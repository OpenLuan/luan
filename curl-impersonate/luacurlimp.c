/*
 * Lua curl-impersonate binding.
 *
 * The coroutine and teardown contract deliberately follows luafan2's
 * fan.http_c implementation:
 *   - fan_coro_park() pins a yielded coroutine;
 *   - fan_coro_wake() resumes it and releases the pin after resume returns;
 *   - the cached main Lua state is invalidated before teardown;
 *   - easy handles and request-owned buffers are released before wake.
 */
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

#include "runtime/loop.h"
#include "runtime/coro.h"

#include <curl/curl.h>
#include <event.h>
#include <event2/event.h>
#include <string.h>
#include <stdlib.h>

extern CURLcode curl_easy_impersonate(CURL *easy, const char *target, int default_headers);

typedef struct CI_Request CI_Request;
typedef struct CI_Sock CI_Sock;
typedef struct CI_Wake CI_Wake;

struct CI_Request {
    CURL *easy;
    struct curl_slist *headers;
    char error[CURL_ERROR_SIZE];
    char *body;
    size_t body_len;
    size_t body_cap;
    char *raw_headers;
    size_t raw_headers_len;
    size_t raw_headers_cap;
    lua_State *co;
    lua_State *main_L;
    int co_ref;
    int onreceive_ref;
    int onheader_ref;
    int buffered;
    int header_dispatched;
    char *cancel_err;
    CURLcode result;
    int nrets;
    int sync_done;
    int completed;
    CI_Request *next;
    CI_Request *prev;
};

struct CI_Sock {
    curl_socket_t fd;
    struct event *ev;
    CI_Sock *next;
    CI_Sock *prev;
};

struct CI_Wake {
    struct event *ev;
    lua_State *co;
    int co_ref;
    int nrets;
    CI_Wake *next;
    CI_Wake *prev;
};

static CURLM *ci_multi;
static struct event *ci_timer;
static struct event *ci_check;
static CI_Request *ci_requests;
static CI_Sock *ci_sockets;
static CI_Wake *ci_wakes;
static lua_State *ci_main_L;
static int ci_running;
static int ci_shutting_down;

static void ci_check_cb(int fd, short what, void *ud);
static void ci_complete(CI_Request *r, int synchronous);
static void ci_wake_cb(int fd, short what, void *ud);
static void push_headers_table(lua_State *L, const char *raw, size_t len);
static void push_reason(lua_State *L, const char *raw, size_t len);
void cleanup_curlimp(void);

static void request_add(CI_Request *r) {
    r->prev = NULL;
    r->next = ci_requests;
    if (ci_requests) ci_requests->prev = r;
    ci_requests = r;
}

static void request_remove(CI_Request *r) {
    if (r->prev) r->prev->next = r->next; else ci_requests = r->next;
    if (r->next) r->next->prev = r->prev;
    r->prev = NULL;
    r->next = NULL;
}

static void sock_add(CI_Sock *s) {
    s->prev = NULL;
    s->next = ci_sockets;
    if (ci_sockets) ci_sockets->prev = s;
    ci_sockets = s;
}

static void sock_remove(CI_Sock *s) {
    if (s->prev) s->prev->next = s->next; else ci_sockets = s->next;
    if (s->next) s->next->prev = s->prev;
    s->prev = NULL;
    s->next = NULL;
}

static void sock_free(CI_Sock *s) {
    if (!s) return;
    sock_remove(s);
    if (s->ev) {
        event_del(s->ev);
        event_free(s->ev);
    }
    free(s);
}

static void wake_add(CI_Wake *w) {
    w->prev = NULL;
    w->next = ci_wakes;
    if (ci_wakes) ci_wakes->prev = w;
    ci_wakes = w;
}

static void wake_remove(CI_Wake *w) {
    if (w->prev) w->prev->next = w->next; else ci_wakes = w->next;
    if (w->next) w->next->prev = w->prev;
    w->prev = NULL;
    w->next = NULL;
}

static int append_bytes(char **dst, size_t *len, size_t *cap, const char *src, size_t n) {
    if (*len + n + 1 > *cap) {
        size_t next = *cap ? *cap * 2 : 8192;
        while (next < *len + n + 1) next *= 2;
        char *grown = (char *)realloc(*dst, next);
        if (!grown) return 0;
        *dst = grown;
        *cap = next;
    }
    memcpy(*dst + *len, src, n);
    *len += n;
    (*dst)[*len] = '\0';
    return 1;
}

