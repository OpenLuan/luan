#define _GNU_SOURCE
#include <lua.h>
#include <lauxlib.h>

#include <dirent.h>
#include <errno.h>
#include <fnmatch.h>
#include <pthread.h>
#include <regex.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sys/stat.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_FILE_SIZE (1024 * 1024)
#define MAX_DEPTH 50
#define MAX_SYMLINK_DEPTH 5
#define MAX_RESULTS 500
#define MAX_NOTES 20


typedef struct scan_ctx {
    char *root;
    char *mode;
    char *needle;
    char *type;
    int glob;
    int regex;
    int depth;
    int limit;
    int offset;
    int total;
    int shown;
    unsigned long long scanned_files;
    unsigned long long scanned_bytes;
    char *out;
    size_t len;
    size_t cap;
    char *error;
    char *skipped_dirs[MAX_NOTES];
    int skipped_dir_count;
    int skipped_dir_more;
    char *skipped_large[MAX_NOTES];
    int skipped_large_count;
    int skipped_large_more;
    char **skip_dir_names;
    int skip_dir_name_count;
    regex_t re;
    int re_ok;
    _Atomic int *cancel_requested;
} scan_ctx;

static void set_error(scan_ctx *ctx, const char *message) {
    if (!ctx->error && message) ctx->error = strdup(message);
}

static int append_text(scan_ctx *ctx, const char *text) {
    size_t n = strlen(text);
    if (ctx->len + n + 1 > ctx->cap) {
        size_t cap = ctx->cap ? ctx->cap : 4096;
        while (ctx->len + n + 1 > cap) {
            if (cap > (size_t)-1 / 2) return 0;
            cap *= 2;
        }
        char *out = realloc(ctx->out, cap);
        if (!out) return 0;
        ctx->out = out;
        ctx->cap = cap;
    }
    memcpy(ctx->out + ctx->len, text, n);
    ctx->len += n;
    ctx->out[ctx->len] = '\0';
    return 1;
}

static char *join_path(const char *a, const char *b) {
    size_t na = strlen(a), nb = strlen(b);
    int slash = na > 0 && a[na - 1] != '/';
    char *path = malloc(na + nb + (slash ? 2 : 1));
    if (!path) return NULL;
    memcpy(path, a, na);
    if (slash) path[na++] = '/';
    memcpy(path + na, b, nb);
    path[na + nb] = '\0';
    return path;
}

static int path_glob(const char *pattern, const char *path) {
    const char *ps = strchr(pattern, '/');
    const char *xs = strchr(path, '/');
    size_t pn = ps ? (size_t)(ps - pattern) : strlen(pattern);
    size_t xn = xs ? (size_t)(xs - path) : strlen(path);
    if (pn == 2 && pattern[0] == '*' && pattern[1] == '*') {
        if (!ps) return 1;
        if (path_glob(ps + 1, path)) return 1;
        return xs && path_glob(pattern, xs + 1);
    }
    char *part = malloc(pn + 1), *name = malloc(xn + 1);
    if (!part || !name) {
        free(part);
        free(name);
        return 0;
    }
    memcpy(part, pattern, pn); part[pn] = '\0';
    memcpy(name, path, xn); name[xn] = '\0';
    int matched = fnmatch(part, name, 0) == 0;
    free(part);
    free(name);
    if (!matched) return 0;
    if (!ps) return !xs;
    return xs && path_glob(ps + 1, xs + 1);
}

static void note_path(char **items, int *count, int *more, const char *path) {
    for (int i = 0; i < *count; i++) if (!strcmp(items[i], path)) return;
    if (*count < MAX_NOTES) {
        items[*count] = strdup(path);
        if (items[*count]) (*count)++;
    } else {
        (*more)++;
    }
}

static int skipped_dir(const scan_ctx *ctx, const char *name) {
    for (int i = 0; i < ctx->skip_dir_name_count; i++) {
        if (!strcmp(name, ctx->skip_dir_names[i])) return 1;
    }
    return 0;
}

static int hidden_dir(const char *name) {
    return name[0] == '.' && strcmp(name, ".") && strcmp(name, "..");
}

static int type_match(const scan_ctx *ctx, char kind, int target_is_dir) {
    if (!ctx->type || !ctx->type[0]) return 1;
    if (ctx->type[0] == 'l') return kind == 'L';
    if (ctx->type[0] == 'd') return target_is_dir;
    if (ctx->type[0] == 'f') return !target_is_dir;
    return 1;
}

