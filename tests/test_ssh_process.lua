-- Isolated SSH Process Log integration; no network or filesystem mutation.
local json = require "fan.json"
return function()
    local count, clock, last, running, closed = 0, 0, nil, true, false
    local filter
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local manager = {
        start = function(opts)
            last = opts; filter = opts.output_filter
            return {id = 77, status = "running"}
        end,
        get = function(uid, slug, id, output)
            check("process ownership", uid == 1 and slug == "fixture" and id == 77)
            local result = {id = id, status = running and "running" or "completed", exit_code = running and nil or 0,
                owner = {kind = "ssh", slug = slug}, timeout_ms = 0}
            if output ~= false then result.stdout = "out"; result.stderr = "err" end
            return result
        end,
        kill = function(uid, slug, id) closed = uid == 1 and slug == "fixture" and id == 77; return true end,
    }
    local modules = {
        fan = {gettime = function() return clock end}, ["fan.json"] = json, ["fan.popen"] = {},
        wait_poll = {pause = function(deadline) clock = deadline; return false end},
        background_process = manager, service_connections = {},
        process_manager = {run = function() return {stdout = "ok", exit_code = 0} end},
        lfs = {attributes = function(path) return {mode = path:match("/ssh$") and "file" or "directory"} end,
            mkdir = function() return true end},
    }
    local env = setmetatable({require = function(name) return assert(modules[name], name) end,
        os = {getenv = function() return "/usr/bin" end, time = function() return 1 end, remove = function() end}}, {__index = _G})
    local ssh = assert(loadfile((WORKDIR or "") .. "mcp_client_ssh.lua", "t", env))()
    local client = assert(ssh.connect({cwd = "/fixture", slug = "fixture", user_id = 1}))
    client._sessions["1"] = {host = "fixture", user = "user", target = "user@fixture", port = 22,
        strict = "accept-new", control_path = "/tmp/fixture.sock"}
    client._passwords["1"] = "secret-pass"
    local result = client:call_tool("ssh_exec", {session_id = "1", command = "printf progress", timeout = 1},
        {tool_call_id = "ssh-call", thread_id = "main"})
    check("result exposes Process Log id", result.process_id == 77 and result.process.status == "running")
    check("timeout leaves task attachable", client._sessions["1"].running_proc.id == 77)
    check("separate streams and no execution deadline", not last.command[3]:find("2>&1", 1, true) and last.timeout_ms == 0)
    check("SSH owner and tool context", last.owner.kind == "ssh" and last.owner.tool_call_id == "ssh-call" and last.owner.thread_id == "main")
    check("no automatic Bash completion", last.foreground == true and last.owner.background ~= true)
    check("split secret prefix withheld", filter("stdout", "before sec", false) == "before ")
    check("split secret redacted", filter("stdout", "ret-pass after", false) == "*** after")
    check("streams redacted independently", filter("stderr", "secret-pass", false) == "***")
    check("private cwd redacted", filter("stdout", "/fixture", false) == "***")
    check("final unmatched prefix flushed", filter("stderr", "sec", false) == "" and filter("stderr", "", true) == "sec")
    local rejected = client:call_tool("ssh_exec", {session_id = "1", command = "second"})
    check("one command per session", rejected.content[1].text:find("running command", 1, true))
    running = false
    local attached = client:call_tool("ssh_attach", {session_id = "1", timeout = 1})
    check("attach same retained process", attached.process_id == 77 and attached.process.status == "completed")
    check("completed attach releases session", client._sessions["1"].running_proc == nil)
    check("text compatibility", attached.content[1].text:find("outerr", 1, true))
    running = true
    client:call_tool("ssh_exec", {session_id = "1", command = "again", timeout = 1})
    check("Kill reuses session disconnect cleanup", type(last.on_kill) == "function")
    last.on_kill()
    check("Kill removes only associated session and credentials", client._sessions["1"] == nil and client._passwords["1"] == nil and closed)
    client:close()
    check("client close remains safe after Kill", closed)

    -- Real capture layer must filter before previews and callback/spooling.
    local callbacks
    local pm_env = setmetatable({require = function(name)
        if name == "fan.popen" then return {spawn = function(opts)
            callbacks = opts; return {close = function() end}
        end} end
        if name == "fan" then return {gettime = function() return 1 end} end
        if name == "wait_poll" then return {} end
        if name == "fan.json" then return json end
        error(name)
    end}, {__index = _G})
    local pm = assert(loadfile((WORKDIR or "") .. "process_manager.lua", "t", pm_env))()
    local captured = ""
    local state = assert(pm.spawn({command = {"fixture"}, capture_stderr = true,
        output_filter = function(_, data) return data:gsub("secret", "***") end,
        onread = function(data) captured = captured .. data end}))
    callbacks.onread("secret"); callbacks.onstderr("secret"); callbacks.ondisconnected("exit", 0)
    check("filter precedes capture and callbacks", table.concat(state.stdout) == "***" and table.concat(state.stderr) == "***" and captured == "***")
    local background, real_fan = require "background_process", require "fan"
    local uid, slug = 99882, "ssh-log-fixture"
    local job = assert(background.start({command = {"/bin/sh", "-c", "printf secret; printf error >&2"},
        owner = {kind = "ssh", user_id = uid, slug = slug}, foreground = true, capture_limit = 2,
        output_filter = function(_, data) return data:gsub("secret", "***") end}))
    local deadline = real_fan.gettime() + 3
    local snapshot
    repeat snapshot = assert(background.get(uid, slug, job.id)); if snapshot.status ~= "running" then break end
        require("wait_poll").pause(deadline)
    until real_fan.gettime() >= deadline
    check("real process completes despite preview cap", snapshot.status == "completed" and snapshot.truncated)
    check("real SSH owner preserved", snapshot.owner.kind == "ssh")
    local out = assert(background.read_global_log(job.id, "stdout", 0, 65536))
    local err = assert(background.read_global_log(job.id, "stderr", 0, 65536))
    check("complete filtered spool independent of preview", require("base64").decode(out.data_b64) == "***"
        and require("base64").decode(err.data_b64) == "error")
    check("cross slug log access denied", background.get(uid, "other", job.id) == nil)
    local disconnects = 0
    local killed = assert(background.start({command = {"/bin/sh", "-c", "sleep 5"},
        owner = {kind = "ssh", user_id = uid, slug = slug}, foreground = true,
        on_kill = function() disconnects = disconnects + 1 end}))
    check("cross slug kill denied", background.kill(uid, "other", killed.id) == nil)
    local stopped = assert(background.kill(uid, slug, killed.id, {source = "user_ui", user_id = uid}))
    check("local SSH kill provenance", stopped.killed and stopped.termination_source == "user_ui")
    background.kill(uid, slug, killed.id)
    check("disconnect callback runs once", disconnects == 1)
    local failed = assert(background.start({command = {"/bin/sh", "-c", "printf secret; sleep 5"},
        owner = {kind = "ssh", user_id = uid, slug = slug}, foreground = true,
        output_filter = function() error("fixture filter failure") end}))
    deadline = real_fan.gettime() + 3
    repeat snapshot = assert(background.get(uid, slug, failed.id)); if snapshot.status ~= "running" then break end
        require("wait_poll").pause(deadline)
    until real_fan.gettime() >= deadline
    if snapshot.status == "running" then background.kill(uid, slug, failed.id) end
    check("filter failure closes without exposing data", snapshot.status ~= "running" and snapshot.stdout == "")
    print("PASS ssh_process: " .. count .. " checks")
    return true
end
