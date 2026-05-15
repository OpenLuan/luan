-- test_tcpd_close_leak.lua
-- Regression: fan.tcpd.connect + conn:close() must not leak parked coroutines
-- into the Lua registry. This covers the cdp.lua / tcpd_compat.lua class of
-- leak (M22 investigation): tcpd_compat spawned a per-connection coroutine
-- blocked on raw:receive() which, prior to the luafan2 fix, was never woken
-- when the conn was closed and remained in the registry as a `thread` ref.
--
-- With the current fix, luafan2 tcp.c l_close() calls conn_fail_parked() to
-- wake any parked receive coroutine with (nil, "closed"), and conn_gc also
-- clears co_ref defensively. For callback-based use (fan.tcpd, as adopted by
-- cdp.lua), there is no parked coroutine in the first place, so this test
-- simply asserts no additional thread refs accumulate across many
-- connect+close cycles.

local fan   = require "fan"
local tcpd  = require "fan.tcpd"

local failed = false
local function check(name, cond, extra)
    if cond then
        print("PASS " .. name)
    else
        print("FAIL " .. name .. (extra ~= nil and (": " .. tostring(extra)) or ""))
        failed = true
    end
end

local function count_registry_threads()
    local n = 0
    for k, v in pairs(debug.getregistry()) do
        if type(k) == "number" and type(v) == "thread" then n = n + 1 end
        -- (ignore non-numeric keys: those are stable module/thread caches)
    end
    return n
end

-- Pick a listening TCP port on the local test instance. The QA entry
-- point (127.0.0.1:8081) is guaranteed up when this unit is run via
-- /_test/unit, since the HTTP request itself goes through it.
local function do_cycle(host, port)
    local st = { connected = false, closed = false }
    local ok, conn = pcall(tcpd.connect, {
        host = host,
        port = port,
        onconnected    = function() st.connected = true end,
        onread         = function(_, _) end,
        ondisconnected = function(_, _) st.closed = true end,
    })
    if not ok or not conn then return false, conn end
    -- wait briefly for TCP connect to complete (callback-based)
    local deadline = fan.gettime() + 1.0
    while not st.connected and not st.closed and fan.gettime() < deadline do
        fan.sleep(0.01)
    end
    conn:close()
    -- give the event loop a chance to drain the close
    for _ = 1, 5 do fan.sleep(0.005) end
    return st.connected
end

-- warm up: first connect may allocate module-level singletons that
-- survive subsequently; measure baseline after a warm-up cycle.
do_cycle("127.0.0.1", 8081)
collectgarbage("collect"); collectgarbage("collect")

local baseline = count_registry_threads()
local N = 20
local ok_cycles = 0
for _ = 1, N do
    if do_cycle("127.0.0.1", 8081) then ok_cycles = ok_cycles + 1 end
end
collectgarbage("collect"); collectgarbage("collect")
local after = count_registry_threads()

check("at least some connect cycles succeeded", ok_cycles > 0, ok_cycles)

local delta = after - baseline
-- Allow a small slack (<= 2) to tolerate unrelated transient refs in the
-- registry caused by other site work during the test window. The old
-- tcpd_compat leak was ~1 thread per connect (N=20 → delta ~= 20).
check("tcpd.connect+close does not accumulate parked coroutines",
      delta <= 2,
      string.format("baseline=%d after=%d delta=%d (N=%d, ok=%d)",
                    baseline, after, delta, N, ok_cycles))

print(string.format("RESULT %s (baseline=%d after=%d delta=%d N=%d ok=%d)",
                    failed and "FAIL" or "PASS",
                    baseline, after, delta, N, ok_cycles))
os.exit(failed and 1 or 0)
