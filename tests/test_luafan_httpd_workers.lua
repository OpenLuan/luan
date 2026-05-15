-- test_luafan_httpd_workers.lua (cli mode; run via luan CLI with workers >= 2)
-- Multi-worker validation for luafan's C HTTPD (fan.httpd.core) and the core
-- HTTP client (fan.http.core). Contract asserted here is documented in
-- luafan/docs/threading-model.md (sections 3-4) and luafan/docs/api/httpd.md.
--
-- Scenarios:
--   1. distribute mode (worker omitted, worker pool present): each worker
--      owns a listener with SO_REUSEPORT; every request reports
--      req.worker_id >= 0 and is handled by a worker-owned base;
--   2. worker = -1: single instance on the main base, req.worker_id == -1;
--   3. worker = N: single instance pinned to worker N, req.worker_id == N;
--   4. invalid worker values are rejected (non-integer, < -1, >= pool size);
--   5. /metrics is served by the distributed instances;
--   6. WebSocket is accepted on a worker and then send/ping/pong/close are
--      driven from the main thread (cross-thread marshalling to the owner);
--   7. core HTTP client worker rules: worker = -1 on the main thread is
--      accepted; a worker id that does not match the current thread is
--      rejected, and the rejected call must not wedge the pool (it raises a
--      Lua error from a helper running with the coarse Lua lock held — see
--      luafan/src/http.c:http_lua_error and threading-model.md §2);
--   8. cross-worker WebSocket: a WS pinned to worker 0 is driven from an HTTP
--      handler running on worker 1.
--
-- Exit code 0 == pass (run_unit.sh treats non-zero as fail).

local fan = require 'fan'

local failed = false
local function check(name, cond, extra)
    if cond then
        print("PASS " .. name)
    else
        print("FAIL " .. name .. (extra ~= nil and (": " .. tostring(extra)) or ""))
        failed = true
    end
end

local function wait_until(pred, secs)
    local steps = math.max(1, math.floor((secs or 1) / 0.02))
    for _ = 1, steps do
        if pred() then return true end
        fan.sleep(0.02)
    end
    return pred()
end

local ok_core, core = pcall(require, 'fan.httpd')
check("fan.httpd.core available", ok_core, core)
if not ok_core then
    print("RESULT FAIL")
    os.exit(1)
end

local WORKERS_WANTED = 8
local workers = (fan.worker_count and fan.worker_count()) or 0
if workers < WORKERS_WANTED and fan.workers_init then
    pcall(fan.workers_init, WORKERS_WANTED)
    workers = (fan.worker_count and fan.worker_count()) or 0
end
check("event worker pool enabled (>= 8)", workers >= WORKERS_WANTED, workers)
if workers < WORKERS_WANTED then
    print("RESULT FAIL")
    os.exit(1)
end

local http_lua = require 'fan.http.http'
local function fetch(url)
    local ok, res = pcall(http_lua.get, { url = url })
    if not ok then return nil, res end
    return res
end

-- Bounded fetch: never blocks the test if the server does not answer.
local function fetch_timeout(url, secs)
    local out = nil
    local co = coroutine.wrap(function()
        local ok, r = pcall(http_lua.get, { url = url })
        if ok then out = r end
    end)
    co()
    wait_until(function() return out ~= nil end, secs or 3)
    return out
end

local function close_server(s)
    if s and s.serv then pcall(function() s.serv:close() end) end
end

-- Bounded liveness probe for one worker: bind a pinned server on that worker
-- and confirm it answers. A wedged worker pool (e.g. a leaked global Lua lock)
-- makes every worker stop answering, so this guards the error paths below.
local function worker_alive(i, secs)
    local d = core.bind{ host = "127.0.0.1", port = 0, worker = i,
        onService = function(req, resp) resp:reply(200, "OK", "p") end }
    local r = fetch_timeout("http://127.0.0.1:" .. d.port .. "/", secs or 1)
    close_server(d)
    return r ~= nil and r.responseCode == 200
end

