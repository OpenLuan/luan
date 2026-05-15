-- test_luafan_lock.lua (cli mode)
--
-- Host-side (Apple/embedded) lock verification: which mechanism serialises Lua
-- in this build, and whether the worker-owned event bases really run while the
-- main thread is parked in the loop.
--
-- Why this is separate from luafan/tests/lua/test_lock_granularity.lua: that
-- suite needs -DLUAFAN_TESTING=ON (fan.diag_lock_sleep) and >= 4 workers, and it
-- never touches the C HTTPD. The Apple/embedded interpreter always reports its
-- lock mode and depth (no compile-time probe needed), and the embedded host is
-- the shape where the core lock, the worker pool and the HTTPD meet -- so those
-- are what is checked here.
--
-- Structure matters on this host:
--   * the pool MUST be sized before the first yield: the embedded host enters
--     its own event loop as soon as the entry chunk yields, and event_mgr
--     refuses workers_init while a loop is running;
--   * every probe that can wait has to run inside fan.loop(), because the probes
--     need a coroutine and a running loop;
--   * the hand-off itself is performed by the loop entry (event_mgr_loop()), so
--     it also covers the LuanMac/LuaBridge.m implicit entry -- a script that
--     yields before fan.loop() makes the host park the loop on its own. That
--     entry is asserted separately by test_luafan_lock_implicit_entry.lua,
--     because a process cannot start a second worker pool after a loop ran.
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

local function info(name, value)
    print("INFO " .. name .. ": " .. tostring(value))
end

local function wait_until(pred, secs)
    local steps = math.max(1, math.floor((secs or 1) / 0.02))
    for _ = 1, steps do
        if pred() then return true end
        fan.sleep(0.02)
    end
    return pred()
end

-- ---------------------------------------------------------------- 1) the shape
check("fan.diag_lock_mode available", type(fan.diag_lock_mode) == 'function')
local MODE = type(fan.diag_lock_mode) == 'function' and fan.diag_lock_mode() or nil
info("lock mode", MODE)
check("diag_lock_mode reports a real lock implementation",
      MODE == "core-hook" or MODE == "wrapper", MODE)
local expect = os.getenv and os.getenv("LUAN_LOCK_MODE_EXPECT")
if expect and #expect > 0 then
    check("lock mode matches LUAN_LOCK_MODE_EXPECT=" .. expect, MODE == expect, MODE)
end

local HAVE_DEPTH = type(fan.diag_lock_depth) == 'function'
local entry_depth = HAVE_DEPTH and fan.diag_lock_depth() or nil
if HAVE_DEPTH then
    info("main-thread lock depth at script entry", entry_depth)
    check("main thread starts without holding the lock",
          entry_depth == 0 or MODE == "wrapper", entry_depth)
end

-- -------------------------------------------------- 2) size the pool (pre-yield)
local wanted = tonumber(os.getenv and os.getenv("LUAN_TEST_WORKERS") or "") or 8
local workers = (fan.worker_count and fan.worker_count()) or 0
info("worker pool at script entry", workers)
if workers < wanted and fan.workers_init then
    pcall(fan.workers_init, wanted)
    workers = (fan.worker_count and fan.worker_count()) or workers
    info("worker pool after init", workers)
end
check("event worker pool enabled (>= " .. wanted .. ")", workers >= wanted, workers)

local pool_depth = nil
if HAVE_DEPTH then
    pool_depth = fan.diag_lock_depth()
    info("main-thread lock depth after workers_init", pool_depth)
    -- workers_init holds one extra level on the calling thread so that script
    -- work cannot interleave with worker callbacks; both shapes do this.
    check("worker pool holds a lock level on the main thread", pool_depth >= 1, pool_depth)
end

-- ------------------------------------------------- 3) core HTTPD in this shape
local ok_core, core = pcall(require, 'fan.httpd')
check("fan.httpd.core available", ok_core, core)
local ok_http, http_lua = pcall(require, 'fan.http.http')
check("fan.http.http available", ok_http, http_lua)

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

-- Bounded bind/serve/close probe. Pinned probes (worker = N / -1) isolate "worker
-- bases do not serve" from "SO_REUSEPORT distribution does not serve".
local function httpd_probe(label, worker_opt)
    local seen = nil
    local opts = {
        host = "127.0.0.1", port = 0,
        onService = function(req, resp)
            seen = req.worker_id
            resp:reply(200, "OK", "probe")
        end,
    }
    if worker_opt ~= nil then opts.worker = worker_opt end
    local okb, srv = pcall(core.bind, opts)
    check(label .. ": bind ok", okb and srv ~= nil and srv.port ~= nil, okb and srv and srv.port)
    if not (okb and srv and srv.port) then return end
    local r = fetch_timeout("http://127.0.0.1:" .. srv.port .. "/", 3)
    check(label .. ": serves a request", r ~= nil and r.responseCode == 200,
          r and r.responseCode or "timed out")
    info(label .. ": req.worker_id", seen)
    pcall(function() srv.serv:close() end)
    collectgarbage("collect")
end

-- ------------------------------------------------------- 4) parked-loop checks
-- fan.sleep/fan.http and every other waiting fan API need a coroutine, so the
-- probes run inside fan.loop(); the pool level is released while that loop is
-- parked (by event_mgr_loop() itself), which is the thing being verified.
local inside_depth, inside_depth_set = nil, false
local ok_loop, loop_err = pcall(fan.loop, function()
    local ok, err = pcall(function()
        if HAVE_DEPTH then
            inside_depth = fan.diag_lock_depth()
            inside_depth_set = true
            info("main-thread lock depth parked in fan.loop()", inside_depth)
        end
        if ok_core and ok_http then
            httpd_probe("main base (worker -1), pool " .. workers, -1)
            httpd_probe("pinned worker 0, pool " .. workers, 0)
            httpd_probe("pinned worker " .. (workers - 1) .. ", pool " .. workers, workers - 1)
            httpd_probe("distribute, pool " .. workers, nil)
        end
    end)
    if not ok then
        print("FAIL suite error inside fan.loop(): " .. tostring(err))
        failed = true
    end
    fan.loopbreak()
end)
check("fan.loop() ran", ok_loop, loop_err)
check("probes ran inside fan.loop()", inside_depth_set or not HAVE_DEPTH)

if HAVE_DEPTH then
    -- The hand-off really happens: the pool level is gone while the loop is
    -- parked, which is what lets a worker callback take the mutex at all.
    check("pool level is released while the loop is parked", inside_depth == 0, inside_depth)
    local exit_depth = fan.diag_lock_depth()
    info("main-thread lock depth after fan.loop()", exit_depth)
    check("lock depth restored after fan.loop()", exit_depth == pool_depth,
          tostring(pool_depth) .. " -> " .. tostring(exit_depth))
end

print(failed and "RESULT FAIL" or "RESULT PASS")
os.exit(failed and 1 or 0)
