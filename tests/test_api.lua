local json = require "fan.json"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local token
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
local run_id = os.getenv("TEST_RUN_ID") or tostring(os.time())
local slug = "api_lua_" .. run_id:gsub("[^%w_]", "_")

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function request(method, path, body, auth, no_redirect)
    local headers = {}
    if auth ~= false and token then headers.Cookie = "luan_token=" .. token end
    if body ~= nil then
        headers["Content-Type"] = "application/json; charset=utf-8"
    end
    local options = {url = base_url .. path, timeout = 30, headers = headers}
    if no_redirect then options.follow_redirects = false end
    if body ~= nil then options.body = json.encode(body) end
    local fn = fan_http[string.lower(method)]
    if not fn then return nil, "unsupported method" end
    local ok, response = pcall(fn, options)
    if not ok then return nil, response end
    return response
end

local function body_json(response)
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

local function write_file(path, content)
    return request("POST", "/_api/sites/" .. slug .. "/files", {path = path, content = content})
end

local function delete_site(name)
    if name then request("DELETE", "/_api/sites/" .. name) end
end

return function()
print("=== Lua API Integration Tests ===")

local login = request("POST", "/_api/auth/login", {username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin", password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"}, false)
local login_data = body_json(login)
token = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

local root_unauth = request("GET", "/", nil, false, true)
check("unauthenticated root redirects", root_unauth and root_unauth.responseCode == 302, root_unauth and root_unauth.responseCode)
local root_auth = request("GET", "/")
check("authenticated root is served", root_auth and root_auth.responseCode == 200, root_auth and root_auth.responseCode)

local created = request("POST", "/_api/sites", {name = "Lua API Test", slug = slug})
local created_data = body_json(created)
check("create site returns 201", created and created.responseCode == 201, created and created.body)
check("created site has requested slug", created_data and created_data.slug == slug, created and created.body)

local duplicate = request("POST", "/_api/sites", {name = "Duplicate", slug = slug})
check("duplicate slug returns 409", duplicate and duplicate.responseCode == 409, duplicate and duplicate.responseCode)

local sites = request("GET", "/_api/sites")
local sites_data = body_json(sites)
local found_site = false
if type(sites_data) == "table" then
    for _, site in pairs(sites_data) do
        if type(site) == "table" and site.slug == slug then found_site = true end
    end
end
check("site list includes created site", found_site, sites and sites.body)

local got = request("GET", "/_api/sites/" .. slug)
local got_data = body_json(got)
check("get site returns created site", got and got.responseCode == 200 and got_data and got_data.name == "Lua API Test", got and got.body)

local handler = write_file("handle/hello.lua", "function onGet(req, resp) return {msg='hello'} end")
check("create handler returns 201", handler and handler.responseCode == 201, handler and handler.body)
local route = request("GET", "/" .. slug .. "/hello")
local route_data = body_json(route)
check("dynamic route returns 200", route and route.responseCode == 200, route and route.body)
check("dynamic route returns JSON", route_data and route_data.msg == "hello", route and route.body)

local prefix = write_file("handle/user.lua", "function onGet(req, resp) return {path=req.path} end")
check("create prefix handler", prefix and (prefix.responseCode == 201 or prefix.responseCode == 200), prefix and prefix.body)
local exact = request("GET", "/" .. slug .. "/user")
local nested = request("GET", "/" .. slug .. "/user/1/posts")
local missing = request("GET", "/" .. slug .. "/missing/1")
local exact_data = body_json(exact)
check("exact handler route works", exact and exact.responseCode == 200 and exact_data and exact_data.path == "/" .. slug .. "/user", exact and exact.body)
check("prefix handler route works", nested and nested.responseCode == 200, nested and nested.responseCode)
check("unknown prefix returns 404", missing and missing.responseCode == 404, missing and missing.responseCode)

local static = write_file("static/page.html", "<h1>Lua Hello</h1>")
check("create static file returns 201", static and static.responseCode == 201, static and static.body)
local static_response = request("GET", "/" .. slug .. "/page.html")
check("static file is served", static_response and static_response.responseCode == 200 and static_response.body and static_response.body:find("Lua Hello", 1, true) ~= nil, static_response and static_response.body)

