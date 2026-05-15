-- test_luafan_lock_implicit_entry.lua (cli mode)
--
-- Focused regression test for WHERE the Lua-lock hand-off happens, on the path
-- that fan.loop() never touches.
--
-- The embedded host parks the main base's loop itself when the entry chunk
-- yields before fan.loop() (LuanMac/LuaBridge.m: "lua entry yielded before
-- fan.loop; entering event_mgr_loop"). event_mgr_workers_init()'s pool level is
-- still held on this thread at that moment, so releasing it around the loop is
-- the loop entry's job -- not fan.loop()'s caller's. With the hand-off in
-- luafan_start() only, this path parked the loop holding the pool level and
-- every worker-owned event base stopped serving Lua work: a silent hang (no
-- error, no log, main base still answering, worker bases dead).
--
-- Structure: everything that must not happen inside the loop runs first
-- (workers_init is refused once a loop is running), then one top-level
-- fan.sleep() yields the chunk and makes the host enter its event_mgr_loop().
-- From that point the process lives inside that implicitly entered loop, so
-- this file has a single phase: it ends with os.exit() from the resumed chunk,
-- exactly like the other cli suites.
--
-- Why a separate file: the pool cannot be re-created after a loop ran
-- (event_mgr_workers_init refuses a second time), so the fan.loop() path and
-- this one cannot be exercised in the same process. fan.loop() is covered by
-- test_luafan_lock.lua, the implicit entry by this file, and the full worker
-- feature matrix by test_luafan_httpd_workers.lua (which never calls
-- fan.loop() and therefore also only passes on this path).
--
-- Exit code 0 == pass, or skip when this host has no implicit entry (e.g. a
-- stock `lua` running the script on its main thread, where a top-level yield is
-- an error); non-zero == fail (run_unit.sh treats non-zero as fail).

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
local MODE = type(fan.diag_lock_mode) == 'function' and fan.diag_lock_mode() or nil
info("lock mode", MODE)
check("diag_lock_mode reports a real lock implementation",
      MODE == "core-hook" or MODE == "wrapper", MODE)

local HAVE_DEPTH = type(fan.diag_lock_depth) == 'function'
if HAVE_DEPTH then
    local entry_depth = fan.diag_lock_depth()
    info("main-thread lock depth at script entry", entry_depth)
    check("main thread starts without holding the lock",
          entry_depth == 0 or MODE == "wrapper", entry_depth)
end

-- -------------------------------------------------- 2) size the pool (pre-yield)
local wanted = tonumber(os.getenv and os.getenv("LUAN_TEST_WORKERS") or "") or 8
local workers = (fan.worker_count and fan.worker_count()) or 0
if workers < wanted and fan.workers_init then
    pcall(fan.workers_init, wanted)
    workers = (fan.worker_count and fan.worker_count()) or workers
end
info("worker pool", workers)
check("event worker pool enabled (>= " .. wanted .. ")", workers >= wanted, workers)

local pool_depth = nil
if HAVE_DEPTH then
    pool_depth = fan.diag_lock_depth()
    info("main-thread lock depth after workers_init", pool_depth)
    -- The level this test needs the loop entry to release.
    check("worker pool holds a lock level on the main thread", pool_depth >= 1, pool_depth)
end

-- ------------------------------------------- 3) servers bound before the yield
local ok_core, core = pcall(require, 'fan.httpd')
check("fan.httpd.core available", ok_core, core)
local ok_http, http_lua = pcall(require, 'fan.http.http')
check("fan.http.http available", ok_http, http_lua)
if not (ok_core and ok_http) then
    print("RESULT FAIL")
    os.exit(1)
end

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

-- One listener pinned to a worker base (serving it needs a worker callback that
-- can take the Lua lock) and one on the main base (the control: it kept working
-- even when the hand-off was missing). Bound now, before the yield, so a failure
-- can only be "the worker base stopped serving", never "bind was refused".
local worker_seen, worker_port = nil, nil
local w = core.bind{
    host = "127.0.0.1", port = 0, worker = 0,
    onService = function(req, resp)
        worker_seen = req.worker_id
        resp:reply(200, "OK", "worker")
    end,
}
check("worker-pinned bind ok", w and w.port, w and w.port)
worker_port = w and w.port

local main_seen, main_port = nil, nil
local m = core.bind{
    host = "127.0.0.1", port = 0, worker = -1,
    onService = function(req, resp)
        main_seen = req.worker_id
        resp:reply(200, "OK", "main")
    end,
}
check("main-base bind ok", m and m.port, m and m.port)
main_port = m and m.port

-- ------------------------------------------ 4) the implicit host loop entry
-- The yield that makes the host enter event_mgr_loop() on its own. Everything
-- below runs inside that loop.
local yielded, yield_err = pcall(fan.sleep, 0.05)
if not yielded then
    print("SKIP host does not accept a top-level yield (" .. tostring(yield_err) .. ")")
    os.exit(0)
end

if HAVE_DEPTH then
    local inside_depth = fan.diag_lock_depth()
    info("main-thread lock depth inside the implicitly entered loop", inside_depth)
    -- The hand-off: released at loop entry, so a worker callback can take the
    -- mutex at all.
    check("pool level is released while the loop is parked", inside_depth == 0, inside_depth)
end

if worker_port then
    local r = fetch_timeout("http://127.0.0.1:" .. worker_port .. "/", 3)
    check("worker base serves while the loop is implicitly entered",
          r ~= nil and r.responseCode == 200, r and r.responseCode or "timed out")
    check("worker base reports its worker id",
          type(worker_seen) == "number" and worker_seen >= 0, worker_seen)
end

if main_port then
    local r = fetch_timeout("http://127.0.0.1:" .. main_port .. "/", 3)
    check("main base serves while the loop is implicitly entered",
          r ~= nil and r.responseCode == 200, r and r.responseCode or "timed out")
    check("main base reports worker_id == -1", main_seen == -1, main_seen)
end

if w and w.serv then pcall(function() w.serv:close() end) end
if m and m.serv then pcall(function() m.serv:close() end) end

print(failed and "RESULT FAIL" or "RESULT PASS")
os.exit(failed and 1 or 0)