-- ---------------------------------------------------------------- 1) distribute
local seen, hits = {}, 0
local srv = core.bind{
    host = "127.0.0.1", port = 0,
    onService = function(req, resp)
        hits = hits + 1
        seen[req.worker_id] = (seen[req.worker_id] or 0) + 1
        resp:reply(200, "OK", "distribute")
    end,
}
check("distribute bind ok", srv and srv.port, srv and srv.port)
local base = "http://127.0.0.1:" .. tostring(srv and srv.port or 0) .. "/"

local served = 0
for _ = 1, 8 do
    local res = fetch(base)
    if res and res.responseCode == 200 then served = served + 1 end
end
check("distribute serves 8 requests", served == 8 and hits == 8,
      "served=" .. served .. " hits=" .. hits)

local distinct, nonneg = 0, true
for k in pairs(seen) do
    distinct = distinct + 1
    if type(k) ~= "number" or k < 0 then nonneg = false end
end
check("distribute requests report worker_id >= 0", nonneg)
check("distribute uses worker-owned listeners", distinct >= 1 and distinct <= workers,
      "distinct=" .. distinct .. "/" .. workers)

local mres = fetch(base .. "metrics")
check("/metrics responds 200", mres and mres.responseCode == 200)
check("/metrics exposes requests_total",
      mres and mres.body and mres.body:find("requests_total", 1, true) ~= nil)

close_server(srv)
srv = nil
collectgarbage("collect")

-- ---------------------------------------------------------------- 2) worker = -1
local main_seen = false
local srv2 = core.bind{
    host = "127.0.0.1", port = 0, worker = -1,
    onService = function(req, resp)
        if req.worker_id == -1 then main_seen = true end
        resp:reply(200, "OK", "main")
    end,
}
check("worker=-1 bind ok", srv2 and srv2.port)
local base2 = "http://127.0.0.1:" .. tostring(srv2 and srv2.port or 0) .. "/"
local ok2 = 0
for _ = 1, 3 do
    local res = fetch(base2)
    if res and res.responseCode == 200 then ok2 = ok2 + 1 end
end
check("worker=-1 serves", ok2 == 3, ok2)
check("worker=-1 reports worker_id == -1", main_seen)
close_server(srv2)
srv2 = nil
collectgarbage("collect")

-- ---------------------------------------------------------------- 3) worker = 0
local w0_seen = false
local srv3 = core.bind{
    host = "127.0.0.1", port = 0, worker = 0,
    onService = function(req, resp)
        if req.worker_id == 0 then w0_seen = true end
        resp:reply(200, "OK", "w0")
    end,
}
check("worker=0 bind ok", srv3 and srv3.port)
local base3 = "http://127.0.0.1:" .. tostring(srv3 and srv3.port or 0) .. "/"
local ok3 = 0
for _ = 1, 3 do
    local res = fetch(base3)
    if res and res.responseCode == 200 then ok3 = ok3 + 1 end
end
check("worker=0 serves", ok3 == 3, ok3)
check("worker=0 reports worker_id == 0", w0_seen)
do
    local probe3 = fetch_timeout(base3, 3)
    check("fetch_timeout helper works", probe3 and probe3.responseCode == 200,
          probe3 and probe3.responseCode)
end
close_server(srv3)
srv3 = nil
collectgarbage("collect")

-- ---------------------------------------------------------------- 4) invalid worker
local invalid = {
    { "worker >= pool size", { host = "127.0.0.1", port = 0, worker = workers, onService = function() end } },
    { "worker < -1",         { host = "127.0.0.1", port = 0, worker = -2, onService = function() end } },
    { "worker non-integer",  { host = "127.0.0.1", port = 0, worker = "x", onService = function() end } },
}
for _, case in ipairs(invalid) do
    local okb, s = pcall(core.bind, case[2])
    close_server(s)
    check("rejects " .. case[1], not okb)
end