static int name_match(const scan_ctx *ctx, const char *name, const char *relative) {
    if (!ctx->needle[0]) return 1;
    if (ctx->glob) {
        if (strchr(ctx->needle, '/')) return path_glob(ctx->needle, relative);
        return fnmatch(ctx->needle, name, 0) == 0;
    }
    return strstr(name, ctx->needle) != NULL;
}

static int line_match(const scan_ctx *ctx, const char *line) {
    if (ctx->regex) return ctx->re_ok && regexec(&ctx->re, line, 0, NULL, 0) == 0;
    const char *start = ctx->needle;
    const char *p = ctx->needle;
    while (*p) {
        if (*p == '|' || (*p == '\\' && p[1] == '|')) {
            size_t n = (size_t)(p - start);
            if (n > 0) {
                char *term = malloc(n + 1);
                if (!term) return 0;
                memcpy(term, start, n); term[n] = '\0';
                int found = strstr(line, term) != NULL;
                free(term);
                if (found) return 1;
            }
            if (*p == '\\') p++;
            start = p + 1;
        }
        p++;
    }
    return *start && strstr(line, start) != NULL;
}

static void emit_record(scan_ctx *ctx, char kind, const char *relative, int line, const char *text) {
    ctx->total++;
    if (ctx->total <= ctx->offset || ctx->shown >= ctx->limit) return;
    size_t need = strlen(relative) + (text ? strlen(text) : 0) + 64;
    char *record = malloc(need);
    if (!record) {
        set_error(ctx, "out of memory");
        return;
    }
    snprintf(record, need, "%c\t%s\t%d\t%s\n", kind, relative, line, text ? text : "");
    if (!append_text(ctx, record)) set_error(ctx, "out of memory");
    else ctx->shown++;
    free(record);
}

static void grep_file(scan_ctx *ctx, const char *full, const char *relative, int force) {
    if (ctx->cancel_requested && atomic_load(ctx->cancel_requested)) return;
    struct stat st;
    if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) return;
    if (!force && st.st_size >= MAX_FILE_SIZE) {
        note_path(ctx->skipped_large, &ctx->skipped_large_count, &ctx->skipped_large_more, relative);
        return;
    }
    FILE *file = fopen(full, "rb");
    if (!file) return;
    setvbuf(file, NULL, _IOFBF, 64 * 1024);
    ctx->scanned_files++;
    unsigned char probe[512];
    size_t probe_n = fread(probe, 1, sizeof(probe), file);
    ctx->scanned_bytes += probe_n;
    for (size_t i = 0; i < probe_n; i++) {
        if (probe[i] == 0) {
            fclose(file);
            return;
        }
    }
    rewind(file);
    char *line = NULL;
    size_t cap = 0;
    int number = 0;
    while (getline(&line, &cap, file) >= 0) {
        number++;
        size_t n = strlen(line);
        while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = '\0';
        if (line_match(ctx, line)) emit_record(ctx, 'M', relative, number, line);
        if (ctx->error) break;
    }
    if (ferror(file)) clearerr(file);
    if (st.st_size > 512) ctx->scanned_bytes += (unsigned long long)st.st_size - 512;
    free(line);
    fclose(file);
}

