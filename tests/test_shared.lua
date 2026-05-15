local http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
local token
local slug = "lua_shared_" .. tostring(os.time())

local function check(name, condition, detail)
    if condition then passed = passed + 1; print("PASS  " .. name)
    else failed = failed + 1; print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or "")) end
end
local function req(method, path, body)
    local headers = {}
    if token then headers.Cookie = "luan_token=" .. token end
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    local o = {url = base_url .. path, timeout = 30, headers = headers}
    if body ~= nil then o.body = json.encode(body) end
    local ok, r = pcall(http[string.lower(method)], o)
    return ok and r or nil
end
local function text(r)
    return r and (r.body or "") or ""
end

return function()
    local user = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
    local pass = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
    local login = req("POST", "/_api/auth/login", {username = user, password = pass})
    local ok_login = false
    if login and login.body then
        local ok, value = pcall(json.decode, login.body)
        if ok and value and value.token then token = value.token; ok_login = true end
    end
    check("shared login", login and login.responseCode == 200 and ok_login, login and login.body)

    local site = req("POST", "/_api/sites", {name = "Lua Shared", slug = slug})
    check("create shared site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)
    local first = req("POST", "/_api/shared/files", {path = "lua_shared_hello.txt", content = "shared content"})
    check("create shared file", first and (first.responseCode == 200 or first.responseCode == 201), first and first.body)
    local second = req("POST", "/_api/shared/files", {path = "lua_shared_hello.txt", content = "second", no_overwrite = true})
    check("no-overwrite renames shared file", second and (second.responseCode == 200 or second.responseCode == 201), second and second.body)

    local read = req("GET", "/_api/sites/" .. slug .. "/files/.shared/lua_shared_hello.txt")
    check("read shared file through site API", read and read.responseCode == 200 and text(read):find("shared content", 1, true) ~= nil, read and read.body)
    local traversal = req("GET", "/_api/sites/" .. slug .. "/files/.shared/../../etc/passwd")
    check("shared path traversal is blocked", traversal and (traversal.responseCode == 400 or traversal.responseCode == 404), traversal and traversal.body)
    local bad_write = req("POST", "/_api/shared/files", {path = "../../../etc/lua_shared_evil", content = "no"})
    check("shared write traversal is blocked", bad_write and bad_write.responseCode == 400, bad_write and bad_write.body)
    req("DELETE", "/_api/sites/" .. slug)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
