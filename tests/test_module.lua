local json = require "fan.json"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local token = nil
local slug = "module_lua_test"
local base_url = os.getenv("BASE_URL") or ""

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function request(method, path, body)
    local options = {url = base_url .. path, timeout = 20, headers = {}}
    if token then options.headers.Cookie = "luan_token=" .. token end
    if body ~= nil then
        options.headers["Content-Type"] = "application/json; charset=utf-8"
        local encoded_ok, encoded = pcall(json.encode, body)
        if not encoded_ok then return nil, encoded end
        options.body = encoded
    end
    local ok, response = pcall(fan_http[string.lower(method)], options)
    return ok and response or nil
end

local function body_json(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function write_file(path, content)
    return request("POST", "/_api/sites/" .. slug .. "/files", {path = path, content = content})
end

local function update_file(path, content)
    return request("PUT", "/_api/sites/" .. slug .. "/files/" .. path, {content = content})
end

return function()
print("=== Lua Module Tests ===")
local login = request("POST", "/_api/auth/login", {
    username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin",
    password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123",
})
local login_data = body_json(login)
token = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

local site = request("POST", "/_api/sites", {name = "Module Lua Test", slug = slug})
check("create test site", site and (site.responseCode == 201 or site.responseCode == 200 or site.responseCode == 409), site and site.body)

local module_content = [[local M = {}
function M.greet(name) return "Hello, " .. tostring(name) .. "!" end
function M.add(a, b) return a + b end
function M.concat(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end
    return table.concat(parts, " ")
end
return M]]
local created = write_file("module/utils.lua", module_content)
check("create module file", created and created.responseCode == 201, created and created.body)

local handler = [[local utils = require("utils")
function onGet(req, resp)
    return {greeting = utils.greet("world"), sum = utils.add(10, 20)}
end]]
local handler_result = write_file("handle/use_mod.lua", handler)
check("create module handler", handler_result and (handler_result.responseCode == 201 or handler_result.responseCode == 200), handler_result and handler_result.body)
local invoked = request("GET", "/" .. slug .. "/use_mod")
local invoked_data = body_json(invoked)
check("handler requires module", invoked and invoked.responseCode == 200 and invoked_data and invoked_data.greeting == "Hello, world!", invoked and invoked.body)
check("module function adds", invoked_data and invoked_data.sum == 30, invoked and invoked.body)

local bad_handler = [[function onGet(req, resp)
    local ok, err = pcall(require, "nonexistent")
    return {ok = ok, err = tostring(err)}
end]]
write_file("handle/bad_req.lua", bad_handler)
local bad = request("GET", "/" .. slug .. "/bad_req")
local bad_data = body_json(bad)
check("missing module is rejected", bad and bad.responseCode == 200 and bad_data and bad_data.ok == false, bad and bad.body)
check("missing module explains sandbox", bad_data and bad_data.err and bad_data.err:find("not available in sandbox", 1, true) ~= nil, bad and bad.body)

    local invalid_handler = [[function onGet(req, resp)
    local ok, err = pcall(require, "../escape")
    return {ok = ok, err = tostring(err)}
end]]
    local invalid_handler_result = write_file("handle/invalid_req.lua", invalid_handler)
    local invalid_response = request("GET", "/" .. slug .. "/invalid_req")
    local invalid_data = body_json(invalid_response)
    check("require with path traversal is blocked", invalid_handler_result and invalid_response and invalid_response.responseCode == 200 and invalid_data and invalid_data.ok == false, invalid_response and invalid_response.body)

local dependency = write_file("module/helper.lua", "local M = {}\nfunction M.double(x) return x * 2 end\nreturn M")
local caller = write_file("module/caller.lua", "local h = require(\"helper\")\nlocal M = {}\nfunction M.quad(x) return h.double(h.double(x)) end\nreturn M")
check("create dependent modules", dependency and caller and dependency.responseCode == 201 and caller.responseCode == 201, caller and caller.body)
write_file("handle/dep.lua", "local c = require(\"caller\")\nfunction onGet() return {result = c.quad(3)} end")
local dep = request("GET", "/" .. slug .. "/dep")
local dep_data = body_json(dep)
check("module dependencies resolve", dep and dep.responseCode == 200 and dep_data and dep_data.result == 12, dep and dep.body)

local self_module = write_file("module/json.lua", [[local builtin = require("fan.json")
local M = {}
function M.to_json(value) return builtin.encode(value) end
return M]])
    local self_handler = write_file("handle/selfref.lua", [[local json_module = require("json")
function onGet(req, resp) return {result = json_module.to_json({a = 1})} end]])
    local self_response = request("GET", "/" .. slug .. "/selfref")
    local self_data = body_json(self_response)
    check("module name json loads site module", self_module and self_handler and self_response and self_response.responseCode == 200 and self_data and tostring(self_data.result):find('"a":1', 1, true) ~= nil, self_response and self_response.body)

    local function exec_module(module_name, method_name, args)
        return request("POST", "/_api/sites/" .. slug .. "/exec_module", {
            module_name = module_name,
            method_name = method_name,
            args = args or json.array(),
        })
    end
    local exec_greet = body_json(exec_module("utils", "greet", {"Lua"}))
    local exec_add = body_json(exec_module("utils", "add", {1.5, 2.5}))
    local exec_concat = body_json(exec_module("utils", "concat", {"hello", "world", 123}))
    check("exec_module greet returns result", exec_greet and exec_greet.result == "Hello, Lua!", json.encode(exec_greet or json.object()))
    check("exec_module add accepts numbers", exec_add and tonumber(exec_add.result) == 4, json.encode(exec_add or json.object()))
    check("exec_module concat accepts mixed args", exec_concat and exec_concat.result == "hello world 123", json.encode(exec_concat or json.object()))
    local exec_missing_module = body_json(exec_module("noexist", "foo"))
    local exec_missing_method = body_json(exec_module("utils", "nonexistent"))
    local exec_invalid = body_json(exec_module("../escape", "foo"))
    check("exec_module missing module returns error", exec_missing_module and exec_missing_module.error ~= nil, json.encode(exec_missing_module or json.object()))
    check("exec_module missing method returns error", exec_missing_method and exec_missing_method.error ~= nil, json.encode(exec_missing_method or json.object()))
    check("exec_module invalid module returns error", exec_invalid and exec_invalid.error ~= nil, json.encode(exec_invalid or json.object()))

    local utils_v2 = [[local M = {}
function M.greet(name) return "Hi, " .. tostring(name) .. "!" end
function M.add(a, b) return a + b end
function M.concat(...) local parts = {}; for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end; return table.concat(parts, " ") end
return M]]
    update_file("module/utils.lua", utils_v2)
    local exec_v2 = body_json(exec_module("utils", "greet", {"v2"}))
    check("module cache invalidates after edit", exec_v2 and exec_v2.result == "Hi, v2!", json.encode(exec_v2 or json.object()))
    local cache_handler = write_file("handle/mod_cache.lua", [[local utils = require("utils")
function onGet(req, resp) return {msg = utils.greet("test")} end]])
    local cache_response = request("GET", "/" .. slug .. "/mod_cache")
    local cache_data = body_json(cache_response)
    check("handler uses updated module", cache_handler and cache_data and cache_data.msg == "Hi, test!", cache_response and cache_response.body)

    local utils_v3 = utils_v2:gsub("Hi, ", "Hey ")
    update_file("module/utils.lua", utils_v3)
    local cache_response_v3 = request("GET", "/" .. slug .. "/mod_cache")
    local cache_data_v3 = body_json(cache_response_v3)
    check("handler sees second module update", cache_data_v3 and cache_data_v3.msg == "Hey test!", cache_response_v3 and cache_response_v3.body)

    local hot_v1 = write_file("handle/hot.lua", "function onGet(req, resp) return {version = 1} end")
    local hot_response_v1 = request("GET", "/" .. slug .. "/hot")
    local hot_data_v1 = body_json(hot_response_v1)
    check("handler version one works", hot_v1 and hot_data_v1 and hot_data_v1.version == 1, hot_response_v1 and hot_response_v1.body)
    update_file("handle/hot.lua", "function onGet(req, resp) return {version = 2} end")
    local hot_response_v2 = request("GET", "/" .. slug .. "/hot")
    local hot_data_v2 = body_json(hot_response_v2)
    check("handler edit takes effect immediately", hot_data_v2 and hot_data_v2.version == 2, hot_response_v2 and hot_response_v2.body)

    local helper_v2 = "local M = {}\nfunction M.double(x) return x * 3 end\nreturn M"
    update_file("module/helper.lua", helper_v2)
    local dep_response_v2 = request("GET", "/" .. slug .. "/dep")
    local dep_data_v2 = body_json(dep_response_v2)
    check("dependent module sees updated dependency", dep_data_v2 and dep_data_v2.result == 27, dep_response_v2 and dep_response_v2.body)

    local exec_target = [[function onGet(req, resp)
    return {val = "original"}
end
function compute()
    return "original_compute"
end]]
    local exec_target_result = write_file("handle/exec_target.lua", exec_target)
    local exec_target_response = request("GET", "/" .. slug .. "/exec_target")
    check("exec target handler is available", exec_target_result and exec_target_response and exec_target_response.responseCode == 200, exec_target_response and exec_target_response.body)
    local exec_latest = body_json(exec_module("utils", "greet", {"exec"}))
    check("exec_module uses latest module version after second edit", exec_latest and exec_latest.result == "Hey exec!", json.encode(exec_latest or json.object()))

    local cleanup = request("DELETE", "/_api/sites/" .. slug)
    check("cleanup test site", cleanup and (cleanup.responseCode == 200 or cleanup.responseCode == 204 or cleanup.responseCode == 404), cleanup and cleanup.body)

    print("  Total: " .. tostring(passed + failed) .. " | Passed: " .. tostring(passed) .. " | Failed: " .. tostring(failed))
    return failed == 0
end

