local json = require "fan.json"

local units = {
    health = "test_health.lua",
    auth = "test_auth.lua",
    api = "test_api.lua",
    site_static = "test_site_static.lua",
    site_static_http = "test_site_static_http.lua",
    user_config = "test_user_config.lua",
    file_scan_symlink = "test_file_scan_symlink.lua",
    agent_tools = "test_agent_tools.lua",
    agent_tools_batch = "test_agent_tools_batch.lua",
    anonymous = "test_anonymous.lua",
    retry = "test_retry.lua",
    stream = "test_stream.lua",
    module = "test_module.lua",
    maintenance = "test_maintenance.lua",
    site_agent = "test_site_agent.lua",
    json = "test_json.lua",
    native_digest = "test_native_digest.lua",
    cache_manager = "test_cache_manager.lua",
    cache_adapters = "test_cache_adapters.lua",
    cache_api = "test_cache_api.lua",
    file_manager_patterns = "test_file_manager_patterns.lua",
    file_scan_cancel = "test_file_scan_cancel.lua",
    wait_poll = "test_wait_poll.lua",
    lua_exec_cancel = "test_lua_exec_cancel.lua",
    process_memory = "test_process_memory.lua",
    cache_auth = "test_cache_auth.lua",
    auth_identity = "test_auth_identity.lua",
    auth_cache = "test_auth_cache.lua",
    utf8_util = "test_utf8_util.lua",
    channel_auth = "test_channel_auth.lua",
    redis_errors = "test_redis_errors.lua",
    ssh_sync_resume = "test_ssh_sync_resume.lua",
    ssh_sync_interrupt = "test_ssh_sync_interrupt.lua",
    cdp_cache = "test_cdp_cache.lua",
    cdp_poll = "test_cdp_poll.lua",
    cdp_receive = "test_cdp_receive.lua",
    im_caches = "test_im_caches.lua",
    cron_timezones = "test_cron_timezones.lua",
    global_process = "test_global_process.lua",
    edit_file_plan_indent = "test_edit_file_plan_indent.lua",
    redis = "test_redis.lua",
    redis_client = "test_redis_client.lua",
    memory_todo = "test_memory_todo.lua",
    process_manager = "test_process_manager.lua",
    process_completion_integration = "test_process_completion_integration.lua",
    process_completion = "test_process_completion.lua",
    bash_cwd = "test_bash_cwd.lua",
    file_history = "test_file_history.lua",
    global_http_proxy = "test_global_http_proxy.lua",
    ssl_ca = "test_ssl_ca.lua",
    sqlite_journal_mode = "test_sqlite_journal_mode.lua",
    mcp_git = "test_mcp_git.lua",
    mcp_gh = "test_mcp_gh.lua",
    mcp_ssh_sync = "test_mcp_ssh_sync.lua",
    providers = "test_providers.lua",
    provider_errors = "test_provider_errors.lua",
    idn = "test_idn.lua",
    chat = "test_chat.lua",
    compact = "test_compact.lua",
    agent_expiry_compact = "test_agent_expiry_compact.lua",
    copilot_usage = "test_copilot_usage.lua",
    copilot_deferred_save = "test_copilot_deferred_save.lua",
    usage_window = "test_usage_window.lua",
    proxy_upload = "test_proxy_upload.lua",
    proxy_http = "test_proxy_http.lua",
    agent_pending_compact = "test_agent_pending_compact.lua",
    orchestration_stream = "test_orchestration_stream.lua",
    ssh_process = "test_ssh_process.lua",
    git_process = "test_git_process.lua",
    git_process_real = "test_git_process_real.lua",
    ssh_timeout = "test_ssh_timeout.lua",
    openssl = "test_openssl.lua",
    sse = "test_sse.lua",
    ai_skills = "test_ai_skills.lua",
    slug_access = "test_slug_access.lua",
    manifest = "test_manifest.lua",
    websocket = "test_websocket.lua",
    cron = "test_cron.lua",
    trash = "test_trash.lua",
    shared = "test_shared.lua",
    sandbox = "test_sandbox.lua",
    embedded_runtime = "test_embedded_runtime.lua",
    chrome_native = "test_chrome_native.lua",
    https_probe = "test_https_probe.lua",
    tcpd_close_leak = "test_tcpd_close_leak.lua",
    tcpd_callback_leak = "test_tcpd_callback_leak.lua",
}

local function run_unit(name)
    local file_name = units[name]
    if not file_name then
        return 400, {error = "unknown unit", unit = name}
    end

    local output = {}
    local function capture_print(...)
        local parts = {}
        for i = 1, select("#", ...) do
            parts[#parts + 1] = tostring(select(i, ...))
        end
        output[#output + 1] = table.concat(parts, "\t")
    end

    local test_os = setmetatable({
        exit = function(code)
            error({unit_exit = tonumber(code) or 0}, 0)
        end,
    }, {__index = os})
    local env = setmetatable({print = capture_print, os = test_os}, {__index = _G})
    local original_loadfile = loadfile
    env.loadfile = function(path, mode, custom_env)
        if path == "edit_file_plan.lua" then
            path = (WORKDIR or "") .. "edit_file_plan.lua"
        end
        return original_loadfile(path, mode or "t", custom_env or env)
    end

    local path = (WORKDIR or "") .. "unit/" .. file_name
    local chunk, load_err = loadfile(path, "t", env)
    if not chunk then
        return 500, {error = tostring(load_err), output = table.concat(output, "\n")}
    end
    local ok, result = pcall(chunk)
    local exit_code = 0
    if not ok then
        if type(result) == "table" and result.unit_exit then
            exit_code = result.unit_exit
        else
            return 500, {error = tostring(result), output = table.concat(output, "\n")}
        end
    elseif type(result) == "function" then
        local suite_ok, suite_result = pcall(result)
        if not suite_ok then
            return 500, {error = tostring(suite_result), output = table.concat(output, "\n")}
        end
        if suite_result == false then
            exit_code = 1
        end
    else
        return 500, {error = "unit must return a suite function", output = table.concat(output, "\n")}
    end
    local body = {ok = exit_code == 0, exit_code = exit_code, output = table.concat(output, "\n")}
    return exit_code == 0 and 200 or 500, body
end

local function onGet(req, resp)
    if os.getenv("LUAN_TEST_ENV") ~= "1" then
        resp:reply(404, "Not Found", "")
        return
    end
    local name = req.params and req.params.unit or ""
    local status, body = run_unit(name)
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:reply(status, status == 200 and "OK" or "Unit Failed", json.encode(body))
end

return {route = "/_test/unit", onGet = onGet}
