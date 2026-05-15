local json = require "fan.json"
local http = require "fan.http"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local token

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function decode(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function request(method, path, body, auth_token)
    local headers = {}
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    if auth_token then headers.Cookie = "luan_token=" .. auth_token end
    local options = {url = base_url .. path, timeout = 30, headers = headers}
    if body ~= nil then options.body = json.encode(body) end
    local ok, response = pcall(http[string.lower(method)], options)
    if not ok then return nil, response end
    return response
end

return function()
    print("=== Lua Site Agent HTTP Tests ===")

    local login = request("POST", "/_api/auth/login", {
        username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin",
        password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123",
    })
    local login_data = decode(login)
    token = login_data and login_data.token or nil
    check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)
    if not token then
        print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
        return false
    end

    local path = "/_api/sites/__workspace_agent__/chat"
    local unauthenticated = request("POST", path, {connect = true})
    check("unauthenticated workspace-agent request is rejected", unauthenticated and unauthenticated.responseCode == 401, unauthenticated and unauthenticated.body)

    local cookie = "luan_token=" .. token
    local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
    local admin_name = "site_agent_admin_" .. run_id
    local user_name = "site_agent_user_" .. run_id
    local admin_created = request("POST", "/_api/users", {username = admin_name, password = "site_agent_admin_password", role = "admin"}, token)
    local user_created = request("POST", "/_api/users", {username = user_name, password = "site_agent_user_password", role = "user"}, token)
    check("root can create site-agent admin fixture", admin_created and (admin_created.responseCode == 201 or admin_created.responseCode == 409), admin_created and admin_created.body)
    check("root can create site-agent user fixture", user_created and (user_created.responseCode == 201 or user_created.responseCode == 409), user_created and user_created.body)

    local function login_as(username, password)
        local response = request("POST", "/_api/auth/login", {username = username, password = password})
        local data = decode(response)
        return response, data and data.token or nil
    end
    local admin_login, admin_token = login_as(admin_name, "site_agent_admin_password")
    local user_login, user_token = login_as(user_name, "site_agent_user_password")
    check("site-agent admin fixture login returns token", admin_login and admin_login.responseCode == 200 and admin_token ~= nil, admin_login and admin_login.body)
    check("site-agent user fixture login returns token", user_login and user_login.responseCode == 200 and user_token ~= nil, user_login and user_login.body)

    local function check_role(role, role_token)
        local role_cookie = "luan_token=" .. role_token
        local role_clear = request("POST", path, {clear = true}, role_token)
        check(role .. " can clear workspace-agent session", role_clear and role_clear.responseCode == 200, role_clear and role_clear.body)
        local role_message = request("POST", path, {messages = {{role = "user", content = "list all sites"}}}, role_token)
        check(role .. " receives expected no-AI response", role_message and role_message.responseCode == 400, role_message and role_message.body)
        local role_stop = request("POST", path .. "/stop", {session_id = "nonexistent-" .. role}, role_token)
        check(role .. " can stop a nonexistent session", role_stop and role_stop.responseCode == 200, role_stop and role_stop.body)
        return role_cookie
    end

    check_role("root", token)
    if admin_token then check_role("admin", admin_token) end
    if user_token then check_role("user", user_token) end

    local clear = request("POST", path, {clear = true}, token)
    check("workspace-agent clear returns success", clear and clear.responseCode == 200, clear and clear.body)

    local message = request("POST", path, {messages = {{role = "user", content = "list all sites"}}}, token)
    check("workspace-agent message without AI config returns 400", message and message.responseCode == 400, message and message.body)

    local stop = request("POST", path .. "/stop", {session_id = "nonexistent"}, token)
    check("workspace-agent stop without session is a no-op", stop and stop.responseCode == 200, stop and stop.body)

    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
