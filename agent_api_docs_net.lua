-- luan/agent_api_docs_net.lua | Auto-split static docs part (from agent_tools get_lua_api_docs).
return {
    ["fan.http"] = [=[fan.http — HTTP client (coroutine-based, yields until response arrives)
Methods: fan.http.get(arg), fan.http.post(arg), fan.http.put(arg), fan.http.patch(arg), fan.http.delete(arg), fan.http.head(arg)
All methods yield the current coroutine while waiting for the HTTP response. The server continues
handling other requests during this time. No callback needed — the call returns the response directly.
If arg is a string, it is used as the url. Otherwise arg is a table with these keys:
Request options:
- url (string) — the URL
- headers (table?) — {key=value, key2=value2}
- body (string?) — request body (for POST/PUT/PATCH)
- timeout (number?) — low speed timeout in seconds (less than 1byte/s triggers timeout)
- conntimeout (number?) — connection timeout in seconds
- cookiejar (string?) — cookie file path (use "/dev/null" to disable cookies)
- ssl_verifypeer (integer?) — 0 to skip SSL peer verification
- cainfo (string?) — per-request PEM CA bundle path
- capath (string?) — per-request hashed CA directory
- follow_redirects (boolean?) — override the module default for this call
- max_redirects (integer?) — redirect limit, default 5
- proxy (string?) — HTTP proxy. One param is enough:
    "http://user:pass@host:port" (libcurl parses user/pass/host/port).
    Or host-only with proxyport / proxyuser / proxypassword.
- proxyport (integer?) — optional if port is in proxy URL
- proxyuser (string?) — optional if userinfo is in proxy URL
- proxypassword (string?) — optional if userinfo is in proxy URL
- proxytunnel (integer?) — CURLOPT_HTTPPROXYTUNNEL (1 = CONNECT tunnel; useful for HTTPS)
- verbose (boolean?) — log request details to verbose.log
- onreceive (function?) — callback for each decoded body chunk
- onheader (function?) — callback once after status and headers are parsed
- buffered (boolean?) — default true; retain the aggregate body even with onreceive;
  set false for streaming-only consumers
- onsend (function?) — upload callback (alternative to body)
Response table:
- status (integer) and responseCode (integer) — HTTP status code aliases
- body (string) — complete body by default; may be absent when buffered=false
- headers (table) — {singlekey="value", multikey={"v1","v2"}}
- cookies (table) — list of cookies
- error (string?) — error message, MUST check this to confirm request completed;
  M21 surfaces specific TLS/DNS/socket reasons instead of generic connection error
Utility: fan.http.escape(str), fan.http.unescape(str) — URL encode/decode
  - Relative URLs (starting with "/") auto-resolve to http://127.0.0.1:PORT/slug/path
  - Internal auth token is auto-injected for local requests
Example:
  local r = fan.http.get({url="https://api.example.com/data", timeout=10})
  if not r.error and r.responseCode == 200 then
    local data = json.decode(r.body)
  end
  local r = fan.http.post({url="https://api.example.com/submit",
    headers={["Content-Type"]="application/json"},
    body=json.encode({key="value"}), timeout=10})
Concurrent requests pattern (coroutine pool):
  local counter = 0
  local max_concurrent = 5
  for i, item in ipairs(items) do
    while counter >= max_concurrent do fan.sleep(0.2) end
    local co = coroutine.create(function()
      local r = fan.http.get({url = item.url, timeout = 15})
      if r and not r.error then
-- process r.body here (inside this coroutine)
      end
      counter = counter - 1
    end)
    counter = counter + 1
    coroutine.resume(co)
  end
  while counter > 0 do fan.sleep(0.2) end
Note: HTTP result is only available INSIDE the coroutine that yielded. The outer
coroutine.resume() returns immediately (with nil) when http yields — do NOT use
its return value as the HTTP response.]=],
    ["curlimp"] = [=[curlimp — HTTP client with browser TLS/JA3/HTTP2 fingerprint impersonation (coroutine-based, yields until response arrives)
Same underlying libcurl as fan.http but calls curl_easy_impersonate(easy, target, default_headers)
to activate a real browser's ClientHello / cipher order / ALPN / HTTP2 SETTINGS + window frames,
so servers running JA3/JA4/HTTP2 fingerprint filters cannot tell it apart from a real browser.
Use when a normal HTTP client gets 403/blocked or a captcha wall; use fan.http for everything else
(proxy, cookies, streaming callbacks — curlimp does not have those).

API: local ci = require("curlimp")
     local ok, resp = ci.request(arg)      -- yields; resumed with (ok, resp) or (false, err_str)

arg (table):
  url (string, required)
  method (string?)                 GET (default), POST, PUT, DELETE, etc.
  target (string?)                 impersonation profile, default "chrome150".
                                   Common: chrome131, chrome136, chrome146, chrome150,
                                           chrome-latest, firefox133, safari18_0, edge136.
                                           Server availability depends on the linked
                                           libcurl-impersonate build.
  headers (array of strings?)      ["User-Agent: ...", "Accept: ..."] — full lines, NOT map.
                                   Appended to the browser's default headers when
                                   default_headers=true; replace them entirely when false.
  body (string?)                   request body (POST/PUT)
  timeout (number?)                seconds (default 30)
  default_headers (bool?)          keep browser default headers ordering (default true)
  ssl_verify (bool?)               verify peer + host (default true; false skips both)
  low_speed_limit (number?)        bytes/sec threshold; abort when throughput stays below it
                                   for low_speed_time seconds. Both must be > 0 to activate
                                   (libcurl contract); default 0/0 disables the check.
  low_speed_time (number?)         seconds window for low_speed_limit (see above).
  proxy (string?)                  proxy URL, e.g. "http://host:port" or
                                   "socks5://host:port". Full URL form (http://user:pass@host:port)
                                   also supported — libcurl parses embedded credentials.
  proxyport (number?)              override port (only when proxy is host-only without port)
  proxyuser (string?)              proxy auth username (optional override for full-URL form)
  proxypassword (string?)          proxy auth password
  proxytunnel (bool?)              force HTTP CONNECT tunneling (default false); required
                                   for HTTPS targets through an HTTP proxy.

resp (table on success):
  status (integer)                 HTTP response code
  headers (string)                 raw header block, CRLF-separated lines
  body (string)                    response body after libcurl's automatic content
                                   decoding (gzip/deflate/br/zstd when supported by
                                   the linked libcurl-impersonate build)
  total_time (number)              seconds

Error: returns (false, err_string) on transport / impersonate() failure.
Follows redirects automatically (max 5). No cookiejar / onreceive stream options.

Example:
  local ci = require("curlimp")
  local ok, r = ci.request({
    url = "https://example.com/",
    target = "chrome131",
    headers = {"Accept-Language: en-US,en;q=0.9"},
    timeout = 20,
  })
  if not ok then error(r) end
  if r.status == 200 then process(r.body) end

Concurrent requests (fan.http-style coroutine pool works the same):
  local counter, done = 0, 0
  local N, MAX = 20, 10
  local results = {}
  for i = 1, N do
    while counter >= MAX do fan.sleep(0.02) end
    counter = counter + 1
    coroutine.resume(coroutine.create(function()
      local ok, r = ci.request({url = urls[i], timeout = 30})
      results[i] = ok and r or {error = r}
      counter = counter - 1; done = done + 1
    end))
  end
  while done < N do fan.sleep(0.02) end

Availability: native module, preloaded by the host (caplua.c) on Xcode / Docker builds.
Dev builds without the native lib have curlimp = nil in the sandbox; require("curlimp") then
raises "not available in sandbox" — pcall it or feature-detect before calling.]=],
    ["fan.sleep"] = [[fan.sleep — pause the current coroutine (coroutine-based, yields until time elapses)
fan.sleep(sec)
  sec (number) — seconds to sleep, e.g. 0.5, 1.0, 3. The argument is in SECONDS, not milliseconds.
  Passing a value > 60 raises an error (likely a unit mistake).
  Under exec_lua/exec_module wall-clock budget: max 5s per call; also cannot exceed remaining budget.
Yields the coroutine — other requests continue processing during the sleep.
Example:
  fan.sleep(2.5)   -- sleep 2.5 seconds
  fan.sleep(0.1)   -- sleep 100ms]],
    ["utils.gettime"] = [[utils.gettime — current unix time as a float (sub-second precision)
utils.gettime() -> number
Returns seconds since the Unix epoch, e.g. 1735603200.4821. Preferred over os.time() for
timestamps and duration measurements when you need sub-second resolution.
Compared with os.*:
  os.time()      -> integer seconds since epoch (no sub-second precision)
  os.clock()     -> disabled in sandbox; calling it raises an error. Use utils.gettime().
  os.difftime()  -> seconds between two os.time() values
  os.date(fmt?, t?) -> format a timestamp (accepts utils.gettime's float; will truncate)
Use os.date("!%Y-%m-%dT%H:%M:%SZ", utils.gettime()) for ISO-8601 UTC.
Examples:
  local t0 = utils.gettime()
  do_work()
  print(string.format("took %.3fs", utils.gettime() - t0))
  local now_iso = os.date("!%Y-%m-%dT%H:%M:%SZ", utils.gettime())]],
    ["fan.tcp"] = [[fan.tcp — TCP client/server (coroutine and callback APIs)

Coroutine API (v1-style, must run inside a coroutine):
- conn = fan.tcp.connect(host, port, opts?) — yields until connected; returns conn or raises on failure.
- server = fan.tcp.bind(host, port, onaccept) — accepts clients and invokes onaccept(client) in a coroutine.
- conn:send(data) -> true or nil, error
- conn:receive([n]) -> data, or nil, error; without n returns currently available bytes and yields when needed
- conn:close(), conn:shutdown([how]), conn:pause_read(), conn:resume_read()
- conn:getsockname(), conn:getpeername() -> host, port
- server:close(), server:getport()

Callback API (immediate handle return):
- conn = fan.tcp.connect_async{host, port, ssl?, ssl_host?, ssl_verifypeer?, ssl_verifyhost?, cainfo?, capath?, pkcs12?, connect_timeout?, read_timeout?, write_timeout?, evdns?, onconnected(conn), onread(conn, data), onsendready(conn), ondisconnected(conn, reason)}
- server = fan.tcp.bind_async{host?, port?, ssl?, cert?, key?, onaccept(server, client)}
- async client methods: send, close, reconnect, shutdown, pause_read, resume_read, getsockname, getpeername
- async server methods: close, rebind, getport
- accepted client methods: bind{onread, onsendready, ondisconnected}, send, close, flush, remoteinfo, pause_read, resume_read

All callback forms are self-first in luafan2; `worker` and `callback_self_first` are rejected by the async API.
Example coroutine client:
  local tcp = require("fan").tcp
  local conn = tcp.connect("127.0.0.1", 9000)
  conn:send("hello")
  local data = conn:receive()
Example callback client:
  local tcp = require("fan").tcp
  local conn = tcp.connect_async{
    host = "127.0.0.1", port = 9000,
    onconnected = function(conn) conn:send("hello") end,
    onread = function(conn, data) print(data) end,
  }
Note: fan.tcp is a C-level sub-table registered under the built-in fan module. `require("fan.tcp")` is also supported by a compatibility loader.]],

    ["fan.udpd"] = [[fan.udpd — DEPRECATED compatibility API

This v1 compatibility shim aliases the callback API from fan.udp.
Use `require("fan").udp` and `fan.udp.new_async` / `make_dest` for new code.
The shim remains available for legacy code but should not be used for new implementations.]],

    ["fan.tcpd"] = [[fan.tcpd — DEPRECATED compatibility API

This v1 compatibility shim aliases the callback API from fan.tcp.
Use `require("fan").tcp` and `fan.tcp.connect_async` / `bind_async` for new code.
The shim remains available for legacy code but should not be used for new implementations.]],

    ["fan.udp"] = [[fan.udp — UDP socket (coroutine and callback APIs)

`fan.udp` is a C-level sub-table registered under the built-in `fan` module. Use `require("fan").udp` for new code; `require("fan.udp")` is also supported by a compatibility loader.

Coroutine API:
- sock = fan.udp.new(bind_host?, bind_port?) — create a socket; `sock:recv()` yields until a datagram arrives.
- sock:send(data, host?, port?) or sock:send(data, dest?) — send a datagram.
- sock:recv() -> data, sender; sock:close()

Callback API:
- sock = fan.udp.new_async{bind_host?, bind_port?, host?, port?, onread(sock, data, dest), onsendready(sock)}
- dest = fan.udp.make_dest(host, port); dests = fan.udp.make_dests(host, port)
- sock:send(data, dest?), sock:send_req(), sock:getPort(), sock:rebind(), sock:close()
- dest:getHost(), dest:getIP(), dest:getPort()

All callback forms are self-first in luafan2; `callback_self_first` is not supported, and `make_dest` DNS resolution is synchronous in the current v2 implementation.
Example:
  local udp = require("fan").udp
  local sock = udp.new_async{
    bind_port = 0,
    onread = function(sock, data, dest) print(data, dest:getIP()) end,
  }
  sock:send("hello", udp.make_dest("127.0.0.1", 9000))]],
    ["fan.httpd"] = [[fan.httpd — HTTP server (C core, event-driven; onService fires in coroutine context)

The sandbox exposes fan.httpd (the public LuaFan v2 HTTP server shim). onService is the
ONLY entry point — the Lua-side Router sugar (serv:get/post/use/...) belongs
to fan.httpd.httpd and is NOT available here. Route inside onService yourself
by inspecting req.method and req.path.

Trust model: bound port is NOT protected by luan auth. Anything that can
reach the bind host talks to onService directly. Bind to 127.0.0.1 for
private local endpoints; only bind 0.0.0.0 when you intend LAN/public reach
and have your own auth in onService.

Create server: info = fan.httpd.bind(arg)
  arg keys:
    host (string?) — bind host, default "0.0.0.0" (prefer "127.0.0.1")
    port (integer?) — bind port, 0 or nil = random free port
    onService(req, resp) — called per request; runs in the server coroutine
    cert (string?) — TLS cert PEM path (libevent >= 2.1.5)
    key (string?)  — TLS key PEM path
  returns info = { serv = <server>, host = <string>, port = <integer> }
    info.serv:rebind() — rebind same host/port (e.g. after suspend)
  Capture info.port when you passed port=0 to learn the OS-assigned port.

HTTP_REQUEST (req):
  req.method  (string) — GET / POST / ...
  req.path    (string) — request path (no query)
  req.query   (string) — raw query string; preserve order, duplicates, encoding
  req.params  (table)  — decoded query + urlencoded form map; form values win
  req.headers (table)  — {header_name="value"}; repeated names keep the last value
  req.body    (string) — full request body (subject to max_content_length)
  req.http_version (string) — "1.0" or "1.1"
  req:query_values(name) — new array of every decoded URL-query value for name,
                           in wire order; excludes form-body values
  req:available() — bytes still readable from input stream
  req:read()      — pull next chunk from input stream, nil when done

HTTP_RESPONSE (resp):
  resp:addheader(k, v)             — before reply/reply_start
  resp:reply(status, msg, body?)   — one-shot response
  resp:reply_start(status, msg)    — begin chunked/streaming reply
  resp:reply_chunk(data)           — append body chunk
  resp:reply_end()                 — finish streaming reply
  State machine: PENDING -> STARTED -> COMPLETED (invalid transitions error).

Lifecycle: `info.serv` keeps the listener alive as long as it is reachable.
Nothing in the sandbox auto-closes it on request end / reload / site delete
— hold a reference in _S or module upvalue and manage it yourself. Leaking
the reference leaves the port bound until the luan process exits.

Example — private JSON echo on a random loopback port:
  local httpd = require("fan.httpd")
  local json  = require("fan.json")
  local info = httpd.bind({
    host = "127.0.0.1",
    port = 0,
    onService = function(req, resp)
      if req.method ~= "POST" then
        resp:reply(405, "Method Not Allowed", "")
        return
      end
      resp:addheader("Content-Type", "application/json; charset=utf-8")
      resp:reply(200, "OK", json.encode({echo = req.body, path = req.path}))
    end,
  })
  _S.echo_server = info      -- pin so it is not GC'd
  _S.echo_port   = info.port -- share the assigned port with other handlers]],
    ["fan.stream"] = [[fan.stream — Binary stream reader/writer (little-endian byte packing)

Create: s = fan.stream.new([data])
  new() — empty stream for writing
  new(data) — stream initialized with data for reading

Write methods (append to stream):
  s:AddU8(n)      — 1 byte unsigned int
  s:AddU16(n)     — 2 bytes unsigned int
  s:AddU24(n)     — 3 bytes unsigned int
  s:AddS24(n)     — 3 bytes signed int
  s:AddU30(n)     — 1-5 bytes variable-length unsigned int (7 bits per byte, high bit = continuation)
  s:AddD64(n)     — 8 bytes double
  s:AddBytes(str) — raw bytes (length = #str)
  s:AddString(str) — length-prefixed string

Read methods (consume from stream):
  s:GetU8()       — 1 byte unsigned int
  s:GetU16()      — 2 bytes unsigned int
  s:GetU24()      — 3 bytes unsigned int
  s:GetS24()      — 3 bytes signed int
  s:GetU30()      — variable-length unsigned int (returns nil if incomplete)
  s:GetU32()      — 4 bytes unsigned int
  s:GetD64()      — 8 bytes double
  s:GetBytes(n)   — n raw bytes as string
  s:GetString()   — length-prefixed string (returns nil, expected_len if incomplete)

Control methods:
  s:available()   — bytes remaining to read
  s:package()     — finalize write stream, return full binary string
  s:prepare_get() — switch write stream to read mode
  s:prepare_add() — switch read stream to append mode
  s:mark()        — mark current read position
  s:reset()       — rewind to last mark

Example — pack/unpack a message:
  local stream = require("fan.stream")
  local s = stream.new()
  s:AddU8(1)
  s:AddString("hello")
  s:AddD64(3.14)
  local packet = s:package()

  local r = stream.new(packet)
  r:prepare_get()
  local version = r:GetU8()      -- 1
  local msg = r:GetString()      -- "hello"
  local val = r:GetD64()         -- 3.14]],
    ["fan.objectbuf"] = [[fan.objectbuf — Compact binary codec for Lua values (tables, numbers, strings, bools)

Access: fan.objectbuf  or  require("fan.objectbuf")
API:
  bin = objectbuf.encode(value [, sym])
    Encode a Lua value to a binary string. Optional sym from objectbuf.symbol()
    shrinks payloads with repeated keys/strings.
  value = objectbuf.decode(bin [, sym])
    Decode binary back to Lua. If encode used sym, decode must pass the same sym.
  sample_list = objectbuf.sample(value [, max_count])
    Collect frequent atoms (default max 127) — helper before building a symbol table.
  sym = objectbuf.symbol(value)
    Build a symbol table from a sample value for smaller encode/decode.

Notes:
  - Pure in-memory codec; no network/file I/O.
  - Output is binary (may contain non-UTF-8 bytes). Prefer base64/hex only when you
    must embed in JSON text; for WSS Binary frames send raw bytes.
  - Functions / userdata / threads are not portable payload types — stick to tables,
    strings, numbers, booleans, nil (nil fields are typically omitted).
  - Empty tables round-trip as tables; array vs map semantics follow Lua table shape.

Example:
  local objectbuf = require("fan.objectbuf")
  local msg = { v = 1, type = "tool_result", id = "req_1", ok = true, n = 42 }
  local bin = objectbuf.encode(msg)
  local back = objectbuf.decode(bin)
  assert(back.type == "tool_result" and back.n == 42)

  -- Shared dictionary for many similar messages:
  local sample = { type = "tool_request", tool = "list_files", args = { path = "" } }
  local sym = objectbuf.symbol(sample)
  local b1 = objectbuf.encode(sample, sym)
  local d1 = objectbuf.decode(b1, sym)]],
    ["json"] = [[json — JSON encoding/decoding
json.encode(value) — serialize Lua value to JSON string
  - raises on unsupported types, NaN/Inf, non-string object keys, and circular tables
  - circular tables raise "cannot encode a circular table as JSON"; shared non-cyclic
    subtables are allowed because detection is per recursion path
  - finite floating-point values use %.17g and must round-trip exactly after decode;
    do not reduce precision to %.15g
json.decode(str) — parse JSON string to Lua value; parse errors include line/col
json.array(t?) — create/mark a table as array type (encodes as [] when empty)
json.object(t?) — create/mark a table as object type (encodes as {} when empty)
  - NEVER use bare {} for an intentionally empty container — its shape is ambiguous
  - Empty array:  json.array()  → []
  - Empty object: json.object() → {}
  - Tables with string keys encode as objects
  - nil values in tables are omitted
  Anti-pattern (common AI mistake):
    local out = {}              -- BAD for an intentionally empty JSON list/object
    table.insert(out, x)
    return out / json.encode(out)
  Correct:
    local out = json.array()    -- GOOD: always start lists this way
    table.insert(out, x)
    return out / json.encode(out)
  Nested empty fields:
    return { items = json.array(), meta = json.object() }]],
    ["md5"] = [[md5 — MD5 hashing
local m = md5.new()       — create new MD5 context
m:update(data)            — feed data (can call multiple times)
m:digest()                — finalize and return hex digest string
m:reset()                 — reset for reuse

Shortcut: md5.sum(data) is NOT available; use md5.new():update(data):digest()]],
    ["base64"] = [[base64 — Base64 encoding/decoding
base64.encode(str)  — encode string to base64
base64.decode(str)  — decode base64 to string]],
}