-- ------------------------------------------------------- 5) WebSocket cross-thread
local ws_req, ws_accepted = nil, false
local srv4 = core.bind{
    host = "127.0.0.1", port = 0,
    onService = function(req, resp)
        if req:is_websocket_upgrade() then
            local okw = pcall(function() req:websocket_accept() end)
            if okw then
                ws_accepted = true
                ws_req = req
            end
        else
            resp:reply(200, "OK", "ws-host")
        end
    end,
}
check("websocket host bind ok", srv4 and srv4.port)

local tcpd = require 'fan.tcpd'
local ws_buf, ws_connected = "", false
local ws_conn = tcpd.connect{
    host = "127.0.0.1", port = srv4.port,
    onconnected = function() ws_connected = true end,
    onread = function(_, data) ws_buf = ws_buf .. data end,
}
wait_until(function() return ws_connected end, 3)
ws_conn:send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ..
             "Connection: Upgrade\r\n" ..
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ..
             "Sec-WebSocket-Version: 13\r\n\r\n")
check("websocket upgrade completes",
      wait_until(function() return ws_buf:find("101", 1, true) ~= nil end, 3),
      ws_buf)
check("websocket accepted", ws_accepted)
check("websocket request reports worker_id >= 0",
      ws_req ~= nil and type(ws_req.worker_id) == "number" and ws_req.worker_id >= 0,
      ws_req and ws_req.worker_id)

if ws_req then
    local ok_send = pcall(function() ws_req:websocket_send("hello-from-main") end)
    check("cross-thread websocket_send accepted", ok_send)
    check("client receives cross-thread frame payload",
          wait_until(function() return ws_buf:find("hello-from-main", 1, true) ~= nil end, 3),
          ws_buf)
    check("cross-thread websocket_ping accepted",
          pcall(function() ws_req:websocket_ping("p") end))
    check("cross-thread websocket_pong accepted",
          pcall(function() ws_req:websocket_pong("q") end))
    check("cross-thread websocket_close accepted",
          pcall(function() ws_req:websocket_close(1000, "bye") end))
end
pcall(function() ws_conn:close() end)
close_server(srv4)
srv4 = nil
collectgarbage("collect")

-- ------------------------------------- 6) core HTTP client inside a worker thread
-- The per-worker CURLM runtime must serve a request issued from a worker
-- callback (worker option omitted -> the current worker's runtime).
local http_core_worker = require 'http_compat'
local backend = core.bind{
    host = "127.0.0.1", port = 0, worker = -1,
    onService = function(req, resp) resp:reply(200, "OK", "backend-ok") end,
}
check("upstream backend bind ok", backend and backend.port)

local upstream_body, upstream_worker = nil, nil
local srv6 = core.bind{
    host = "127.0.0.1", port = 0,
    onService = function(req, resp)
        local ok, res = pcall(http_core_worker.get,
                              { url = "http://127.0.0.1:" .. backend.port .. "/" })
        if ok and res and res.responseCode == 200 then
            upstream_body = res.body
            upstream_worker = req.worker_id
            resp:reply(200, "OK", "upstream=" .. tostring(res.body))
        else
            resp:reply(500, "ERR", tostring(res))
        end
    end,
}
local res6 = fetch("http://127.0.0.1:" .. srv6.port .. "/")
check("worker-thread core client request succeeds",
      res6 and res6.responseCode == 200, res6 and res6.body)
check("worker-thread core client saw backend body",
      upstream_body == "backend-ok", upstream_body)
check("worker-thread core client ran on a worker",
      type(upstream_worker) == "number" and upstream_worker >= 0, upstream_worker)
close_server(srv6)
srv6 = nil
close_server(backend)
backend = nil
collectgarbage("collect")

-- ------------------------------------------------- 7) core HTTP client worker rules
local ok_http_core, http_core = pcall(require, 'http_compat')
check("fan.http.core available", ok_http_core, http_core)

local srv5 = core.bind{
    host = "127.0.0.1", port = 0, worker = -1,
    onService = function(req, resp) resp:reply(200, "OK", "core-client") end,
}
local base5 = "http://127.0.0.1:" .. tostring(srv5 and srv5.port or 0) .. "/"