static void walk(scan_ctx *ctx, const char *dir, const char *prefix, int depth, int symlink_depth) {
    if (depth > ctx->depth || ctx->error || (ctx->cancel_requested && atomic_load(ctx->cancel_requested))) return;
    DIR *stream = opendir(dir);
    if (!stream) return;
    struct dirent *entry;
    while ((entry = readdir(stream)) && !ctx->error && !(ctx->cancel_requested && atomic_load(ctx->cancel_requested))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        char *full = join_path(dir, entry->d_name);
        char *relative = prefix[0] ? join_path(prefix, entry->d_name) : strdup(entry->d_name);
        if (!full || !relative) {
            free(full); free(relative);
            set_error(ctx, "out of memory");
            break;
        }
        struct stat link_st;
        if (lstat(full, &link_st) == 0) {
            struct stat target_st;
            int target_is_dir = stat(full, &target_st) == 0 && S_ISDIR(target_st.st_mode);
            int entry_is_symlink = S_ISLNK(link_st.st_mode);
            int next_symlink_depth = symlink_depth + (entry_is_symlink ? 1 : 0);
            char kind = entry_is_symlink ? 'L' : (S_ISDIR(link_st.st_mode) ? 'D' : 'F');
            if (!strcmp(ctx->mode, "find") && type_match(ctx, kind, target_is_dir) && name_match(ctx, entry->d_name, relative))
                emit_record(ctx, kind, relative, 0, "");
            if (target_is_dir) {
                if (!strcmp(ctx->mode, "grep")) {
                    if (skipped_dir(ctx, entry->d_name)) {
                        note_path(ctx->skipped_dirs, &ctx->skipped_dir_count, &ctx->skipped_dir_more, relative);
                    } else if (hidden_dir(entry->d_name)) {
                        /* Match the Lua implementation: other hidden directories are silent. */
                    } else if (depth < ctx->depth && next_symlink_depth <= MAX_SYMLINK_DEPTH) {
                        walk(ctx, full, relative, depth + 1, next_symlink_depth);
                    }
                } else if (skipped_dir(ctx, entry->d_name)) {
                    /* find reports the directory itself but does not descend. */
                    note_path(ctx->skipped_dirs, &ctx->skipped_dir_count, &ctx->skipped_dir_more, relative);
                } else if (depth < ctx->depth && next_symlink_depth <= MAX_SYMLINK_DEPTH) {
                    walk(ctx, full, relative, depth + 1, next_symlink_depth);
                }
            } else if (!target_is_dir && !strcmp(ctx->mode, "grep")) {
                grep_file(ctx, full, relative, 0);
            }
        }
        free(full);
        free(relative);
    }
    closedir(stream);
}

static void free_ctx(scan_ctx *ctx) {
    if (!ctx) return;
    free(ctx->root);
    free(ctx->mode);
    free(ctx->needle);
    free(ctx->type);
    free(ctx->out);
    free(ctx->error);
    for (int i = 0; i < ctx->skipped_dir_count; i++) free(ctx->skipped_dirs[i]);
    for (int i = 0; i < ctx->skipped_large_count; i++) free(ctx->skipped_large[i]);
    for (int i = 0; i < ctx->skip_dir_name_count; i++) free(ctx->skip_dir_names[i]);
    free(ctx->skip_dir_names);
    free(ctx);
}

static char *copy_lua_string(lua_State *L, int index, const char *fallback) {
    const char *value = luaL_optstring(L, index, fallback);
    return value ? strdup(value) : NULL;
}

typedef struct scan_task {
    uint64_t id;
    pthread_mutex_t mutex;
    pthread_t worker;
    int worker_started;
    int state;
    _Atomic int cancel_requested;
    scan_ctx *ctx;
    struct scan_task *next;
} scan_task;

enum { TASK_PENDING = 0, TASK_DONE = 1, TASK_ERROR = 2, TASK_CANCELLED = 3 };

static pthread_mutex_t tasks_mutex = PTHREAD_MUTEX_INITIALIZER;
static scan_task *tasks;
static uint64_t next_task_id = 1;

static scan_ctx *prepare_ctx(lua_State *L, int first) {
    scan_ctx *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->root = copy_lua_string(L, first, "");
    ctx->mode = copy_lua_string(L, first + 1, "grep");
    ctx->needle = copy_lua_string(L, first + 2, "");
    ctx->depth = luaL_optinteger(L, first + 3, 20);
    ctx->limit = luaL_optinteger(L, first + 4, 200);
    ctx->offset = luaL_optinteger(L, first + 5, 0);
    if (lua_istable(L, first + 6)) {
        lua_getfield(L, first + 6, "type"); ctx->type = copy_lua_string(L, -1, ""); lua_pop(L, 1);
        lua_getfield(L, first + 6, "name_mode"); ctx->glob = !strcmp(luaL_optstring(L, -1, "literal"), "glob"); lua_pop(L, 1);
        lua_getfield(L, first + 6, "pattern_mode"); ctx->regex = !strcmp(luaL_optstring(L, -1, "literal"), "regex"); lua_pop(L, 1);
        lua_getfield(L, first + 6, "skip_dirs");
        if (lua_istable(L, -1)) {
            size_t count = lua_rawlen(L, -1);
            ctx->skip_dir_names = calloc(count, sizeof(char *));
            if (count > 0 && !ctx->skip_dir_names) set_error(ctx, "out of memory");
            for (size_t i = 1; i <= count && !ctx->error; i++) {
                lua_rawgeti(L, -1, (lua_Integer)i);
                const char *name = lua_tostring(L, -1);
                if (name && name[0]) {
                    char *copy = strdup(name);
                    if (!copy) set_error(ctx, "out of memory");
                    else ctx->skip_dir_names[ctx->skip_dir_name_count++] = copy;
                }
                lua_pop(L, 1);
            }
        }
        lua_pop(L, 1);
    } else ctx->type = strdup("");
    if (!ctx->root || !ctx->mode || !ctx->needle || !ctx->type) { free_ctx(ctx); return NULL; }
    if (ctx->depth < 0) ctx->depth = 0;
    if (ctx->depth > MAX_DEPTH) ctx->depth = MAX_DEPTH;
    if (ctx->limit < 1) ctx->limit = 1;
    if (ctx->limit > MAX_RESULTS) ctx->limit = MAX_RESULTS;
    if (ctx->offset < 0) ctx->offset = 0;
    if (ctx->regex) {
        ctx->re_ok = regcomp(&ctx->re, ctx->needle, REG_EXTENDED | REG_NOSUB) == 0;
        if (!ctx->re_ok) set_error(ctx, "invalid POSIX regular expression");
    }
    return ctx;
}

