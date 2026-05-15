-- Isolated SSH sync handler and timeout policy; no sockets or filesystem writes.
local json = require "fan.json"
return function()
    local count, calls, last, allowed = 0, 0, nil, false
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local modules = {
        fan = {posix = {signals = {SIGINT = 2}, kill = function(pid, sig)
            check("timeout signals only rsync leader", pid == 42 and sig == 2); return true
        end}},
        wait_poll = require "wait_poll",
        ["fan.popen"] = {}, ["fan.json"] = json,
        lfs = {attributes = function(path)
            if path:match("/ssh$") or path:match("/rsync$") or path:match("file$") then return {mode = "file"} end
            return {mode = "directory"}
        end, mkdir = function() return true end},
        service_connections = {},
        slug_access = {unrestricted_scope_enabled_for_slug = function() return allowed end},
        process_manager = {run = function(opts)
            calls = calls + 1
            if opts.command[3]:find("exec ", 1, true) == 1 then last = opts end
            return {stdout = "fixture", exit_code = 0}
        end},
    }
    local env = setmetatable({require = function(name) return assert(modules[name], name) end,
        os = {getenv = function() return "/usr/bin" end, time = function() return 1 end}}, {__index = _G})
    local ssh = assert(loadfile((WORKDIR or "") .. "mcp_client_ssh.lua", "t", env))()
    local client = assert(ssh.connect({cwd = "/fixture", slug = "fixture", user_id = 1}))
    local schema = {}
    for _, tool in ipairs(client:list_tools()) do schema[tool.name] = tool end
    check("sync preferred API and default resume advertised", schema.ssh_sync.description:find("use ssh_sync first", 1, true)
        and schema.ssh_sync.description:find("Default resumable", 1, true))
    for _, name in ipairs({"ssh_upload", "ssh_download"}) do
        check(name .. " retained as fallback only", schema[name].description:find("only when sync cannot be used", 1, true))
    end
    client._sessions["1"] = {host = "fixture", user = "user", target = "user@fixture", port = 22,
        strict = "accept-new", control_path = "/tmp/fixture.sock", rsync_probed = true}
    client._passwords["1"] = "fixture-password"
    local function sync(args)
        args.session_id = "1"
        args.local_path = args.local_path or "source"
        args.remote_path = args.remote_path or "/target"
        last = nil
        local result = client:call_tool("ssh_sync", args)
        return result, last and last.command[3] or ""
    end
    for _, direction in ipairs({"push", "pull"}) do
        for _, options in ipairs({{contents = false}, {contents = true}, {preserve = false}, {dry_run = true}}) do
            options.direction = direction
            local result, cmd = sync(options)
            check(direction .. " default partial retention", cmd:find("'--partial-dir=.luan-rsync-partial'", 1, true))
            check(direction .. " reserved directory excluded", cmd:find("'--exclude=.luan-rsync-partial/'", 1, true))
            check(direction .. " safe final target", not cmd:find("--inplace", 1, true) and not cmd:find("--append", 1, true))
            check(direction .. " bounded timeout grace", last.timeout == 270 and last.timeout_grace == 2 and type(last.on_timeout) == "function")
            check(direction .. " resume status", result.content[1].text:find("resume=true partial_dir=.luan-rsync-partial", 1, true))
            if options.contents then
                check(direction .. " directory contents path", cmd:find(direction == "push" and "'/fixture/source/'" or "'user@fixture:/target/'", 1, true))
            end
            if options.preserve == false then check("preserve=false keeps rltD", cmd:find("'-rltD'", 1, true)) end
            if options.dry_run then check("dry run retained", cmd:find("'-n'", 1, true)) end
        end
    end
    local _, file_cmd = sync({direction = "push", local_path = "a file", contents = true, timeout = 999})
    check("file not given directory slash and whitespace quoted", file_cmd:find("'/fixture/a file'", 1, true))
    check("timeout cap unchanged", last.timeout == 270)
    assert(last.on_timeout({getpid = function() return 42 end}))
    check("invalid PID not signaled", last.on_timeout({getpid = function() return 1 end}) == false)
    local before = calls
    local denied = sync({direction = "push", delete = true})
    check("delete denied before process creation", calls == before and denied.content[1].text:find("Unrestricted", 1, true))
    allowed = true
    local _, delete_cmd = sync({direction = "pull", delete = true})
    check("delete uses protected partial dir", delete_cmd:find("'--delete'", 1, true) and delete_cmd:find("--partial-dir", 1, true))
    before = calls
    local invalid = sync({direction = "invalid"})
    check("invalid direction before process creation", calls == before and invalid.content[1].text:find("direction", 1, true))

    -- Exercise the real process_manager timeout loop with a deterministic clock.
    local now, callback, closed, signaled = 0, nil, 0, false
    local proc = {close_stdin = function() end, close = function() closed = closed + 1 end}
    local pm_modules = {["fan.json"] = json,
        fan = {gettime = function() return now end, sleep = function(sec)
            now = now + sec
            if signaled and now >= 0.3 and callback then callback("exit", 20); callback = nil end
        end}, ["fan.popen"] = {spawn = function(opts) callback = opts.ondisconnected; return proc end}}
    local pm_env = setmetatable({require = function(name) return assert(pm_modules[name], name) end}, {__index = _G})
    pm_modules.wait_poll = assert(loadfile((WORKDIR or "") .. "wait_poll.lua", "t", pm_env))()
    local pm = assert(loadfile((WORKDIR or "") .. "process_manager.lua", "t", pm_env))()
    local timed = assert(pm.run({command = {"fixture"}, timeout = 0.1, timeout_grace = 2,
        on_timeout = function(p) signaled = p == proc; return signaled end}))
    check("grace permits cleanup callback", timed.timed_out and timed.exit_code == 20 and now >= 0.3 and now < 2 and closed == 1)
    now, callback, closed, signaled = 0, nil, 0, false
    local immediate = assert(pm.run({command = {"fixture"}, timeout = 0.1}))
    check("other tools keep immediate timeout", immediate.timed_out and now < 0.2 and closed == 1)
    now, callback, closed = 0, nil, 0
    local forced = assert(pm.run({command = {"fixture"}, timeout = 0.1, timeout_grace = 0.2, on_timeout = function() return true end}))
    check("unresponsive cleanup remains bounded", forced.timed_out and now >= 0.3 and now < 0.5 and closed == 1)
    print("ssh sync resume checks=" .. count)
    return true
end
