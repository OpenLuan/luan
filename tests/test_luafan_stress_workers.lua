-- test_luafan_stress_workers.lua (cli mode; run via luan CLI, workers >= 8)
-- Stress/quality validation for the luafan multi-worker runtime. Complements
-- test_luafan_httpd_workers.lua (functional contract) by pushing concurrency,
-- sustained throughput, long-lived WebSockets and teardown cycles through the
-- real worker pool using independent SO_REUSEPORT listeners.
--
-- Scenarios:
--   A  200 simultaneous HTTP clients on a distributed listener: every response
--      is 200, the server counts every request, and worker-owned listeners serve them;
--   B  10000 serial requests with exact server-side accounting;
--   C  100 concurrent WebSockets, each receiving a distinct cross-thread frame
--      queued from the main thread (owner-loop marshalling under load);
--   D  5000 back-to-back cross-thread sends from the main thread on one socket;
--      every payload must arrive at the client;
--   D2 cross-worker WebSocket pressure: a WebSocket pinned to worker 0 is
--      driven by HTTP handlers running on every other worker (N sends each);
--      every frame must cross the worker boundary and arrive intact;
--   E  500 bind/close/collect cycles in distribute mode (async teardown under
--      worker load) with no crash/hang;
--   F  a fresh server still serves correctly after the stress phases;
--   G  Lua heap does not grow unbounded across the whole run.
--
-- Exit code 0 == pass.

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

-- fan.gettime() returns Unix wall-clock seconds with sub-second precision.
local function now()
    return fan.gettime()
end

local function wait_until(pred, secs)
    local steps = math.max(1, math.floor((secs or 1) / 0.01))
    for _ = 1, steps do
        if pred() then return true end
        fan.sleep(0.01)
    end
    return pred()
end

local function close_server(s)
    if s and s.serv then pcall(function() s.serv:close() end) end
end

local function count_occurrences(s, sub)
    local n, pos = 0, 1
    while true do
        local i = s:find(sub, pos, true)
        if not i then break end
        n = n + 1
        pos = i + #sub
    end
    return n
end

local function distinct_workers(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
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

local ok_core, core = pcall(require, 'fan.httpd')
check("fan.httpd.core available", ok_core, core)
if not ok_core then
    print("RESULT FAIL")
    os.exit(1)
end

local http_lua = require 'fan.http.http'
local tcpd = require 'fan.tcpd'

-- Bounded HTTP GET: never blocks the run if the server does not answer.
local function fetch_timeout(url, secs)
    local out = nil
    coroutine.wrap(function()
        local ok, r = pcall(http_lua.get, { url = url })
        if ok then out = r end
    end)()
    wait_until(function() return out ~= nil end, secs or 10)
    return out
end

local mem_start = collectgarbage("count")

-- ============================================================ A) concurrent burst
local A_CONC = 200
local hits, seen = 0, {}
local srv = core.bind{
    host = "127.0.0.1", port = 0,
    onService = function(req, resp)
        hits = hits + 1
        seen[req.worker_id] = (seen[req.worker_id] or 0) + 1
        resp:reply(200, "OK", "stress")
    end,
}
check("A distributed listener bind ok", srv and srv.port)
local base = "http://127.0.0.1:" .. tostring(srv and srv.port or 0) .. "/"

local done, okc, failc = 0, 0, 0
local tA = now()
for _ = 1, A_CONC do
    coroutine.wrap(function()
        local ok, res = pcall(http_lua.get, { url = base })
        if ok and res and res.responseCode == 200 then
            okc = okc + 1
        else
            failc = failc + 1
        end
        done = done + 1
    end)()
end
local finishedA = wait_until(function() return done >= A_CONC end, 60)
local dtA = now() - tA
check("A concurrent burst completes", finishedA, "done=" .. done)
check("A no failed requests", failc == 0, "fail=" .. failc)
check("A all responses 200 and counted", okc == A_CONC and hits == A_CONC,
      "ok=" .. okc .. " hits=" .. hits)
local distinctA = distinct_workers(seen)
-- SO_REUSEPORT does not guarantee that one short connection burst visits
-- every listener, especially on macOS. D2 below provides deterministic
-- cross-worker coverage; this phase verifies valid worker ownership instead.
check("A uses valid worker-owned listeners", distinctA >= 1 and distinctA <= workers,
      "distinct=" .. distinctA .. "/" .. workers)
do
    local parts = {}
    for k, v in pairs(seen) do
        parts[#parts + 1] = string.format("worker[%s]=%d", tostring(k), v)
    end
    table.sort(parts)
    print("INFO A distribution: " .. table.concat(parts, " "))
end
print(string.format("INFO A: %d concurrent in %.3fs (%.0f req/s)", A_CONC, dtA, A_CONC / math.max(dtA, 1e-6)))

-- ============================================================ B) serial throughput
local B_N = 10000
seen = {}
local baseB = hits
local tB = now()
local okB = 0
for _ = 1, B_N do
    local ok, res = pcall(http_lua.get, { url = base })
    if ok and res and res.responseCode == 200 then okB = okB + 1 end