local files = request("GET", "/_api/sites/" .. slug .. "/files")
check("file listing includes handle", files and files.responseCode == 200 and files.body and files.body:find("handle", 1, true) ~= nil, files and files.body)
local read_file = request("GET", "/_api/sites/" .. slug .. "/files/handle/hello.lua")
check("read file returns source", read_file and read_file.responseCode == 200 and read_file.body and read_file.body:find("onGet", 1, true) ~= nil, read_file and read_file.body)
local updated = request("PUT", "/_api/sites/" .. slug .. "/files/handle/hello.lua", {content = "function onGet(req, resp) return {msg='updated'} end"})
check("update file returns 200", updated and updated.responseCode == 200, updated and updated.body)
local updated_route = request("GET", "/" .. slug .. "/hello")
local updated_data = body_json(updated_route)
check("updated handler is reloaded", updated_data and updated_data.msg == "updated", updated_route and updated_route.body)

local nested = write_file("docs/readme.txt", "hello rename")
check("create nested file", nested and nested.responseCode == 201, nested and nested.body)
local renamed_file = request("POST", "/_api/sites/" .. slug .. "/files/docs/readme.txt/rename", {new_path = "docs/README.md"})
local renamed_file_data = body_json(renamed_file)
check("rename file returns new path", renamed_file and renamed_file.responseCode == 200 and renamed_file_data and renamed_file_data.path == "docs/README.md", renamed_file and renamed_file.body)
local old_file = request("GET", "/_api/sites/" .. slug .. "/files/docs/readme.txt")
local new_file = request("GET", "/_api/sites/" .. slug .. "/files/docs/README.md")
check("old renamed path is gone", old_file and old_file.responseCode == 404, old_file and old_file.body)
check("renamed file preserves content", new_file and new_file.responseCode == 200 and new_file.body and new_file.body:find("hello rename", 1, true) ~= nil, new_file and new_file.body)
local archive_created = request("POST", "/_api/sites/" .. slug .. "/files", {path = "archive", is_dir = true})
local moved = request("POST", "/_api/sites/" .. slug .. "/files/docs/README.md/rename", {new_path = "archive/README.md"})
check("move file into directory succeeds", archive_created and (archive_created.responseCode == 201 or archive_created.responseCode == 409) and moved and moved.responseCode == 200, moved and moved.body)
local conflict_file = write_file("archive/other.txt", "conflict")
local conflict_move = request("POST", "/_api/sites/" .. slug .. "/files/archive/README.md/rename", {new_path = "archive/other.txt"})
check("rename existing destination returns conflict", conflict_file and conflict_file.responseCode == 201 and conflict_move and conflict_move.responseCode == 409, conflict_move and conflict_move.body)
local traversal_move = request("POST", "/_api/sites/" .. slug .. "/files/archive/README.md/rename", {new_path = "../escape.txt"})
check("rename path traversal is rejected", traversal_move and traversal_move.responseCode == 400, traversal_move and traversal_move.body)

local chinese_file = write_file("中文 文件.txt", "chinese content")
check("create UTF-8 filename", chinese_file and chinese_file.responseCode == 201, chinese_file and chinese_file.body)
local chinese_read = request("GET", "/_api/sites/" .. slug .. "/files/%E4%B8%AD%E6%96%87%20%E6%96%87%E4%BB%B6.txt")
check("read URL-encoded UTF-8 filename", chinese_read and chinese_read.responseCode == 200 and chinese_read.body and chinese_read.body:find("chinese content", 1, true) ~= nil, chinese_read and chinese_read.body)
local chinese_rename = request("POST", "/_api/sites/" .. slug .. "/files/%E4%B8%AD%E6%96%87%20%E6%96%87%E4%BB%B6.txt/rename", {new_path = "中文重命名.txt"})
check("rename URL-encoded UTF-8 filename", chinese_rename and chinese_rename.responseCode == 200, chinese_rename and chinese_rename.body)
local spaced_file = write_file("my docs/hello world.txt", "space content")
check("create filename with spaces", spaced_file and spaced_file.responseCode == 201, spaced_file and spaced_file.body)
local spaced_read = request("GET", "/_api/sites/" .. slug .. "/files/my%20docs/hello%20world.txt")
check("read URL-encoded spaced filename", spaced_read and spaced_read.responseCode == 200 and spaced_read.body and spaced_read.body:find("space content", 1, true) ~= nil, spaced_read and spaced_read.body)