static void record_cancel(CI_Request *r, const char *message) {
    if (!r->cancel_err && message) r->cancel_err = strdup(message);
}

static size_t write_cb(char *ptr, size_t size, size_t nmemb, void *ud) {
    CI_Request *r = (CI_Request *)ud;
    size_t n = size * nmemb;
    if (r->buffered && !append_bytes(&r->body, &r->body_len, &r->body_cap, ptr, n)) return 0;
    if (r->onreceive_ref == LUA_NOREF || !ci_main_L || r->cancel_err) return n;
    lua_rawgeti(ci_main_L, LUA_REGISTRYINDEX, r->onreceive_ref);
    lua_pushlstring(ci_main_L, ptr, n);
    if (lua_pcall(ci_main_L, 1, 1, 0) != LUA_OK) {
        const char *message = lua_tostring(ci_main_L, -1);
        record_cancel(r, message ? message : "onreceive callback error");
        lua_pop(ci_main_L, 1);
        return 0;
    }
    int cancelled = lua_isboolean(ci_main_L, -1) && !lua_toboolean(ci_main_L, -1);
    lua_pop(ci_main_L, 1);
    if (cancelled) {
        record_cancel(r, "onreceive callback canceled");
        return 0;
    }
    return n;
}

static size_t header_cb(char *ptr, size_t size, size_t nmemb, void *ud) {
    CI_Request *r = (CI_Request *)ud;
    size_t n = size * nmemb;
    if (!append_bytes(&r->raw_headers, &r->raw_headers_len, &r->raw_headers_cap, ptr, n)) return 0;
    if (r->onheader_ref != LUA_NOREF && !r->header_dispatched && n == 2 && ptr[0] == '\r' && ptr[1] == '\n' && ci_main_L) {
        long status = 0;
        curl_easy_getinfo(r->easy, CURLINFO_RESPONSE_CODE, &status);
        r->header_dispatched = 1;
        lua_rawgeti(ci_main_L, LUA_REGISTRYINDEX, r->onheader_ref);
        lua_newtable(ci_main_L);
        lua_pushinteger(ci_main_L, status); lua_setfield(ci_main_L, -2, "status");
        lua_pushinteger(ci_main_L, status); lua_setfield(ci_main_L, -2, "responseCode");
        push_reason(ci_main_L, r->raw_headers, r->raw_headers_len);
        lua_setfield(ci_main_L, -2, "reason");
        push_headers_table(ci_main_L, r->raw_headers, r->raw_headers_len);
        lua_setfield(ci_main_L, -2, "headers");
        if (lua_pcall(ci_main_L, 1, 1, 0) != LUA_OK) {
            record_cancel(r, "onheader callback error");
            lua_pop(ci_main_L, 1);
            return 0;
        }
        int cancelled = lua_isboolean(ci_main_L, -1) && !lua_toboolean(ci_main_L, -1);
        lua_pop(ci_main_L, 1);
        if (cancelled) {
            record_cancel(r, "onheader callback canceled");
            return 0;
        }
    }
    return n;
}

static void timer_cb(int fd, short what, void *ud) {
    (void)fd;
    (void)what;
    (void)ud;
    if (ci_shutting_down || !ci_multi || !ci_check) return;
    curl_multi_socket_action(ci_multi, CURL_SOCKET_TIMEOUT, 0, &ci_running);
    ci_check_cb(-1, 0, NULL);
}

static int multi_timer_cb(CURLM *m, long timeout_ms, void *ud) {
    (void)m;
    (void)ud;
    if (ci_shutting_down || !ci_timer) return 0;
    if (timeout_ms < 0) {
        evtimer_del(ci_timer);
        return 0;
    }
    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;
    evtimer_add(ci_timer, &tv);
    return 0;
}

