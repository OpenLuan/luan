local fs_util = require "agent_tools_fs_util"

return function()
    local _, git_error = fs_util.bash_command_allowed("git status --short", {"python3"})
    assert(git_error:find("command not in bash allowlist: git", 1, true), "git remains blocked")
    local expected = "You can try the built-in MCP via the mcp tool for this operation."
    assert(fs_util.builtin_mcp_suggestion("git status --short") == expected,
        "git should suggest the mcp tool")
    assert(fs_util.builtin_mcp_suggestion("ssh example.com") == expected,
        "ssh should suggest the mcp tool")
    assert(fs_util.builtin_mcp_suggestion("python3 script.py") == nil,
        "non-MCP commands should not get a misleading suggestion")

    local workspace = "/tmp"

    local default_root = fs_util.resolve_bash_cwd(workspace, "/", true, false)
    assert(default_root == "/tmp", "leading slash should remain workspace-relative by default")

    local absolute_root = fs_util.resolve_bash_cwd(workspace, "/", true, true)
    assert(absolute_root == "/", "absolute_cwd should enable host absolute paths in unrestricted mode")

    local rejected, rejected_err = fs_util.resolve_bash_cwd(workspace, "/", false, true)
    assert(rejected == nil and tostring(rejected_err):find("requires unrestricted", 1, true),
        "absolute_cwd must be rejected outside unrestricted mode")

    local relative_root = fs_util.resolve_bash_cwd(workspace, "", true, true)
    assert(relative_root == "/tmp", "empty cwd should remain the workspace root")

    -- Capture process options without spawning commands or writing Bash history.
    local manager = require "background_process"
    local bash = require "agent_tools_bash"
    local old_start = manager.start
    local old_open = io.open
    local observed
    manager.start = function(options) observed = options; return nil, "test spawn prevented" end
    io.open = function(path, mode)
        if path == "/virtual-slug/.env" and mode == "r" then
            local lines = {"SLUG_PRIVATE=visible", "PATH=/env/path", "# ignored"}
            local index = 0
            return {
                lines = function()
                    return function()
                        index = index + 1
                        return lines[index]
                    end
                end,
                close = function() end,
            }
        end
        return old_open(path, mode)
    end
    local ok, failure = pcall(function()
        local ctx = {
            opts = {user_id = 1}, base = "/tmp", slug = "timeout-test", tool_timeout = 900,
            workspace_base = function() return "/virtual-slug" end,
            err = function(message) return message end,
            user_role_is_root = function() return true end,
            user_is_root_unrestricted = function() return true end,
        }
        bash.bash(ctx, {command = "echo synthetic", timeout_ms = 600000})
        assert(observed.clear_env == true, "Bash must clear inherited service environment")
        assert(observed.env.SLUG_PRIVATE == "visible", "Bash must receive slug .env variables")
        assert(observed.env.PATH ~= "/env/path", "configured Bash PATH must override slug .env PATH")
        assert(observed.timeout_ms == 600000 and observed.timeout == 600,
            "foreground Bash accepts longer requests with configured tool_timeout")
        bash.bash(ctx, {command = "echo synthetic", timeout_ms = 1200000})
        assert(observed.timeout_ms == 900000, "foreground Bash respects configured upper bound")
        bash.bash(ctx, {command = "echo synthetic"})
        assert(observed.timeout_ms == 30000, "foreground per-call default remains 30 seconds")
        ctx.tool_timeout = 290
        bash.bash(ctx, {command = "echo synthetic", timeout_ms = 600000})
        assert(observed.timeout_ms == 290000, "default user limit remains unchanged")
    end)
    io.open = old_open
    manager.start = old_start
    assert(ok, failure)
    -- Verify bounded get timing with a virtual clock, without real jobs or sleeps.
    local fan = require "fan"
    local old_sleep, old_clock, old_export, old_get = fan.sleep, fan.gettime, manager.export_logs, manager.get
    local now, waited, exports, checks = 0, 0, 0, 0
    local status, finish_at, get_error = "completed", nil, nil
    fan.gettime = function() return now end
    fan.sleep = function(seconds)
        assert(seconds > 0 and seconds <= 0.1, "wait must use bounded cooperative pauses")
        waited = waited + seconds; now = now + seconds
    end
    manager.get = function(user_id, slug, id, include_output)
        checks = checks + 1
        assert(user_id == 1 and slug == "fixture" and id == 1 and include_output == false,
            "poll must preserve ownership and skip output assembly")
        if get_error then return nil, get_error end
        if finish_at and now >= finish_at then status = "completed" end
        return {id = id, status = status}
    end
    manager.export_logs = function()
        exports = exports + 1
        return {id = 1, status = status, log_complete = status ~= "running"}
    end
    local timing_ok, timing_error = pcall(function()
        local ctx = {opts = {user_id = 1}, slug = "fixture", base = "/virtual",
            user_role_is_root = function() return true end,
            err = function(message) return {error = message} end,
            encode_and_maybe_spill = function(value) return value end}
        local value = bash.process(ctx, {action = "get", id = 1})
        assert(waited == 0 and checks == 0 and value.current_system_time, "default is immediate")
        bash.process(ctx, {action = "get", id = 1, wait_seconds = 0})
        assert(waited == 0 and checks == 0, "explicit zero does not poll or wait")
        for _, terminal in ipairs({"completed", "failed", "timed_out", "killed"}) do
            status = terminal
            local before = exports
            value = bash.process(ctx, {action = "get", id = 1, wait_seconds = 270})
            assert(waited == 0 and value.log_complete, "finished jobs return immediately: " .. terminal)
            assert(exports == before + 1, "finished get exports once")
        end
        status, finish_at = "running", now + 0.25
        local before = exports
        value = bash.process(ctx, {action = "get", id = 1, wait_seconds = 30})
        assert(waited >= 0.25 and waited < 0.4 and value.log_complete, "exit ends wait early")
        assert(exports == before + 1, "polling exports only the final snapshot")
        status, finish_at, waited = "running", nil, 0
        before = exports
        value = bash.process(ctx, {action = "get", id = 1, wait_seconds = 0.25})
        assert(math.abs(waited - 0.25) < 0.000001 and not value.log_complete,
            "deadline returns a running snapshot and caps the final pause")
        assert(exports == before + 1, "deadline get exports once")
        get_error, waited = "background process not found", 0
        before = exports
        value = bash.process(ctx, {action = "get", id = 1, wait_seconds = 30})
        assert(value.error == get_error and waited == 0 and exports == before,
            "missing or inaccessible job fails immediately without log export")
        get_error = nil
        for _, invalid in ipairs({-1, 271, math.huge, 0/0, "270"}) do
            before = exports
            assert(bash.process(ctx, {action = "get", id = 1, wait_seconds = invalid}).error,
                "invalid wait must be rejected")
            assert(exports == before, "invalid wait must not export logs")
        end
    end)
    fan.sleep, fan.gettime, manager.export_logs, manager.get = old_sleep, old_clock, old_export, old_get
    assert(timing_ok, timing_error)
    -- Drive the real process tool; always release a claim, even on failure.
    local completion = require "process_completion"
    local previous_wake = completion.set_wake(nil)
    local old_export, claim_sleep, claim_get = manager.export_logs, fan.sleep, manager.get
    local ids = {}
    local claim_ok, claim_error = pcall(function()
        local ctx = {opts = {user_id = 99881, thread_id = "main"}, slug = "get-claims", base = "/virtual",
            user_role_is_root = function() return true end, err = function(message) return {error = message} end,
            encode_and_maybe_spill = function(value) return value end}
        for index, mode in ipairs({"running", "completed", "export-error", "encode-error", "wait-error", "other-thread", "internal"}) do
            local id = 99881000 + index
            ids[#ids+1] = id
            local job = {id = id, owner = {user_id = 99881, slug = ctx.slug, thread_id = "main",
                background = true, tool_call_id = "claim-" .. index}}
            completion.register(job); completion.arm(id)
            if mode ~= "running" and mode ~= "export-error" then completion.completed(job) end
            manager.export_logs = function()
                if mode == "export-error" then error("fixture export failure") end
                return {id = id, log_complete = mode ~= "running"}
            end
            ctx.opts.thread_id = mode == "other-thread" and "fork" or "main"
            ctx.opts.internal_completion = mode == "internal" or nil
            ctx.encode_and_maybe_spill = function(value)
                if mode == "encode-error" then error("fixture encode failure") end
                return value
            end
            manager.get = function() return {id = id, status = "running"} end
            fan.sleep = function() error("fixture wait failure") end
            local result = bash.process(ctx, {action = "get", id = id,
                wait_seconds = mode == "wait-error" and 1 or 0})
            if mode == "export-error" or mode == "encode-error" or mode == "wait-error" then assert(result.error) end
            completion.completed(job)
            local pending = completion.has(99881, ctx.slug, "main")
            assert(pending == (mode ~= "completed"), "unexpected notification state: " .. mode)
            local messages = require("fan.json").array()
            local injected = completion.drain(99881, ctx.slug, "main", messages, nil, nil,
                function() return '{"log_complete":true}' end)
            assert(injected == pending, "waiter leaked or duplicate injected: " .. mode)
            completion.clear(99881, ctx.slug, "main")
        end
    end)
    manager.export_logs, fan.sleep, manager.get = old_export, claim_sleep, claim_get
    completion.set_wake(previous_wake)
    completion.clear(99881, "get-claims", "main")
    for _, id in ipairs(ids) do completion.forget(id) end
    assert(claim_ok, claim_error)
    return true
end
