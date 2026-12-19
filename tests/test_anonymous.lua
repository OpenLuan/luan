local json = require "fan.json"
local fan_http = require "fan.http"

return function()
    local passed, failed = 0, 0
    local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
    local run_id = tostring(os.time())
    local username = "lua_anon_" .. run_id
    local slug = "lua_public_" .. run_id
    local root_token
    local anon_token
    local anon_id

    local function check(name, condition, detail)
        if condition then
            passed = passed + 1
            print("PASS  " .. name)
        else
            failed = failed + 1
            print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
        end
    end
    local function request(method, path, body, token, no_redirect)
        local headers = {}
        if token then headers.Cookie = "luan_token=" .. token end
        if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
        local options = {url = base_url .. path, timeout = 30, headers = headers}
        if no_redirect then options.follow_redirects = false end
        if body ~= nil then
            local encoded_ok, encoded = pcall(json.encode, body)
            if not encoded_ok then return nil, encoded end
            options.body = encoded
        end
        local ok, response = pcall(fan_http[string.lower(method)], options)
        return ok and response or nil
    end
    local function decode(response)
        if not response or not response.body then return nil end
        local ok, value = pcall(json.decode, response.body)
        return ok and value or nil
    end
    local function status(path, token)
        local response = request("GET", path, nil, token, true)
        return response and response.responseCode or 0, response
    end

    local user = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
    local password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
    local login = request("POST", "/_api/auth/login", {username = user, password = password})
    local login_data = decode(login)
    root_token = login_data and login_data.token
    check("anonymous root login", login and login.responseCode == 200 and root_token ~= nil, login and login.body)

    local unset = request("PUT", "/_api/config", {anonymous_user_id = 0}, root_token)
    check("clear anonymous user config", unset and unset.responseCode == 200, unset and unset.body)
    local root_code = status("/", nil)
    check("root redirects when anonymous user is unset", root_code == 302, tostring(root_code))

    local created = request("POST", "/_api/users", {username = username, password = "pass123", role = "user"}, root_token)
    check("create anonymous public user", created and (created.responseCode == 200 or created.responseCode == 201 or created.responseCode == 409), created and created.body)
    local anon_login = request("POST", "/_api/auth/login", {username = username, password = "pass123"})
    local anon_data = decode(anon_login)
    anon_token = anon_data and anon_data.token
    anon_id = anon_data and (anon_data.id or anon_data.user and anon_data.user.id)
    if not anon_id then
        local users = decode(request("GET", "/_api/users", nil, root_token))
        if type(users) == "table" then
            for _, item in pairs(users) do
                if type(item) == "table" and item.username == username then anon_id = item.id end
            end
        end
    end
    check("anonymous user login returns token and id", anon_login and anon_login.responseCode == 200 and anon_token ~= nil and anon_id ~= nil, anon_login and anon_login.body)

    local site = request("POST", "/_api/sites", {name = "Lua Public Site", slug = slug}, root_token)
    check("create public site for anonymous user", site and (site.responseCode == 200 or site.responseCode == 201 or site.responseCode == 409), site and site.body)
    local handler = request("POST", "/_api/sites/" .. slug .. "/files", {path = "handle/hello.lua", content = "function onGet(req, resp) return {public=true, path=req.path} end"}, anon_token)
    check("write anonymous public handler", handler and (handler.responseCode == 200 or handler.responseCode == 201), handler and handler.body)
    local static_file = request("POST", "/_api/sites/" .. slug .. "/files", {path = "static/index.html", content = "<h1>public home</h1>"}, anon_token)
    check("write anonymous public static file", static_file and (static_file.responseCode == 200 or static_file.responseCode == 201), static_file and static_file.body)
    local public = request("GET", "/" .. slug .. "/hello", nil, anon_token)
    local public_data = decode(public)
    check("public handler works with auth", public and public.responseCode == 200 and public_data and public_data.public == true, public and public.body)

    local anon_site_pref = request("PUT", "/_api/user/prefs", {root_redirect = slug}, anon_token)
    check("set anonymous public root redirect", anon_site_pref and anon_site_pref.responseCode == 200, anon_site_pref and anon_site_pref.body)

    local invalid = request("PUT", "/_api/config", {anonymous_user_id = 999999}, root_token)
    check("unknown anonymous user is rejected", invalid and invalid.responseCode == 400, invalid and invalid.body)
    local configured = request("PUT", "/_api/config", {anonymous_user_id = anon_id}, root_token)
    check("valid anonymous user is accepted", configured and configured.responseCode == 200, configured and configured.body)
    local config = decode(request("GET", "/_api/config", nil, root_token))
    check("config exposes anonymous user id", config and tostring(config.anonymous_user_id) == tostring(anon_id), json.encode(config or json.object()))

    local public_without_auth = request("GET", "/" .. slug .. "/hello")
    local public_without_data = decode(public_without_auth)
    check("public site works without cookie", public_without_auth and public_without_auth.responseCode == 200 and public_without_data and public_without_data.public == true, public_without_auth and public_without_auth.body)
    local root_public_code = status("/", nil)
    check("anonymous root redirect serves public site", root_public_code == 200, tostring(root_public_code))
    local admin_code = status("/_admin", nil)
    local admin_slash_code = status("/_admin/", nil)
    check("admin remains protected", admin_code == 302 or admin_slash_code == 302, tostring(admin_code) .. " / " .. tostring(admin_slash_code))
    local agent_code = status("/_agent", nil)
    check("agent remains protected", agent_code == 302, tostring(agent_code))
    local missing_code = status("/no_such_anon_site", nil)
    check("missing anonymous site redirects to login", missing_code == 302, tostring(missing_code))

    local cleared = request("PUT", "/_api/config", {anonymous_user_id = 0}, root_token)
    check("clearing anonymous user restores redirect", cleared and cleared.responseCode == 200 and status("/", nil) == 302, cleared and cleared.body)
    request("DELETE", "/_api/sites/" .. slug, nil, anon_token)
    request("DELETE", "/_api/users/" .. username, nil, root_token)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
