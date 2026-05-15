-- Deterministic scan cancellation/resource-lifetime contracts, no source writes.
local json = require "fan.json"
local wait = require "file_scan_wait"
local control = require "lua_exec_control"
return function()
    local count = 0
    local function check(name, ok) assert(ok, name); count = count + 1; print("PASS " .. name) end
    local root = WORKDIR or ""
    local stopped, polls, cancels, releases, sleeps = false, 0, 0, 0, 0
    local scanner = {
        start = function() return 123 end,
        poll = function() polls = polls + 1; if polls < 3 then return "pending" end; return "cancelled", false, "cancelled" end,
        cancel = function(id) assert(id == 123); cancels = cancels + 1 end,
        release = function(id) assert(id == 123 and polls >= 3); releases = releases + 1 end,
    }
    local function sleep(sec) assert(sec == 0.1); sleeps = sleeps + 1; stopped = true end
    local ok, err, cancelled = wait.run(scanner, sleep, table.pack(root, "find"), {is_stopped = function() return stopped end})
    check("cancelled scan returns structured status", not ok and err == "file_scan_cancelled" and cancelled)
    check("cancel requested once and release after terminal", cancels == 1 and releases == 1 and sleeps == 2)
    check("100ms scan interval", wait.POLL_INTERVAL == 0.1)
    check("execution context removed", control.current() == nil)
    local starts = 0
    local pre = wait.run({start = function() starts = starts + 1 end}, sleep, table.pack(root), {is_stopped = function() return true end})
    check("already cancelled scan never starts", not pre and starts == 0)
    polls, cancels, releases, stopped = 0, 0, 0, false
    scanner.poll = function() polls = polls + 1; if polls < 3 then return "pending" end; return "done", true, "raw result" end
    ok, err, cancelled = wait.run(scanner, sleep, table.pack(root), {is_stopped = function() return stopped end})
    check("cancel beats completed result after observation", not ok and cancelled and cancels == 1 and releases == 1)
    polls, cancels, releases, stopped = 0, 0, 0, false
    scanner.poll = function() polls = polls + 1; if polls == 1 then error("fixture poll error") end; if polls < 3 then return "pending" end; return "done", true, "raw" end
    local ran, failure = pcall(wait.run, scanner, function(sec) assert(sec == 0.1) end, table.pack(root))
    check("poll error cancels and drains before release", not ran and tostring(failure):find("fixture poll error", 1, true) and cancels == 1 and releases == 1)
    check("error also removes execution context", control.current() == nil)
    for _, mode in ipairs({"find", "grep"}) do
        polls, cancels, releases, stopped = 0, 0, 0, false
        scanner.poll = function() polls = polls + 1; if polls < 3 then return "pending" end; return "cancelled", false, "cancelled" end
        local env = setmetatable({require = function(name)
            if name == "file_scan" then return scanner end
            if name == "fan" then return {sleep = sleep} end
            return require(name)
        end}, {__index = _G})
        local tools = assert(loadfile(root .. "agent_tools_files.lua", "t", env))()
        local ctx = {base = root:gsub("/$", ""), opts = {user_id = 1, session_id = "scan_" .. mode,
            is_stopped = function() return stopped end}, err = function(e) return json.encode({error = e}) end}
        local response = json.decode(tools[mode](ctx, {pattern = "fixture", name = "fixture"}))
        check(mode .. " forwards stop and returns cancelled", response.cancelled == true and response.error == "file_scan_cancelled" and releases == 1)
    end
    polls, cancels, releases, stopped = 0, 0, 0, false
    scanner.poll = function() polls = polls + 1; if polls < 3 then return "pending" end; return "done", true, "raw" end
    ok, err, cancelled = wait.run(scanner, function(sec)
        assert(sec == 0.1)
        control.cancel_session(77, "latched_scan")
    end, table.pack(root), {user_id = 77, session_id = "latched_scan", is_stopped = function() return false end})
    check("session stop remains latched with cleared callback", not ok and cancelled and cancels == 1 and releases == 1)
    local parent = control.push({user_id = 77, session_id = "parent_scan"})
    scanner.poll = function() polls = polls + 1; return "done", true, "raw" end
    ok = wait.run(scanner, sleep, table.pack(root))
    check("nested scan restores parent execution context", ok and control.current() == parent)
    control.pop()
    check("parent execution context removed", control.current() == nil)
    local native = require "file_scan"
    local real_ok, raw = wait.run(native, require("fan").sleep, table.pack(root, "find", "core.lua", 1, 10, 0, {name_mode = "literal"}))
    check("real native scan still completes", real_ok and type(raw) == "string")
    print("file scan cancellation checks=" .. count)
    return true
end