static void execute_ctx(scan_ctx *ctx) {
    if (!ctx->error) {
        struct stat st;
        if (stat(ctx->root, &st) != 0) set_error(ctx, strerror(errno));
        else if (S_ISREG(st.st_mode) && !strcmp(ctx->mode, "grep")) {
            const char *slash = strrchr(ctx->root, '/');
            grep_file(ctx, ctx->root, slash ? slash + 1 : ctx->root, 1);
        } else if (S_ISDIR(st.st_mode)) {
            struct stat root_link_st;
            int root_symlink_depth = lstat(ctx->root, &root_link_st) == 0 && S_ISLNK(root_link_st.st_mode) ? 1 : 0;
            walk(ctx, ctx->root, "", 0, root_symlink_depth);
        } else set_error(ctx, "path is not a regular file or directory");
    }
    if (ctx->regex && ctx->re_ok) { regfree(&ctx->re); ctx->re_ok = 0; }
    if (ctx->cancel_requested && atomic_load(ctx->cancel_requested)) return;
    if (ctx->error) return;
    char note[1024];
    for (int i = 0; i < ctx->skipped_dir_count; i++) {
        snprintf(note, sizeof(note), "#\tSKIPDIR\t%s\n", ctx->skipped_dirs[i]);
        if (!append_text(ctx, note)) { set_error(ctx, "out of memory"); return; }
    }
    if (ctx->skipped_dir_more) { snprintf(note, sizeof(note), "#\tSKIPDIR_MORE\t%d\n", ctx->skipped_dir_more); if (!append_text(ctx, note)) { set_error(ctx, "out of memory"); return; } }
    for (int i = 0; i < ctx->skipped_large_count; i++) {
        snprintf(note, sizeof(note), "#\tSKIPFILE\t%s\n", ctx->skipped_large[i]);
        if (!append_text(ctx, note)) { set_error(ctx, "out of memory"); return; }
    }
    if (ctx->skipped_large_more) { snprintf(note, sizeof(note), "#\tSKIPFILE_MORE\t%d\n", ctx->skipped_large_more); if (!append_text(ctx, note)) { set_error(ctx, "out of memory"); return; } }
    snprintf(note, sizeof(note), "#\tTOTAL\t%d\tSHOWN\t%d\tFILES\t%llu\tBYTES\t%llu\n", ctx->total, ctx->shown, ctx->scanned_files, ctx->scanned_bytes);
    if (!append_text(ctx, note)) set_error(ctx, "out of memory");
}

static int push_result(lua_State *L, scan_ctx *ctx) {
    if (ctx->error) { lua_pushboolean(L, 0); lua_pushstring(L, ctx->error); }
    else { lua_pushboolean(L, 1); lua_pushlstring(L, ctx->out ? ctx->out : "", ctx->len); }
    return 2;
}

static int scan(lua_State *L) {
    scan_ctx *ctx = prepare_ctx(L, 1);
    if (!ctx) return luaL_error(L, "out of memory");
    execute_ctx(ctx);
    int result = push_result(L, ctx);
    free_ctx(ctx);
    return result;
}

static void *scan_worker(void *arg) {
    scan_task *task = arg;
    execute_ctx(task->ctx);
    pthread_mutex_lock(&task->mutex);
    task->state = atomic_load(&task->cancel_requested) ? TASK_CANCELLED : (task->ctx->error ? TASK_ERROR : TASK_DONE);
    pthread_mutex_unlock(&task->mutex);
    return NULL;
}