static void socket_cb_event(int fd, short what, void *ud) {
    (void)ud;
    if (ci_shutting_down || !ci_multi) return;
    int action = 0;
    if (what & EV_READ) action |= CURL_CSELECT_IN;
    if (what & EV_WRITE) action |= CURL_CSELECT_OUT;
    curl_multi_socket_action(ci_multi, fd, action, &ci_running);
    ci_check_cb(-1, 0, NULL);
}

static int multi_socket_cb(CURL *easy, curl_socket_t fd, int what, void *cbp, void *sockp) {
    (void)easy;
    (void)cbp;
    CI_Sock *s = (CI_Sock *)sockp;
    if (what == CURL_POLL_REMOVE) {
        if (s) {
            curl_multi_assign(ci_multi, fd, NULL);
            sock_free(s);
        }
        return 0;
    }
    if (ci_shutting_down) return 0;
    if (!s) {
        s = (CI_Sock *)calloc(1, sizeof(*s));
        if (!s) return 0;
        s->fd = fd;
        sock_add(s);
        curl_multi_assign(ci_multi, fd, s);
    } else if (s->ev) {
        event_del(s->ev);
        event_free(s->ev);
        s->ev = NULL;
    }
    short mask = EV_PERSIST;
    if (what == CURL_POLL_IN || what == CURL_POLL_INOUT) mask |= EV_READ;
    if (what == CURL_POLL_OUT || what == CURL_POLL_INOUT) mask |= EV_WRITE;
    s->ev = event_new(fan_loop_current_base(), fd, mask, socket_cb_event, s);
    if (s->ev) event_add(s->ev, NULL);
    return 0;
}

static void push_header_key(lua_State *L, const char *p, size_t n) {
    size_t i;
    luaL_Buffer b;
    luaL_buffinit(L, &b);
    for (i = 0; i < n; i++) {
        char c = p[i];
        if (c >= 'A' && c <= 'Z') c = (char)(c + ('a' - 'A'));
        luaL_addchar(&b, c);
    }
    luaL_pushresult(&b);
}

static void push_headers_table(lua_State *L, const char *raw, size_t len) {
    const char *p = raw;
    const char *end = raw + len;
    lua_newtable(L);
    while (p < end) {
        const char *line_end = memchr(p, '\n', (size_t)(end - p));
        const char *stop = line_end ? line_end : end;
        if (stop > p && stop[-1] == '\r') stop--;
        if (stop > p && !(stop - p >= 5 && memcmp(p, "HTTP/", 5) == 0)) {
            const char *colon = memchr(p, ':', (size_t)(stop - p));
            if (colon && colon > p) {
                const char *value = colon + 1;
                while (value < stop && (*value == ' ' || *value == '\t')) value++;
                push_header_key(L, p, (size_t)(colon - p));
                lua_pushlstring(L, value, (size_t)(stop - value));
                lua_settable(L, -3);
            }
        }
        if (!line_end) break;
        p = line_end + 1;
    }
}

static void push_reason(lua_State *L, const char *raw, size_t len) {
    const char *line_end = memchr(raw, '\n', len);
    const char *stop = line_end ? line_end : raw + len;
    const char *first = memchr(raw, ' ', (size_t)(stop - raw));
    if (!first) { lua_pushliteral(L, ""); return; }
    first++;
    const char *second = memchr(first, ' ', (size_t)(stop - first));
    if (!second) { lua_pushliteral(L, ""); return; }
    second++;
    if (stop > second && stop[-1] == '\r') stop--;
    lua_pushlstring(L, second, (size_t)(stop - second));
}

