local process_manager = require "process_manager"
local fan = require "fan"
require "fan.compat"

return function()
    local schemas = require "agent_tool_schemas"
    local function tool_names(root)
        local out = {}
        for _, tool in ipairs(schemas.tools_for(1, {}, function() return root end)) do
            out[tool["function"].name] = tool["function"]
        end
        return out
    end
    assert(tool_names(true).process, "root must see process tool")
    assert(not tool_names(false).process, "non-root must not see process tool")
    local bash_schema
    for _, tool in ipairs(schemas.TOOLS) do
        if tool["function"].name == "bash" then bash_schema = tool["function"] end
    end
    assert(bash_schema.parameters.properties.background.type == "boolean", "bash background schema missing")
    assert(bash_schema.description:find("Do not wait or repeatedly poll", 1, true)
        and bash_schema.parameters.properties.background.description:find("View process", 1, true),
        "Bash schema must direct the model to automatic completion instead of polling")
    assert(tool_names(true).process.description:find("do not wait or repeatedly poll", 1, true),
        "process schema must not encourage completion polling")
    assert(type(fan.kill) == "function", "fan.compat did not restore fan.kill")
    local refused, refuse_err = fan.kill(-1, fan.signals.SIGTERM)
    assert(refused ~= true, "fan.kill must retain the v2 dangerous-PID guardrail")
    assert(type(refuse_err) == "string" and refuse_err:match("refused"),
        "fan.kill guardrail error was not reported")
    local stdin_result, stdin_err = process_manager.run({
        command = {"cat"},
        stdin = "hello process manager\n",
        timeout = 2,
        capture_limit = 1024,
        process_group = true,
        owner = {kind = "test-stdin"},
    })
    assert(stdin_result, stdin_err)
    assert(stdin_result.stdout == "hello process manager\n", "stdin was not delivered")
    assert(stdin_result.exit_code == 0, "cat exit code mismatch")

    local shell_out, shell_err, shell_code = require("api_helpers").run_shell("cat", {
        stdin = "hello shell helper\n",
        timeout = 2,
    })
    assert(not shell_err, shell_err)
    assert(shell_out == "hello shell helper\n", "run_shell stdin was not delivered")
    assert(shell_code == 0, "run_shell exit code mismatch")

    local truncated = assert(process_manager.run({
        command = {"/bin/sh", "-c", "printf 1234567890"},
        timeout = 2,
        capture_limit = 5,
        process_group = true,
        owner = {kind = "test-truncate"},
    }))
    assert(truncated.stdout == "12345", "capture limit mismatch")
    assert(truncated.truncated, "truncated flag missing")
    assert(truncated.exit_code == 0, "truncated process must continue and exit normally")

    local truncate_close = assert(process_manager.run({
        command = {"/bin/sh", "-c", "printf 1234567890; sleep 5"},
        timeout = 2,
        capture_limit = 5,
        close_on_truncate = true,
        process_group = true,
        owner = {kind = "test-truncate-close"},
    }))
    assert(truncate_close.truncated, "close-on-truncate flag missing")
    assert(truncate_close.close_reason == "truncated", "close-on-truncate reason mismatch")
    assert(not truncate_close.timed_out, "close-on-truncate must not wait for timeout")

    local timed = assert(process_manager.run({
        command = {"sleep", "5"},
        timeout = 0.1,
        process_group = true,
        owner = {kind = "test-timeout"},
    }))
    assert(timed.timed_out, "timeout flag missing")

    -- Integrated native check: timeout must terminate the shell descendant too.
    local grouped = assert(process_manager.run({
        command = {"/bin/sh", "-c", "sleep 100 & echo $!; wait"},
        timeout = 0.2,
        capture_limit = 128,
        process_group = true,
        owner = {kind = "test-process-group"},
    }))
    assert(grouped.timed_out, "process-group timeout flag missing")
    local child_pid = tonumber(grouped.stdout:match("(%d+)"))
    assert(child_pid, "process-group child pid missing")
    local child_alive = require("fan").kill(child_pid, 0)
    assert(child_alive ~= true, "process-group child survived timeout")

    local cancelled = assert(process_manager.run({
        command = {"sleep", "5"},
        timeout = 2,
        is_cancelled = function() return true end,
        process_group = true,
        owner = {kind = "test-cancel"},
    }))
    assert(cancelled.cancelled, "cancel flag missing")
    assert(not cancelled.killed, "cancel must not set killed (distinct signals)")
    assert(#process_manager.list() == 0, "active process registry was not cleaned")

    -- Natural exit must close the popen object as well as removing the registry entry.
    local naturally_closed = assert(process_manager.spawn({
        command = {"/bin/sh", "-c", "printf done"},
        timeout = 2,
        process_group = true,
        owner = {kind = "test-natural-close"},
    }))
    local natural_deadline = fan.gettime() + 2
    while not naturally_closed.done and fan.gettime() < natural_deadline do fan.sleep(0.02) end
    assert(naturally_closed.done, "natural process exit was not observed")
    assert(naturally_closed.closed, "natural process exit did not close popen handles")
    assert(naturally_closed.proc == nil, "closed process retained popen object")

    -- Timeout must not set killed either.
    assert(not timed.killed, "timeout must not set killed (distinct signals)")

    -- run() reports killed=true when a concurrent close_by_tool_call_id
    -- terminates the still-blocking run() call. Fire the kill from a coroutine
    -- so run()'s poll loop sees state.done via ondisconnected.
    local fan = require "fan"
    coroutine.wrap(function()
        -- Wait for our run() to enter the registry, then kill it by tool_call_id
        -- (matches how the admin chat tool-cell menu terminates a running bash).
        local deadline_reg = fan.gettime() + 2
        while fan.gettime() < deadline_reg do
            if process_manager.close_by_tool_call_id("call_run_killed", "test-kill") > 0 then
                return
            end
            fan.sleep(0.02)
        end
    end)()
    local killed_result = assert(process_manager.run({
        command = {"sleep", "5"},
        timeout = 5,
        process_group = true,
        owner = {kind = "test-run-killed", tool_call_id = "call_run_killed"},
    }))
    assert(killed_result.killed, "run() must report killed=true after close_by_tool_call_id")
    assert(not killed_result.cancelled, "kill must not set cancelled")
    assert(not killed_result.timed_out, "kill must not set timed_out")
    assert(killed_result.close_reason == "test-kill", "close_reason should surface")

    -- End-to-end: Bash preserves killed=true, reason and server-assigned user provenance.
    local agent_tools_bash = require "agent_tools_bash"
    local captured_payload
    local fake_ctx = {
        err = function(msg) return require("fan.json").encode({ error = msg }) end,
        encode_and_maybe_spill = function(payload)
            captured_payload = payload
            return require("fan.json").encode(payload)
        end,
        user_role_is_root = function() return true end,
        user_is_root_unrestricted = function() return true end,
        get_bash_command_allowlist = function() return {} end,
        bash_command_allowed = function() return true end,
        get_bash_path = function() return nil end,
        workspace_base = function() return "/tmp" end,
        base = "/tmp",
        slug = "test",
        inline_limit = 65536,
        tool_timeout = 30,
        opts = {
            user_id = 1,
            thread_id = "t1",
            session_id = "s1",
            tool_call_id = "call_bash_kill_payload",
            is_stopped = function() return false end,
        },
    }
    coroutine.wrap(function()
        local d = fan.gettime() + 2
        while fan.gettime() < d do
            if process_manager.close_by_tool_call_id("call_bash_kill_payload", "e2e-kill",
                {source = "user_ui", user_id = 1}) > 0 then
                return
            end
            fan.sleep(0.02)
        end
    end)()
    agent_tools_bash.bash(fake_ctx, { command = "sleep 5" })
    assert(captured_payload, "bash tool did not emit a payload")
    assert(captured_payload.killed == true, "bash payload must set killed=true when process was killed")
    assert(captured_payload.error == "killed by user" and captured_payload.termination_source == "user_ui"
        and captured_payload.terminated_by_user_id == 1 and captured_payload.close_reason == "e2e-kill",
        "bash payload must preserve explicit user kill provenance")
    assert(not captured_payload.cancelled, "kill must not mix with cancelled in payload")

    local active = assert(process_manager.spawn({
        command = {"sleep", "5"},
        process_group = true,
        owner = {kind = "test-close-all"},
    }))
    local listed = process_manager.list()
    assert(#listed == 1 and listed[1].id == active.id, "active process was not listed")
    assert(process_manager.close_by_id("nope") == false, "close_by_id must reject non-numeric id")
    assert(process_manager.close_by_id(active.id + 999) == false, "close_by_id must miss unknown id")
    assert(process_manager.close_by_id(active.id, "test") == true, "close_by_id should terminate the listed process")
    assert(#process_manager.list() == 0, "close_by_id did not clear registry")

    -- close_by_tool_call_id: matches owner.tool_call_id set by agent_slug_turn
    -- so the tool-cell right-click Kill menu can terminate a running bash.
    assert(process_manager.close_by_tool_call_id(nil) == 0, "nil tool_call_id must be a no-op")
    assert(process_manager.close_by_tool_call_id("") == 0, "empty tool_call_id must be a no-op")
    assert(process_manager.close_by_tool_call_id("call_missing") == 0, "unknown tool_call_id must return 0")
    local tc_a = assert(process_manager.spawn({
        command = {"sleep", "5"},
        process_group = true,
        owner = {kind = "test-tc", tool_call_id = "call_A"},
    }))
    local tc_b = assert(process_manager.spawn({
        command = {"sleep", "5"},
        process_group = true,
        owner = {kind = "test-tc", tool_call_id = "call_B"},
    }))
    assert(#process_manager.list() == 2, "tool_call_id spawns not listed")
    assert(process_manager.close_by_tool_call_id("call_A", "test") == 1, "close_by_tool_call_id count mismatch (A)")
    local remaining = process_manager.list()
    assert(#remaining == 1 and remaining[1].id == tc_b.id, "wrong process remained after tool_call_id kill")
    assert(process_manager.close_by_tool_call_id("call_A", "test") == 0, "second call_A kill must be a no-op")
    assert(process_manager.close_by_tool_call_id("call_B", "test") == 1, "close_by_tool_call_id count mismatch (B)")
    assert(#process_manager.list() == 0, "close_by_tool_call_id did not clear registry")
    local _ = tc_a

    local batch = assert(process_manager.spawn({
        command = {"sleep", "5"},
        process_group = true,
        owner = {kind = "test-close-all"},
    }))
    assert(#process_manager.list() == 1, "second spawn not listed")
    assert(process_manager.close_all("test") == 1, "close_all count mismatch")
    assert(#process_manager.list() == 0, "close_all did not clear registry")
    local _ = batch

    -- ================================================================
    -- HTTP integration: /_api/process-manager (root) end-to-end.
    -- Skipped when TEST_ADMIN credentials or BASE_URL are not provided
    -- (e.g. running via `luan --script` outside of start_test_app.sh).
    -- ================================================================
    local http = require "fan.http"
    local json = require "fan.json"
    local base_url = os.getenv("BASE_URL")
    local admin_user = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER")
    local admin_pw = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD")
    local http_ok = base_url and admin_user and admin_pw
        and #base_url > 0 and #admin_user > 0 and #admin_pw > 0

    if not http_ok then
        print("SKIP process-manager HTTP suite (BASE_URL / TEST_ADMIN_* not set)")
    else
        -- Login and grab a root token.
        local function api(method, path, body, token)
            local headers = {}
            if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
            if token then headers["Cookie"] = "luan_token=" .. token end
            local resp = http[method:lower()]({
                url = base_url .. path,
                headers = headers,
                body = body and json.encode(body) or nil,
                timeout = 15,
            })
            local decoded
            if resp and resp.body then
                local ok_d, v = pcall(json.decode, resp.body)
                if ok_d then decoded = v end
            end
            return resp, decoded
        end

        local login_resp, login_body = api("POST", "/_api/auth/login",
            { username = admin_user, password = admin_pw })
        assert(login_resp and login_resp.responseCode == 200,
            "login failed: " .. tostring(login_resp and login_resp.body))
        local token = login_body and login_body.token
        assert(type(token) == "string" and #token > 0, "login did not return a token")

        -- Unauthenticated GET → 403 (no cookie); the site treats missing auth
        -- as forbidden on root-only surfaces.
        local unauth = api("GET", "/_api/process-manager")
        assert(unauth and (unauth.responseCode == 401 or unauth.responseCode == 403),
            "unauth GET must be 401/403, got " .. tostring(unauth and unauth.responseCode))

        -- GET list → 200; processes is an array (may be non-empty in shared env).
        local list_resp, list_body = api("GET", "/_api/process-manager", nil, token)
        assert(list_resp and list_resp.responseCode == 200,
            "GET list failed: " .. tostring(list_resp and list_resp.body))
        assert(type(list_body) == "table" and type(list_body.processes) == "table",
            "list response missing processes array")

        -- POST kill with empty body → 400.
        local empty_resp = api("POST", "/_api/process-manager/kill", json.object(), token)
        assert(empty_resp and empty_resp.responseCode == 400,
            "empty kill body must be 400, got " .. tostring(empty_resp and empty_resp.responseCode))

        -- POST kill with unknown numeric id → 404.
        local unk_id = api("POST", "/_api/process-manager/kill", { id = 999999 }, token)
        assert(unk_id and unk_id.responseCode == 404,
            "unknown id must be 404, got " .. tostring(unk_id and unk_id.responseCode))

        -- POST kill with unknown tool_call_id → 404.
        local unk_tc = api("POST", "/_api/process-manager/kill",
            { tool_call_id = "call_no_such_process" }, token)
        assert(unk_tc and unk_tc.responseCode == 404,
            "unknown tool_call_id must be 404, got " .. tostring(unk_tc and unk_tc.responseCode))

        -- POST kill with empty tool_call_id → 400 (fall-through to id/all check).
        local empty_tc = api("POST", "/_api/process-manager/kill",
            { tool_call_id = "" }, token)
        assert(empty_tc and empty_tc.responseCode == 400,
            "empty tool_call_id must be 400, got " .. tostring(empty_tc and empty_tc.responseCode))

        -- End-to-end kill by tool_call_id: spawn a real process, hit the
        -- endpoint, and verify state.killed is set and the process is gone.
        local target = assert(process_manager.spawn({
            command = {"sleep", "10"},
            process_group = true,
            owner = {kind = "http-suite", tool_call_id = "call_http_kill_tcid"},
        }))
        local kill_resp, kill_body = api("POST", "/_api/process-manager/kill",
            { tool_call_id = "call_http_kill_tcid" }, token)
        assert(kill_resp and kill_resp.responseCode == 200,
            "kill by tool_call_id failed: " .. tostring(kill_resp and kill_resp.body))
        assert(kill_body and kill_body.closed == 1,
            "kill response must report closed=1, got " .. tostring(kill_body and kill_body.closed))
        -- Wait for ondisconnected to propagate state.done + state.killed.
        local wait_until = fan.gettime() + 2
        while not target.done and fan.gettime() < wait_until do fan.sleep(0.02) end
        assert(target.killed == true, "HTTP tool_call_id kill must set state.killed")
        assert(target.done == true, "HTTP tool_call_id kill must set state.done")

        -- End-to-end kill by numeric id.
        local target2 = assert(process_manager.spawn({
            command = {"sleep", "10"},
            process_group = true,
            owner = {kind = "http-suite-id"},
        }))
        local kill2_resp, kill2_body = api("POST", "/_api/process-manager/kill",
            { id = target2.id }, token)
        assert(kill2_resp and kill2_resp.responseCode == 200,
            "kill by id failed: " .. tostring(kill2_resp and kill2_resp.body))
        assert(kill2_body and kill2_body.ok == true, "kill by id must return ok=true")
        wait_until = fan.gettime() + 2
        while not target2.done and fan.gettime() < wait_until do fan.sleep(0.02) end
        assert(target2.killed == true, "HTTP id kill must set state.killed")

        -- POST kill all → 200 with closed count (0 or more; ambient processes
        -- from other suites may be running, so just require the field type).
        local all_resp, all_body = api("POST", "/_api/process-manager/kill",
            { all = true }, token)
        assert(all_resp and all_resp.responseCode == 200,
            "kill all failed: " .. tostring(all_resp and all_resp.body))
        assert(type(all_body.closed) == "number", "kill-all must return numeric closed count")

        local missing_slug = api("GET", "/_api/process-manager?background=true", nil, token)
        assert(missing_slug.responseCode == 400, "background list must require slug")
        local bulk_bg = api("POST", "/_api/process-manager/kill",
            {background = true, slug = "test-background-http", all = true}, token)
        assert(bulk_bg.responseCode == 400, "background kill must not fall through to global kill-all")
        local invalid_config = api("PUT", "/_api/config", {background_process = {max_active = 0}}, token)
        assert(invalid_config.responseCode == 400, "invalid background config must be rejected")
        local _, me = api("GET", "/_api/auth/me", nil, token)
        local uid = me and (me.id or (me.user and me.user.id))
        assert(uid, "root identity missing")
        local bg = require "background_process"
        local job = assert(bg.start({command = {"sleep", "5"}, timeout = 2,
            owner = {user_id = uid, slug = "test-background-http"}}))
        local _, scoped = api("GET", "/_api/sites/test-background-http/process-manager?background=true", nil, token)
        assert(scoped and scoped.processes[1] and scoped.processes[1].id == job.id, "scoped background list missing task")
        assert(scoped.processes[1].timeout_ms == 2000 and scoped.processes[1].timeout_enabled
            and scoped.processes[1].deadline_at, "scoped HTTP list must expose timeout metadata")
        local wrong = api("POST", "/_api/sites/other-slug/process-manager/kill",
            {background = true, id = job.id}, token)
        assert(wrong.responseCode == 404, "cross-slug background kill was accepted")
        local killed_bg = api("POST", "/_api/sites/test-background-http/process-manager/kill",
            {background = true, id = job.id}, token)
        assert(killed_bg.responseCode == 200 and bg.get(uid, "test-background-http", job.id).killed,
            "scoped background HTTP kill failed")
        print("PASS process-manager HTTP suite (login, list, kill by id/tool_call_id/all, background isolation/config)")
    end

    -- ================================================================
    -- Background process regressions: isolated ownership, lifecycle, Bash
    -- detached-turn semantics, notifier privacy, and config validation.
    -- Keep this block self-cleaning so failed assertions do not leak jobs.
    -- ================================================================
    local background = require "background_process"
    local background_config = require "background_process_config"
    local json = require "fan.json"
    local bg_policy_get = background_config.get
    local bg_previous_notifier
    local bg_jobs = {}
    local bg_notices = {}
    local test_limits = {
        max_active = 128,
        max_user_active = 32,
        max_slug_active = 8,
        retain_seconds = 3600,
        max_finished = 128,
        capture_limit_bytes = 65536,
    }

    local function remember(uid, slug, item)
        bg_jobs[#bg_jobs + 1] = { user_id = uid, slug = slug, id = item.id }
        return item
    end

    local function start_bg(opts)
        opts.owner = opts.owner or {}
        opts.owner.background = true
        local item, start_err = background.start(opts)
        assert(item, start_err or "background start failed")
        return remember(opts.owner.user_id, opts.owner.slug, item)
    end

    local function wait_bg(uid, slug, id, timeout)
        local deadline = fan.gettime() + (timeout or 3)
        local item
        repeat
            item = background.get(uid, slug, id)
            if item and item.status ~= "running" and item.finished_at then return item end
            fan.sleep(0.02)
        until fan.gettime() >= deadline
        return item
    end

    local function decode_tool(value)
        assert(type(value) == "string", "bash/process tool must return a JSON string")
        return assert(json.decode(value), "tool returned invalid JSON")
    end

    local function run_background_regressions()
        -- Exact policy defaults and validation boundaries are pure tests; no
        -- resource-limit stress is needed to verify the configured values.
        local expected_defaults = {
            max_active = 128,
            max_user_active = 32,
            max_slug_active = 8,
            retain_seconds = 3600,
            max_finished = 128,
            capture_limit_bytes = 65536,
        }
        for key, value in pairs(expected_defaults) do
            assert(background_config.defaults[key] == value, "wrong default for " .. key)
            assert(background_config.spec[key] and background_config.spec[key].default == value,
                "missing config spec/default for " .. key)
        end
        local validated = assert(background_config.validate({ max_slug_active = 3 }, expected_defaults))
        assert(validated.max_slug_active == 3 and validated.max_active == 128,
            "config patch must preserve unspecified current/default values")
        local invalid, invalid_err = background_config.validate({ max_active = 0 }, expected_defaults)
        assert(not invalid and type(invalid_err) == "string", "config must reject below-minimum values")
        invalid, invalid_err = background_config.validate({ max_active = 1.5 }, expected_defaults)
        assert(not invalid and type(invalid_err) == "string", "config must reject non-integer values")
        invalid, invalid_err = background_config.validate({ unknown_setting = 1 }, expected_defaults)
        assert(not invalid and type(invalid_err) == "string", "config must reject unknown keys")
        local migrated = assert(background_config.validate({ default_timeout_ms = 4000, max_timeout_ms = 3000 }, expected_defaults))
        assert(migrated.default_timeout_ms == nil and migrated.max_timeout_ms == nil and migrated.max_active == 128,
            "obsolete timeout settings must be ignored and removed without losing resource policy")
        local legacy_current = assert(background_config.validate({ max_slug_active = 4 }, {
            default_timeout_ms = 900, max_timeout_ms = 1000, max_active = 64,
        }))
        assert(legacy_current.max_active == 64 and legacy_current.max_slug_active == 4
            and legacy_current.default_timeout_ms == nil and legacy_current.max_timeout_ms == nil,
            "legacy current settings must preserve custom resource limits while dropping timeout keys")
        invalid, invalid_err = background_config.validate("not-an-object", expected_defaults)
        assert(not invalid and type(invalid_err) == "string", "config must reject non-object patches")

        -- Install a deterministic policy for lifecycle and Bash tests, while
        -- keeping all limits modest; only a handful of jobs are created.
        background_config.get = function() return test_limits end
        bg_previous_notifier = background.set_notifier(function(uid, slug, processes)
            bg_notices[#bg_notices + 1] = { user_id = uid, slug = slug, processes = processes }
        end)

        local uid, slug = 910001, "test-background-process"
        local started_at = fan.gettime()
        local quick = start_bg({
            command = {"/bin/sh", "-c", "sleep 0.8; printf 'background-output'"},
            cwd = "/tmp",
            display_command = string.rep("a", 1023) .. "中文参数",
            timeout = 3,
            capture_limit = 1024,
            process_group = true,
            owner = {
                kind = "bash", user_id = uid, slug = slug, thread_id = "thread-safe",
                session_id = "must-not-leak-session", tool_call_id = "must-not-leak-call",
                command = "must-not-leak-command",
            },
        })
        assert(fan.gettime() - started_at < 0.6, "background start waited for process completion")
        assert(quick.status == "running", "long-running background process should return immediately")
        assert(quick.stdout == nil and quick.stderr == nil, "start snapshot must not include output")

        local notice = bg_notices[#bg_notices]
        assert(notice and notice.user_id == uid and notice.slug == slug,
            "notifier did not receive scoped process update")
        local notice_row = notice.processes and notice.processes[1]
        assert(notice_row and notice_row.id == quick.id, "notifier snapshot missing started process")
        assert(notice_row.cwd == "/tmp" and quick.cwd == "/tmp",
            "start and notifier snapshots must expose the working directory")
        assert(notice_row.command == string.rep("a", 1023) .. "…",
            "command preview must be bounded without splitting UTF-8")
        assert(quick.command == notice_row.command,
            "start and notifier snapshots should share the command preview")
        assert(notice_row.stdout == nil and notice_row.stderr == nil,
            "notifier must not receive process output")
        local safe_owner = notice_row.owner or {}
        assert(safe_owner.kind == "bash" and safe_owner.user_id == uid
                and safe_owner.slug == slug and safe_owner.background == true,
            "notifier owner metadata is incomplete")
        assert(safe_owner.session_id == nil and safe_owner.tool_call_id == nil
                and safe_owner.command == nil,
            "notifier exposed session, tool-call, or command metadata")

        local other_user = start_bg({
            command = {"sleep", "5"}, timeout = 3, process_group = true,
            owner = { user_id = uid + 1, slug = slug },
        })
        local other_slug = start_bg({
            command = {"sleep", "5"}, timeout = 3, process_group = true,
            owner = { user_id = uid, slug = slug .. "-other" },
        })
        assert(#background.list(uid, slug, true) == 1,
            "list must isolate by both user and slug")
        assert(background.get(uid + 1, slug, quick.id) == nil,
            "get must reject another user's job")
        assert(background.get(uid, slug .. "-other", quick.id) == nil,
            "get must reject another slug's job")
        assert(background.kill(uid + 1, slug, quick.id) == nil,
            "kill must reject another user's job")
        assert(background.kill(uid, slug .. "-other", quick.id) == nil,
            "kill must reject another slug's job")
        assert(other_user.status == "running" and other_slug.status == "running",
            "isolation probes unexpectedly changed process state")

        local completed = wait_bg(uid, slug, quick.id, 3)
        assert(completed and completed.status == "completed", "natural completion status mismatch")
        local snapshot = assert(background.get(uid, slug, quick.id))
        assert(snapshot.stdout == "background-output", "completed output snapshot mismatch")
        assert(snapshot.exit_code == 0 and snapshot.finished_at,
            "completed snapshot missing exit code or finish time")
        assert(not snapshot.timed_out and not snapshot.killed,
            "natural completion must not be marked timeout or killed")
        local active_ids = {}
        for _, proc in ipairs(process_manager.list()) do active_ids[proc.id] = true end
        assert(not active_ids[quick.id], "completed process remained in active process registry")

        local timed_id = start_bg({
            command = {"sleep", "3"}, timeout = 0.18, process_group = true,
            owner = { user_id = uid, slug = slug },
        })
        local timed_result = wait_bg(uid, slug, timed_id.id, 3)
        assert(timed_result and timed_result.status == "timed_out" and timed_result.timed_out,
            "background timeout state was not retained")
        assert(not timed_result.killed, "timeout must not be reported as kill")

        -- Both native numeric opcodes and fan.websocket string opcodes reach chat handlers.
        local Channel = require "channel"
        for _, opcode in ipairs({1, 2, "text", "binary"}) do
            local receives, handled = 0, false
            local fake_req = {
                websocket_state = function() return receives < 1 and "open" or "closed" end,
                websocket_receive = function() receives = receives + 1; return "subscription", opcode end,
                websocket_close = function() end,
            }
            local channel = setmetatable({_conns = {}}, Channel)
            channel:subscribe_ws("test", fake_req, function(data) handled = data == "subscription" end)
            assert(handled and not channel:has_subscribers("test"), "chat channel dropped opcode " .. tostring(opcode))
        end

        -- The chat WebSocket owns one private, replaceable log subscription.
        local stream = require "background_process_stream"
        local base64 = require "base64"
        -- Process controls use private request/response messages on the same socket.
        local controlled = start_bg({command = {"sleep", "5"}, owner = {user_id = uid, slug = slug, tool_call_id = "private-control-call"}})
        local controls = json.array()
        local control_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            controls[#controls + 1] = event
            return true
        end)
        assert(control_conn.handle({type = "process_list", request_id = "list-1"}))
        local listed = controls[#controls]
        assert(listed.type == "process_result" and listed.ok and listed.action == "list"
            and listed.request_id == "list-1" and listed.slug == slug, "WS list result missing correlation/scope")
        local found_controlled = false
        for _, item in ipairs(listed.processes) do
            assert(item.owner.user_id == uid and item.owner.slug == slug and item.stdout == nil and item.stderr == nil,
                "WS list leaked output or ownership")
            if item.id == controlled.id then
                assert(item.tool_call_id == "private-control-call", "private WS list missing tool-call mapping")
                found_controlled = true
            end
        end
        assert(found_controlled, "WS list omitted an active process")
        for _, denied in ipairs({
            {user = {id = uid + 1, role = "root"}, slug = slug, error = "not_found"},
            {user = {id = uid, role = "root"}, slug = slug .. "-other", error = "not_found"},
            {user = {id = uid, role = "admin"}, slug = slug, error = "forbidden"},
            {user = {id = uid, role = "root", _api_token = true}, slug = slug, error = "forbidden"},
        }) do
            local reply
            local denied_conn = stream.connection(denied.user, denied.slug, function(event) reply = event end)
            denied_conn.handle({type = "process_list", request_id = "private-list"})
            if denied.error == "forbidden" then
                assert(not reply.ok and reply.error == "forbidden" and reply.processes == nil)
            else
                assert(reply.ok, "scoped WS list failed")
                for _, item in ipairs(reply.processes) do
                    assert(item.id ~= controlled.id and item.owner.user_id == denied.user.id
                        and item.owner.slug == denied.slug, "WS list leaked another scope")
                end
            end
            denied_conn.handle({type = "process_kill", request_id = "private-kill", id = controlled.id})
            assert(not reply.ok and reply.error == denied.error, "WS kill escaped role/ownership isolation")
            denied_conn.close()
        end
        for _, invalid in ipairs({
            {type = "process_kill", id = "1"}, {type = "process_kill", id = 0},
            {type = "process_kill", id = 1.5}, {type = "process_kill", id = math.huge},
            {type = "process_kill", id = controlled.id, all = true},
            {type = "process_kill", id = controlled.id, tool_call_id = "all"},
            {type = "process_kill", id = controlled.id, owner = {user_id = uid}},
            {type = "process_list", slug = slug}, {type = "process_list", user_id = uid},
        }) do
            invalid.request_id = "invalid"
            control_conn.handle(invalid)
            assert(controls[#controls].error == "invalid_request", "invalid WS control accepted")
        end
        local before_invalid = #controls
        for _, token in ipairs({false, "", string.rep("x", 129)}) do
            control_conn.handle({type = "process_kill", request_id = token, id = controlled.id})
        end
        assert(#controls == before_invalid and background.get(uid, slug, controlled.id).status == "running",
            "invalid request token caused side effects")
        control_conn.handle({type = "process_kill", request_id = "kill-1", id = controlled.id})
        local stopped = controls[#controls]
        assert(stopped.ok and stopped.action == "kill" and stopped.request_id == "kill-1"
            and stopped.id == controlled.id and stopped.process.killed, "WS kill did not terminate the scoped process")
        control_conn.handle({type = "process_kill", request_id = "kill-again", id = controlled.id})
        assert(controls[#controls].error == "not_found", "repeated WS kill must not report success")
        control_conn.close()
        local closed_count = #controls
        control_conn.handle({type = "process_list", request_id = "closed"})
        local empty_reply
        local empty_conn = stream.connection({id = uid, role = "root"}, slug .. "-empty-ws", function(event) empty_reply = event end)
        empty_conn.handle({type = "process_list", request_id = "empty"})
        assert(empty_reply.ok and #empty_reply.processes == 0
            and json.encode(empty_reply):find('"processes":%[%]'), "empty WS list must encode as array")
        empty_conn.close()
        assert(#controls == closed_count, "closed connection sent a control response")

        local log_job = start_bg({
            command = {"/bin/sh", "-c", "printf '\\344'; sleep 0.12; printf '\\270\\255\\000'; printf 'err-one' >&2; sleep 0.2; printf 'tail'; printf 'err-two' >&2"},
            capture_stderr = true, owner = {user_id = uid, slug = slug},
        })
        local events = json.array()
        local conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            events[#events + 1] = event
            return true
        end)
        assert(not conn.handle({type = "ui_event"}), "log handler consumed unrelated chat message")
        assert(conn.handle({type = "process_log_subscribe", id = log_job.id, subscription_id = "first", full = true}))
        assert(events[1] and events[1].reset and events[1].stdout_offset == 0,
            "log subscription must begin with a reset snapshot")
        assert(events[1].process.stdout == nil, "metadata must not duplicate raw output")
        assert(wait_bg(uid, slug, log_job.id).status == "completed")
        fan.sleep(0.1)
        local stdout, stderr, final = "", "", nil
        for _, event in ipairs(events) do
            assert(event.type == "process_log" and event.subscription_id == "first", "unexpected log event")
            assert(event.stdout_offset == #stdout and event.stderr_offset == #stderr, "log offsets have gaps or duplicates")
            stdout = stdout .. base64.decode(event.stdout_b64)
            stderr = stderr .. base64.decode(event.stderr_b64)
            final = event.process
        end
        assert(#events >= 3 and stdout == "中\0tail" and stderr == "err-oneerr-two",
            "incremental logs must preserve split UTF-8, NUL, and stderr bytes")
        assert(final.status == "completed" and final.exit_code == 0, "final log status missing")
        local completed_count = #events
        fan.sleep(0.1)
        assert(#events == completed_count, "finished logs must stop streaming")
        conn.handle({type = "process_log_subscribe", id = log_job.id, subscription_id = "reconnected"})
        local replay = events[#events]
        assert(replay.reset and replay.subscription_id == "reconnected"
            and base64.decode(replay.stdout_b64) == stdout and replay.process.status == "completed",
            "reconnect must recover a complete retained snapshot")
        conn.close()

        local huge_line = start_bg({
            command = {"/bin/sh", "-c", "head -c 9000000 /dev/zero"},
            capture_stderr = true, owner = {user_id = uid, slug = slug},
        })
        assert(wait_bg(uid, slug, huge_line.id).status == "completed")
        local tail_events = json.array()
        local tail_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            tail_events[#tail_events + 1] = event
            return true
        end)
        assert(tail_conn.handle({type = "process_log_subscribe", id = huge_line.id,
            subscription_id = "huge-tail", tail = 300}))
        assert(#tail_events == 1 and tail_events[1].reset and tail_events[1].tail
            and tail_events[1].tail_limited and #base64.decode(tail_events[1].stdout_b64) <= 8 * 1024 * 1024,
            "huge single-line tail must return a bounded initial window")
        tail_conn.close()

        for _, denied in ipairs({
            {user = {id = uid + 1, role = "root"}, slug = slug, error = "not_found"},
            {user = {id = uid, role = "root"}, slug = slug .. "-other", error = "not_found"},
            {user = {id = uid, role = "admin"}, slug = slug, error = "forbidden"},
            {user = {id = uid, role = "root", _api_token = true}, slug = slug, error = "forbidden"},
        }) do
            for _, full in ipairs({false, true}) do
                local denied_event
                local denied_conn = stream.connection(denied.user, denied.slug, function(event) denied_event = event end)
                denied_conn.handle({type = "process_log_subscribe", id = log_job.id, subscription_id = "denied", full = full})
                assert(denied_event.type == "process_log_error" and denied_event.error == denied.error
                    and denied_event.stdout_b64 == nil, "private logs escaped ownership or role checks")
                denied_conn.close()
            end
        end

        local live = start_bg({command = {"/bin/sh", "-c", "sleep 0.15; printf after-unsubscribe; sleep 5"},
            owner = {user_id = uid, slug = slug}})
        conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            events[#events + 1] = event
        end)
        conn.handle({type = "process_log_subscribe", id = live.id, subscription_id = "old"})
        conn.handle({type = "process_log_subscribe", id = live.id, subscription_id = "new"})
        conn.handle({type = "process_log_unsubscribe", subscription_id = "old"})
        local stream_start = #events
        local streamed = ""
        local deadline = fan.gettime() + 1.5
        repeat
            for index = stream_start + 1, #events do
                local event = events[index]
                if event.subscription_id == "new" then
                    streamed = streamed .. base64.decode(event.stdout_b64 or "")
                end
            end
            if streamed == "after-unsubscribe" then break end
            fan.sleep(0.05)
        until fan.gettime() >= deadline
        assert(streamed == "after-unsubscribe",
            "replacing subscriptions or stale unsubscribe lost the live stream")
        conn.handle({type = "process_log_unsubscribe", subscription_id = "new"})
        local unsubscribed_count = #events
        assert(background.get(uid, slug, live.id).status == "running", "unsubscribe must not kill the process")
        assert(background.kill(uid, slug, live.id))
        fan.sleep(0.1)
        assert(#events == unsubscribed_count, "unsubscribed connection received logs")
        conn.handle({type = "process_log_subscribe", id = live.id, subscription_id = "killed"})
        assert(events[#events].process.killed and events[#events].process.status == "killed", "kill snapshot missing")
        conn.handle({type = "process_log_subscribe", id = timed_id.id, subscription_id = "timeout"})
        assert(events[#events].process.timed_out, "timeout log snapshot missing")
        conn.close()
        local closed_count = #events
        conn.handle({type = "process_log_subscribe", id = log_job.id, subscription_id = "closed"})
        assert(#events == closed_count, "closed connections must not acquire subscriptions")
        local closing_job = start_bg({command = {"/bin/sh", "-c", "sleep 0.15; printf after-close"},
            owner = {user_id = uid, slug = slug}})
        local closing_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            events[#events + 1] = event
        end)
        closing_conn.handle({type = "process_log_subscribe", id = closing_job.id, subscription_id = "closing"})
        closing_conn.close()
        closed_count = #events
        assert(wait_bg(uid, slug, closing_job.id).status == "completed")
        fan.sleep(0.1)
        assert(#events == closed_count, "closed connection received subsequent output")

        local slow_job = start_bg({command = {"/bin/sh", "-c", "sleep 0.08; printf slow; sleep 5"},
            timeout_ms = 160, owner = {user_id = uid, slug = slug}})
        local slow_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            if not event.reset then fan.sleep(0.35) end
        end)
        slow_conn.handle({type = "process_log_subscribe", id = slow_job.id, subscription_id = "slow", full = true})
        fan.sleep(0.25)
        assert(background.get(uid, slug, slow_job.id).timed_out,
            "slow log clients must not delay process timeout enforcement")
        slow_conn.close()
        fan.sleep(0.3)

        local kill_target = start_bg({
            command = {"sleep", "5"}, timeout = 3, process_group = true,
            owner = { user_id = uid, slug = slug },
        })
        local killed = assert(background.kill(uid, slug, kill_target.id))
        assert(killed.status == "killed" and killed.killed,
            "background kill did not mark killed state")
        assert(background.get(uid, slug, kill_target.id).status == "killed",
            "killed job snapshot was not retained")

        -- A background bash call returns a JSON string immediately. Its timeout
        -- is caller-controlled, independent of global or turn tool timeouts,
        -- and the turn's stopped callback must not cancel the detached job.
        local bash_ctx = {
            err = function(msg) return json.encode({ error = msg }) end,
            encode_and_maybe_spill = function(payload) return json.encode(payload) end,
            user_role_is_root = function() return true end,
            user_is_root_unrestricted = function() return true end,
            get_bash_command_allowlist = function() return { "sleep" } end,
            bash_command_allowed = function() return true end,
            get_bash_path = function() return nil end,
            workspace_base = function() return "/tmp" end,
            base = "/tmp",
            slug = slug,
            inline_limit = 65536,
            tool_timeout = 0.05,
            opts = {
                user_id = uid, thread_id = "bash-thread", session_id = "bash-session",
                tool_call_id = "bash-tool-call", is_stopped = function() return true end,
            },
        }
        local bash_started_at = fan.gettime()
        local bash_response = decode_tool(agent_tools_bash.bash(bash_ctx, {
            command = "sleep 0.8; printf bash-detached-ok",
            background = true,
            timeout_ms = 1500,
        }))
        assert(fan.gettime() - bash_started_at < 0.6,
            "background bash branch blocked waiting for the command")
        assert(bash_response.ok == true and bash_response.background == true,
            "background bash did not return success JSON")
        assert(bash_response.next_step:find("Do not wait or repeatedly poll", 1, true)
            and bash_response.next_step:find("View process", 1, true)
            and bash_response.next_step:find("end the turn", 1, true),
            "agent background result must explain non-blocking automatic completion delivery")
        assert(bash_response.process and bash_response.process.status == "running",
            "background bash response missing running process snapshot")
        assert(bash_response.process.command == "sleep 0.8; printf bash-detached-ok",
            "background Bash preview should show the original command, not the cwd wrapper")
        remember(uid, slug, bash_response.process)
        assert(bash_response.timeout_ms == 1500 and bash_response.timeout_enabled == true
            and bash_response.process.timeout_ms == 1500 and bash_response.process.timeout_enabled == true
            and bash_response.deadline_at == bash_response.process.deadline_at,
            "tool result must report the actual caller-specified timeout and deadline")
        local metadata = background.get(uid, slug, bash_response.process.id, false)
        assert(metadata.stdout == nil and metadata.stderr == nil,
            "metadata-only get must not assemble captured output")
        local get_started_at = fan.gettime()
        local bash_done = decode_tool(agent_tools_bash.process(bash_ctx, {
            action = "get", id = bash_response.process.id, wait_seconds = 30,
        }))
        assert(fan.gettime() - get_started_at < 3 and bash_done.log_complete,
            "process get must return early when a real process exits")
        assert(bash_done and bash_done.status == "completed",
            "background bash inherited turn timeout or turn-stop cancellation")
        os.remove(bash_ctx.base .. "/" .. bash_done.stdout_path)
        if bash_done.stderr_path then os.remove(bash_ctx.base .. "/" .. bash_done.stderr_path) end
        require("lfs").rmdir(bash_ctx.base .. "/" .. bash_done.stdout_path:match("^(.*)/[^/]+$"))
        get_started_at = fan.gettime()
        local already_done = decode_tool(agent_tools_bash.process(bash_ctx, {
            action = "get", id = bash_response.process.id, wait_seconds = 30,
        }))
        assert(fan.gettime() - get_started_at < 1 and already_done.log_complete,
            "already finished process must not consume its requested wait")
        os.remove(bash_ctx.base .. "/" .. already_done.stdout_path)
        if already_done.stderr_path then os.remove(bash_ctx.base .. "/" .. already_done.stderr_path) end
        require("lfs").rmdir(bash_ctx.base .. "/" .. already_done.stdout_path:match("^(.*)/[^/]+$"))
        assert(background.get(uid, slug, bash_response.process.id).stdout == "bash-detached-ok",
            "background bash output was not captured")

        -- Omission and explicit zero disable timeout, even when the turn is stopped.
        for _, call_args in ipairs({
            {command = "sleep 0.25; printf unlimited-ok", background = true},
            {command = "sleep 0.25; printf unlimited-ok", background = true, timeout_ms = 0},
        }) do
            local origin = bash_ctx.opts.tool_call_id
            bash_ctx.opts.tool_call_id = nil
            local unlimited_response = decode_tool(agent_tools_bash.bash(bash_ctx, call_args))
            bash_ctx.opts.tool_call_id = origin
            assert(unlimited_response.next_step:find("no automatic completion notification", 1, true),
                "direct background calls must not promise an agent completion notification")
            assert(unlimited_response.ok and unlimited_response.timeout_ms == 0
                and unlimited_response.timeout_enabled == false and unlimited_response.deadline_at == nil,
                "tool result must explicitly report no timeout")
            remember(uid, slug, unlimited_response.process)
            assert(unlimited_response.process.timeout_ms == 0 and not unlimited_response.process.timeout_enabled,
                "process snapshot must explicitly report no timeout")
            local unlimited_done = wait_bg(uid, slug, unlimited_response.process.id)
            assert(unlimited_done.status == "completed" and not unlimited_done.timed_out,
                "unlimited Bash inherited a turn timeout")
        end
        local long_response = decode_tool(agent_tools_bash.bash(bash_ctx, {
            command = "sleep 5", background = true, timeout_ms = 172800000,
        }))
        assert(long_response.ok and long_response.timeout_ms == 172800000 and long_response.timeout_enabled,
            "Bash must accept timeouts above the former 24-hour configuration ceiling")
        remember(uid, slug, long_response.process)
        local deadline_started_at = fan.gettime()
        local running_get = decode_tool(agent_tools_bash.process(bash_ctx, {
            action = "get", id = long_response.process.id, wait_seconds = 0.15,
        }))
        local deadline_elapsed = fan.gettime() - deadline_started_at
        assert(deadline_elapsed >= 0.1 and deadline_elapsed < 1 and not running_get.log_complete,
            "real process get must return a running snapshot at the wait deadline")
        os.remove(bash_ctx.base .. "/" .. running_get.stdout_path)
        if running_get.stderr_path then os.remove(bash_ctx.base .. "/" .. running_get.stderr_path) end
        require("lfs").rmdir(bash_ctx.base .. "/" .. running_get.stdout_path:match("^(.*)/[^/]+$"))
        assert(background.kill(uid, slug, long_response.process.id))

        local exact_response = decode_tool(agent_tools_bash.bash(bash_ctx, {
            command = "sleep 5", background = true, timeout_ms = 1001,
        }))
        assert(exact_response.ok and exact_response.timeout_ms == 1001
            and exact_response.process.timeout_ms == 1001, "timeout milliseconds must round-trip exactly")
        remember(uid, slug, exact_response.process)
        assert(background.kill(uid, slug, exact_response.process.id))

        local exact_get = decode_tool(agent_tools_bash.process(bash_ctx, {
            action = "get", id = exact_response.process.id, wait_seconds = 0,
        }))
        assert(type(exact_get.current_system_time) == "number",
            "process get must return the current system Unix time")
        assert(exact_get.timeout_ms == 1001 and exact_get.timeout_enabled and exact_get.deadline_at,
            "process get tool must preserve timeout metadata after completion")
        assert(exact_get.stdout == nil and exact_get.stderr == nil and exact_get.stdout_path
            and exact_get.stderr_path == nil and exact_get.stderr_bytes == nil and exact_get.stderr_note == "no stderr",
            "process get must omit empty stderr paths but explicitly report no stderr")
        local function read_export(result, stream)
            local file = assert(io.open(bash_ctx.base .. "/" .. result[stream .. "_path"], "rb"))
            local data = file:read("*a"); file:close()
            assert(#data == result[stream .. "_bytes"], "export byte count mismatch")
            return data
        end
        local function remove_export(result)
            os.remove(bash_ctx.base .. "/" .. result.stdout_path)
            if result.stderr_path then os.remove(bash_ctx.base .. "/" .. result.stderr_path) end
            require("lfs").rmdir(bash_ctx.base .. "/" .. result.stdout_path:match("^(.*)/[^/]+$"))
        end
        assert(read_export(exact_get, "stdout") == "")
        local empty_stderr_path = bash_ctx.base .. "/" .. exact_get.stdout_path:gsub("stdout%.log$", "stderr.log")
        assert(not require("lfs").attributes(empty_stderr_path), "empty stderr must not create an export file")
        remove_export(exact_get)
        local exact_list = decode_tool(agent_tools_bash.process(bash_ctx, {action = "list"}))
        assert(exact_list.limit == 5 and #exact_list.processes <= 5,
            "process list tool must default to the five most recent jobs")
        local listed_exact
        for _, item in ipairs(exact_list.processes) do
            if item.id == exact_response.process.id then listed_exact = item end
        end
        assert(listed_exact and listed_exact.timeout_ms == 1001 and listed_exact.timeout_enabled,
            "process list tool must expose timeout metadata")
        local one_list = decode_tool(agent_tools_bash.process(bash_ctx, {action = "list", limit = 1}))
        assert(one_list.limit == 1 and #one_list.processes == 1
            and one_list.processes[1].id == exact_response.process.id,
            "process list limit=1 must return the most recently started job")
        local running_priority = assert(background.start({
            command = {"sleep", "5"}, timeout = 3, process_group = true,
            owner = {user_id = uid, slug = slug},
        }))
        local priority_list = decode_tool(agent_tools_bash.process(bash_ctx, {action = "list", limit = 1}))
        assert(priority_list.processes[1] and priority_list.processes[1].id == running_priority.id
            and priority_list.processes[1].status == "running",
            "process list must prioritize a running job over newer completed jobs")
        assert(background.kill(uid, slug, running_priority.id),
            "running-priority fixture cleanup failed")
        local invalid_list = agent_tools_bash.process(bash_ctx,
            {action = "list", limit = 0})
        assert(type(invalid_list) == "string" and invalid_list:find("limit", 1, true),
            "process list must reject an out-of-range limit")

        local short_response = decode_tool(agent_tools_bash.bash(bash_ctx, {
            command = "sleep 3", background = true, timeout_ms = 20,
        }))
        assert(short_response.ok and short_response.timeout_ms == 20 and short_response.timeout_enabled,
            "explicit short timeout must not be clamped to the synchronous minimum")
        remember(uid, slug, short_response.process)
        local short_done = wait_bg(uid, slug, short_response.process.id)
        assert(short_done.status == "timed_out" and short_done.timed_out and short_done.timeout_ms == 20,
            "explicit background timeout must terminate and remain visible in get results")
        -- Delay only the monitor's first wakeup so natural exit wins the race.
        -- Completion before the deadline stays successful; after it is timed out.
        for _, case in ipairs({{timeout_ms = 20, expected = "timed_out"},
                {timeout_ms = 1000, expected = "completed"}}) do
            local real_sleep = fan.sleep
            local boundary_job
            local race_ok, race_err = xpcall(function()
                fan.sleep = function()
                    fan.sleep = real_sleep
                    real_sleep(0.2)
                end
                boundary_job = start_bg({
                    command = {"sleep", "0.06"}, timeout_ms = case.timeout_ms,
                    owner = {user_id = uid, slug = slug},
                })
            end, debug.traceback)
            fan.sleep = real_sleep
            assert(race_ok, race_err)
            local boundary_done = wait_bg(uid, slug, boundary_job.id)
            assert(boundary_done.status == case.expected,
                "delayed monitor misclassified natural completion: " .. boundary_done.status)
            assert(boundary_done.exit_code == 0 and not boundary_done.killed,
                "race fixture must exit naturally, without monitor termination")
        end
        for _, invalid_ms in ipairs({-1, 0.5, math.huge, -math.huge, 0/0, "500", false}) do
            local invalid_response = decode_tool(agent_tools_bash.bash(bash_ctx, {
                command = "sleep 5", background = true, timeout_ms = invalid_ms,
            }))
            assert(type(invalid_response.error) == "string", "invalid background timeout must be rejected")
        end

        -- Background permission checks must remain identical to synchronous Bash.
        local denied_ctx = {
            err = function(msg) return json.encode({ error = msg }) end,
            user_role_is_root = function() return false end,
            user_is_root_unrestricted = function() return false end,
            opts = { user_id = uid },
            slug = slug,
        }
        local denied = decode_tool(agent_tools_bash.bash(denied_ctx,
            { command = "sleep 1", background = true }))
        assert(type(denied.error) == "string" and denied.error:match("root role"),
            "background bash bypassed root-role permission check")
        local restricted_ctx = {
            err = bash_ctx.err,
            user_role_is_root = function() return true end,
            user_is_root_unrestricted = function() return false end,
            get_bash_command_allowlist = function() return { "echo" } end,
            bash_command_allowed = function() return false, "command denied by test" end,
            opts = bash_ctx.opts,
            slug = slug,
        }
        local restricted = decode_tool(agent_tools_bash.bash(restricted_ctx,
            { command = "sleep 1", background = true }))
        assert(type(restricted.error) == "string" and restricted.error:match("denied"),
            "background bash bypassed command allowlist")

        local grouped_bg = start_bg({
            command = {"/bin/sh", "-c", "sleep 100 & echo $!; wait"}, timeout = 0.2,
            capture_limit = 128, owner = {user_id = uid, slug = slug},
        })
        local grouped_result = wait_bg(uid, slug, grouped_bg.id)
        local grouped_child = tonumber(grouped_result.stdout:match("(%d+)"))
        assert(grouped_result.timed_out and grouped_child, "background process-group fixture failed")
        assert(fan.kill(grouped_child, 0) ~= true, "background timeout left a child process alive")

        -- Enforce configurable limits with only one concurrent fixture.
        test_limits.max_slug_active = 1
        local capped = start_bg({command = {"sleep", "5"}, timeout = 3,
            owner = {user_id = uid, slug = slug}})
        local refused, cap_err = background.start({command = {"sleep", "5"}, timeout = 3,
            owner = {user_id = uid, slug = slug}})
        assert(not refused and cap_err:match("limit"), "configured slug concurrency limit was ignored")
        assert(background.kill(uid, slug, capped.id))
        test_limits.max_slug_active = 8
        test_limits.capture_limit_bytes = 4
        local limited = start_bg({command = {"/bin/sh", "-c", "printf 1234567890"}, timeout = 2,
            capture_limit = 100, owner = {user_id = uid, slug = slug}})
        local limited_events = json.array()
        local limited_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            limited_events[#limited_events + 1] = event
        end)
        limited_conn.handle({type = "process_log_subscribe", id = limited.id, subscription_id = "limited"})
        assert(wait_bg(uid, slug, limited.id).status == "completed")
        fan.sleep(0.1)
        local limited_output = ""
        for _, event in ipairs(limited_events) do
            assert(event.stdout_offset == #limited_output, "truncated log offset mismatch")
            limited_output = limited_output .. base64.decode(event.stdout_b64)
        end
        local limited_final = limited_events[#limited_events].process
        assert(limited_output == "1234" and limited_final.truncated and limited_final.status == "completed",
            "log stream must respect capture bounds and report truncation in its final frame")
        limited_conn.close()
        local captured = assert(background.get(uid, slug, limited.id))
        assert(captured.stdout == "1234" and captured.truncated, "configured output limit was ignored")
        local full_events = json.array()
        local full_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            full_events[#full_events + 1] = event
        end)
        full_conn.handle({type = "process_log_subscribe", id = limited.id, subscription_id = "full-limited", full = true})
        assert(#full_events == 1 and full_events[1].full and full_events[1].complete
            and base64.decode(full_events[1].stdout_b64) == "1234567890"
            and full_events[1].process.full_log_available,
            "full logs must survive bounded preview truncation")
        full_conn.close()

        -- Default options must capture stderr rather than inheriting the host stream.
        local default_stderr = start_bg({command = {"/bin/sh", "-c", "printf default-error >&2"},
            owner = {user_id = uid, slug = slug}})
        assert(wait_bg(uid, slug, default_stderr.id).status == "completed")
        local default_events = json.array()
        local default_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            default_events[#default_events + 1] = event
        end)
        default_conn.handle({type = "process_log_subscribe", id = default_stderr.id,
            subscription_id = "default-stderr", full = true})
        assert(#default_events == 1 and default_events[1].complete
            and base64.decode(default_events[1].stdout_b64) == ""
            and base64.decode(default_events[1].stderr_b64) == "default-error",
            "default background options lost stderr from full logs")
        default_conn.close()

        -- Foreground Bash must preserve stdout and stderr as separate result fields.
        bash_ctx.opts.is_stopped = function() return false end
        local split_response = decode_tool(agent_tools_bash.bash(bash_ctx, {
            command = "printf foreground-out; printf foreground-err >&2",
        }))
        assert(split_response.stdout == "foreground-out" and split_response.stderr == "foreground-err"
            and split_response.exit_code == 0,
            "foreground Bash result must preserve stdout and stderr separately")

        -- A completed process may need many replay frames. Only complete=true
        -- means the terminal frame, not process.status alone.
        local large = start_bg({command = {"/bin/sh", "-c",
            "i=0; while [ $i -lt 9000 ]; do printf '0123456789'; i=$((i+1)); done; printf '\\000中文' >&2"},
            capture_stderr = true, owner = {user_id = uid, slug = slug}})
        assert(wait_bg(uid, slug, large.id).status == "completed")
        local function replay_large(token)
            local output, errors, count, complete = "", "", 0, false
            local conn = stream.connection({id = uid, role = "root"}, slug, function(event)
                assert(event.type == "process_log" and event.full, "full replay unexpectedly failed")
                assert(event.stdout_offset == #output and event.stderr_offset == #errors, "full replay offsets differ")
                local out, err = base64.decode(event.stdout_b64), base64.decode(event.stderr_b64)
                assert(#out <= 32768 and #err <= 32768, "full frame exceeded chunk limit")
                output, errors, count = output .. out, errors .. err, count + 1
                complete = event.complete
                if not complete then assert(#output < 90000, "terminal frame failed to mark completion") end
            end)
            conn.handle({type = "process_log_subscribe", id = large.id, subscription_id = token, full = true})
            local deadline = fan.gettime() + 3
            while not complete and fan.gettime() < deadline do fan.sleep(0.02) end
            conn.close()
            assert(complete and count >= 3 and output == string.rep("0123456789", 9000)
                and errors == "\0中文", "full multi-frame binary replay was incomplete")
        end
        replay_large("large-full")
        replay_large("large-reconnect")
        local exported = decode_tool(agent_tools_bash.process(bash_ctx, {action = "get", id = large.id, wait_seconds = 0}))
        assert(exported.stdout == nil and exported.stderr == nil and exported.log_snapshot and exported.log_complete,
            "get must return complete snapshot paths without inline logs")
        assert(exported.stdout_bytes == 90000 and read_export(exported, "stdout") == string.rep("0123456789", 9000)
            and read_export(exported, "stderr") == "\0中文", "export lost full raw output beyond preview limits")
        assert(exported.stdout_path:match("^tmp/process_") and not exported.stdout_path:find("%.%."))
        local denied_export = background.export_logs(uid + 1, slug, large.id, bash_ctx.base)
        assert(not denied_export and not background.export_logs(uid, slug .. "-other", large.id, bash_ctx.base),
            "export must enforce owner and slug before creating files")
        local saved_open = io.open
        local failed_export, export_error
        local export_ok, export_trace = xpcall(function()
            io.open = function(path, mode)
                if mode == "wb" then return nil, "injected export failure" end
                return saved_open(path, mode)
            end
            failed_export, export_error = background.export_logs(uid, slug, large.id, bash_ctx.base)
        end, debug.traceback)
        io.open = saved_open
        assert(export_ok, export_trace)
        assert(not failed_export and export_error == "log_export_failed", "export failure must be explicit")
        remove_export(exported)

        local growing = start_bg({command = {"/bin/sh", "-c", "printf first; sleep 0.3; printf second"},
            owner = {user_id = uid, slug = slug}})
        fan.sleep(0.08)
        local first_snapshot = assert(background.export_logs(uid, slug, growing.id, bash_ctx.base))
        assert(not first_snapshot.log_complete and read_export(first_snapshot, "stdout") == "first")
        assert(wait_bg(uid, slug, growing.id).status == "completed")
        local last_snapshot = assert(background.export_logs(uid, slug, growing.id, bash_ctx.base))
        assert(last_snapshot.log_complete and last_snapshot.stdout_path ~= first_snapshot.stdout_path
            and read_export(first_snapshot, "stdout") == "first" and read_export(last_snapshot, "stdout") == "firstsecond",
            "get must create immutable snapshots and allow refreshing running output")
        local file_tools = require("agent_tools_files")
        local via_read_file = file_tools.read_file(bash_ctx, {
            path = last_snapshot.stdout_path, from_line = 1, to_line = 1,
        })
        assert(type(via_read_file) == "string" and via_read_file:find("firstsecond", 1, true)
            and not via_read_file:find('"error"', 1, true),
            "exported relative paths must be readable by the same-scope read_file tool")
        remove_export(first_snapshot)
        remove_export(last_snapshot)
        local forbidden_events = json.array()
        local forbidden_conn = stream.connection({id = uid + 1, role = "root"}, slug, function(event)
            forbidden_events[#forbidden_events + 1] = event
        end)
        forbidden_conn.handle({type = "process_log_subscribe", id = large.id, subscription_id = "wrong-full-owner", full = true})
        assert(#forbidden_events == 1 and forbidden_events[1].error == "not_found", "full replay leaked across owners")
        forbidden_conn.close()

        -- Anonymous files are private runtime artifacts. Inject file failures
        -- without changing the production API or writing fixture source files.
        local real_tmpfile = io.tmpfile
        local files, close_count = {}, 0
        local fixture
        local injection_ok, injection_err = xpcall(function()
            io.tmpfile = function()
                local file = assert(real_tmpfile())
                local proxy = {
                    seek = function(_, ...) return file:seek(...) end,
                    write = function(_, ...) return file:write(...) end,
                    flush = function() return file:flush() end,
                    read = function(_, ...) return file:read(...) end,
                    close = function() close_count = close_count + 1; return file:close() end,
                }
                files[#files + 1] = proxy
                return proxy
            end
            fixture = start_bg({command = {"/bin/sh", "-c", "printf raw-file"}, owner = {user_id = uid, slug = slug}})
        end, debug.traceback)
        io.tmpfile = real_tmpfile
        assert(injection_ok, injection_err)
        assert(wait_bg(uid, slug, fixture.id).status == "completed")
        files[1].read = function() error("injected read failure") end
        local failed_events = json.array()
        local failed_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            failed_events[#failed_events + 1] = event
        end)
        failed_conn.handle({type = "process_log_subscribe", id = fixture.id, subscription_id = "read-error", full = true})
        assert(#failed_events == 1 and failed_events[1].error == "full_log_unavailable",
            "raw IO failure must not silently end the stream")
        failed_conn.close()
        assert(not background.get(uid, slug, fixture.id).full_log_available)
        local previous_age = test_limits.retain_seconds
        test_limits.retain_seconds = 0
        background.list(uid, slug, true)
        test_limits.retain_seconds = previous_age
        assert(close_count == 2, "prune must close both raw files")

        local unavailable
        local create_ok, create_err = xpcall(function()
            io.tmpfile = function() return nil, "injected disk failure" end
            unavailable = start_bg({command = {"/bin/sh", "-c", "printf preview-only"}, owner = {user_id = uid, slug = slug}})
        end, debug.traceback)
        io.tmpfile = real_tmpfile
        assert(create_ok, create_err)
        assert(wait_bg(uid, slug, unavailable.id).status == "completed")
        assert(not background.get(uid, slug, unavailable.id).full_log_available,
            "disk failure must leave the bounded preview usable")
        local unavailable_export, unavailable_error = background.export_logs(uid, slug, unavailable.id, bash_ctx.base)
        assert(not unavailable_export and unavailable_error == "full_log_unavailable",
            "process get must never substitute a preview for unavailable full logs")
        local unavailable_event
        local unavailable_conn = stream.connection({id = uid, role = "root"}, slug, function(event) unavailable_event = event end)
        unavailable_conn.handle({type = "process_log_subscribe", id = unavailable.id, subscription_id = "disk-error", full = true})
        assert(unavailable_event.error == "full_log_unavailable")
        unavailable_conn.close()
        for _, failure in ipairs({"write", "flush"}) do
            local writing_job
            local write_ok, write_err = xpcall(function()
                io.tmpfile = function()
                    local file = assert(real_tmpfile())
                    return {
                        seek = function(_, ...) return file:seek(...) end,
                        write = function(_, ...)
                            if failure == "write" then error("injected write failure") end
                            return file:write(...)
                        end,
                        flush = function() return nil, "injected flush failure" end,
                        close = function() return file:close() end,
                    }
                end
                writing_job = start_bg({command = {"/bin/sh", "-c", "printf write-failed"}, owner = {user_id = uid, slug = slug}})
            end, debug.traceback)
            io.tmpfile = real_tmpfile
            assert(write_ok, write_err)
            assert(wait_bg(uid, slug, writing_job.id).status == "completed")
            assert(not background.get(uid, slug, writing_job.id).full_log_available,
                "write/flush failures must mark raw capture unavailable")
        end

        local expired_events = json.array()
        local expiring = start_bg({command = {"/bin/sh", "-c", "i=0; while [ $i -lt 9000 ]; do printf 1234567890; i=$((i+1)); done"},
            owner = {user_id = uid, slug = slug}})
        assert(wait_bg(uid, slug, expiring.id).status == "completed")
        local expiring_conn = stream.connection({id = uid, role = "root"}, slug, function(event)
            expired_events[#expired_events + 1] = event
        end)
        expiring_conn.handle({type = "process_log_subscribe", id = expiring.id, subscription_id = "expire-replay", full = true})
        assert(not expired_events[1].complete)
        test_limits.retain_seconds = 0
        background.list(uid, slug, true)
        test_limits.retain_seconds = previous_age
        -- Event delivery may run after a timer with the same 100ms deadline.
        local expiry_deadline = fan.gettime() + 1
        while #expired_events < 2 and fan.gettime() < expiry_deadline do fan.sleep(0.02) end
        assert(#expired_events == 2 and expired_events[2].error == "not_found",
            "expiry during raw replay must signal an error and stop reading closed files")
        expiring_conn.close()
        test_limits.capture_limit_bytes = 65536
        -- Legacy persisted timeout settings must never impose a deadline.
        test_limits.default_timeout_ms, test_limits.max_timeout_ms = 120, 150
        local unlimited = start_bg({command = {"sleep", "5"}, owner = {user_id = uid, slug = slug}})
        fan.sleep(0.25)
        local unlimited_result = assert(background.get(uid, slug, unlimited.id))
        assert(unlimited_result.status == "running" and unlimited_result.timeout_ms == 0
            and unlimited_result.timeout_enabled == false and unlimited_result.deadline_at == nil,
            "omitted timeout must remain unlimited despite legacy settings")
        assert(background.kill(uid, slug, unlimited.id))
        local long_timed = start_bg({command = {"sleep", "5"}, timeout = 172800,
            owner = {user_id = uid, slug = slug}})
        assert(long_timed.timeout_ms == 172800000 and long_timed.timeout_enabled
            and long_timed.deadline_at - long_timed.started_at == 172800,
            "caller timeout must not be clamped to former global limits")
        assert(background.kill(uid, slug, long_timed.id))
        test_limits.default_timeout_ms, test_limits.max_timeout_ms = nil, nil

        -- The short retention override proves finished snapshots are pruned on
        -- access; restore the real policy after cleanup below.
        local retained_id = start_bg({
            command = {"/bin/sh", "-c", "printf retained-then-pruned"},
            timeout = 2, process_group = true,
            owner = { user_id = uid, slug = slug },
        })
        local retained = wait_bg(uid, slug, retained_id.id, 3)
        assert(retained and retained.status == "completed", "prune fixture did not finish")
        test_limits.retain_seconds = 0
        background.list(uid, slug, true)
        assert(background.get(uid, slug, retained_id.id) == nil,
            "expired completed snapshot was not removed")

        assert(#background.list(uid, slug, false) == 0,
            "default list must exclude completed snapshots")
    end

    local bg_ok, bg_err = xpcall(run_background_regressions, debug.traceback)
    -- Always stop tasks created by this suite, expire their snapshots, and
    -- clear the injected notifier, including when a regression assertion fails.
    for _, item in ipairs(bg_jobs) do
        pcall(background.kill, item.user_id, item.slug, item.id)
    end
    fan.sleep(0.1)
    test_limits.retain_seconds = 0
    test_limits.max_finished = 0
    local cleanup_owners = {
        { user_id = 910001, slug = "test-background-process" },
        { user_id = 910002, slug = "test-background-process" },
        { user_id = 910001, slug = "test-background-process-other" },
    }
    for _, owner in ipairs(cleanup_owners) do
        pcall(background.list, owner.user_id, owner.slug, true)
    end
    background.set_notifier(bg_previous_notifier)
    background_config.get = bg_policy_get
    if not bg_ok then error(bg_err) end

    print("PASS background process lifecycle, isolation, notifier, Bash detach, permissions, config")
    print("PASS process manager stdin, truncation, timeout, cancellation, kill, registry")
    return true
end
