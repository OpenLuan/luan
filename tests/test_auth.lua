local http = require "fan.http"
local json = require "fan.json"
local base64 = require "base64"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
local username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
local password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
local activation_key = os.getenv("ACTIVATION_KEY") or "testkey123"
local token

local function check(name, condition, detail)
    if condition then passed = passed + 1; print("PASS  " .. name)
    else failed = failed + 1; print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or "")) end
end

local function request(method, path, body, auth_token, headers)
    headers = headers or {}
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    if auth_token then headers.Cookie = "luan_token=" .. auth_token end
    local options = {url = base_url .. path, timeout = 30, headers = headers}
    if body ~= nil then options.body = json.encode(body) end
    local ok, response = pcall(http[string.lower(method)], options)
    if not ok then return nil, response end
    return response
end

local function decode(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function has_content(value, text)
    if type(value) == "string" then return value:find(text, 1, true) ~= nil end
    if type(value) ~= "table" then return false end
    for _, item in pairs(value) do
        if has_content(item, text) then return true end
    end
    return false
end

local function jwt_payload(token)
    local body = token and token:match("^[^.]+%.([^.]+)%.[^.]+$")
    if not body then return nil end
    body = body:gsub("-", "+"):gsub("_", "/")
    body = body .. ("="):rep((4 - #body % 4) % 4)
    local ok, value = pcall(json.decode, base64.decode(body))
    return ok and value or nil
end

return function()
    local status = request("GET", "/_api/auth/status")
    local status_data = decode(status)
    check("auth status responds", status and status.responseCode == 200, status and status.body)
    check("auth status has_users field", status_data and status_data.has_users ~= nil, status and status.body)

    local login = request("POST", "/_api/auth/login", {username = username, password = password}, nil)
    local login_data = decode(login)
    if not login_data or not login_data.token then
        local register = request("POST", "/_api/auth/register", {
            username = username, password = password, activation_key = activation_key,
        })
        login_data = decode(register)
        login = register
    end
    token = login_data and login_data.token or nil
    local payload = jwt_payload(token)
    check("login or bootstrap returns token", login and (login.responseCode == 200 or login.responseCode == 201) and token ~= nil, login and login.body)
    check("login token has 30-day exp window", payload and payload.iat and payload.exp and payload.exp - payload.iat == 30 * 24 * 60 * 60, login and login.body)

    local me = request("GET", "/_api/auth/me", nil, token)
    local me_data = decode(me)
    check("auth me accepts token", me and me.responseCode == 200, me and me.body)
    check("auth me returns configured user", me_data and me_data.username == username, me and me.body)

    local bad = request("POST", "/_api/auth/login", {username = username, password = "definitely-wrong"})
    check("wrong password is rejected", bad and bad.responseCode == 401, bad and bad.body)

    local unauth = request("GET", "/_api/auth/me")
    check("auth me without token is rejected", unauth and unauth.responseCode == 401, unauth and unauth.body)

    local exclusive_one = request("POST", "/_api/auth/login", {username = username, password = password}, false)
    local exclusive_one_data = decode(exclusive_one)
    local exclusive_one_token = exclusive_one_data and exclusive_one_data.token
    local exclusive_two = request("POST", "/_api/auth/login", {username = username, password = password, exclusive = true}, false)
    local exclusive_two_data = decode(exclusive_two)
    local exclusive_two_token = exclusive_two_data and exclusive_two_data.token
    local old_me = request("GET", "/_api/auth/me", nil, exclusive_one_token)
    local new_me = request("GET", "/_api/auth/me", nil, exclusive_two_token)
    check("exclusive login invalidates previous token", exclusive_one and exclusive_one.responseCode == 200 and old_me and old_me.responseCode == 401, old_me and old_me.body)
    check("exclusive login keeps new token valid", exclusive_two and exclusive_two.responseCode == 200 and new_me and new_me.responseCode == 200, new_me and new_me.body)
    token = exclusive_two_token or token

    local api_token_response = request("POST", "/_api/tokens", {name = "lua-auth-token-" .. tostring(os.time()), permissions = {api = true}}, token)
    local api_token_data = decode(api_token_response)
    local api_token = api_token_data and api_token_data.token
    local api_token_id = api_token_data and api_token_data.id
    local api_prefix = api_token_data and api_token_data.prefix
    check("create API token returns id, prefix, and secret", api_token_response and (api_token_response.responseCode == 200 or api_token_response.responseCode == 201) and type(api_token) == "string" and type(api_token_id) == "number" and type(api_prefix) == "string" and #api_prefix > 0 and #api_token >= 64, api_token_response and api_token_response.body)
    local token_list = request("GET", "/_api/tokens", nil, token)
    check("list tokens includes created token and full secret for copy", token_list and token_list.responseCode == 200 and has_content(decode(token_list), api_token), token_list and token_list.body)
    local bearer_me = request("GET", "/_api/auth/me", nil, nil, {Authorization = "Bearer " .. tostring(api_token or "")})
    check("API token works with Authorization Bearer", bearer_me and bearer_me.responseCode == 200 and has_content(decode(bearer_me), username), bearer_me and bearer_me.body)
    local apikey_me = request("GET", "/_api/auth/me", nil, nil, {["X-Api-Key"] = tostring(api_token or "")})
    check("API token works with X-Api-Key", apikey_me and apikey_me.responseCode == 200 and has_content(decode(apikey_me), username), apikey_me and apikey_me.body)
    local invalid_api = request("GET", "/_api/auth/me", nil, nil, {Authorization = "Bearer invalidtoken123"})
    check("invalid API token is rejected", invalid_api and invalid_api.responseCode == 401, invalid_api and invalid_api.body)
    local deleted_api = request("DELETE", "/_api/tokens/" .. tostring(api_token_id), nil, token)
    local deleted_me = request("GET", "/_api/auth/me", nil, nil, {Authorization = "Bearer " .. tostring(api_token or "")})
    check("delete API token succeeds", deleted_api and deleted_api.responseCode == 200, deleted_api and deleted_api.body)
    check("deleted API token is rejected", deleted_me and deleted_me.responseCode == 401, deleted_me and deleted_me.body)

    local logout_all = request("POST", "/_api/auth/logout", {all = true}, token)
    local invalidated_me = request("GET", "/_api/auth/me", nil, token)
    check("logout all returns success", logout_all and logout_all.responseCode == 200, logout_all and logout_all.body)
    check("logout all invalidates token", invalidated_me and invalidated_me.responseCode == 401, invalidated_me and invalidated_me.body)
    local relogin = request("POST", "/_api/auth/login", {username = username, password = password}, false)
    local relogin_data = decode(relogin)
    token = relogin_data and relogin_data.token or token

    local change_name = "lua_password_user_" .. tostring(os.time())
    local created_user = request("POST", "/_api/users", {username = change_name, password = "oldpass123", role = "user"}, token)
    local change_login = request("POST", "/_api/auth/login", {username = change_name, password = "oldpass123"}, false)
    local change_data = decode(change_login)
    local change_token = change_data and change_data.token
    check("create password-change fixture succeeds", created_user and (created_user.responseCode == 201 or created_user.responseCode == 409) and change_token ~= nil, change_login and change_login.body)
    local change_noauth = request("POST", "/_api/auth/change-password", {password = "newpass456"}, nil)
    check("change password without auth is rejected", change_noauth and change_noauth.responseCode == 401, change_noauth and change_noauth.body)
    local change_short = request("POST", "/_api/auth/change-password", {password = "ab"}, change_token)
    check("change password rejects short password", change_short and change_short.responseCode == 400, change_short and change_short.body)
    local change_ok = request("POST", "/_api/auth/change-password", {password = "newpass456"}, change_token)
    local old_password_login = request("POST", "/_api/auth/login", {username = change_name, password = "oldpass123"}, false)
    local new_password_login = request("POST", "/_api/auth/login", {username = change_name, password = "newpass456"}, false)
    check("change password succeeds", change_ok and change_ok.responseCode == 200, change_ok and change_ok.body)
    check("old password is rejected after change", old_password_login and old_password_login.responseCode == 401, old_password_login and old_password_login.body)
    check("new password works after change", new_password_login and new_password_login.responseCode == 200, new_password_login and new_password_login.body)
    local permission_login = request("POST", "/_api/auth/login", {username = username, password = password}, false)
    local permission_login_data = decode(permission_login)
    token = permission_login_data and permission_login_data.token or token

    local perm_suffix = tostring(os.time())
    local perm_site = "lua_perm_" .. perm_suffix
    local other_site = "lua_other_" .. perm_suffix
    local root_headers = {Authorization = "Bearer " .. tostring(token or "")}
    local perm_created = request("POST", "/_api/sites", {name = "Lua Permission Site", slug = perm_site}, nil, root_headers)
    local other_created = request("POST", "/_api/sites", {name = "Lua Other Site", slug = other_site}, nil, root_headers)
    check("create API token permission fixtures", perm_created and (perm_created.responseCode == 201 or perm_created.responseCode == 409) and other_created and (other_created.responseCode == 201 or other_created.responseCode == 409), other_created and other_created.body)
    local scoped_response = request("POST", "/_api/tokens", {name = "lua-scoped-" .. perm_suffix, permissions = {api = true, sites = {perm_site}}}, token)
    local scoped_data = decode(scoped_response)
    local scoped_token = scoped_data and scoped_data.token
    local scoped_id = scoped_data and scoped_data.id
    local allowed_site = request("GET", "/" .. perm_site .. "/", nil, nil, {Authorization = "Bearer " .. tostring(scoped_token or "")})
    local denied_site = request("GET", "/" .. other_site .. "/", nil, nil, {Authorization = "Bearer " .. tostring(scoped_token or "")})
    check("scoped API token is created", scoped_response and (scoped_response.responseCode == 200 or scoped_response.responseCode == 201) and scoped_token ~= nil, scoped_response and scoped_response.body)
    check("scoped API token can access allowed site", allowed_site and (allowed_site.responseCode == 200 or allowed_site.responseCode == 302 or allowed_site.responseCode == 404), allowed_site and allowed_site.body)
    check("scoped API token denies unauthorized site", denied_site and denied_site.responseCode == 403, denied_site and denied_site.body)
    local api_only_response = request("POST", "/_api/tokens", {name = "lua-api-only-" .. perm_suffix, permissions = {api = true}}, token)
    local api_only_data = decode(api_only_response)
    local api_only_token = api_only_data and api_only_data.token
    local api_only_id = api_only_data and api_only_data.id
    local api_only_site = request("GET", "/" .. perm_site .. "/", nil, nil, {Authorization = "Bearer " .. tostring(api_only_token or "")})
    check("API-only token without sites is denied Site Web Service", api_only_response and api_only_token ~= nil and api_only_site and api_only_site.responseCode == 403, api_only_site and api_only_site.body)

    local wildcard_response = request("POST", "/_api/tokens", {name = "lua-wildcard-" .. perm_suffix, permissions = {api = true, sites = {"*"}}}, token)
    local wildcard_data = decode(wildcard_response)
    local wildcard_token = wildcard_data and wildcard_data.token
    local wildcard_id = wildcard_data and wildcard_data.id
    local wildcard_site = request("GET", "/" .. other_site .. "/", nil, nil, {Authorization = "Bearer " .. tostring(wildcard_token or "")})
    check("wildcard site token can access any site", wildcard_response and wildcard_token ~= nil and wildcard_site and (wildcard_site.responseCode == 200 or wildcard_site.responseCode == 302 or wildcard_site.responseCode == 404), wildcard_site and wildcard_site.body)

    local root_mcp_response = request("POST", "/_api/tokens", {
        name = "lua-root-mcp-" .. perm_suffix,
        permissions = {api = true, sites = {perm_site}},
    }, token)
    local root_mcp_data = decode(root_mcp_response)
    local root_mcp_id = root_mcp_data and root_mcp_data.id
    local root_mcp_config_before = decode(request("GET", "/_api/config", nil, token))
    local root_mcp_servers = json.array()
    if type(root_mcp_config_before) == "table" and type(root_mcp_config_before.mcp_servers) == "table" then
        for _, server in ipairs(root_mcp_config_before.mcp_servers) do table.insert(root_mcp_servers, server) end
    end
    table.insert(root_mcp_servers, {name = "lua-root-mcp-" .. perm_suffix, transport = "root", token_id = root_mcp_id, allowed_slugs = {perm_site}})
    local root_mcp_config = request("PUT", "/_api/config", {mcp_servers = root_mcp_servers}, token)
    local root_mcp_list = request("POST", "/_api/sites/" .. perm_site .. "/execute_tool", {name = "list_mcp_tools", args = {server = "lua-root-mcp-" .. perm_suffix}, context_length = 200000}, token)
    local root_mcp_list_data = decode(root_mcp_list)
    local root_mcp_call = request("POST", "/_api/sites/" .. perm_site .. "/execute_tool", {name = "call_mcp_tool", args = {server = "lua-root-mcp-" .. perm_suffix, tool_name = "list_sites", arguments = json.object()}, context_length = 200000}, token)
    local root_mcp_call_data = decode(root_mcp_call)
    local root_mcp_eval = request("POST", "/_api/sites/" .. perm_site .. "/execute_tool", {name = "call_mcp_tool", args = {server = "lua-root-mcp-" .. perm_suffix, tool_name = "eval", arguments = {script = "print('auth-root-mcp-eval'); return 42"}}, context_length = 200000}, token)
    local root_mcp_eval_data = decode(root_mcp_eval)
    local root_mcp_users = request("POST", "/_api/sites/" .. perm_site .. "/execute_tool", {name = "call_mcp_tool", args = {server = "lua-root-mcp-" .. perm_suffix, tool_name = "list_users", arguments = json.object()}, context_length = 200000}, token)
    local root_mcp_users_data = decode(root_mcp_users)
    local root_mcp_denied = request("POST", "/_api/sites/" .. perm_site .. "/execute_tool", {name = "call_mcp_tool", args = {server = "lua-root-mcp-" .. perm_suffix, tool_name = "update_site", arguments = {slug = perm_site, name = "unchanged"}}, context_length = 200000}, token)
    local console_api_token = request("POST", "/_api/lua_console", {script = "return 1"}, root_mcp_data and root_mcp_data.token)
    check("Lua console rejects API token", console_api_token and console_api_token.responseCode == 403, console_api_token and console_api_token.body)
    check("root MCP token and config are created", root_mcp_response and root_mcp_id ~= nil and root_mcp_config and root_mcp_config.responseCode == 200, root_mcp_config and root_mcp_config.body)
    check("root MCP exposes fine-grained tools", root_mcp_list and root_mcp_list.responseCode == 200 and has_content(root_mcp_list_data, "list_sites") and has_content(root_mcp_list_data, "create_site") and has_content(root_mcp_list_data, "delete_user"), root_mcp_list and root_mcp_list.body)
    check("root MCP exposes LLM Trace tools", root_mcp_list and root_mcp_list.responseCode == 200
        and has_content(root_mcp_list_data, "list_llm_traces")
        and has_content(root_mcp_list_data, "get_llm_trace")
        and has_content(root_mcp_list_data, "clear_llm_traces"), root_mcp_list and root_mcp_list.body)
    check("root MCP exposes audited management tools", root_mcp_list and root_mcp_list.responseCode == 200
        and has_content(root_mcp_list_data, "clone_site")
        and has_content(root_mcp_list_data, "get_site_logs")
        and has_content(root_mcp_list_data, "list_trash")
        and has_content(root_mcp_list_data, "list_service_connections")
        and has_content(root_mcp_list_data, "get_site_memory_item"), root_mcp_list and root_mcp_list.body)
    check("root MCP list_sites ignores token site ACL", root_mcp_call and root_mcp_call.responseCode == 200
        and has_content(root_mcp_call_data, perm_site) and has_content(root_mcp_call_data, other_site), root_mcp_call and root_mcp_call.body)
    check("root MCP eval returns print and value", root_mcp_eval and root_mcp_eval.responseCode == 200
        and has_content(root_mcp_eval_data, "auth-root-mcp-eval") and has_content(root_mcp_eval_data, "42"), root_mcp_eval and root_mcp_eval.body)
    check("root MCP users tool works with full API token", root_mcp_users and root_mcp_users.responseCode == 200 and type(root_mcp_users_data) == "table", root_mcp_users and root_mcp_users.body)
    check("root MCP write tool works with full API token", root_mcp_denied and root_mcp_denied.responseCode == 200 and not has_content(decode(root_mcp_denied), "scope required"), root_mcp_denied and root_mcp_denied.body)

    local full_suffix = tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
    local full_response = request("POST", "/_api/tokens", {
        name = "lua-full-api-" .. full_suffix,
        permissions = {api = true, sites = {perm_site}},
    }, token)
    local full_data = decode(full_response)
    local full_token = full_data and full_data.token
    local full_id = full_data and full_data.id
    local full_headers = {Authorization = "Bearer " .. tostring(full_token or "")}
    local full_sites = request("GET", "/_api/sites", nil, nil, full_headers)
    local full_config = request("GET", "/_api/config", nil, nil, full_headers)
    local full_invalid_write = request("POST", "/_api/sites", {name = "invalid", slug = "bad full slug"}, nil, full_headers)
    check("full API token is created without scopes", full_response and full_token ~= nil, full_response and full_response.body)
    check("full API token can read Management API", full_sites and full_sites.responseCode == 200, full_sites and full_sites.body)
    check("full API token can access config", full_config and full_config.responseCode == 200, full_config and full_config.body)
    check("full API token reaches write handler without scope denial", full_invalid_write and full_invalid_write.responseCode == 400 and not has_content(decode(full_invalid_write), "scope required"), full_invalid_write and full_invalid_write.body)

    local site_only_response = request("POST", "/_api/tokens", {
        name = "lua-site-only-" .. full_suffix,
        permissions = {api = false, sites = {perm_site}},
    }, token)
    local site_only_data = decode(site_only_response)
    local site_only_token = site_only_data and site_only_data.token
    local site_only_id = site_only_data and site_only_data.id
    local site_only_headers = {Authorization = "Bearer " .. tostring(site_only_token or "")}
    local site_only_api = request("GET", "/_api/sites", nil, nil, site_only_headers)
    local site_only_allowed = request("GET", "/" .. perm_site .. "/", nil, nil, site_only_headers)
    local site_only_denied = request("GET", "/" .. other_site .. "/", nil, nil, site_only_headers)
    check("site-only token is created", site_only_response and site_only_token ~= nil, site_only_response and site_only_response.body)
    check("site-only token cannot access Management API", site_only_api and site_only_api.responseCode == 401, site_only_api and site_only_api.body)
    check("site-only token can access selected site", site_only_allowed and (site_only_allowed.responseCode == 200 or site_only_allowed.responseCode == 302 or site_only_allowed.responseCode == 404), site_only_allowed and site_only_allowed.body)
    check("site-only token denies unselected site", site_only_denied and site_only_denied.responseCode == 403, site_only_denied and site_only_denied.body)

    local escalation = request("POST", "/_api/tokens", {
        name = "lua-site-only-escalation-" .. full_suffix,
        permissions = {api = true, sites = {perm_site}},
    }, nil, site_only_headers)
    local site_escalation = request("POST", "/_api/tokens", {
        name = "lua-site-only-site-escalation-" .. full_suffix,
        permissions = {api = false, sites = {other_site}},
    }, nil, site_only_headers)
    check("site-only token cannot grant Management API", escalation and escalation.responseCode == 401, escalation and escalation.body)
    check("site-only token cannot grant unauthorized site", site_escalation and site_escalation.responseCode == 401, site_escalation and site_escalation.body)

    local legacy_response = request("POST", "/_api/tokens", {
        name = "lua-unrestricted-api-" .. full_suffix,
        permissions = {api = true},
    }, token)
    local legacy_data = decode(legacy_response)
    local legacy_token = legacy_data and legacy_data.token
    local legacy_id = legacy_data and legacy_data.id
    local legacy_list = request("GET", "/_api/sites", nil, nil, {Authorization = "Bearer " .. tostring(legacy_token or "")})
    check("API token without site list is unrestricted", legacy_response and legacy_token ~= nil and legacy_list and legacy_list.responseCode == 200, legacy_response and legacy_response.body)


    if root_mcp_config_before and type(root_mcp_config_before.mcp_servers) == "table" then
        request("PUT", "/_api/config", {mcp_servers = root_mcp_config_before.mcp_servers}, token)
    end
    if root_mcp_id then request("DELETE", "/_api/tokens/" .. tostring(root_mcp_id), nil, token) end
    if scoped_id then request("DELETE", "/_api/tokens/" .. tostring(scoped_id), nil, token) end
    if api_only_id then request("DELETE", "/_api/tokens/" .. tostring(api_only_id), nil, token) end
    if wildcard_id then request("DELETE", "/_api/tokens/" .. tostring(wildcard_id), nil, token) end
    if full_id then request("DELETE", "/_api/tokens/" .. tostring(full_id), nil, token) end
    if site_only_id then request("DELETE", "/_api/tokens/" .. tostring(site_only_id), nil, token) end
    if legacy_id then request("DELETE", "/_api/tokens/" .. tostring(legacy_id), nil, token) end
    request("DELETE", "/_api/sites/" .. perm_site)
    request("DELETE", "/_api/sites/" .. other_site)

    local registration_open = request("PUT", "/_api/config", {registration_open = true}, token)
    check("root can open registration", registration_open and registration_open.responseCode == 200, registration_open and registration_open.body)
    local open_suffix = tostring(os.time())
    local open_user = "lua_open_user_" .. open_suffix
    local open_register = request("POST", "/_api/auth/register", {username = open_user, password = "openpass123"}, false)
    local open_data = decode(open_register)
    local open_token = open_data and open_data.token
    check("registration-open creates second user", open_register and open_register.responseCode == 201 and open_data and open_data.user and open_data.user.role == "user", open_register and open_register.body)
    local registration_closed = request("PUT", "/_api/config", {registration_open = false}, token)
    check("root can close registration", registration_closed and registration_closed.responseCode == 200, registration_closed and registration_closed.body)
    local closed_register = request("POST", "/_api/auth/register", {username = "lua_closed_user_" .. open_suffix, password = "closedpass123"}, false)
    check("closed registration rejects new user", closed_register and closed_register.responseCode == 403, closed_register and closed_register.body)
    local users = request("GET", "/_api/users", nil, token)
    local users_data = decode(users)
    local open_user_id
    if type(users_data) == "table" then
        for _, item in pairs(users_data) do
            if type(item) == "table" and item.username == open_user then open_user_id = item.id end
        end
    end
    check("root user list includes registered user", users and users.responseCode == 200 and open_user_id ~= nil, users and users.body)
    local open_user_login = request("POST", "/_api/auth/login", {username = open_user, password = "openpass123"}, false)
    local open_user_login_data = decode(open_user_login)
    local nonadmin_token = open_user_login_data and open_user_login_data.token or open_token
    local nonadmin_users = request("GET", "/_api/users", nil, nonadmin_token)
    check("non-admin cannot list users", nonadmin_users and nonadmin_users.responseCode == 403, nonadmin_users and nonadmin_users.body)
    if open_user_id then
        local deleted_user = request("DELETE", "/_api/users/" .. tostring(open_user_id), nil, token)
        check("root can delete registered user", deleted_user and deleted_user.responseCode == 200, deleted_user and deleted_user.body)
    end
    local registration_reopened = request("PUT", "/_api/config", {registration_open = true}, token)
    check("registration is restored for following suites", registration_reopened and registration_reopened.responseCode == 200, registration_reopened and registration_reopened.body)

    local logout = request("POST", "/_api/auth/logout", json.object(), token)
    check("logout returns success", logout and logout.responseCode == 200, logout and logout.body)

    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
