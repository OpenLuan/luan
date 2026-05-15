-- Cancellation contracts and real sandbox execution; no AI requests or source writes.
local json = require "fan.json"
local fan = require "fan"
local control = require "lua_exec_control"
return function()
    local checks = 0
    local function check(name, value) assert(value, name); checks = checks + 1; print("PASS " .. name) end
    local stopped = false
    local token = control.push({user_id = 1, session_id = "fixture", is_stopped = function() return stopped end})
    local protected, extended, co = control.sandbox_api(control.check)
    local ok, value, extra = protected(function() return nil, 4 end)
    check("pcall preserves nil returns", ok and value == nil and extra == 4)
    local child = co.create(function() co.yield("ready"); return "not reached" end)
    check("child yields normally", select(2, co.resume(child)) == "ready")
    control.cancel_session(2, "fixture")
    check("cancel is user scoped", not control.stopped())
    control.cancel_session(1, "fixture")
    check("session cancellation latched", control.stopped())
    check("pcall cannot swallow cancellation", not pcall(protected, function() return true end))
    local handled = false
    check("xpcall cannot swallow cancellation", not pcall(extended, function() error("fixture") end, function() handled = true end) and not handled)
    check("child cannot resume after cancel", not pcall(co.resume, child))
    control.pop()
    check("execution stack cleaned", control.current() == nil)
    control.release(child)
    local t2 = control.push({is_stopped = function() return stopped end})
    stopped = true
    check("callback observes stop", control.stopped())
    stopped = false
    check("clearing conversation flag cannot revive execution", control.stopped(t2))
    control.pop()
    local recovered = control.push({user_id = 1, session_id = "new"})
    check("new execution not cancelled", not control.stopped(recovered))
    local handler_ran = false
    local caught = pcall(extended, function()
        control.cancel_session(1, "new")
        control.check()
    end, function() handler_ran = true end)
    check("xpcall handler cannot run after in-call cancellation", not caught and not handler_ran)
    control.pop()
    local precreated = co.create(function() co.yield("bound"); return "after cancel" end)
    control.push({user_id = 1, session_id = "precreated"})
    check("precreated child binds on first resume", select(2, co.resume(precreated)) == "bound")
    control.pop()
    control.cancel_session(1, "precreated")
    check("precreated child keeps owner cancellation", not pcall(co.resume, precreated))
    control.release(precreated)

    local svc = assert(require("service_utils").get_site_routes_service())
    local user = require("ctxpool"):safe(function(ctx)
        return ctx.user("one", "where username=?", os.getenv("TEST_ADMIN_USER") or "test")
    end)
    assert(user, "QA test user required")
    local run_id = "cancel_fixture_" .. tostring(require("fan.utils").gettime())
    local callback_stop = false
    local opts = {session_id = run_id, is_stopped = function() return callback_stop end}
    local results, err
    local worker = coroutine.create(function()
        results, err = svc.run_script(user.id, "__workspace_agent__", [[
            local ok = pcall(function() fan.sleep(0.08) end)
            return "after stop", ok
        ]], 5, opts)
    end)
    assert(coroutine.resume(worker))
    fan.sleep(0.02)
    control.cancel_session(user.id, run_id)
    callback_stop = false
    fan.sleep(0.12)
    check("real sandbox stopped after sleep despite pcall", coroutine.status(worker) == "dead" and results == nil and tostring(err):find("execution cancelled", 1, true))
    local normal = assert(svc.run_script(user.id, "__workspace_agent__", [[
        local ok, value = xpcall(function() error("ordinary") end, function() return "handled" end)
        local f = coroutine.wrap(function() return 7, nil, 9 end)
        local a, b, c = f()
        return ok, value, a, b, c
    ]], 5))
    check("ordinary xpcall and coroutine remain compatible", normal[1] == false and normal[2] == "handled" and normal[3] == 7 and normal[5] == 9)
    local before, e = svc.run_script(user.id, "__workspace_agent__", "return 1", 5,
        {is_stopped = function() return true end})
    check("already stopped execution never runs", before == nil and tostring(e):find("execution cancelled", 1, true))
    local tools = require "agent_tools_exec"
    local forwarded = 0
    local mock_ctx = {opts = {user_id = user.id, session_id = "forward", is_stopped = function() return true end},
        slug = "__workspace_agent__", err = function(e) return e end,
        get_site_routes_service = function() return {
            run_script = function(uid, slug, script, timeout, token)
                assert(token.session_id == "forward" and token.is_stopped()); forwarded = forwarded + 1; return {1}
            end,
            exec_module = function(uid, slug, mod, method, args, timeout, token)
                assert(token.session_id == "forward" and token.is_stopped()); forwarded = forwarded + 1; return {1}
            end,
        } end,
        format_script_results = function() return "ok" end}
    tools.exec_lua(mock_ctx, {script = "return 1"})
    tools.exec_module(mock_ctx, {module_name = "fixture", method_name = "run"})
    check("both tools forward cancellation context", forwarded == 2)
    local http = require "fan.http"
    local base = assert(os.getenv("BASE_URL"), "BASE_URL required")
    local login = http.post({url = base .. "/_api/auth/login",
        headers = {["Content-Type"] = "application/json; charset=utf-8"},
        body = json.encode({username = os.getenv("TEST_ADMIN_USER") or "test",
            password = os.getenv("TEST_ADMIN_PASSWORD") or "test"})})
    local auth = json.decode(assert(login.body)).token
    assert(auth, "test login failed")
    local stop_id = run_id .. "_http"
    local http_result, http_err
    local http_worker = coroutine.create(function()
        http_result, http_err = svc.run_script(user.id, "__workspace_agent__", [[
            xpcall(function() fan.sleep(0.3) end, function() return "swallowed" end)
            return "after stop"
        ]], 5, {session_id = stop_id})
    end)
    assert(coroutine.resume(http_worker))
    local stop = http.post({url = base .. "/_api/sites/__workspace_agent__/chat/stop",
        headers = {Cookie = "luan_token=" .. auth, ["Content-Type"] = "application/json; charset=utf-8"},
        body = json.encode({session_id = stop_id})})
    check("real Stop HTTP accepted", stop.responseCode == 200)
    fan.sleep(0.35)
    check("Stop HTTP cancels execution without polling callback", coroutine.status(http_worker) == "dead" and http_result == nil and tostring(http_err):find("execution cancelled", 1, true))
    local child_result = assert(svc.run_script(user.id, "__workspace_agent__", [[
        return coroutine.create(function() coroutine.yield("ready"); return "after stop" end), coroutine.resume
    ]], 5, {session_id = stop_id .. "_child"}))
    local late_child, resume = child_result[1], child_result[2]
    check("child can run after parent returned", select(2, resume(late_child)) == "ready")
    control.cancel_session(user.id, stop_id .. "_child")
    check("surviving child retains cancelled token", not pcall(resume, late_child))
    control.release(late_child)
    local hook_checks = 0
    local cpu, cpu_err = svc.run_script(user.id, "__workspace_agent__", [[
        local sum = 0
        for i = 1, 1000000 do sum = sum + i end
        return sum
    ]], 5, {is_stopped = function() hook_checks = hook_checks + 1; return hook_checks > 4 end})
    check("instruction hook automatically observes cancellation", cpu == nil and tostring(cpu_err):find("execution cancelled", 1, true))
    check("cancelled hook leaves no execution context", control.current() == nil)
    local next_run = assert(svc.run_script(user.id, "__workspace_agent__", "return 42", 5))
    check("execution after hook cancellation remains healthy", next_run[1] == 42)
    local missing, module_err = svc.exec_module(user.id, "__workspace_agent__", "missing_cancel_fixture", "run", {}, 5,
        {is_stopped = function() return true end})
    check("cancel precedes module initialization", missing == nil and tostring(module_err):find("execution cancelled", 1, true))
    local before_hook, before_mask, before_count = debug.gethook()
    local failed = svc.run_script(user.id, "__workspace_agent__", "error('ordinary fixture')", 5)
    local after_hook, after_mask, after_count = debug.gethook()
    check("execution restores host instruction hook", failed == nil and before_hook == after_hook and before_mask == after_mask and before_count == after_count)
    local payload_lua = json.decode(tools.exec_lua({opts = {user_id = user.id, is_stopped = function() return true end},
        slug = "__workspace_agent__", get_site_routes_service = function() return svc end}, {script = "return 1"}))
    local payload_module = json.decode(tools.exec_module({opts = {user_id = user.id, is_stopped = function() return true end},
        slug = "__workspace_agent__", get_site_routes_service = function() return svc end}, {module_name = "missing_fixture", method_name = "run"}))
    check("Lua tool cancellation is structured", payload_lua.cancelled == true and payload_lua.error == "execution_cancelled")
    check("Module tool cancellation is structured", payload_module.cancelled == true and payload_module.error == "execution_cancelled")
    local expired = assert(svc.run_script(user.id, "__workspace_agent__", [[
        return coroutine.create(function() return "late" end), coroutine.resume
    ]], 1))
    fan.sleep(1.05)
    local ran, expiry = pcall(expired[2], expired[1])
    check("child retains deadline after parent return", not ran and tostring(expiry):find("wall-clock limit exceeded", 1, true))
    control.release(expired[1])
    print("lua cancellation checks=" .. checks)
    return true
end
