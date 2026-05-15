-- test_tcpd_callback_leak.lua
-- Regression: fan.tcpd async conn callback refs (onconnected/onread/
-- ondisconnected/evdns) must be released even when the Lua callers form a
-- Lua-side cycle through upvalues.
--
-- Original cdp.lua pattern (now fixed): callbacks captured a state table
-- `st` as upvalue, and `st.conn = conn` closed a cycle:
--     registry[cb_ref] -> fn -> upvalue st -> st.conn -> conn userdata
--                 ^                                              |
--                 +----------------- cb_ref stored on conn ------+
-- The collector cannot break this because registry refs are strong roots.
-- Each conn:close() leaked 3 function entries into number:function registry
-- buckets (observed as 2218 entries in production after ~744 WS calls).
--
-- Fix lands on two sides:
--   1. tcp.c l_async_close() now explicitly luaL_unref's all callback refs
--      — close() is terminal (reconnect() refuses c->closed=1) so this is
--      safe and immediately breaks the cycle without waiting for __gc.
--   2. cdp.lua moved callback-to-state lookup through a weak-key table
--      (ws_states) and removed st.conn, eliminating the cycle at the
--      source. Even without the C fix, Lua GC can now collect the conn
--      once the owner drops it.
--
-- This test reproduces the ORIGINAL cycle (callback upvalue -> st -> conn)
-- and asserts the number:function count does NOT accumulate across N
-- connect+close cycles. Pre-fix behaviour: delta ≈ 3*N. Post-fix (C side):
-- delta ≤ small slack.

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

local function count_number_functions()
    local n = 0
    for k, v in pairs(debug.getregistry()) do
        if type(k) == "number" and type(v) == "function" then n = n + 1 end
    end
    return n
end

-- Reproduce the leak-prone pattern: callbacks capture `st` as upvalue, and
-- st.conn stores the conn — closing a Lua-side cycle that only the C-side
-- l_async_close unref-callbacks fix can break promptly.
local function do_cycle(host, port)
    local st = { connected = false, closed = false, conn = nil, buf = "" }
    local ok, conn = pcall(tcpd.connect, {
        host = host,
        port = port,
        -- All three callbacks reference `st` through upvalues; st.conn below
        -- closes the cycle. This is the exact shape cdp.lua used before the
        -- fix.
        onconnected    = function(self) st.connected = true end,
        onread         = function(self, data) st.buf = st.buf .. data end,
        ondisconnected = function(self, reason) st.closed = true end,
    })
    if not ok or not conn then return false end
    st.conn = conn  -- closes the Lua cycle
    local deadline = fan.gettime() + 1.0
    while not st.connected and not st.closed and fan.gettime() < deadline do
        fan.sleep(0.01)
    end
    conn:close()
    -- Drop every strong reference the test harness still holds. If the
    -- l_async_close fix is working, the C side has already unref'd its
    -- callback refs and the function entries have left the registry.
    st.conn = nil
    conn = nil
    st = nil
    -- Give the event loop a chance to drain any pending events.
    for _ = 1, 5 do fan.sleep(0.005) end
    return true
end

-- Warm-up to settle module singletons / one-time registry allocations.
do_cycle("127.0.0.1", 8081)
collectgarbage("collect"); collectgarbage("collect")

local baseline = count_number_functions()
local N = 20
local ok_cycles = 0
for _ = 1, N do
    if do_cycle("127.0.0.1", 8081) then ok_cycles = ok_cycles + 1 end
end
collectgarbage("collect"); collectgarbage("collect")
local after = count_number_functions()

check("at least some connect cycles succeeded", ok_cycles > 0, ok_cycles)

local delta = after - baseline
-- Pre-fix: delta ≈ 3*N (= 60 for N=20). Post-fix: ≤ 2 slack for unrelated
-- transient allocations during the test window.
check("tcpd async conn callback refs do not accumulate (cycle-closing pattern)",
      delta <= 2,
      string.format("baseline=%d after=%d delta=%d (N=%d, ok=%d) — pre-fix would be ~%d",
                    baseline, after, delta, N, ok_cycles, 3 * N))

print(string.format("RESULT %s (baseline=%d after=%d delta=%d N=%d ok=%d)",
                    failed and "FAIL" or "PASS",
                    baseline, after, delta, N, ok_cycles))
os.exit(failed and 1 or 0)