static scan_task *find_task_locked(uint64_t id) {
    for (scan_task *task = tasks; task; task = task->next) if (task->id == id) return task;
    return NULL;
}

static int start_scan(lua_State *L) {
    scan_task *task = calloc(1, sizeof(*task));
    if (!task) return luaL_error(L, "out of memory");
    task->ctx = prepare_ctx(L, 1);
    if (!task->ctx) { free(task); return luaL_error(L, "out of memory"); }
    atomic_init(&task->cancel_requested, 0);
    task->ctx->cancel_requested = &task->cancel_requested;
    pthread_mutex_init(&task->mutex, NULL);
    pthread_mutex_lock(&tasks_mutex);
    task->id = next_task_id++;
    if (next_task_id == 0) next_task_id = 1;
    task->next = tasks;
    tasks = task;
    if (pthread_create(&task->worker, NULL, scan_worker, task) != 0) {
        tasks = task->next;
        pthread_mutex_unlock(&tasks_mutex);
        free_ctx(task->ctx); pthread_mutex_destroy(&task->mutex); free(task);
        return luaL_error(L, "failed to create file scan worker");
    }
    task->worker_started = 1;
    pthread_mutex_unlock(&tasks_mutex);
    lua_pushinteger(L, (lua_Integer)task->id);
    return 1;
}

static int poll_scan(lua_State *L) {
    uint64_t id = (uint64_t)luaL_checkinteger(L, 1);
    pthread_mutex_lock(&tasks_mutex);
    scan_task *task = find_task_locked(id);
    if (!task) {
        pthread_mutex_unlock(&tasks_mutex);
        lua_pushliteral(L, "error"); lua_pushboolean(L, 0); lua_pushliteral(L, "unknown file scan task"); return 3;
    }
    pthread_mutex_lock(&task->mutex);
    pthread_mutex_unlock(&tasks_mutex);
    int state = task->state;
    if (state == TASK_PENDING) { pthread_mutex_unlock(&task->mutex); lua_pushliteral(L, "pending"); return 1; }
    if (state == TASK_CANCELLED) { pthread_mutex_unlock(&task->mutex); lua_pushliteral(L, "cancelled"); lua_pushboolean(L, 0); lua_pushliteral(L, "file scan cancelled"); return 3; }
    int result = push_result(L, task->ctx);
    pthread_mutex_unlock(&task->mutex);
    lua_pushstring(L, state == TASK_DONE ? "done" : "error");
    lua_insert(L, -result - 1);
    return result + 1;
}

static int cancel_scan(lua_State *L) {
    uint64_t id = (uint64_t)luaL_checkinteger(L, 1);
    pthread_mutex_lock(&tasks_mutex);
    scan_task *task = find_task_locked(id);
    if (!task) { pthread_mutex_unlock(&tasks_mutex); return 0; }
    pthread_mutex_lock(&task->mutex);
    atomic_store(&task->cancel_requested, 1);
    pthread_mutex_unlock(&task->mutex);
    pthread_mutex_unlock(&tasks_mutex);
    return 0;
}

static int release_scan(lua_State *L) {
    uint64_t id = (uint64_t)luaL_checkinteger(L, 1);
    pthread_mutex_lock(&tasks_mutex);
    scan_task *task = find_task_locked(id);
    if (!task) {
        pthread_mutex_unlock(&tasks_mutex);
        return 0;
    }
    pthread_mutex_lock(&task->mutex);
    int state = task->state;
    pthread_mutex_unlock(&task->mutex);
    if (state == TASK_PENDING) {
        pthread_mutex_unlock(&tasks_mutex);
        return luaL_error(L, "file scan task is still running");
    }
    scan_task **link = &tasks;
    while (*link && *link != task) link = &(*link)->next;
    if (*link == task) *link = task->next;
    pthread_mutex_unlock(&tasks_mutex);
    if (task->worker_started) pthread_join(task->worker, NULL);
    free_ctx(task->ctx); pthread_mutex_destroy(&task->mutex); free(task);
    return 0;
}

LUA_API int luaopen_file_scan(lua_State *L) {
    luaL_Reg funcs[] = {
        {"scan", scan}, {"start", start_scan}, {"poll", poll_scan},
        {"cancel", cancel_scan}, {"release", release_scan}, {NULL, NULL}
    };
    luaL_newlib(L, funcs);
    return 1;
}