local env_file = write_file(".env", "APP_NAME=lua-test\nVERSION=1.0")
check("create env file returns 201", env_file and env_file.responseCode == 201, env_file and env_file.body)
local env_read = request("GET", "/_api/sites/" .. slug .. "/files/.env")
check("read env file preserves content", env_read and env_read.responseCode == 200 and env_read.body and env_read.body:find("APP_NAME", 1, true) ~= nil, env_read and env_read.body)

local agents_file = request("GET", "/_api/sites/" .. slug .. "/files/AGENTS.md")
local agents_data = body_json(agents_file)
check("site workspace creates root AGENTS.md", agents_file and agents_file.responseCode == 200 and agents_data and agents_data.content == "", agents_file and agents_file.body)
local agents_write = write_file("AGENTS.md", "Site-specific instructions")
check("write root AGENTS.md", agents_write and (agents_write.responseCode == 201 or agents_write.responseCode == 200), agents_write and agents_write.body)

local whoami = write_file("handle/whoami.lua", "function onGet(req, resp) return {username=req.user and req.user.username} end")
check("create authenticated handler", whoami and (whoami.responseCode == 201 or whoami.responseCode == 200), whoami and whoami.body)
local noauth = request("GET", "/" .. slug .. "/whoami", nil, false, true)
check("site handler without auth redirects", noauth and noauth.responseCode == 302, noauth and noauth.responseCode)
local auth_route = request("GET", "/" .. slug .. "/whoami")
local auth_data = body_json(auth_route)
check("site handler receives req.user", auth_route and auth_route.responseCode == 200 and auth_data and auth_data.username == (os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"), auth_route and auth_route.body)

local reorder_suffix = tostring(os.time())
local reorder_a = "lua_re_a_" .. reorder_suffix
local reorder_b = "lua_re_b_" .. reorder_suffix
local reorder_a_created = request("POST", "/_api/sites", {name = "Lua Reorder A", slug = reorder_a})
local reorder_b_created = request("POST", "/_api/sites", {name = "Lua Reorder B", slug = reorder_b})
local sidebar = {folders = {{id = "lua-folder-" .. reorder_suffix, name = "Lua Group", collapsed = false}}, root = {{type = "folder", id = "lua-folder-" .. reorder_suffix}}, children = {}}
sidebar.children["lua-folder-" .. reorder_suffix] = {reorder_b, reorder_a}
local reordered = request("POST", "/_api/sites/reorder", {slugs = {reorder_b, reorder_a}, sidebar = sidebar})
check("sites reorder returns success", reorder_a_created and reorder_b_created and reordered and reordered.responseCode == 200, reordered and reordered.body)
local reordered_sites = request("GET", "/_api/sites")
local order_a, order_b
local reordered_data = body_json(reordered_sites)
if type(reordered_data) == "table" then
    for _, item in pairs(reordered_data) do
        if type(item) == "table" and item.slug == reorder_a then order_a = tonumber(item.sort_order or 0) end
        if type(item) == "table" and item.slug == reorder_b then order_b = tonumber(item.sort_order or 0) end
    end
end
check("sites reorder persists requested order", order_a ~= nil and order_b ~= nil and order_b < order_a, reordered_sites and reordered_sites.body)
local saved_prefs = request("GET", "/_api/user/prefs")
check("sites reorder saves sidebar prefs", saved_prefs and saved_prefs.responseCode == 200 and has_content(body_json(saved_prefs), "Lua Group"), saved_prefs and saved_prefs.body)
local bad_reorder = request("POST", "/_api/sites/reorder", {slugs = {"lua_missing_site_" .. reorder_suffix}})
check("sites reorder rejects unknown slug", bad_reorder and bad_reorder.responseCode == 400, bad_reorder and bad_reorder.body)
request("DELETE", "/_api/sites/" .. reorder_a)
request("DELETE", "/_api/sites/" .. reorder_b)

local prefs = request("PUT", "/_api/user/prefs", {timezone = "Asia/Shanghai"})
local prefs_data = body_json(prefs)
check("update timezone returns 200", prefs and prefs.responseCode == 200, prefs and prefs.body)
check("timezone is saved", prefs_data and prefs_data.timezone == "Asia/Shanghai", prefs and prefs.body)
local config = request("GET", "/_api/config")
local config_data = body_json(config)
check("config returns saved timezone", config_data and config_data.timezone == "Asia/Shanghai", config and config.body)
local confirm_on = request("PUT", "/_api/config", {file_manager = {confirm_unsupported_files = true}})
local confirm_on_config = body_json(request("GET", "/_api/config"))
check("unsupported-file confirmation can be enabled", confirm_on and confirm_on.responseCode == 200 and confirm_on_config and confirm_on_config.file_manager and confirm_on_config.file_manager.confirm_unsupported_files == true, confirm_on and confirm_on.body)
local confirm_off = request("PUT", "/_api/config", {file_manager = {confirm_unsupported_files = false}})
local confirm_off_config = body_json(request("GET", "/_api/config"))
check("unsupported-file confirmation can be disabled", confirm_off and confirm_off.responseCode == 200 and confirm_off_config and confirm_off_config.file_manager and confirm_off_config.file_manager.confirm_unsupported_files == false, confirm_off and confirm_off.body)
local invalid_confirm = request("PUT", "/_api/config", {file_manager = {confirm_unsupported_files = "false"}})
check("non-boolean unsupported-file confirmation is rejected", invalid_confirm and invalid_confirm.responseCode == 400, invalid_confirm and invalid_confirm.body)
request("PUT", "/_api/config", {file_manager = {confirm_unsupported_files = true}})
request("PUT", "/_api/user/prefs", {timezone = "UTC"})

local renamed = request("PUT", "/_api/sites/" .. slug, {slug = slug .. "_renamed", name = "Renamed Lua API Test"})
local renamed_data = body_json(renamed)
local renamed_slug = slug .. "_renamed"
check("rename site returns updated site", renamed and renamed.responseCode == 200 and renamed_data and renamed_data.slug == renamed_slug, renamed and renamed.body)
local old_site = request("GET", "/_api/sites/" .. slug)
local new_site = request("GET", "/_api/sites/" .. renamed_slug)
check("old slug is gone", old_site and old_site.responseCode == 404, old_site and old_site.responseCode)
check("new slug is accessible", new_site and new_site.responseCode == 200, new_site and new_site.body)
local invalid = request("PUT", "/_api/sites/" .. renamed_slug, {slug = "bad slug!"})
check("invalid slug returns 400", invalid and invalid.responseCode == 400, invalid and invalid.responseCode)

local deleted = request("DELETE", "/_api/sites/" .. renamed_slug .. "/files/handle/hello.lua")
local deleted_data = body_json(deleted)
check("delete file moves to recycle bin", deleted and deleted.responseCode == 200 and deleted_data
    and deleted_data.recycled == true and deleted_data.recycle_path == ".trash/hello.lua", deleted and deleted.body)
local blocked_trash_delete = request("DELETE", "/_api/sites/" .. renamed_slug .. "/files/.trash/hello.lua")
check("recycle bin items cannot be deleted directly", blocked_trash_delete and blocked_trash_delete.responseCode == 400, blocked_trash_delete and blocked_trash_delete.body)
local cleared_trash = request("POST", "/_api/sites/" .. renamed_slug .. "/trash/clear", json.object())
local cleared_data = body_json(cleared_trash)
check("empty recycle bin clears moved file", cleared_trash and cleared_trash.responseCode == 200
    and cleared_data and cleared_data.ok == true and (cleared_data.cleared or 0) >= 1, cleared_trash and cleared_trash.body)
local gone = request("GET", "/" .. renamed_slug .. "/hello")
check("deleted route returns 404", gone and gone.responseCode == 404, gone and gone.responseCode)
delete_site(renamed_slug)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
