local fan_http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local slug = "mcp_gh_lua_" .. run_id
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

local function call_tool(name, args, context_length)
    local payload = {name = name, args = args or json.object()}
    if context_length then payload.context_length = context_length end
    return request("POST", "/_api/sites/" .. slug .. "/execute_tool", payload)
end

local function call_gh(tool_name, arguments)
    return call_tool("call_mcp_tool", {server = "gh", tool_name = tool_name, arguments = arguments or json.object()})
end

local function text(value)
    if type(value) == "string" then return value end
    if type(value) ~= "table" then return tostring(value or "") end
    local out = {}
    for _, item in pairs(value) do table.insert(out, text(item)) end
    return table.concat(out, " ")
end

local function error_text(response)
    return text(decode(response) or (response and response.body) or "")
end

return function()
print("=== Lua GitHub CLI MCP Integration Tests ===")

local login = request("POST", "/_api/auth/login", {
    username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin",
    password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123",
}, false)
local login_data = decode(login)
token = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

local site = request("POST", "/_api/sites", {name = "Lua GitHub MCP", slug = slug})
check("create isolated GH MCP site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)
local configured = request("PUT", "/_api/config", {mcp_servers = {{name = "gh", transport = "gh", allowed_slugs = {slug}}}})
check("configure gh MCP server", configured and configured.responseCode == 200, configured and configured.body)

local listed = call_tool("list_mcp_tools", {server = "gh"}, 200000)
local listed_data = decode(listed)
local tools = listed_data and (listed_data.tools or (listed_data.result and listed_data.result.tools))
check("list_mcp_tools succeeds", listed and listed.responseCode == 200 and type(tools) == "table", listed and listed.body)
check("gh MCP exposes at least 12 tools", type(tools) == "table" and #tools >= 12, listed and listed.body)
for _, tool_name in ipairs({"gh_auth_status", "gh_repo_view", "gh_pr_list", "gh_pr_view", "gh_pr_create", "gh_pr_comment", "gh_issue_list", "gh_issue_view", "gh_issue_create", "gh_issue_comment", "gh_run_list", "gh_api"}) do
    check("gh MCP exposes " .. tool_name, text(listed_data):find(tool_name, 1, true) ~= nil, listed and listed.body)
end

local traversal = call_gh("gh_auth_status", {dir = "../.."})
local traversal_text = error_text(traversal)
check("GH dir traversal is rejected", traversal_text:lower():find("traversal", 1, true) ~= nil or traversal_text:lower():find("invalid", 1, true) ~= nil or traversal_text:lower():find("error", 1, true) ~= nil, traversal_text)

local absolute = call_gh("gh_auth_status", {dir = "/tmp"})
local absolute_text = error_text(absolute)
check("GH absolute dir is rejected", absolute_text:lower():find("relative", 1, true) ~= nil or absolute_text:lower():find("invalid", 1, true) ~= nil or absolute_text:lower():find("error", 1, true) ~= nil, absolute_text)

local missing_pr_body = call_gh("gh_pr_comment", {pr = "1"})
local missing_pr_text = error_text(missing_pr_body)
check("gh_pr_comment requires body", missing_pr_text:lower():find("body", 1, true) ~= nil or missing_pr_text:lower():find("error", 1, true) ~= nil, missing_pr_text)

local missing_issue_body = call_gh("gh_issue_comment", {issue = "1"})
local missing_issue_text = error_text(missing_issue_body)
check("gh_issue_comment requires body", missing_issue_text:lower():find("body", 1, true) ~= nil or missing_issue_text:lower():find("error", 1, true) ~= nil, missing_issue_text)

local get_body = call_gh("gh_api", {path = "user", method = "GET", body = "{}"})
local get_body_text = error_text(get_body)
check("gh_api GET rejects body", get_body_text:lower():find("body", 1, true) ~= nil or get_body_text:lower():find("error", 1, true) ~= nil, get_body_text)

local query_path = call_gh("gh_api", {path = "search/code?q=LlmImageUploadMessage+org:DAS"})
local query_text = error_text(query_path)
check("gh_api accepts query-string path", query_text:lower():find("invalid api path", 1, true) == nil, query_text)

local post_paginate = call_gh("gh_api", {path = "repos/o/r", method = "POST", paginate = true, body = "{}"})
local post_paginate_text = error_text(post_paginate)
check("gh_api rejects POST with paginate", post_paginate_text:lower():find("paginate", 1, true) ~= nil or post_paginate_text:lower():find("error", 1, true) ~= nil, post_paginate_text)

local auth_status = call_gh("gh_auth_status")
local auth_text = error_text(auth_status)
check("gh_auth_status returns content or auth hint", auth_text ~= "", auth_text)

request("DELETE", "/_api/sites/" .. slug)
print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
