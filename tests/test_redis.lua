local fan_http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local username = "redis_lua_" .. tostring(os.time())
local password = "pass123456"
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

local function request(method, path, body, bearer)
    local headers = {}
    if bearer then headers.Authorization = "Bearer " .. bearer end
    if body ~= nil then
        headers["Content-Type"] = "application/json; charset=utf-8"
    end
    local options = {url = base_url .. path, timeout = 20, headers = headers}
    if body ~= nil then options.body = json.encode(body) end
    local fn = fan_http[string.lower(method)]
    local ok, response = pcall(fn, options)
    if not ok then return nil, response end
    return response
end

local function data(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

return function()
print("=== Lua Redis Integration Tests ===")

local registered = request("POST", "/_api/auth/register", {username = username, password = password})
local registered_data = data(registered)
token = registered_data and registered_data.token or nil
check("register returns token", registered and (registered.responseCode == 200 or registered.responseCode == 201) and token ~= nil, registered and registered.body)

local me = request("GET", "/_api/auth/me", nil, token)
local me_data = data(me)
check("registered token resolves user", me and me.responseCode == 200 and me_data and me_data.username == username, me and me.body)

local login = request("POST", "/_api/auth/login", {username = username, password = password})
local login_data = data(login)
local token2 = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token2 ~= nil, login and login.body)
local me2 = request("GET", "/_api/auth/me", nil, token2)
check("login token is valid", me2 and me2.responseCode == 200, me2 and me2.body)

local exclusive = request("POST", "/_api/auth/login", {username = username, password = password, exclusive = true})
local exclusive_data = data(exclusive)
local token3 = exclusive_data and exclusive_data.token or nil
check("exclusive login returns token", exclusive and exclusive.responseCode == 200 and token3 ~= nil, exclusive and exclusive.body)
local old_me = request("GET", "/_api/auth/me", nil, token2)
check("exclusive login invalidates old token", old_me and old_me.responseCode == 401, old_me and old_me.responseCode)
local new_me = request("GET", "/_api/auth/me", nil, token3)
check("exclusive login token remains valid", new_me and new_me.responseCode == 200, new_me and new_me.body)

local login4 = request("POST", "/_api/auth/login", {username = username, password = password})
local login4_data = data(login4)
local token4 = login4_data and login4_data.token or nil
local logout = request("POST", "/_api/auth/logout", {all = true}, token4)
local logout_data = data(logout)
check("logout all returns ok", logout and logout.responseCode == 200 and logout_data and logout_data.ok == true, logout and logout.body)
local after_logout = request("GET", "/_api/auth/me", nil, token4)
check("logout all invalidates token", after_logout and after_logout.responseCode == 401, after_logout and after_logout.responseCode)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
