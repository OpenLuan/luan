local json = require "fan.json"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local slug = "agent_lua_" .. run_id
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

local function request(method, path, body, auth)
    local headers = {}
    if auth ~= false and token then headers.Cookie = "luan_token=" .. token end
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    local options = {url = base_url .. path, timeout = 30, headers = headers}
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

local function tool(name, args)
    return request("POST", "/_api/sites/" .. slug .. "/execute_tool", {name = name, args = args or json.object()})
end

return function()
print("=== Lua Agent Tools Integration Tests ===")

local login = request("POST", "/_api/auth/login", {username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin", password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"}, false)
local login_data = decode(login)
token = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

local site = request("POST", "/_api/sites", {name = "Lua Agent Tools", slug = slug})
check("create isolated tool site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)

-- JSON null is a scalar sentinel, not an ambiguous empty container.
local null_module = tool("create_file", {path = "module/null_probe.lua", content = [[
local json = require "json"
return {
    inspect = function()
        local value = json.decode('{"value":null,"items":[null],"empty_object":{},"empty_array":[]}')
        return value, json.encode(value)
    end,
    bare = function() return {nested = {}} end,
}
]]})
check("create null module fixture", decode(null_module) and decode(null_module).ok == true)
local null_result = decode(tool("exec_module", {module_name = "null_probe", method_name = "inspect"}))
local null_value = null_result and null_result.results and null_result.results[1]
check("exec_module preserves nested JSON null", null_result and null_result.ok and null_value and null_value.value == json.null and null_value.items[1] == json.null)
local encoded_value = null_result and null_result.results and null_result.results[2]
local encoded_data = type(encoded_value) == "string" and json.decode(encoded_value)
check("sandbox json.encode accepts null and marked empty containers", encoded_data and encoded_data.value == json.null and #encoded_data.empty_array == 0)
local bare_result = decode(tool("exec_module", {module_name = "null_probe", method_name = "bare"}))
check("exec_module still rejects nested bare empty table", bare_result and bare_result.error and bare_result.error:find("ambiguous empty table", 1, true))
local null_handler = tool("create_file", {path = "handle/null_probe.lua", content = 'local json = require "json"\nfunction onGet() return {value = json.null, items = json.array({json.null})} end\n'})
check("create null handler fixture", decode(null_handler) and decode(null_handler).ok == true)
local handler_response = request("GET", "/" .. slug .. "/null_probe")
local handler_value = decode(handler_response)
check("handler return preserves JSON null", handler_response and handler_response.responseCode == 200 and handler_value and handler_value.value == json.null and handler_value.items[1] == json.null)

local http_status = tool("http_request", {url = "/_api/auth/status"})
local http_data = decode(http_status)
check("http_request defaults to fan.http", http_status and http_status.responseCode == 200 and http_data and http_data.status == 200 and http_data.transport ~= "curlimp", http_status and http_status.body)

local fingerprint = tool("http_request", {url = "/_api/auth/status", fingerprint = "chrome150"})
local fingerprint_data = decode(fingerprint)
local fingerprint_text = fingerprint and fingerprint.body or ""
local fingerprint_skip = fingerprint_text:find("curlimp not available", 1, true) ~= nil
check("http_request fingerprint uses curlimp or reports unavailable", fingerprint_skip or (fingerprint and fingerprint.responseCode == 200 and fingerprint_data and fingerprint_data.transport == "curlimp" and fingerprint_data.fingerprint == "chrome150"), fingerprint_text)

-- ssl_verify regression: argument validation + pass-through to HTTP clients.
local bad_ssl = tool("http_request", {url = "/_api/auth/status", ssl_verify = "yes"})
local bad_ssl_text = bad_ssl and bad_ssl.body or ""
check("http_request rejects non-boolean ssl_verify", bad_ssl and bad_ssl.responseCode == 200 and bad_ssl_text:find("ssl_verify must be a boolean", 1, true) ~= nil, bad_ssl_text)

-- In-process spies. They only observe the call when this test runs inside the
-- server process (run_unit.sh http mode / /_test/unit). In CLI mode the tool
-- executes in a separate process, so the capture stays empty and the checks
-- are reported as SKIP instead of failing.
local http_core = require "http_compat"
local fan_captured = {}
local fan_orig_get = http_core.get
http_core.get = function(options)
    if type(options) == "table" and type(options.url) == "string"
        and options.url:find("/_api/auth/status", 1, true) then
        fan_captured[#fan_captured + 1] = options
    end
    return fan_orig_get(options)
end
tool("http_request", {url = "/_api/auth/status"})
tool("http_request", {url = "/_api/auth/status", ssl_verify = true})
http_core.get = fan_orig_get
if #fan_captured >= 2 then
    check("fan.http default ssl_verify disables peer and host checks",
        fan_captured[1].ssl_verifypeer == 0 and fan_captured[1].ssl_verifyhost == 0,
        string.format("ssl_verifypeer=%s ssl_verifyhost=%s",
            tostring(fan_captured[1].ssl_verifypeer), tostring(fan_captured[1].ssl_verifyhost)))
    check("fan.http ssl_verify=true verifies peer and host",
        fan_captured[2].ssl_verifypeer == 1 and fan_captured[2].ssl_verifyhost == 2,
        string.format("ssl_verifypeer=%s ssl_verifyhost=%s",
            tostring(fan_captured[2].ssl_verifypeer), tostring(fan_captured[2].ssl_verifyhost)))
else
    print("SKIP  fan.http ssl_verify pass-through (tool runs in a separate process)")
end

local curlimp_ok, curlimp_mod = pcall(require, "curlimp")
if curlimp_ok and type(curlimp_mod) == "table" and type(curlimp_mod.request) == "function" then
    local ci_captured = {}
    local ci_orig_request = curlimp_mod.request
    curlimp_mod.request = function(options)
        if type(options) == "table" and type(options.url) == "string"
            and options.url:find("/_api/auth/status", 1, true) then
            ci_captured[#ci_captured + 1] = options
        end
        return ci_orig_request(options)
    end
    tool("http_request", {url = "/_api/auth/status", fingerprint = "chrome150", ssl_verify = false})
    tool("http_request", {url = "/_api/auth/status", fingerprint = "chrome150", ssl_verify = true})
    curlimp_mod.request = ci_orig_request
    if #ci_captured >= 2 then
        check("curlimp ssl_verify=false passed through",
            ci_captured[1].ssl_verify == false,
            string.format("ssl_verify=%s", tostring(ci_captured[1].ssl_verify)))
        check("curlimp ssl_verify=true passed through",
            ci_captured[2].ssl_verify == true,
            string.format("ssl_verify=%s", tostring(ci_captured[2].ssl_verify)))
    else
        print("SKIP  curlimp ssl_verify pass-through (tool runs in a separate process)")
    end
else
    print("SKIP  curlimp ssl_verify pass-through (curlimp not available)")
end

local created = tool("create_file", {path = "notes.txt", content = "alpha\nbeta\n"})
local created_data = decode(created)
check("create_file returns ok", created and created.responseCode == 200 and created_data and created_data.ok == true, created and created.body)

local read = tool("read_file", {path = "notes.txt"})
local read_data = decode(read)
local read_text = read and read.body or ""
check("read_file returns saved content", read and read.responseCode == 200 and read_text:find("alpha", 1, true) ~= nil, read and read.body)
check("read_file preserves final newline", read and read_text:sub(-7) == "2\tbeta\n", read and read.body)

local no_final_newline = tool("create_file", {path = "no-final-newline.txt", content = "alpha\nbeta"})
check("create_file writes no-final-newline fixture", no_final_newline and no_final_newline.responseCode == 200, no_final_newline and no_final_newline.body)
local no_final_read = tool("read_file", {path = "no-final-newline.txt"})
local no_final_text = no_final_read and no_final_read.body or ""
check("read_file preserves missing final newline", no_final_read and no_final_text:sub(-6) == "2\tbeta", no_final_read and no_final_read.body)

local reversed_range = tool("read_file", {path = "notes.txt", from_line = 2, to_line = 1})
check("read_file rejects reversed line range", reversed_range and reversed_range.body
    and reversed_range.body:find("from_line must be <= to_line", 1, true) ~= nil, reversed_range and reversed_range.body)

local edited = tool("edit_file", {path = "notes.txt", from_line = 2, to_line = 2, old_content = "beta", new_content = "BETA"})
local edited_data = decode(edited)
check("edit_file returns ok", edited and edited.responseCode == 200 and edited_data and edited_data.ok == true, edited and edited.body)

local after = tool("read_file", {path = "notes.txt"})
local after_content = after and after.body or ""
check("edit_file applies replacement", after and after.responseCode == 200 and after_content:find("BETA", 1, true) ~= nil and not after_content:find("beta", 1, true), after and after.body)

local nested = tool("create_file", {path = "nested/path.txt", content = "nested"})
check("create_file creates nested path", nested and nested.responseCode == 200 and decode(nested) and decode(nested).ok == true, nested and nested.body)
local nested_read = tool("read_file", {path = "nested/path.txt"})
local nested_text = nested_read and nested_read.body or ""
check("nested file is readable", nested_read and nested_read.responseCode == 200 and nested_text:find("nested", 1, true) ~= nil, nested_read and nested_read.body)

local lines = {string.rep("A", 600)}
for i = 1, 2000 do
    lines[#lines + 1] = string.format("line %d %s", i, string.rep("x", 20))
end
local big_content = table.concat(lines, "\n") .. "\n"
local big_created = tool("create_file", {path = "big.txt", content = big_content})
check("create_file accepts large content", big_created and big_created.responseCode == 200 and decode(big_created) and decode(big_created).ok == true, big_created and big_created.body)
local big_read = tool("read_file", {path = "big.txt"})
local big_text = big_read and big_read.body or ""
check("read_file keeps long line prefix when output is under budget", big_text:find("1\t" .. string.rep("A", 600), 1, true) ~= nil and not big_text:find("line 1 truncated", 1, true), big_text:sub(1, 800))
check("read_file marks large output as truncated", big_text:find("[!] output truncated", 1, true) ~= nil, big_text:sub(-400))
local range_response = tool("read_file", {path = "big.txt", from_line = 1, to_line = 1})
local range_text = range_response and range_response.body or ""
check("read_file line range keeps full long line", range_text:find("1\t" .. string.rep("A", 600), 1, true) ~= nil and not range_text:find("[!]", 1, true), range_text:sub(1, 800))
local huge_created = tool("create_file", {path = "huge_line.txt", content = string.rep("H", 50000) .. "\n"})
check("create_file accepts a single huge line", huge_created and huge_created.responseCode == 200 and decode(huge_created) and decode(huge_created).ok == true, huge_created and huge_created.body)
local huge_response = tool("read_file", {path = "huge_line.txt", from_line = 1, to_line = 1})
local huge_text = huge_response and huge_response.body or ""
check("read_file keeps prefix of over-budget line", huge_text:find("1\t" .. string.rep("H", 100), 1, true) ~= nil and huge_text:find("line prefix only", 1, true) ~= nil and not huge_text:find(string.rep("H", 50000), 1, true), huge_text:sub(1, 500))

local duplicate = tool("create_file", {path = "duplicate.txt", content = "same\nmiddle\nsame\n"})
check("create_file prepares duplicate edit case", duplicate and duplicate.responseCode == 200 and decode(duplicate) and decode(duplicate).ok == true, duplicate and duplicate.body)
local duplicate_edit = tool("edit_file", {path = "duplicate.txt", from_line = 2, to_line = 2, old_content = "same", new_content = "DIFF"})
check("edit_file rejects non-unique old_content", duplicate_edit and duplicate_edit.responseCode == 200 and duplicate_edit.body and duplicate_edit.body:find("not unique", 1, true) ~= nil, duplicate_edit and duplicate_edit.body)
local partial = tool("create_file", {path = "partial.txt", content = "aaa X bbb\nother\naaa X bbb\n"})
check("create_file prepares partial edit case", partial and partial.responseCode == 200 and decode(partial) and decode(partial).ok == true, partial and partial.body)
local partial_edit = tool("edit_file", {path = "partial.txt", from_line = 1, to_line = 1, old_content = "X", new_content = "Y"})
check("edit_file rejects mid-line old_content", partial_edit and partial_edit.responseCode == 200 and partial_edit.body and partial_edit.body:find("does not match", 1, true) ~= nil, partial_edit and partial_edit.body)
local partial_after = tool("read_file", {path = "partial.txt"})
local partial_text = partial_after and partial_after.body or ""
check("rejected edit leaves file unchanged", partial_text:find("aaa X bbb", 1, true) ~= nil and not partial_text:find("aaa Y bbb", 1, true), partial_text)

-- Recycle-bin inspection is allowed, but ordinary mutations are not.
local recycled = decode(tool("delete_file", {path = "notes.txt"}))
check("delete_file returns recycle path", recycled and recycled.recycled and recycled.recycle_path, recycled and recycled.recycle_path)
if recycled and recycled.recycle_path then
    local recycle_path = recycled.recycle_path
    local before_trash = tool("read_file", {path = recycle_path})
    check("recycled file remains readable", before_trash and before_trash.body:find("BETA", 1, true), before_trash and before_trash.body)
    for _, path in ipairs({recycle_path, "./" .. recycle_path, ".//./" .. recycle_path, "/" .. recycle_path}) do
        for _, name in ipairs({"edit_file", "create_file", "create_dir"}) do
            local result = decode(tool(name, {path = path, force = true, content = "changed", from_line = 1, to_line = 1, old_content = "alpha", new_content = "changed"}))
            check(name .. " refuses recycle path " .. path, result and result.error == "Files inside .trash are read-only.")
        end
    end
    local after_trash = tool("read_file", {path = recycle_path})
    check("rejected mutations preserve recycled content", before_trash and after_trash and before_trash.body == after_trash.body)
end
local path_policy = require "agent_tools_fs_util"
local policy_base = "/fixture/workspace"
for _, path in ipairs({".trash", ".//./.trash/item", "/fixture//workspace/./.trash/item", "/fixture/workspace/other/../.trash/item"}) do
    check("normalized recycle path protected " .. path, path_policy.is_trash_path(path, policy_base))
end
for _, path in ipairs({".trash-copy/item", "nested/.trash/item", "/fixture/other/item"}) do
    check("ordinary path remains allowed " .. path, not path_policy.is_trash_path(path, policy_base))
end
local ordinary = decode(tool("create_file", {path = ".trash-copy/notes.txt", content = "ordinary"}))
check("similar directory name is writable", ordinary and ordinary.ok)

-- Inspect real archives, not just the export command's exclusion string.
local archive_helpers = require "api_helpers"
for _, endpoint in ipairs({"/_api/sites/" .. slug .. "/download", "/_api/backup"}) do
    local archive = request(endpoint == "/_api/backup" and "POST" or "GET", endpoint)
    local members, archive_error
    if archive and archive.responseCode == 200 and archive.body then
        local archive_path = "/tmp/luan_archive_" .. run_id .. ".tar.gz"
        local file = io.open(archive_path, "wb")
        if file then
            file:write(archive.body)
            file:close()
            members, archive_error = archive_helpers.run_shell("tar tzf " .. archive_path, {timeout = 30})
            os.remove(archive_path)
        end
    end
    check("archive contains slug recycle bin " .. endpoint,
        members and members:find(slug .. "/.trash/notes.txt", 1, true), archive_error or members)
    if endpoint == "/_api/backup" then
        check("workspace archive excludes deleted whole-site bin", members and not members:match("^%.trash/") and not members:find("\n.trash/", 1, true), members)
    end
end

request("DELETE", "/_api/sites/" .. slug)
print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