if ok_http_core then
    local ok_main, res_main = pcall(http_core.get, { url = base5, worker = -1 })
    check("core client accepts worker=-1 on the main thread",
          ok_main and res_main and res_main.responseCode == 200,
          ok_main and tostring(res_main and res_main.responseCode) or res_main)

    local ok_bad = pcall(http_core.get, { url = base5, worker = 0 })
    check("core client rejects a non-matching worker id", not ok_bad)

    -- Regression: the rejected call raises a Lua error from a helper that runs
    -- with the coarse Lua lock held. Leaking that level leaves the global
    -- recursive mutex owned by the main thread and freezes every worker thread
    -- (luafan/docs/threading-model.md §2) — all workers must still answer.
    local alive = 0
    for i = 0, workers - 1 do
        if worker_alive(i) then alive = alive + 1 end
    end
    check("all workers survive a rejected core client call", alive == workers,
          "alive=" .. alive .. "/" .. workers)
end
close_server(srv5)
srv5 = nil
collectgarbage("collect")

-- -------------------------- 8) cross-worker WebSocket (worker N -> worker M)
-- A WebSocket pinned to worker 0 is driven from an HTTP handler running on
-- worker 1, exercising the cross-worker owner-loop marshalling path.
local cw_buf, cw_connected, cw_req = "", false, nil

local ws0 = core.bind{
    host = "127.0.0.1", port = 0, worker = 0,
    onService = function(req, resp)
        if req:is_websocket_upgrade() then
            if pcall(function() req:websocket_accept() end) then
                cw_req = req
            end
        else
            resp:reply(200, "OK", "ws0")
        end
    end,
}
check("cross-worker ws server bind ok", ws0 and ws0.port)
local probe = fetch_timeout("http://127.0.0.1:" .. ws0.port .. "/probe", 3)
check("cross-worker ws server serves plain http",
      probe and probe.responseCode == 200, probe and probe.responseCode)

local cw_conn = tcpd.connect{
    host = "127.0.0.1", port = ws0.port,
    onconnected = function() cw_connected = true end,
    onread = function(_, data) cw_buf = cw_buf .. data end,
}
wait_until(function() return cw_connected end, 5)
cw_conn:send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ..
             "Connection: Upgrade\r\n" ..
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ..
             "Sec-WebSocket-Version: 13\r\n\r\n")
check("cross-worker ws upgrade",
      wait_until(function() return cw_buf:find("101", 1, true) ~= nil end, 5), cw_buf)
check("cross-worker ws accepted on worker 0",
      cw_req ~= nil and cw_req.worker_id == 0, cw_req and cw_req.worker_id)

local ctl_worker = nil
local ctl = core.bind{
    host = "127.0.0.1", port = 0, worker = 1,
    onService = function(req, resp)
        ctl_worker = req.worker_id
        local ok = false
        if cw_req then
            ok = pcall(function() cw_req:websocket_send("cross-worker-hello") end)
        end
        resp:reply(ok and 200 or 500, "OK", "ctl")
    end,
}
check("cross-worker control server bind ok", ctl and ctl.port)
local ctl_res = fetch_timeout("http://127.0.0.1:" .. ctl.port .. "/", 3)
check("cross-worker control request ok", ctl_res and ctl_res.responseCode == 200,
      ctl_res and ctl_res.responseCode)
check("control handler ran on worker 1", ctl_worker == 1, ctl_worker)
check("cross-worker send crossed the worker boundary",
      cw_req ~= nil and ctl_worker ~= nil and cw_req.worker_id ~= ctl_worker,
      cw_req and cw_req.worker_id)
check("client received cross-worker frame",
      wait_until(function() return cw_buf:find("cross-worker-hello", 1, true) ~= nil end, 5),
      cw_buf)

pcall(function() cw_conn:close() end)
close_server(ctl)
ctl = nil
close_server(ws0)
ws0 = nil
collectgarbage("collect")

print(failed and "RESULT FAIL" or "RESULT PASS")
os.exit(failed and 1 or 0)