static void push_result(CI_Request *r, CURLcode result, int *nrets) {
    lua_State *co = r->co;
    if (result != CURLE_OK) {
        lua_pushnil(co);
        lua_pushstring(co, r->cancel_err ? r->cancel_err : (r->error[0] ? r->error : curl_easy_strerror(result)));
        *nrets = 2;
        return;
    }
    long status = 0;
    double total = 0;
    curl_easy_getinfo(r->easy, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(r->easy, CURLINFO_TOTAL_TIME, &total);
    lua_newtable(co);
    lua_pushinteger(co, status); lua_setfield(co, -2, "status");
    lua_pushinteger(co, status); lua_setfield(co, -2, "responseCode");
    push_reason(co, r->raw_headers ? r->raw_headers : "", r->raw_headers_len);
    lua_setfield(co, -2, "reason");
    push_headers_table(co, r->raw_headers ? r->raw_headers : "", r->raw_headers_len);
    lua_setfield(co, -2, "headers");
    lua_pushnumber(co, total); lua_setfield(co, -2, "total_time");
    lua_pushlstring(co, r->body ? r->body : "", r->body_len); lua_setfield(co, -2, "body");
    *nrets = 1;
}

static void ci_check_cb(int fd, short what, void *ud) {
    (void)fd;
    (void)what;
    (void)ud;
    if (ci_shutting_down || !ci_multi) return;
    CURLMsg *msg;
    int left = 0;
    while ((msg = curl_multi_info_read(ci_multi, &left)) != NULL) {
        if (msg->msg != CURLMSG_DONE) continue;
        CURL *easy = msg->easy_handle;
        CI_Request *r = NULL;
        curl_easy_getinfo(easy, CURLINFO_PRIVATE, &r);
        curl_multi_remove_handle(ci_multi, easy);
        if (r) {
            int synchronous = (r->co_ref == LUA_NOREF);
            r->result = msg->data.result;
            r->completed = 1;
            request_remove(r);
            ci_complete(r, synchronous);
            if (synchronous) return;
        } else {
            curl_easy_cleanup(easy);
        }
    }
}

static void ci_complete(CI_Request *r, int synchronous) {
    CI_Wake *w;
    r->nrets = 0;
    push_result(r, r->result, &r->nrets);
    free(r->body);
    free(r->raw_headers);
    r->body = NULL;
    r->raw_headers = NULL;
    if (r->headers) curl_slist_free_all(r->headers);
    r->headers = NULL;
    if (r->onreceive_ref != LUA_NOREF) fan_unref_safe(ci_main_L, r->onreceive_ref);
    if (r->onheader_ref != LUA_NOREF) fan_unref_safe(ci_main_L, r->onheader_ref);
    r->onreceive_ref = LUA_NOREF;
    r->onheader_ref = LUA_NOREF;
    free(r->cancel_err);
    r->cancel_err = NULL;
    curl_easy_cleanup(r->easy);
    r->easy = NULL;
    r->sync_done = synchronous;
    if (synchronous) return;
    w = (CI_Wake *)calloc(1, sizeof(*w));
    if (!w) {
        lua_pop(r->co, r->nrets);
        fan_unref_safe(ci_main_L, r->co_ref);
        free(r);
        return;
    }
    w->co = r->co;
    w->co_ref = r->co_ref;
    w->nrets = r->nrets;
    w->ev = evtimer_new(fan_loop_current_base(), ci_wake_cb, w);
    if (!w->ev) {
        lua_pop(r->co, r->nrets);
        fan_unref_safe(ci_main_L, r->co_ref);
        free(w);
        free(r);
        return;
    }
    wake_add(w);
    struct timeval tv = {0, 1};
    event_add(w->ev, &tv);
    free(r);
}

static void ci_wake_cb(int fd, short what, void *ud) {
    (void)fd;
    (void)what;
    CI_Wake *w = (CI_Wake *)ud;
    wake_remove(w);
    event_free(w->ev);
    if (!ci_shutting_down) fan_coro_wake(ci_main_L, w->co, w->co_ref, w->nrets);
    else fan_unref_safe(ci_main_L, w->co_ref);
    free(w);
}

static int l_request(lua_State *L) {
    const char *url;
    const char *method = "GET";
    const char *target = "chrome150";
    const char *body = NULL;
    size_t body_len = 0;
    double timeout = 30.0;
    int default_headers = 1;
    int verify_peer = 1;
    int verify_host = 1;
    long low_speed_limit = 0;
    long low_speed_time = 0;
    long proxyport = 0;
    int proxytunnel = 0;
    const char *proxy = NULL;
    const char *proxyuser = NULL;
    const char *proxypassword = NULL;
    const char *cainfo = NULL;
    const char *capath = NULL;
    CI_Request *r;
    CURLMcode mrc;

    luaL_checktype(L, 1, LUA_TTABLE);
    lua_getfield(L, 1, "url");
    url = luaL_checkstring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "method");
    if (lua_isstring(L, -1)) method = lua_tostring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "target");
    if (lua_isstring(L, -1)) target = lua_tostring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "fingerprint");
    if (lua_isstring(L, -1)) target = lua_tostring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "body");
    if (lua_isstring(L, -1)) body = lua_tolstring(L, -1, &body_len);
    lua_pop(L, 1);
    lua_getfield(L, 1, "timeout");
    if (lua_isnumber(L, -1)) timeout = lua_tonumber(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "default_headers");
    if (lua_isboolean(L, -1)) default_headers = lua_toboolean(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "verify");
    if (lua_isboolean(L, -1)) {
        verify_peer = lua_toboolean(L, -1);
        verify_host = verify_peer;
    }
    lua_pop(L, 1);
    lua_getfield(L, 1, "verify_peer");
    if (lua_isboolean(L, -1)) verify_peer = lua_toboolean(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "verify_host");
    if (lua_isboolean(L, -1)) verify_host = lua_toboolean(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "ssl_verify");
    if (lua_isboolean(L, -1)) {
        verify_peer = lua_toboolean(L, -1);
        verify_host = verify_peer;
    }
    lua_pop(L, 1);
    lua_getfield(L, 1, "low_speed_limit");
    if (lua_isnumber(L, -1)) low_speed_limit = (long)lua_tointeger(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "low_speed_time");
    if (lua_isnumber(L, -1)) low_speed_time = (long)lua_tointeger(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "proxy");
    if (lua_isstring(L, -1)) proxy = lua_tostring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "proxyport");
    if (lua_isnumber(L, -1)) proxyport = (long)lua_tointeger(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "proxyuser");
    if (lua_isstring(L, -1)) proxyuser = lua_tostring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "proxypassword");
    if (lua_isstring(L, -1)) proxypassword = lua_tostring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "proxytunnel");
    if (lua_isboolean(L, -1)) proxytunnel = lua_toboolean(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "cainfo");
    if (lua_isstring(L, -1)) cainfo = lua_tostring(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "capath");
    if (lua_isstring(L, -1)) capath = lua_tostring(L, -1);
    lua_pop(L, 1);

    if (!ci_multi) {
        ci_main_L = fan_coro_main(L);
        ci_shutting_down = 0;
        ci_multi = curl_multi_init();
        if (!ci_multi) return luaL_error(L, "curl_multi_init failed");
        curl_multi_setopt(ci_multi, CURLMOPT_SOCKETFUNCTION, multi_socket_cb);
        curl_multi_setopt(ci_multi, CURLMOPT_TIMERFUNCTION, multi_timer_cb);
        ci_timer = evtimer_new(fan_loop_current_base(), timer_cb, NULL);
        ci_check = evtimer_new(fan_loop_current_base(), ci_check_cb, NULL);
        if (!ci_timer || !ci_check) {
            cleanup_curlimp();
            return luaL_error(L, "failed to create curlimp events");
        }
    }
    r = (CI_Request *)calloc(1, sizeof(*r));
    if (!r) return luaL_error(L, "out of memory");
    r->co = L;
    r->main_L = ci_main_L;
    r->co_ref = LUA_NOREF;
    r->onreceive_ref = LUA_NOREF;
    r->onheader_ref = LUA_NOREF;
    r->buffered = 1;
    lua_getfield(L, 1, "buffered");
    if (lua_isboolean(L, -1)) r->buffered = lua_toboolean(L, -1);
    lua_pop(L, 1);
    r->easy = curl_easy_init();
    if (!r->easy) {
        free(r);
        return luaL_error(L, "curl_easy_init failed");
    }
    if (curl_easy_impersonate(r->easy, target, default_headers) != CURLE_OK) {
        curl_easy_cleanup(r->easy);
        free(r);
        lua_pushboolean(L, 0);
        lua_pushliteral(L, "curl impersonation failed");
        return 2;
    }
    curl_easy_setopt(r->easy, CURLOPT_URL, url);
    curl_easy_setopt(r->easy, CURLOPT_CUSTOMREQUEST, method);
    curl_easy_setopt(r->easy, CURLOPT_TIMEOUT_MS, (long)(timeout * 1000.0));
    curl_easy_setopt(r->easy, CURLOPT_CONNECTTIMEOUT_MS, (long)(timeout * 1000.0));
    curl_easy_setopt(r->easy, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(r->easy, CURLOPT_ACCEPT_ENCODING, "");
    curl_easy_setopt(r->easy, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(r->easy, CURLOPT_SSL_VERIFYPEER, verify_peer ? 1L : 0L);
    curl_easy_setopt(r->easy, CURLOPT_SSL_VERIFYHOST, verify_host ? 2L : 0L);
    if (cainfo && cainfo[0] != '\0') {
        curl_easy_setopt(r->easy, CURLOPT_CAINFO, cainfo);
    }
    if (capath && capath[0] != '\0') {
        curl_easy_setopt(r->easy, CURLOPT_CAPATH, capath);
    }
    curl_easy_setopt(r->easy, CURLOPT_ERRORBUFFER, r->error);
    curl_easy_setopt(r->easy, CURLOPT_PRIVATE, r);
    curl_easy_setopt(r->easy, CURLOPT_WRITEFUNCTION, write_cb);
    curl_easy_setopt(r->easy, CURLOPT_WRITEDATA, r);
    curl_easy_setopt(r->easy, CURLOPT_HEADERFUNCTION, header_cb);
    curl_easy_setopt(r->easy, CURLOPT_HEADERDATA, r);
    if (strcmp(method, "HEAD") == 0) {
        curl_easy_setopt(r->easy, CURLOPT_NOBODY, 1L);
    } else if (strcmp(method, "POST") == 0) {
        curl_easy_setopt(r->easy, CURLOPT_POST, 1L);
        curl_easy_setopt(r->easy, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
        curl_easy_setopt(r->easy, CURLOPT_COPYPOSTFIELDS, body ? body : "");
    } else if (strcmp(method, "GET") != 0) {
        curl_easy_setopt(r->easy, CURLOPT_CUSTOMREQUEST, method);
        if (body) {
            curl_easy_setopt(r->easy, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
            curl_easy_setopt(r->easy, CURLOPT_COPYPOSTFIELDS, body);
        }
    }
    if (proxy) {
        curl_easy_setopt(r->easy, CURLOPT_PROXY, proxy);
        if (proxyport > 0) curl_easy_setopt(r->easy, CURLOPT_PROXYPORT, proxyport);
        if (proxyuser) curl_easy_setopt(r->easy, CURLOPT_PROXYUSERNAME, proxyuser);
        if (proxypassword) curl_easy_setopt(r->easy, CURLOPT_PROXYPASSWORD, proxypassword);
        if (proxytunnel) curl_easy_setopt(r->easy, CURLOPT_HTTPPROXYTUNNEL, 1L);
    }
    if (low_speed_limit > 0 && low_speed_time > 0) {
        curl_easy_setopt(r->easy, CURLOPT_LOW_SPEED_LIMIT, low_speed_limit);
        curl_easy_setopt(r->easy, CURLOPT_LOW_SPEED_TIME, low_speed_time);
    }
    lua_getfield(L, 1, "headers");
    if (lua_istable(L, -1)) {
        lua_pushnil(L);
        while (lua_next(L, -2) != 0) {
            if (lua_isstring(L, -2) && lua_isstring(L, -1)) {
                const char *key = lua_tostring(L, -2);
                const char *value = lua_tostring(L, -1);
                size_t line_len = strlen(key) + strlen(value) + 3;
                char *line = (char *)malloc(line_len);
                if (line) {
                    snprintf(line, line_len, "%s: %s", key, value);
                    r->headers = curl_slist_append(r->headers, line);
                    free(line);
                }
            } else if (lua_isnumber(L, -2) && lua_isstring(L, -1)) {
                r->headers = curl_slist_append(r->headers, lua_tostring(L, -1));
            }
            lua_pop(L, 1);
        }
        if (r->headers) curl_easy_setopt(r->easy, CURLOPT_HTTPHEADER, r->headers);
    }
    lua_pop(L, 1);
    lua_getfield(L, 1, "onreceive");
    if (lua_isfunction(L, -1)) r->onreceive_ref = luaL_ref(L, LUA_REGISTRYINDEX);
    else lua_pop(L, 1);
    lua_getfield(L, 1, "onheader");
    if (lua_isfunction(L, -1)) r->onheader_ref = luaL_ref(L, LUA_REGISTRYINDEX);
    else lua_pop(L, 1);
    mrc = curl_multi_add_handle(ci_multi, r->easy);
    if (mrc != CURLM_OK) {
        curl_easy_cleanup(r->easy);
        if (r->headers) curl_slist_free_all(r->headers);
        fan_unref_safe(ci_main_L, r->onreceive_ref);
        fan_unref_safe(ci_main_L, r->onheader_ref);
        r->onreceive_ref = LUA_NOREF;
        r->onheader_ref = LUA_NOREF;
        free(r);
        return luaL_error(L, "curl_multi_add_handle: %s", curl_multi_strerror(mrc));
    }
    request_add(r);

    /* Match fan.http_c: drive the first action before parking. Some failures
     * complete synchronously; the current coroutine must not be resumed. */
    {
        int still_running = 0;
        curl_multi_socket_action(ci_multi, CURL_SOCKET_TIMEOUT, 0, &still_running);
        ci_check_cb(-1, 0, NULL);
    }
    if (r->completed) {
        int nrets = r->nrets;
        free(r);
        return nrets;
    }

    r->co_ref = fan_coro_park(L);
    if (r->co_ref == LUA_NOREF) {
        request_remove(r);
        curl_multi_remove_handle(ci_multi, r->easy);
        curl_easy_cleanup(r->easy);
        if (r->headers) curl_slist_free_all(r->headers);
        free(r->body);
        free(r->raw_headers);
        fan_unref_safe(ci_main_L, r->onreceive_ref);
        fan_unref_safe(ci_main_L, r->onheader_ref);
        free(r->cancel_err);
        r->onreceive_ref = LUA_NOREF;
        r->onheader_ref = LUA_NOREF;
        free(r);
        return luaL_error(L, "curlimp.request must be called from a coroutine");
    }
    return lua_yield(L, 0);
}

void cleanup_curlimp(void) {
    lua_State *owner = ci_main_L;
    ci_shutting_down = 1;
    ci_main_L = NULL;
    if (ci_check) {
        event_del(ci_check);
        event_free(ci_check);
        ci_check = NULL;
    }
    if (ci_timer) {
        event_del(ci_timer);
        event_free(ci_timer);
        ci_timer = NULL;
    }
    while (ci_wakes) {
        CI_Wake *w = ci_wakes;
        wake_remove(w);
        event_free(w->ev);
        fan_unref_safe(owner, w->co_ref);
        free(w);
    }
    while (ci_requests) {
        CI_Request *r = ci_requests;
        request_remove(r);
        if (r->easy && ci_multi) curl_multi_remove_handle(ci_multi, r->easy);
        if (r->easy) curl_easy_cleanup(r->easy);
        if (r->headers) curl_slist_free_all(r->headers);
        free(r->body);
        free(r->raw_headers);
        fan_unref_safe(owner, r->co_ref);
        fan_unref_safe(owner, r->onreceive_ref);
        fan_unref_safe(owner, r->onheader_ref);
        free(r->cancel_err);
        free(r);
    }
    while (ci_sockets) sock_free(ci_sockets);
    if (ci_multi) {
        curl_multi_cleanup(ci_multi);
        ci_multi = NULL;
    }
    ci_running = 0;
}

static int ci_module_gc(lua_State *L) {
    (void)L;
    cleanup_curlimp();
    return 0;
}

static char ci_registry_key;
static const luaL_Reg ci_funcs[] = {
    {"request", l_request},
    {NULL, NULL}
};

int luaopen_curlimp(lua_State *L) {
    lua_pushlightuserdata(L, &ci_registry_key);
    lua_rawget(L, LUA_REGISTRYINDEX);
    if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        lua_newuserdata(L, 1);
        if (luaL_newmetatable(L, "curlimp.state")) {
            lua_pushcfunction(L, ci_module_gc);
            lua_setfield(L, -2, "__gc");
        }
        lua_setmetatable(L, -2);
        lua_pushlightuserdata(L, &ci_registry_key);
        lua_pushvalue(L, -2);
        lua_rawset(L, LUA_REGISTRYINDEX);
    }
    lua_pop(L, 1);
    luaL_newlib(L, ci_funcs);
    return 1;
}
