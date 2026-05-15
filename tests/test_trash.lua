local http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
local token
local slug = "lua_trash_" .. tostring(os.time())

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
local function decode(r)
    if not r or not r.body then return nil end
    local ok, v = pcall(json.decode, r.body)
    return ok and v or nil
end

return function()
    local user = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
    local pass = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
    local login = req("POST", "/_api/auth/login", {username = user, password = pass})
    local ld = decode(login)
    token = ld and ld.token
    check("trash login", login and login.responseCode == 200 and token ~= nil, login and login.body)
    local site = req("POST", "/_api/sites", {name = "Lua Trash", slug = slug})
    check("create trash site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)
    local file = req("POST", "/_api/sites/" .. slug .. "/files", {path = "handle/hello.lua", content = "function onGet(req, resp) return {ok=true} end"})
    check("write trash test handler", file and (file.responseCode == 200 or file.responseCode == 201), file and file.body)

    local deleted = req("DELETE", "/_api/sites/" .. slug)
    local dd = decode(deleted)
    check("delete site enters trash", deleted and deleted.responseCode == 200 and dd and dd.trash_name ~= nil, deleted and deleted.body)
    local trash = req("GET", "/_api/trash")
    local trash_data = decode(trash)
    local rows = trash_data
    if type(trash_data) == "table" and type(trash_data.items) == "table" then rows = trash_data.items end
    check("list trash responds", trash and trash.responseCode == 200 and type(rows) == "table", trash and trash.body)
    local trash_name = dd and dd.trash_name
    local found = false
    if type(rows) == "table" then
        for _, item in pairs(rows) do
            if type(item) == "table" and (item.trash_name == trash_name or item.name == trash_name) then found = true end
        end
    end
    check("deleted site appears in trash", found, trash and trash.body)

    local restored = req("POST", "/_api/trash/" .. tostring(trash_name) .. "/restore", json.object())
    check("restore site from trash", restored and restored.responseCode == 200, restored and restored.body)
    local site_again = req("GET", "/_api/sites/" .. slug)
    check("restored site is listed", site_again and site_again.responseCode == 200, site_again and site_again.body)
    local deleted_again = req("DELETE", "/_api/sites/" .. slug)
    local dd2 = decode(deleted_again)
    local trash2 = dd2 and dd2.trash_name or trash_name
    local purged = req("DELETE", "/_api/trash/" .. tostring(trash2))
    check("permanently delete trash item", purged and (purged.responseCode == 200 or purged.responseCode == 204), purged and purged.body)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
