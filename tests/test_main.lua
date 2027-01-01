if os.getenv("LUAN_COVERAGE") == "1" then
    local coverage_ok, coverage_err = pcall(dofile, "tests/coverage.lua")
    if not coverage_ok then
        io.stderr:write("[coverage] hook load failed: " .. tostring(coverage_err) .. "\n")
    end
end

local fan = require "fan"

local suites = {
    health = "test_health",
    ai_skills = "test_ai_skills",
    yaml = "test_yaml",
    manifest = "test_manifest",
    bash_cwd = "test_bash_cwd",
    file_history = "test_file_history",
    global_http_proxy = "test_global_http_proxy",
    ssl_ca = "test_ssl_ca",
    sqlite_journal_mode = "test_sqlite_journal_mode",
    api = "test_api",
    site_static = "test_site_static",
    site_static_http = "test_site_static_http",
    json = "test_json",
    native_digest = "test_native_digest",
    cache_manager = "test_cache_manager",
    cache_adapters = "test_cache_adapters",
    cache_api = "test_cache_api",
    file_manager_patterns = "test_file_manager_patterns",
    file_scan_cancel = "test_file_scan_cancel",
    wait_poll = "test_wait_poll",
    lua_exec_cancel = "test_lua_exec_cancel",
    process_memory = "test_process_memory",
    cache_auth = "test_cache_auth",
    auth_identity = "test_auth_identity",
    auth_cache = "test_auth_cache",
    utf8_util = "test_utf8_util",
    channel_auth = "test_channel_auth",
    redis_errors = "test_redis_errors",
    orchestration_stream = "test_orchestration_stream",
    ssh_process = "test_ssh_process",
    git_process = "test_git_process",
    git_process_real = "test_git_process_real",
    ssh_sync_resume = "test_ssh_sync_resume",
    ssh_sync_interrupt = "test_ssh_sync_interrupt",
    cdp_cache = "test_cdp_cache",
    cdp_poll = "test_cdp_poll",
    cdp_receive = "test_cdp_receive",
    im_caches = "test_im_caches",
    cron_timezones = "test_cron_timezones",
    global_process = "test_global_process",
    process_completion_integration = "test_process_completion_integration",
    process_completion = "test_process_completion",
    edit_file_plan_indent = "test_edit_file_plan_indent",
    embedded_runtime = "test_embedded_runtime",
    cli_runtime = "test_cli_runtime",
    auth = "test_auth",
    chat = "test_chat",
    websocket = "test_websocket",
    redis_client = "test_redis_client",
    retry = "test_retry",
    stream = "test_stream",
    sse = "test_sse",
    compact = "test_compact",
    agent_expiry_compact = "test_agent_expiry_compact",
    copilot_usage = "test_copilot_usage",
    copilot_deferred_save = "test_copilot_deferred_save",
    process_manager = "test_process_manager",
    module = "test_module",
    providers = "test_providers",
    provider_errors = "test_provider_errors",
    mcp_gh = "test_mcp_gh",
    mcp_git = "test_mcp_git",
    redis = "test_redis",
    cron = "test_cron",
    trash = "test_trash",
    shared = "test_shared",
    user_config = "test_user_config",
    anonymous = "test_anonymous",
    memory_todo = "test_memory_todo",
    agent_tools = "test_agent_tools",
    maintenance = "test_maintenance",
    site_agent = "test_site_agent",
    openssl = "test_openssl",
    sandbox = "test_sandbox",
}

local selected = arg and arg[1]
local module_name = suites[selected] or selected
if not module_name then
    print("error: missing suite name")
    os.exit(2)
end

local passed = false
local error_message

if os.getenv("LUAN_UNIT_LAUNCH") == "fan" then
    local ok, suite = pcall(dofile, "tests/" .. module_name .. ".lua")
    if ok and type(suite) == "function" then
        ok, error_message = pcall(suite)
        passed = ok and error_message == true
    else
        error_message = suite
    end
    if not passed and error_message then
        print("FAIL suite " .. tostring(module_name) .. " :: " .. tostring(error_message))
    end
    if type(_G.__luan_coverage_shutdown) == "function" then
        pcall(_G.__luan_coverage_shutdown)
    end
    os.exit(passed and 0 or 1)
end

fan.loop(function()
    fan.sleep(0.2)
    local ok, suite = pcall(dofile, "tests/" .. module_name .. ".lua")
    local suite_result
    if ok and type(suite) == "function" then
        ok, suite_result = pcall(suite)
        if ok and suite_result == true then
            passed = true
        else
            error_message = suite_result
        end
    else
        error_message = suite
    end
    if not passed and error_message then
        print("FAIL suite " .. tostring(module_name) .. " :: " .. tostring(error_message))
    end
    if type(_G.__luan_coverage_shutdown) == "function" then
        pcall(_G.__luan_coverage_shutdown)
    end
    fan.loopbreak()
end)

os.exit(passed and 0 or 1)
