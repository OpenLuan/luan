-- Isolated scheduler regression: execute the real tick with fake dependencies.
return function()
    local root = WORKDIR and WORKDIR:gsub("/*$", "/")
    if not root then
        local source = debug.getinfo(1, "S").source:gsub("^@", "")
        local repo = source:match("^(.*)/luan/tests/[^/]+$")
        root = repo and repo .. "/runtime/" or "../runtime/"
    end
    local file = assert(io.open(root .. "service/cron.lua", "r"))
    local source = file:read("*a")
    file:close()
    local body = assert(source:match("local function tick%(%)\n(.-)\nend\n\nfunction onStart"), "tick source not found")
    local checks, lookups, executed, writes = 0, {}, 0, 0
    local jobs, active = {}, {}
    local env = setmetatable({
        os = {time = function() return 1000 end},
        jobs_cache = jobs,
        running_jobs = active,
        get_user_tz_offset = function(uid)
            lookups[uid] = (lookups[uid] or 0) + 1
            return uid == 1 and 0 or 3600
        end,
        reserve_run = function(_, _, job)
            if job.reject then return false, "execution limit reached" end
            return true
        end,
        execute_job = function() executed = executed + 1 end,
        calc_next_run = function(_, now, offset) return now + 60 + offset end,
        write_jobs = function() writes = writes + 1 end,
    }, {__index = _G})
    local chunk = assert(load("return function()\n" .. body .. "\nend", "@cron-tick-isolated", "t", env))
    local tick = chunk()
    local function check(name, condition)
        assert(condition, "FAIL " .. name)
        checks = checks + 1
        print("PASS " .. name)
    end
    local function job(id, extra)
        local value = {id = id, enabled = true, schedule = "* * * * *", next_run = 1000}
        for key, item in pairs(extra or {}) do value[key] = item end
        return value
    end
    jobs["1:empty"] = {}
    jobs["1:disabled"] = {job("disabled", {enabled = false})}
    jobs["1:future"] = {job("future", {next_run = 2000})}
    jobs["1:running"] = {job("running")}
    active["1:running:running"] = true
    jobs["1:rejected"] = {job("rejected", {reject = true})}
    jobs["1:no-schedule"] = {job("missing", {schedule = ""})}
    tick()
    check("idle, disabled, future, running and rejected jobs do not query timezone", next(lookups) == nil)
    check("skipped jobs do not execute or rewrite schedules", executed == 0 and writes == 0)
    jobs["1:alpha"] = {job("a"), job("b")}
    jobs["1:beta"] = {job("c")}
    jobs["2:gamma"] = {job("d")}
    tick()
    check("same user shares one lookup across jobs and slugs, including UTC zero", lookups[1] == 1)
    check("different users have independent lookups", lookups[2] == 1)
    check("all successfully reserved jobs still execute", executed == 4)
    check("UTC schedules retain expected next run", jobs["1:alpha"][1].next_run == 1060 and jobs["1:beta"][1].next_run == 1060)
    check("other user offset is used independently", jobs["2:gamma"][1].next_run == 4660)
    check("modified sites are persisted once each", writes == 3)
    tick()
    check("next idle tick makes no additional timezone lookups", lookups[1] == 1 and lookups[2] == 1)
    jobs["1:alpha"][1].next_run = 1000
    tick()
    check("later due tick resolves user timezone again", lookups[1] == 2 and lookups[2] == 1)
    -- Execute the real agent-job selection path without network, timers or persistence.
    local execute_body = assert(source:match("function execute_job%(user_id, slug, job%)\n(.-)\nend\n\nlocal function tick"))
    local selected, logged, agent_calls
    local execute_env = setmetatable({
        os = {time = function() return 1000 end},
        read_config = function() return {ai_providers = {selected}} end,
        get_user_config = function() return {} end,
        running_jobs = {}, stopped_cron_jobs = {}, MAX_ITERATIONS = 50,
        coroutine = {wrap = function() return function() end end},
        run_agent_job = function(_, _, _, config)
            agent_calls = agent_calls + 1
            check("selected provider reaches unified agent config", config.provider.name == selected.name
                and config.provider.type == selected.type and config.provider._scope == "global"
                and config.provider.copilot_token == selected.copilot_token
                and config.provider.oauth_token == selected.oauth_token)
            return "mock agent result"
        end,
        append_log = function(_, _, entry) logged = entry end,
        utf8_truncate = function(value) return value end,
        require = function() return {get = function() return nil end} end,
        print = function() end,
    }, {__index = _G})
    local execute = assert(load("return function(user_id, slug, job)\n" .. execute_body .. "\nend", "@cron-agent-isolated", "t", execute_env))()
    local function run(provider)
        selected, logged, agent_calls = provider, nil, 0
        local result, err = execute(1, "mock-site", {id = "mock", type = "agent", prompt = "synthetic"})
        return result, err
    end
    local result, err = run({name = "copilot", type = "github-copilot", copilot_token = "fake-token"})
    check("Copilot token works without api_key or explicit base_url", result == "mock agent result" and err == nil and agent_calls == 1 and logged.status == "ok")
    result, err = run({name = "copilot", type = "github-copilot", oauth_token = "fake-oauth"})
    check("Copilot OAuth refresh credential is accepted", result == "mock agent result" and err == nil and agent_calls == 1)
    result, err = run({name = "copilot", type = "github-copilot"})
    check("unsigned Copilot reports sign-in guidance without running agent", result == nil and err == "GitHub Copilot not configured: sign in in Settings" and agent_calls == 0)
    result, err = run({name = "openai", type = "openai", base_url = "https://mock.invalid"})
    check("ordinary provider still requires api_key", err == "AI not configured" and agent_calls == 0)
    result, err = run({name = "openai", type = "openai", api_key = "fake-key"})
    check("ordinary provider still requires base_url", err == "AI base URL not configured" and agent_calls == 0)
    local turn_file = assert(io.open(root .. "agent_slug_turn.lua", "r"))
    local turn_source = turn_file:read("*a"); turn_file:close()
    local via_body = assert(turn_source:match("function M.via_chat%(user_id, slug, prompt, config, task, opts%)\n(.-)\nend\n\n%-%- Historical"))
    local hidden, fail_visibility, core_calls = true, false, 0
    local events = {}
    local ch = {
        ensure_thread = function(_, tid) return tid end,
        make_thread_visible = function()
            if fail_visibility then return false, "visibility failed" end
            hidden = false; return true
        end,
        load_for_ai = function() return {} end,
        last_id = function() return 1 end,
    }
    local sessions = {}
    local mock = {
        _chat_session = sessions,
        _get_slug_chat_db = function() return ch end,
        _message_event_after_persist = function(_, msg) return {type = "message", role = msg.role} end,
        _clear_chat_session = function(uid, slug, tid) sessions[uid .. ":" .. slug .. ":" .. tid] = nil end,
        core_turn = function(args)
            core_calls = core_calls + 1
            return {messages = args.messages, last_content = "mock turn"}
        end,
    }
    local via_env = setmetatable({M = mock, default_thread_id = function() return "main" end,
        max_running = function() return 3 end,
        agent_tools = {workspace_base = function() return "mock" end},
        ctxpool = {safe = function() return nil end},
        require = function() return {} end,
        json = require "fan.json",
    }, {__index = _G})
    local via = assert(load("return function(user_id, slug, prompt, config, task, opts)\n" .. via_body .. "\nend", "@cron-via-isolated", "t", via_env))()
    local function turn(reopen, tid)
        events = {}
        return via(1, "mock-site", "synthetic", {}, nil, {thread_id = tid or "cron_mock",
            reopen_thread = reopen, send_event = function(event) events[#events + 1] = event end})
    end
    result, err = turn(true)
    check("new Cron turn restores closed tab before execution", result == "mock turn" and err == nil and not hidden)
    check("new Cron connected event marks visibility before message", events[1].type == "connected" and events[1].thread_visible == true and events[2].type == "message")
    hidden = true
    result, err = turn(false)
    check("ordinary background turn preserves closed state", hidden and events[1].thread_visible == nil)
    hidden, fail_visibility = true, true
    local previous_calls = core_calls
    result, err = turn(true)
    check("visibility failure stops before AI and messages", result == nil and err == "visibility failed" and core_calls == previous_calls and #events == 0)
    fail_visibility = false
    result, err = turn(true, "main")
    check("main turn does not alter fork visibility", hidden and result == "mock turn")
    check("Cron dispatch explicitly requests reopening", source:find("reopen_thread = true", 1, true) ~= nil)
    local buffered
    mock._is_replayable_event = function(event) return event.type == "connected" end
    mock._broadcast_event = function() end
    local original_core = mock.core_turn
    mock.core_turn = function(args) buffered = args.session.event_buffer; return original_core(args) end
    via(1, "mock-site", "synthetic", {}, nil, {thread_id = "cron_mock", reopen_thread = true})
    check("Cron visibility marker is not buffered for replay", #buffered == 0)
    via(1, "mock-site", "synthetic", {}, nil, {thread_id = "cron_mock"})
    check("ordinary connected event remains replayable", #buffered == 1)
    print("cron timezone, agent and visibility checks=" .. checks)
    return true
end