end
local dtB = now() - tB
check("B serial throughput all 200", okB == B_N, "ok=" .. okB)
check("B exact server accounting", hits - baseB == B_N, "delta=" .. (hits - baseB))
local distinctB = distinct_workers(seen)
check("B serial load uses worker-owned listeners", distinctB >= 1 and distinctB <= workers,
      "distinct=" .. distinctB)
print(string.format("INFO B: %d serial in %.3fs (%.0f req/s), %d workers used",
                    B_N, dtB, B_N / math.max(dtB, 1e-6), distinctB))

close_server(srv)
srv = nil
collectgarbage("collect")

-- ============================================================ C) concurrent websockets
local C_WS = 100
local ws_reqs = {}
local srvC = core.bind{
    host = "127.0.0.1", port = 0,
    onService = function(req, resp)
        if req:is_websocket_upgrade() then
            if pcall(function() req:websocket_accept() end) then
                ws_reqs[#ws_reqs + 1] = req
            end
        else
            resp:reply(200, "OK", "ws")
        end
    end,
}
check("C websocket host bind ok", srvC and srvC.port)

local clients = {}
for i = 1, C_WS do
    local rec = { buf = "", connected = false }
    local conn = tcpd.connect{
        host = "127.0.0.1", port = srvC.port,
        onconnected = function() rec.connected = true end,
        onread = function(_, data) rec.buf = rec.buf .. data end,
    }
    clients[i] = { conn = conn, rec = rec }
end
local connectedC = wait_until(function()
    for i = 1, C_WS do
        if not clients[i].rec.connected then return false end
    end
    return true
end, 20)
check("C all websocket clients connected", connectedC)

for i = 1, C_WS do
    clients[i].conn:send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ..
                         "Connection: Upgrade\r\n" ..
                         "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ..
                         "Sec-WebSocket-Version: 13\r\n\r\n")
end
local acceptedC = wait_until(function() return #ws_reqs >= C_WS end, 20)
check("C all websockets accepted", acceptedC, #ws_reqs)

for i = 1, #ws_reqs do
    pcall(function() ws_reqs[i]:websocket_send("ws-msg-" .. i) end)
end
local gotC = wait_until(function()
    for i = 1, C_WS do
        if not clients[i].rec.buf:find("ws-msg-", 1, true) then return false end
    end
    return true
end, 30)
check("C every client received a cross-thread frame", gotC)
print(string.format("INFO C: %d concurrent websockets, %d accepted", C_WS, #ws_reqs))

for i = 1, C_WS do pcall(function() clients[i].conn:close() end) end
close_server(srvC)
srvC = nil
collectgarbage("collect")

-- ============================================================ D) cross-thread burst
local D_N = 5000
local dreq = nil
local srvD = core.bind{
    host = "127.0.0.1", port = 0,
    onService = function(req, resp)
        if req:is_websocket_upgrade() then
            if pcall(function() req:websocket_accept() end) then dreq = req end
        else
            resp:reply(200, "OK", "d")
        end
    end,
}
local drec = { buf = "", connected = false }
local dconn = tcpd.connect{
    host = "127.0.0.1", port = srvD.port,
    onconnected = function() drec.connected = true end,
    onread = function(_, data) drec.buf = drec.buf .. data end,
}
wait_until(function() return drec.connected end, 5)
dconn:send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ..
           "Connection: Upgrade\r\n" ..
           "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ..
           "Sec-WebSocket-Version: 13\r\n\r\n")
check("D websocket accepted", wait_until(function() return dreq ~= nil end, 5))

if dreq then
    local tD = now()
    for i = 1, D_N do
        pcall(function() dreq:websocket_send("burst-" .. i .. ";") end)
    end
    local gotD = wait_until(function()
        return count_occurrences(drec.buf, "burst-") >= D_N
    end, 60)
    local received = count_occurrences(drec.buf, "burst-")
    check("D all cross-thread frames delivered", gotD and received >= D_N,
          "received=" .. received .. "/" .. D_N)
    print(string.format("INFO D: %d cross-thread sends, %d frames in %.3fs",
                        D_N, received, now() - tD))
end
pcall(function() dconn:close() end)
close_server(srvD)
srvD = nil
collectgarbage("collect")

-- ============================================ D2) cross-worker websocket pressure
-- A WebSocket pinned to worker 0 is driven by HTTP handlers running on every
-- other worker: each handler issues D2_PER_WORKER sends, and every one of them
-- has to marshal across the worker boundary onto worker 0's owner loop.
-- Payload integrity is checked per sender (frame ordering across senders is
-- explicitly not guaranteed — see luafan/docs/threading-model.md R5).
local D2_PER_WORKER = 500
local d2req, d2_owner = nil, nil
local srvD2 = core.bind{
    host = "127.0.0.1", port = 0, worker = 0,
    onService = function(req, resp)
        if req:is_websocket_upgrade() then
            if pcall(function() req:websocket_accept() end) then
                d2req, d2_owner = req, req.worker_id
            end
        else
            resp:reply(200, "OK", "d2")
        end
    end,
}
check("D2 pinned ws server bind ok", srvD2 and srvD2.port)

local d2rec = { buf = "", connected = false }
local d2conn = tcpd.connect{
    host = "127.0.0.1", port = srvD2.port,
    onconnected = function() d2rec.connected = true end,
    onread = function(_, data) d2rec.buf = d2rec.buf .. data end,
}
wait_until(function() return d2rec.connected end, 5)
d2conn:send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ..
            "Connection: Upgrade\r\n" ..
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ..
            "Sec-WebSocket-Version: 13\r\n\r\n")
