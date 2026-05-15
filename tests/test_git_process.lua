-- Git runner regression: isolated dependencies, no repository or network mutation.
local json = require "fan.json"
return function()
    local count, last, mode, next_id = 0, nil, "ok", 100
    local proxy = {http_proxy = "http://user:fixture-secret@proxy.invalid:8080",
        https_proxy = "http://user:fixture-secret@proxy.invalid:8080", NO_PROXY = "localhost,127.0.0.1,::1"}
    local jobs = {}
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local function output(opts)
        if mode == "throw" then error("fixture runner failure") end
        return {stdout = "fixture output", exit_code = mode == "fail" and 1 or 0,
            timed_out = mode == "timeout", cancelled = mode == "cancel", truncated = mode == "truncate"}
    end
    local manager = {
        start = function(opts)
            last = opts
            if mode == "spawn" then return nil, "fixture spawn failure" end
            next_id = next_id + 1
            local id = next_id; jobs[id] = opts
            if mode == "yield" then coroutine.yield(opts.owner.tool_call_id) end
            return {id = id, status = "running"}
        end,
        wait = function(job) return output(jobs[job.id]) end,
        get = function(uid, slug, id, include)
            local opts = jobs[id]
            assert(uid == opts.owner.user_id and slug == opts.owner.slug and include == false)
            return {id = id, status = "completed", owner = {kind = "git", slug = slug}, command = opts.display_command}
        end,
    }
    local modules = {background_process = manager, ["fan.json"] = json,
        agent_tools_fs_util = {get_bash_path = function() return "/fixture/bin" end},
        global_http_proxy = {bash_env = function() return proxy end},
        process_manager = {run = function(opts) last = opts; return output(opts) end}}
    local env = setmetatable({require = function(name) return assert(modules[name], name) end}, {__index = _G})
    local git = assert(loadfile((WORKDIR or "") .. "mcp_client_git.lua", "t", env))()
    local client = assert(git.connect({cwd = "/fixture", user_id = 1, slug = "fixture", unrestricted = true}))
    local function call(name, args, id)
        return assert(client:call_tool(name or "git_status", args or json.object(), {tool_call_id = id or "git-call", thread_id = "main"}))
    end
    local result = call()
    check("content compatible", result.content[1].text == "fixture output")
    check("retained metadata", result.process_id == 101 and #result.processes == 1 and not result.process.stdout)
    check("proxy and PATH inherited", last.env.http_proxy == proxy.http_proxy and last.env.PATH == "/fixture/bin" and last.env.NO_PROXY:find("::1", 1, true))
    check("owner and context", last.owner.kind == "git" and last.owner.user_id == 1 and last.owner.slug == "fixture" and last.owner.tool_call_id == "git-call" and last.owner.thread_id == "main")
    check("foreground execution deadline", last.foreground and last.timeout == 10 and last.capture_limit == 50 * 1024 and not last.owner.background)
    check("safe command metadata", last.display_command == "git status" and not json.encode(result):find("fixture-secret", 1, true))
    local filter = last.output_filter
    check("split credential prefix withheld", filter("stdout", "before fixture-", false) == "before ")
    check("split credential redacted", filter("stdout", "secret after", false) == "*** after")
    check("separate stream URL filtered", filter("stderr", proxy.http_proxy, true) == "***")
    check("partial final flushed", filter("stdout", "fixt", false) == "" and filter("stdout", "", true) == "fixt")
    proxy = nil; call()
    check("disabled proxy not injected", last.env.http_proxy == nil and last.env.PATH == "/fixture/bin")
    call("git_rebase", {action = "continue"})
    check("editor overrides survive env merge", last.env.GIT_EDITOR == "true")
    mode = "timeout"; result = call("git_remote", {action = "fetch"})
    check("network deadline preserved", last.timeout == 120 and result.content[#result.content].text:find("timed out after 120s", 1, true))
    mode = "fail"; result = call()
    check("exit failure retains metadata", result.process_id and result.content[#result.content].text:find("exited with code 1", 1, true))
    mode = "truncate"; result = call()
    check("preview truncation retains log", result.process_id and result.content[1].text:find("truncated at 50KB", 1, true))
    mode = "spawn"; result = call()
    check("spawn failure explicit", not result.process_id and result.content[1].text:find("failed to execute git", 1, true))
    mode = "throw"; result = call()
    check("handler error restores scope", result.content[1].text:find("fixture runner failure", 1, true))
    mode = "ok"; result = call("git_commit", {paths = {"file.txt"}, message = "fixture"})
    check("multiple subprocess logs retained", #result.processes == 2 and result.process_id == result.processes[2].id)
    local standalone = assert(git.connect({cwd = "/fixture"}))
    result = assert(standalone:call_tool("git_status", json.object()))
    check("standalone compatibility", not result.process_id and last.owner.user_id == nil)
    mode = "yield"
    local a = coroutine.create(function() return call(nil, nil, "call-a") end)
    local b = coroutine.create(function() return call(nil, nil, "call-b") end)
    local ok, value = coroutine.resume(a); check("first concurrent context", ok and value == "call-a")
    ok, value = coroutine.resume(b); check("second concurrent context", ok and value == "call-b")
    mode = "ok"
    local ra, rb
    ok, ra = coroutine.resume(a); assert(ok)
    ok, rb = coroutine.resume(b); assert(ok)
    check("concurrent scopes cleaned", coroutine.status(a) == "dead" and coroutine.status(b) == "dead" and ra.process_id ~= rb.process_id)
    mode = "cancel"; result = call()
    check("cancelled process reported", result.content[#result.content].text:find("execution cancelled", 1, true))
    mode = "ok"
    local stopped = function() return true end
    local previous_id = next_id
    result = assert(client:call_tool("git_status", json.object(), {is_stopped = stopped}))
    check("pre-stopped call does not spawn", next_id == previous_id and not result.process_id)
    local running_check = function() return false end
    result = assert(client:call_tool("git_status", json.object(), {is_stopped = running_check}))
    check("Stop callback forwarded to foreground runner", last.is_cancelled == running_check)
    check("Stop callback omitted from JSON metadata", json.encode(result) ~= "")
    local restricted = assert(git.connect({cwd = "/fixture", unrestricted = false}))
    local dangerous = {paths = {"fixture.txt"}, worktree = true, _unrestricted = true}
    local rejected, rejection = restricted:call_tool("git_restore", dangerous)
    check("restricted client rejects spoofed internal flags", not rejected and rejection:find("unknown argument", 1, true))
    check("caller arguments are not mutated", dangerous._unrestricted == true)
    print("PASS git_process: " .. count .. " checks")
    return true
end
