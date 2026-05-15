local fan_http = require "fan.http"
local json = require "fan.json"

local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local slug = "slug_access_" .. run_id
local token
local passed, failed = 0, 0

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function request(method, path, body, auth)
    local headers = {}
    if auth ~= false and token then headers["Authorization"] = "Bearer " .. token end
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    local options = {url = base_url .. path, timeout = 40, headers = headers}
    if body ~= nil then options.body = json.encode(body) end
    local ok, response = pcall(fan_http[string.lower(method)], options)
    if not ok then return nil, response end
    return response
end

local function decode(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function find_item(items, key, value)
    for _, item in ipairs(items or {}) do
        if item[key] == value then return item end
    end
    return nil
end

return function()
    local login = request("POST", "/_api/auth/login", {
        username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "test",
        password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "test",
    }, false)
    local login_data = decode(login)
    token = login_data and login_data.token or nil
    check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

    local created = request("POST", "/_api/sites", {name = "Slug Access Test", slug = slug})
    check("create isolated site", created and (created.responseCode == 201 or created.responseCode == 409), created and created.body)

    local skill_file = request("POST", "/_api/sites/" .. slug .. "/files", {
        path = ".skills/qa-skill/SKILL.md",
        content = "---\nname: qa-skill\ndescription: QA skill for slug access\n---\n# QA skill\n",
    })
    check("create skill fixture", skill_file and (skill_file.responseCode == 201 or skill_file.responseCode == 200), skill_file and skill_file.body)

    local token_name = "slug-access-token-" .. run_id
    local token_create = request("POST", "/_api/tokens", {
        name = token_name,
        permissions = {api = true, sites = json.array()}
    })
    local token_data = decode(token_create)
    local token_id = token_data and token_data.id
    check("create API token", token_create and token_create.responseCode == 200 and token_id ~= nil, token_create and token_create.body)

    local access = request("GET", "/_api/slugs/" .. slug .. "/access")
    local access_data = decode(access)
    check("access returns resource lists", access and access.responseCode == 200
        and type(access_data and access_data.api_tokens) == "table"
        and type(access_data and access_data.mcp_servers) == "table"
        and type(access_data and access_data.service_connections) == "table", access and access.body)

    local token_item = find_item(access_data and access_data.api_tokens, "id", token_id)
    check("API token is listed", token_item ~= nil, access and access.body)
    local token_grant = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        api_tokens = {{id = token_id, allowed = true}},
    })
    check("API token grant succeeds", token_grant and token_grant.responseCode == 200, token_grant and token_grant.body)
    local token_after_grant = find_item(decode(request("GET", "/_api/slugs/" .. slug .. "/access")).api_tokens, "id", token_id)
    check("API token is enabled after grant", token_after_grant and token_after_grant.allowed == true, json.encode(token_after_grant or json.object()))
    local token_revoke = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        api_tokens = {{id = token_id, allowed = false}},
    })
    check("API token revoke succeeds", token_revoke and token_revoke.responseCode == 200, token_revoke and token_revoke.body)
    local token_after_revoke = find_item(decode(request("GET", "/_api/slugs/" .. slug .. "/access")).api_tokens, "id", token_id)
    check("API token is disabled after revoke", token_after_revoke and token_after_revoke.allowed == false, json.encode(token_after_revoke or json.object()))

    local all_token_create = request("POST", "/_api/tokens", {
        name = "slug-access-all-" .. run_id,
        permissions = {api = true, sites = {"*"}}
    })
    local all_token_data = decode(all_token_create)
    local all_token_id = all_token_data and all_token_data.id
    local all_token_item = find_item(decode(request("GET", "/_api/slugs/" .. slug .. "/access")).api_tokens, "id", all_token_id)
    check("All sites token is marked read-only", all_token_item and all_token_item.all_sites == true, json.encode(all_token_item or json.object()))
    local all_token_revoke = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        api_tokens = {{id = all_token_id, allowed = false}},
    })
    check("All sites token cannot be partially revoked", all_token_revoke and all_token_revoke.responseCode == 400, all_token_revoke and all_token_revoke.body)

    local builtin = find_item(access_data and access_data.mcp_servers, "name", "git")
    check("builtin git is listed", builtin ~= nil, access and access.body)
    check("builtin git is enabled by default for a new site", builtin and builtin.allowed == true, access and access.body)
    local mcp_grant = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        mcp_servers = {{name = "git", allowed = true}},
    })
    check("builtin MCP grant succeeds", mcp_grant and mcp_grant.responseCode == 200, mcp_grant and mcp_grant.body)
    local mcp_after_grant = find_item(decode(request("GET", "/_api/slugs/" .. slug .. "/access")).mcp_servers, "name", "git")
    check("builtin MCP is enabled after grant", mcp_after_grant and mcp_after_grant.allowed == true, json.encode(mcp_after_grant or json.object()))
    local mcp_revoke = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        mcp_servers = {{name = "git", allowed = false}},
    })
    check("builtin MCP revoke succeeds", mcp_revoke and mcp_revoke.responseCode == 200, mcp_revoke and mcp_revoke.body)
    local mcp_after_revoke = find_item(decode(request("GET", "/_api/slugs/" .. slug .. "/access")).mcp_servers, "name", "git")
    check("builtin MCP is disabled after revoke", mcp_after_revoke and mcp_after_revoke.allowed == false, json.encode(mcp_after_revoke or json.object()))
    local config_before = decode(request("GET", "/_api/config"))
    local servers_before = config_before and config_before.mcp_servers
    if type(servers_before) == "table" then
        local custom_name = "slug-access-custom-" .. run_id
        local servers_test = json.array()
        for _, server in ipairs(servers_before) do table.insert(servers_test, server) end
        table.insert(servers_test, {name = custom_name, transport = "stdio", command = "/definitely-missing-mcp-command", allowed_slugs = json.array()})
        local configured_custom = request("PUT", "/_api/config", {mcp_servers = servers_test})
        check("configure non-builtin MCP", configured_custom and configured_custom.responseCode == 200, configured_custom and configured_custom.body)
        local denied_custom = request("POST", "/_api/sites/" .. slug .. "/execute_tool", {name = "list_mcp_tools", args = {server = custom_name}})
        check("non-builtin MCP is denied before connect", denied_custom and not tostring(denied_custom.body):find("connect failed", 1, true), denied_custom and denied_custom.body)
        local custom_grant = request("PUT", "/_api/slugs/" .. slug .. "/access", {mcp_servers = {{name = custom_name, allowed = true}}})
        check("non-builtin MCP grant succeeds", custom_grant and custom_grant.responseCode == 200, custom_grant and custom_grant.body)
        local allowed_custom = request("POST", "/_api/sites/" .. slug .. "/execute_tool", {name = "list_mcp_tools", args = {server = custom_name}})
        check("non-builtin MCP reaches connection after grant", allowed_custom and tostring(allowed_custom.body):find("connect failed", 1, true) ~= nil, allowed_custom and allowed_custom.body)
        request("PUT", "/_api/config", {mcp_servers = servers_before})
    else
        print("SKIP  no global MCP config available")
    end

    local connection_name = "slug-access-ssh-" .. run_id
    local connection_create = request("POST", "/_api/service-connections", {
        name = connection_name, type = "ssh", host = "127.0.0.1", port = 22,
        username = "qa", password = "not-used-in-test", allowed_slugs = json.array()
    })
    local connection_data = decode(connection_create)
    local connection_id = connection_data and connection_data.id
    check("create service connection", connection_create and connection_create.responseCode == 201 and connection_id ~= nil, connection_create and connection_create.body)
    if connection_id then
        local connection_grant = request("PUT", "/_api/slugs/" .. slug .. "/access", {
            service_connections = {{id = connection_id, allowed = true}},
        })
        check("service connection grant succeeds", connection_grant and connection_grant.responseCode == 200, connection_grant and connection_grant.body)
        local connection_after_grant = find_item(decode(request("GET", "/_api/slugs/" .. slug .. "/access")).service_connections, "id", connection_id)
        check("service connection is enabled after grant", connection_after_grant and connection_after_grant.allowed == true, json.encode(connection_after_grant or json.object()))
        local connection_revoke = request("PUT", "/_api/slugs/" .. slug .. "/access", {
            service_connections = {{id = connection_id, allowed = false}},
        })
        check("service connection revoke succeeds", connection_revoke and connection_revoke.responseCode == 200, connection_revoke and connection_revoke.body)
        local connection_after_revoke = find_item(decode(request("GET", "/_api/slugs/" .. slug .. "/access")).service_connections, "id", connection_id)
        check("service connection is disabled after revoke", connection_after_revoke and connection_after_revoke.allowed == false, json.encode(connection_after_revoke or json.object()))
        request("DELETE", "/_api/service-connections/" .. tostring(connection_id))
    end

    local skill = access_data and access_data.skills and access_data.skills[1]
    if skill then
        local granted = request("PUT", "/_api/slugs/" .. slug .. "/access", {
            skills = {{path = skill.path, allowed = true}},
        })
        check("skill grant succeeds", granted and granted.responseCode == 200, granted and granted.body)
        local after_grant = decode(request("GET", "/_api/slugs/" .. slug .. "/access"))
        local granted_skill = find_item(after_grant and after_grant.skills, "path", skill.path)
        check("skill is enabled after grant", granted_skill and granted_skill.allowed == true, json.encode(after_grant or json.object()))
        local revoked = request("PUT", "/_api/slugs/" .. slug .. "/access", {
            skills = {{path = skill.path, allowed = false}},
        })
        check("skill revoke succeeds", revoked and revoked.responseCode == 200, revoked and revoked.body)
    else
        print("SKIP  no discoverable skills in QA")
    end

    if token_id then request("DELETE", "/_api/tokens/" .. tostring(token_id)) end
    if all_token_id then request("DELETE", "/_api/tokens/" .. tostring(all_token_id)) end
    request("DELETE", "/_api/sites/" .. slug)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