check("D2 websocket accepted on worker 0",
      wait_until(function() return d2req ~= nil end, 5) and d2_owner == 0, d2_owner)

local sender_workers, sender_sent = {}, {}
local tD2 = now()
for i = 1, workers - 1 do
    local cs = core.bind{
        host = "127.0.0.1", port = 0, worker = i,
        onService = function(req, resp)
            local n = 0
            for k = 1, D2_PER_WORKER do
                if pcall(function() d2req:websocket_send("w" .. i .. "-" .. k .. ";") end) then
                    n = n + 1
                end
            end
            sender_workers[i] = req.worker_id
            sender_sent[i] = n
            resp:reply(200, "OK", "sent")
        end,
    }
    local r = fetch_timeout("http://127.0.0.1:" .. tostring(cs and cs.port or 0) .. "/", 15)
    if not (r and r.responseCode == 200) then
        print("INFO D2: sender worker " .. i .. " failed: " .. tostring(r and r.responseCode))
    end
    close_server(cs)
end

local senders_ok, sent_total = 0, 0
for i = 1, workers - 1 do
    if sender_workers[i] == i and sender_sent[i] == D2_PER_WORKER then
        senders_ok = senders_ok + 1
    end
    sent_total = sent_total + (sender_sent[i] or 0)
end
check("D2 every non-owner worker issued cross-worker sends",
      senders_ok == workers - 1, "ok=" .. senders_ok .. "/" .. (workers - 1))
check("D2 all sends were marshalled across the boundary",
      sent_total == (workers - 1) * D2_PER_WORKER,
      "sent=" .. sent_total .. "/" .. ((workers - 1) * D2_PER_WORKER))

local function d2_all_delivered()
    for i = 1, workers - 1 do
        if count_occurrences(d2rec.buf, "w" .. i .. "-") < D2_PER_WORKER then
            return false
        end
    end
    return true
end
local gotD2 = wait_until(d2_all_delivered, 60)
local missing = {}
for i = 1, workers - 1 do
    local got = count_occurrences(d2rec.buf, "w" .. i .. "-")
    if got < D2_PER_WORKER then
        missing[#missing + 1] = string.format("w%d=%d/%d", i, got, D2_PER_WORKER)
    end
end
check("D2 every cross-worker frame arrived intact", gotD2,
      table.concat(missing, " "))
print(string.format("INFO D2: %d senders x %d frames in %.3fs",
                    workers - 1, D2_PER_WORKER, now() - tD2))

pcall(function() d2conn:close() end)
close_server(srvD2)
srvD2 = nil
collectgarbage("collect")

-- ============================================================ E) teardown stress
local E_N = 500
local okE = true
local tE = now()
for i = 1, E_N do
    local okb, s = pcall(core.bind, {
        host = "127.0.0.1", port = 0,
        onService = function(req, resp) resp:reply(200, "OK", "e") end,
    })
    if not okb or not s then
        okE = false
        break
    end
    s.serv:close()
    s = nil
    if i % 20 == 0 then collectgarbage("collect") end
end
check("E teardown stress cycles clean", okE)
print(string.format("INFO E: %d bind/close cycles in %.3fs", E_N, now() - tE))

-- ============================================================ F) post-stress sanity
local srvF = core.bind{
    host = "127.0.0.1", port = 0,
    onService = function(req, resp) resp:reply(200, "OK", "healthy") end,
}
local resF = nil
if srvF then
    local ok, r = pcall(http_lua.get, { url = "http://127.0.0.1:" .. srvF.port .. "/" })
    if ok then resF = r end
end
check("F server healthy after stress", resF and resF.responseCode == 200,
      resF and resF.responseCode)
close_server(srvF)
srvF = nil
collectgarbage("collect")

-- ============================================================ G) heap growth guard
local mem_end = collectgarbage("count")
check("G Lua heap growth bounded", mem_end < mem_start * 4 + 4096,
      string.format("%.0fKB -> %.0fKB", mem_start, mem_end))
print(string.format("INFO G: Lua heap %.0fKB -> %.0fKB", mem_start, mem_end))

print(failed and "RESULT FAIL" or "RESULT PASS")
os.exit(failed and 1 or 0)
