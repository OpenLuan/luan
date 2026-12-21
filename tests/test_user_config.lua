local http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
local root_token
local user_token
local fresh_token
local run_id = tostring(os.time())
local user_name = "lua_uc_" .. run_id
local fresh_name = "lua_uc_fresh_" .. run_id
local site_slug = "lua_uc_site_" .. run_id

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function request(method, path, body, token, raw_body)
    local headers = {}
    if token then headers.Cookie = "luan_token=" .. token end
    if body ~= nil or raw_body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    local options = {url = base_url .. path, timeout = 30, headers = headers}
    if raw_body ~= nil then
        options.body = raw_body
    elseif body ~= nil then
        local encoded_ok, encoded = pcall(json.encode, body)
        if not encoded_ok then return nil, encoded end
        options.body = encoded
    end
    local ok, response = pcall(http[string.lower(method)], options)
    return ok and response or nil
end

local function decode(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function login(username, password)
    local response = request("POST", "/_api/auth/login", {username = username, password = password})
    local data = decode(response)
    return response, data and data.token
end

local function providers(config)
    return config and type(config.ai_providers) == "table" and config.ai_providers or json.array()
end

return function()
    local username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
    local password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
    local root_login
    root_login, root_token = login(username, password)
    check("user config root login", root_login and root_login.responseCode == 200 and root_token ~= nil, root_login and root_login.body)

    local created = request("POST", "/_api/users", {username = user_name, password = "pass123", role = "user"}, root_token)
    check("create regular config user", created and (created.responseCode == 200 or created.responseCode == 201 or created.responseCode == 409), created and created.body)
    local user_login
    user_login, user_token = login(user_name, "pass123")
    check("regular config user login", user_login and user_login.responseCode == 200 and user_token ~= nil, user_login and user_login.body)

    local prefs = request("GET", "/_api/user/prefs", nil, user_token)
    local prefs_data = decode(prefs)
    check("GET user prefs returns object", prefs and prefs.responseCode == 200 and type(prefs_data) == "table", prefs and prefs.body)
    local put_prefs = request("PUT", "/_api/user/prefs", {timezone = "Asia/Tokyo", agent_max_iterations = 25}, user_token)
    check("PUT user prefs succeeds", put_prefs and put_prefs.responseCode == 200, put_prefs and put_prefs.body)
    local prefs2 = decode(request("GET", "/_api/user/prefs", nil, user_token))
    check("timezone persists", prefs2 and prefs2.timezone == "Asia/Tokyo", json.encode(prefs2 or json.object()))
    check("agent_max_iterations persists", prefs2 and tonumber(prefs2.agent_max_iterations) == 25, json.encode(prefs2 or json.object()))
    check("default max ephemeral forks is 3", prefs2 and tonumber(prefs2.max_ephemeral_forks) == 3, json.encode(prefs2 or json.object()))

    local hook_site_a = site_slug .. "_a"
    local hook_site_b = site_slug .. "_b"
    local hook_a = request("POST", "/_api/sites", {name = "Auto Hook A", slug = hook_site_a}, root_token)
    local hook_b = request("POST", "/_api/sites", {name = "Auto Hook B", slug = hook_site_b}, root_token)
    check("create auto-hook test sites", hook_a and hook_b
        and (hook_a.responseCode == 200 or hook_a.responseCode == 201)
        and (hook_b.responseCode == 200 or hook_b.responseCode == 201),
        (hook_a and hook_a.body) or (hook_b and hook_b.body))
    local hook_cfg_a = {enabled = true, safety_word = "done-a", auto_send_text = "follow-a", max_auto_sends = 2}
    local hook_cfg_b = {enabled = false, safety_word = "done-b", auto_send_text = "follow-b", max_auto_sends = 3}
    local hook_put_a = request("PUT", "/_api/user/prefs?slug=" .. hook_site_a, {auto_hook_by_slug = {[hook_site_a] = hook_cfg_a}}, root_token)
    local hook_put_b = request("PUT", "/_api/user/prefs?slug=" .. hook_site_b, {auto_hook_by_slug = {[hook_site_b] = hook_cfg_b}}, root_token)
    local hook_get_a = decode(request("GET", "/_api/user/prefs?slug=" .. hook_site_a, nil, root_token))
    local hook_get_b = decode(request("GET", "/_api/user/prefs?slug=" .. hook_site_b, nil, root_token))
    check("auto-hook saves per slug", hook_put_a and hook_put_b
        and hook_put_a.responseCode == 200 and hook_put_b.responseCode == 200
        and hook_get_a and hook_get_a.auto_hook_by_slug and hook_get_a.auto_hook_by_slug[hook_site_a]
        and hook_get_a.auto_hook_by_slug[hook_site_a].auto_send_text == "follow-a"
        and hook_get_b and hook_get_b.auto_hook_by_slug and hook_get_b.auto_hook_by_slug[hook_site_b]
        and hook_get_b.auto_hook_by_slug[hook_site_b].auto_send_text == "follow-b",
        json.encode(hook_get_a or json.object()))
    local hook_missing = request("GET", "/_api/user/prefs?slug=not_owned_" .. run_id, nil, root_token)
    check("auto-hook rejects unknown slug", hook_missing and hook_missing.responseCode == 404, hook_missing and hook_missing.body)
    request("DELETE", "/_api/sites/" .. hook_site_a, nil, root_token)
    request("DELETE", "/_api/sites/" .. hook_site_b, nil, root_token)

    local fork_limit_put = request("PUT", "/_api/user/prefs", {max_ephemeral_forks = 7}, user_token)
    local prefs_fork = decode(request("GET", "/_api/user/prefs", nil, user_token))
    check("max ephemeral forks persists", fork_limit_put and fork_limit_put.responseCode == 200
        and prefs_fork and tonumber(prefs_fork.max_ephemeral_forks) == 7, fork_limit_put and fork_limit_put.body)
    local bad_fork_limit = request("PUT", "/_api/user/prefs", {max_ephemeral_forks = 101}, user_token)
    check("max ephemeral forks rejects values over 100", bad_fork_limit and bad_fork_limit.responseCode == 400, bad_fork_limit and bad_fork_limit.body)

    local config = decode(request("GET", "/_api/config", nil, user_token))
    check("config reflects timezone", config and config.timezone == "Asia/Tokyo", json.encode(config or json.object()))
    check("config reflects agent iterations", config and tonumber(config.agent_max_iterations) == 25, json.encode(config or json.object()))
    check("config reflects max ephemeral forks", config and tonumber(config.max_ephemeral_forks) == 7, json.encode(config or json.object()))
    check("regular user does not receive root fan.http backend setting", config and config.fan_http_backend == nil, json.encode(config or json.object()))

    local root_backend_lua = request("PUT", "/_api/config", {fan_http_backend = "lua"}, root_token)
    local root_backend_config = decode(request("GET", "/_api/config", nil, root_token))
    check("root can set fan.http Lua backend", root_backend_lua and root_backend_lua.responseCode == 200
        and root_backend_config and root_backend_config.fan_http_backend == "lua", root_backend_lua and root_backend_lua.body)
    local bad_backend = request("PUT", "/_api/config", {fan_http_backend = "invalid"}, root_token)
    check("fan.http backend rejects invalid values", bad_backend and bad_backend.responseCode == 400, bad_backend and bad_backend.body)

    local proxy_set = request("PUT", "/_api/config", {global_http_proxy = "http://proxy.example:3128"}, root_token)
    local proxy_root = decode(request("GET", "/_api/config", nil, root_token))
    local proxy_user_config = decode(request("GET", "/_api/config", nil, user_token))
    check("root can configure global HTTP proxy", proxy_set and proxy_set.responseCode == 200 and proxy_root
        and proxy_root.global_http_proxy_configured == true
        and proxy_root.global_http_proxy == "http://proxy.example:3128", proxy_set and proxy_set.body)
    check("config PUT response hides proxy and provider secrets", proxy_set and proxy_root
        and not proxy_set.body:find("proxy.example", 1, true)
        and not proxy_root._raw
        and not proxy_set.body:find("api_key", 1, true)
        and not proxy_set.body:find("client_secret", 1, true)
        and not proxy_set.body:find("mcp_servers", 1, true), proxy_set and "sensitive configuration leaked")
    check("regular user does not receive global proxy status or credentials", proxy_user_config
        and proxy_user_config.global_http_proxy_configured == nil and proxy_user_config.global_http_proxy == nil,
        json.encode(proxy_user_config or json.object()))
    local proxy_disabled = request("PUT", "/_api/config", {global_http_proxy_enabled = false}, root_token)
    local disabled_cfg = decode(request("GET", "/_api/config", nil, root_token))
    check("global proxy can be disabled without deleting URL", proxy_disabled and proxy_disabled.responseCode == 200
        and disabled_cfg and disabled_cfg.global_http_proxy_enabled == false
        and disabled_cfg.global_http_proxy_configured == true
        and disabled_cfg.global_http_proxy == "http://proxy.example:3128")
    local proxy_enabled = request("PUT", "/_api/config", {global_http_proxy_enabled = true}, root_token)
    local enabled_cfg = decode(request("GET", "/_api/config", nil, root_token))
    check("saved global proxy can be enabled again", proxy_enabled and proxy_enabled.responseCode == 200
        and enabled_cfg and enabled_cfg.global_http_proxy_enabled == true
        and enabled_cfg.global_http_proxy == "http://proxy.example:3128")
    local invalid_enabled = request("PUT", "/_api/config", {global_http_proxy_enabled = "false"}, root_token)
    check("global proxy enable flag requires boolean", invalid_enabled and invalid_enabled.responseCode == 400)
    -- Credentials: root GET returns the full proxy URL including the password.
    request("PUT", "/_api/config", {global_http_proxy = "http://alice:s3cret@proxy.example:3128"}, root_token)
    local auth_cfg = decode(request("GET", "/_api/config", nil, root_token))
    check("root GET returns full proxy URL", auth_cfg
        and auth_cfg.global_http_proxy == "http://alice:s3cret@proxy.example:3128",
        json.encode(auth_cfg or json.object()))
    local invalid_proxy = request("PUT", "/_api/config", {global_http_proxy = "socks5://proxy.example:1080"}, root_token)
    check("global proxy rejects unsupported schemes without echoing URL", invalid_proxy and invalid_proxy.responseCode == 400
        and not invalid_proxy.body:find("proxy.example", 1, true), invalid_proxy and invalid_proxy.body)
    local cleared_proxy = request("PUT", "/_api/config", {global_http_proxy = ""}, root_token)
    local cleared_proxy_config = decode(request("GET", "/_api/config", nil, root_token))
    check("global proxy can be cleared", cleared_proxy and cleared_proxy.responseCode == 200 and cleared_proxy_config and cleared_proxy_config.global_http_proxy_configured == false, cleared_proxy and cleared_proxy.body)

    local fresh = request("POST", "/_api/users", {username = fresh_name, password = "pass123", role = "user"}, root_token)
    check("create fresh config user", fresh and (fresh.responseCode == 200 or fresh.responseCode == 201 or fresh.responseCode == 409), fresh and fresh.body)
    local fresh_login
    fresh_login, fresh_token = login(fresh_name, "pass123")
    check("fresh config user login", fresh_login and fresh_login.responseCode == 200 and fresh_token ~= nil, fresh_login and fresh_login.body)
    local fresh_config = decode(request("GET", "/_api/config", nil, fresh_token))
    check("default agent_max_iterations is 50", fresh_config and tonumber(fresh_config.agent_max_iterations) == 50, json.encode(fresh_config or json.object()))
    check("default ai_timeout is 300", fresh_config and tonumber(fresh_config.ai_timeout) == 300, json.encode(fresh_config or json.object()))
    check("default ai_retries is 10", fresh_config and tonumber(fresh_config.ai_retries) == 10, json.encode(fresh_config or json.object()))
    check("default retry delay is 0", fresh_config and tonumber(fresh_config.ai_retry_delay_ms) == 0, json.encode(fresh_config or json.object()))
    for _, value in ipairs({900, 1800}) do
        local saved = request("PUT", "/_api/user/prefs", {tool_timeout = value}, fresh_token)
        local saved_prefs = decode(request("GET", "/_api/user/prefs", nil, fresh_token))
        local saved_config = decode(request("GET", "/_api/config", nil, fresh_token))
        check("tool timeout persists " .. value, saved and saved.responseCode == 200
            and saved_prefs and saved_prefs.tool_timeout == value
            and saved_config and saved_config.tool_timeout == value, saved and saved.body)
    end
    for _, value in ipairs({-1, 0, 1.5, "900", true}) do
        local bad = request("PUT", "/_api/user/prefs", {tool_timeout = value}, fresh_token)
        check("tool timeout rejects " .. tostring(value), bad and bad.responseCode == 400, bad and bad.body)
    end
    local isolated = decode(request("GET", "/_api/config", nil, user_token))
    check("tool timeout is isolated per user", isolated and isolated.tool_timeout == 290)
    request("PUT", "/_api/user/prefs", {tool_timeout = 290}, fresh_token)

    local delay = request("PUT", "/_api/user/prefs", {ai_retry_delay_ms = 1250}, fresh_token)
    local delay_config = decode(request("GET", "/_api/config", nil, fresh_token))
    check("retry delay accepts integer milliseconds", delay and delay.responseCode == 200 and delay_config and tonumber(delay_config.ai_retry_delay_ms) == 1250, delay and delay.body)
    local bad_delay = request("PUT", "/_api/user/prefs", nil, fresh_token, '{"ai_retry_delay_ms":1.5}')
    check("retry delay rejects fractional milliseconds", bad_delay and bad_delay.responseCode == 400, bad_delay and bad_delay.body)

    local global_provider = json.object()
    global_provider.name = "lua_global_" .. run_id
    global_provider.type = "openai"
    global_provider.api_key = "sk-test"
    global_provider.model = "gpt-test"
    global_provider.base_url = "https://example.invalid/v1"
    global_provider.max_tokens = 4096
    local global_providers = json.array()
    table.insert(global_providers, global_provider)
    local global_put = request("PUT", "/_api/config", {ai_providers = global_providers}, root_token)
    check("root PUT config accepts provider", global_put and global_put.responseCode == 200, global_put and global_put.body)
    local admin_providers = decode(request("GET", "/_api/config/providers", nil, root_token))
    local admin_provider
    for _, provider in ipairs(admin_providers or {}) do
        if provider.name == global_provider.name then admin_provider = provider end
    end
    check("admin provider list keeps api key", admin_provider and admin_provider.api_key == "sk-test", "missing admin api key")
    check("admin provider list keeps base url", admin_provider and admin_provider.base_url == global_provider.base_url, "missing admin base url")

    local user_provider = json.object()
    user_provider.name = "lua_user_" .. run_id
    user_provider.type = "anthropic"
    user_provider.api_key = "sk-ant-test"
    user_provider.model = "claude-test"
    user_provider.base_url = "https://example.invalid"
    user_provider.max_tokens = 8192
    local user_providers = json.array()
    table.insert(user_providers, user_provider)
    local user_put = request("PUT", "/_api/user/prefs", {ai_providers = user_providers}, user_token)
    check("user PUT prefs accepts provider", user_put and user_put.responseCode == 200, user_put and user_put.body)
    check("user PUT prefs response hides provider secrets", user_put
        and not user_put.body:find("sk-ant-test", 1, true)
        and not user_put.body:find("api_key", 1, true), user_put and user_put.body)
    local merged = decode(request("GET", "/_api/config", nil, user_token))
    local merged_providers = providers(merged)
    check("merged providers include global and user", #merged_providers >= 2, json.encode(merged or json.object()))
    local has_global, has_user, exposes_key = false, false, false
    for _, provider in ipairs(merged_providers) do
        if provider.name == global_provider.name and provider.global == true then has_global = true end
        if provider.name == user_provider.name then has_user = true end
        if provider.api_key ~= nil then exposes_key = true end
    end
    check("global provider is marked global", has_global, json.encode(merged or json.object()))
    check("user provider is present", has_user, json.encode(merged or json.object()))
    check("sanitized providers hide api keys", not exposes_key, json.encode(merged or json.object()))

    local forbidden = request("PUT", "/_api/config", {ai_providers = json.array()}, user_token)
    check("non-root PUT config is forbidden", forbidden and forbidden.responseCode == 403, forbidden and forbidden.body)
    local root_only = request("PUT", "/_api/config", {ai_providers = json.array(), timezone = "ignored"}, root_token)
    check("root PUT config ignores unrelated fields", root_only and root_only.responseCode == 200, root_only and root_only.body)

    local echo_name = "lua_echo_" .. run_id
    local echo_provider = json.object()
    echo_provider.name = echo_name
    echo_provider.type = "openai"
    echo_provider.api_key = "test"
    echo_provider.model = "default-model"
    echo_provider.base_url = base_url .. "/_test/providers/echo_model"
    echo_provider.max_tokens = 4096
    local echo_providers = json.array()
    table.insert(echo_providers, echo_provider)
    local echo_put = request("PUT", "/_api/config", {ai_providers = echo_providers}, root_token)
    check("root PUT config accepts echo provider", echo_put and echo_put.responseCode == 200, echo_put and echo_put.body)
    local model_pref = request("PUT", "/_api/user/prefs", {
        default_provider_ai_client = echo_name,
        default_model_ai_client = "custom-model-42",
    }, root_token)
    local ai_site = "lua_uc_ai_" .. run_id
    local ai_created = request("POST", "/_api/sites", {name = "Lua AI Client Test", slug = ai_site}, root_token)
    check("create ai client test site", ai_created and (ai_created.responseCode == 200 or ai_created.responseCode == 201), ai_created and ai_created.body)
    local ai_handler = request("POST", "/_api/sites/" .. ai_site .. "/files", {
        path = "handle/test.lua",
        content = "function onGet(req, resp) local client = ai_client() local result, err = client:chat({{role='user', content='hello'}}) if err then return {error=err} end return {content=result.content} end",
    }, root_token)
    check("create ai client handler", ai_handler and (ai_handler.responseCode == 200 or ai_handler.responseCode == 201), ai_handler and ai_handler.body)
    local custom_result = decode(request("GET", "/" .. ai_site .. "/test", nil, root_token))
    check("ai_client uses user default model", custom_result and custom_result.content == "model=custom-model-42", json.encode(custom_result or json.object()))
    local clear_model = request("PUT", "/_api/user/prefs", {default_model_ai_client = ""}, root_token)
    local provider_result = decode(request("GET", "/" .. ai_site .. "/test", nil, root_token))
    check("ai_client falls back to provider model", clear_model and clear_model.responseCode == 200 and provider_result and provider_result.content == "model=default-model", json.encode(provider_result or json.object()))
    request("DELETE", "/_api/sites/" .. ai_site, nil, root_token)
    request("PUT", "/_api/config", {ai_providers = json.array()}, root_token)

    local quick_replies = json.array()
    table.insert(quick_replies, "  hello  ")
    table.insert(quick_replies, "world")
    table.insert(quick_replies, "hello")
    table.insert(quick_replies, "")
    table.insert(quick_replies, {text = "from obj"})
    table.insert(quick_replies, {text = "configured", provider = "test-provider", model = "test-model", compact = true})
    local quick = request("PUT", "/_api/user/quick-replies", {quick_replies = quick_replies}, user_token)
    local quick_data = decode(quick)
    check("PUT quick replies succeeds", quick and quick.responseCode == 200 and quick_data and quick_data.ok == true, quick and quick.body)
    local quick_items = quick_data and quick_data.quick_replies
    local configured = quick_items and quick_items[4]
    check("quick replies are normalized", type(quick_items) == "table" and #quick_items == 4 and quick_items[1] == "hello" and quick_items[3] == "from obj", quick and quick.body)
    check("quick reply model settings persist", type(configured) == "table" and configured.text == "configured" and configured.provider == "test-provider" and configured.model == "test-model" and configured.compact == true, quick and quick.body)
    local quick_get = request("GET", "/_api/user/quick-replies", nil, user_token)
    local quick_get_data = decode(quick_get)
    check("GET quick replies returns saved list", quick_get and quick_get.responseCode == 200 and quick_get.body and quick_get.body:find("hello", 1, true) ~= nil, quick_get and quick_get.body)
    local configured_get = quick_get_data and quick_get_data.quick_replies and quick_get_data.quick_replies[4]
    check("GET quick reply keeps model settings", type(configured_get) == "table" and configured_get.provider == "test-provider" and configured_get.model == "test-model" and configured_get.compact == true, quick_get and quick_get.body)

    local default_prefs = request("PUT", "/_api/user/prefs", {
        default_provider_ws_agent = user_provider.name,
        default_provider_slug_agent = global_provider.name,
        default_provider_cron = user_provider.name,
        default_provider_fork = user_provider.name,
    }, user_token)
    local prefs3 = decode(request("GET", "/_api/user/prefs", nil, user_token))
    check("default ws agent provider persists", default_prefs and default_prefs.responseCode == 200 and prefs3 and prefs3.default_provider_ws_agent == user_provider.name, default_prefs and default_prefs.body)
    check("default slug agent provider persists", prefs3 and prefs3.default_provider_slug_agent == global_provider.name, json.encode(prefs3 or json.object()))
    check("default cron provider persists", prefs3 and prefs3.default_provider_cron == user_provider.name, json.encode(prefs3 or json.object()))
    check("default fork provider persists", prefs3 and prefs3.default_provider_fork == user_provider.name, json.encode(prefs3 or json.object()))

    local redirect_site = "lua_uc_redirect_" .. run_id
    local redirect_created = request("POST", "/_api/sites", {name = "Lua Redirect Site", slug = redirect_site}, root_token)
    check("create root redirect site", redirect_created and (redirect_created.responseCode == 200 or redirect_created.responseCode == 201), redirect_created and redirect_created.body)
    local redirect_handler = request("POST", "/_api/sites/" .. redirect_site .. "/files", {path = "handle/v1.lua", content = "function onGet(req, resp) return {ok=true, path=req.path} end"}, user_token)
    check("create root redirect handler", redirect_handler and (redirect_handler.responseCode == 200 or redirect_handler.responseCode == 201), redirect_handler and redirect_handler.body)
    local redirect_pref = request("PUT", "/_api/user/prefs", {root_redirect = "_agent"}, user_token)
    local redirect_root = request("GET", "/", nil, user_token)
    check("root redirect rewrite serves agent", redirect_pref and redirect_pref.responseCode == 200 and redirect_root and redirect_root.responseCode == 200, redirect_root and redirect_root.body)
    local redirect_site_pref = request("PUT", "/_api/user/prefs", {root_redirect = redirect_site}, user_token)
    local direct = decode(request("GET", "/" .. redirect_site .. "/v1/foo", nil, user_token))
    local fallthrough = decode(request("GET", "/v1/foo", nil, user_token))
    check("direct root redirect site path works", redirect_site_pref and redirect_site_pref.responseCode == 200 and direct and direct.path == "/" .. redirect_site .. "/v1/foo", json.encode(direct or json.object()))
    check("unknown slug falls through to root redirect site", fallthrough and fallthrough.path == "/v1/foo", json.encode(fallthrough or json.object()))
    request("PUT", "/_api/user/prefs", {root_redirect = ""}, user_token)
    request("DELETE", "/_api/sites/" .. redirect_site, nil, root_token)
    request("PUT", "/_api/config", {fan_http_backend = "c"}, root_token)

    local instr_root = request("DELETE", "/_api/instruction-usage", nil, root_token)
    local instr_user = request("DELETE", "/_api/instruction-usage", nil, user_token)
    check("root can clear instruction usage", instr_root and instr_root.responseCode == 200, instr_root and instr_root.body)
    check("user cannot clear instruction usage", instr_user and (instr_user.responseCode == 401 or instr_user.responseCode == 403), instr_user and instr_user.body)
    local my_usage = request("DELETE", "/_api/my-usage", nil, user_token)
    local all_usage = request("DELETE", "/_api/token-usage", nil, root_token)
    check("user can clear own usage", my_usage and my_usage.responseCode == 200, my_usage and my_usage.body)
    check("root can clear all token usage", all_usage and all_usage.responseCode == 200, all_usage and all_usage.body)
    local all_user = request("DELETE", "/_api/token-usage", nil, user_token)
    check("user cannot clear all token usage", all_user and (all_user.responseCode == 401 or all_user.responseCode == 403), all_user and all_user.body)

    request("DELETE", "/_api/users/" .. user_name, nil, root_token)
    request("DELETE", "/_api/users/" .. fresh_name, nil, root_token)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
