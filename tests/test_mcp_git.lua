local fan_http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local slug = "mcp_git_lua_" .. run_id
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

local function call_mcp(tool_name, arguments)
    return call_tool("call_mcp_tool", {
        server = "git",
        tool_name = tool_name,
        arguments = arguments or json.object(),
    })
end

local function has_error(value)
    if type(value) ~= "table" then return false end
    if value.error ~= nil or value.isError == true then return true end
    if value.ok == false then return true end
    for _, item in pairs(value) do
        if type(item) == "table" and has_error(item) then return true end
    end
    return false
end

local function tool_ok(response)
    local value = decode(response)
    return response and response.responseCode == 200 and value and not has_error(value), value
end

local function text(value)
    if type(value) == "string" then return value end
    if type(value) ~= "table" then return tostring(value or "") end
    local out = {}
    for _, item in pairs(value) do table.insert(out, text(item)) end
    return table.concat(out, " ")
end

local function result_text(value)
    if type(value) == "string" then return value end
    if type(value) ~= "table" then return "" end
    for _, key in ipairs({"result", "output", "content", "data", "value"}) do
        if value[key] ~= nil then return result_text(value[key]) end
    end
    return text(value)
end

local function contains(value, needle)
    return text(value):find(needle, 1, true) ~= nil
end

local function error_text(response)
    return text(decode(response) or (response and response.body) or "")
end

return function()
print("=== Lua Git MCP Integration Tests ===")

local login = request("POST", "/_api/auth/login", {
    username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin",
    password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123",
}, false)
local login_data = decode(login)
token = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

local site = request("POST", "/_api/sites", {name = "Lua Git MCP", slug = slug})
check("create isolated MCP site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)

local configured = request("PUT", "/_api/config", {mcp_servers = {{name = "git", transport = "git", allowed_slugs = {slug}}}})
check("configure git MCP server", configured and configured.responseCode == 200, configured and configured.body)

local listed = call_tool("list_mcp_tools", {server = "git"}, 200000)
local listed_data = decode(listed)
local tools = listed_data and (listed_data.tools or (listed_data.result and listed_data.result.tools))
check("list_mcp_tools succeeds", listed and listed.responseCode == 200 and type(tools) == "table", listed and listed.body)
check("git MCP exposes at least 33 tools", type(tools) == "table" and #tools >= 33, listed and listed.body)
for _, tool_name in ipairs({"git_switch", "git_clone", "git_reset", "git_rebase", "git_merge", "git_cherry_pick", "git_revert", "git_tag", "git_add", "git_rm", "git_blame", "git_reflog", "git_clean", "git_rev_parse", "git_worktree", "git_bisect", "git_grep", "git_ls_files", "git_describe", "git_shortlog", "git_mv", "git_restore", "git_submodule"}) do
    check("git MCP exposes " .. tool_name, contains(listed_data, tool_name), listed and listed.body)
end
check("git_branch exposes set_upstream", contains(listed_data, "set_upstream"), listed and listed.body)

local branch_upstream_missing = call_mcp("git_branch", {action = "set_upstream", name = "feature"})
check("git_branch set_upstream requires upstream", contains(error_text(branch_upstream_missing), "upstream"), branch_upstream_missing and branch_upstream_missing.body)
local push_upstream_missing = call_mcp("git_remote", {action = "push", set_upstream = true})
check("git_remote set_upstream requires branch", contains(error_text(push_upstream_missing), "branch"), push_upstream_missing and push_upstream_missing.body)

local initialized, initialized_data = tool_ok(call_mcp("git_init"))
check("git_init succeeds", initialized, initialized_data)

local email = call_mcp("git_config", {key = "user.email", value = "lua-mcp@example.com"})
local name = call_mcp("git_config", {key = "user.name", value = "Lua MCP Test"})
check("git_config email succeeds", tool_ok(email), email and email.body)
check("git_config name succeeds", tool_ok(name), name and name.body)

local created = call_tool("create_file", {path = "mcp-note.txt", content = "created by Lua MCP test\n"})
local created_data = decode(created)
check("create_file prepares git content", created and created.responseCode == 200 and created_data and created_data.ok == true, created and created.body)

local commit, commit_data = tool_ok(call_mcp("git_commit", {message = "Lua MCP initial commit", paths = {"mcp-note.txt"}}))
check("git_commit succeeds", commit, commit_data)
check("git_commit mentions commit", contains(commit_data, "Lua MCP initial commit"), commit_data)

local log, log_data = tool_ok(call_mcp("git_log", {path = "mcp-note.txt"}))
check("git_log succeeds", log, log_data)
check("git_log contains Lua commit", contains(log_data, "Lua MCP initial commit"), log_data)

local status, status_data = tool_ok(call_mcp("git_status"))
check("git_status succeeds", status, status_data)

local current_branch, current_branch_data = tool_ok(call_mcp("git_rev_parse", {abbrev_ref = true}))
local original_branch = result_text(current_branch_data)
original_branch = original_branch:gsub("%s+$", "")
check("git_rev_parse returns current branch", current_branch and original_branch ~= "", current_branch_data)

local tracking_branch = "lua-upstream-" .. run_id
local tracking_created, tracking_created_data = tool_ok(call_mcp("git_branch", {action = "create", name = tracking_branch, start_point = "HEAD"}))
check("git_branch creates tracking test branch", tracking_created, tracking_created_data)
local switched_original_before_remote, switched_original_before_remote_data = tool_ok(call_mcp("git_switch", {branch = original_branch}))
check("git_switch returns before remote test", switched_original_before_remote, switched_original_before_remote_data)

local remote_clone, remote_clone_data = tool_ok(call_mcp("git_clone", {url = ".", dest = "lua-upstream-remote-" .. run_id}))
check("git_clone prepares local upstream remote", remote_clone, remote_clone_data)
local remote_name = "local-upstream"
local remote_path = "lua-upstream-remote-" .. run_id
local remote_added, remote_added_data = tool_ok(call_mcp("git_remote", {
    action = "add",
    remote = remote_name,
    url = remote_path,
}))
check("git_remote adds local upstream remote", remote_added, remote_added_data)
local seeded_remote, seeded_remote_data = tool_ok(call_mcp("git_remote", {
    action = "push",
    remote = remote_name,
    branch = tracking_branch,
}))
check("git_remote seeds local upstream branch", seeded_remote, seeded_remote_data)
local tracking_set, tracking_set_data = tool_ok(call_mcp("git_branch", {
    action = "set_upstream",
    name = tracking_branch,
    upstream = remote_name .. "/" .. tracking_branch,
}))
check("git_branch set_upstream succeeds", tracking_set, tracking_set_data)
local switched_tracking, switched_tracking_data = tool_ok(call_mcp("git_switch", {branch = tracking_branch}))
check("git_switch enters tracking test branch", switched_tracking, switched_tracking_data)
local tracking_status, tracking_status_data = tool_ok(call_mcp("git_status"))
check("git_branch set_upstream configures tracking", tracking_status
    and contains(tracking_status_data, "## " .. tracking_branch .. "..." .. remote_name .. "/" .. tracking_branch), tracking_status_data)
local switched_original_after_branch_upstream, switched_original_after_branch_upstream_data = tool_ok(call_mcp("git_switch", {branch = original_branch}))
check("git_switch returns after branch upstream test", switched_original_after_branch_upstream, switched_original_after_branch_upstream_data)
local pushed_upstream, pushed_upstream_data = tool_ok(call_mcp("git_remote", {
    action = "push",
    remote = remote_name,
    branch = tracking_branch,
    set_upstream = true,
}))
check("git_remote push set_upstream succeeds", pushed_upstream, pushed_upstream_data)
local switched_pushed_tracking, switched_pushed_tracking_data = tool_ok(call_mcp("git_switch", {branch = tracking_branch}))
check("git_switch enters pushed tracking branch", switched_pushed_tracking, switched_pushed_tracking_data)
local pushed_status, pushed_status_data = tool_ok(call_mcp("git_status"))
check("git_remote push set_upstream configures tracking", pushed_status
    and contains(pushed_status_data, "## " .. tracking_branch .. "..." .. remote_name .. "/" .. tracking_branch), pushed_status_data)
local switched_original, switched_original_data = tool_ok(call_mcp("git_switch", {branch = original_branch}))
check("git_switch returns after upstream tests", switched_original, switched_original_data)

local switch_branch = "lua-switch-" .. run_id
local switched, switched_data = tool_ok(call_mcp("git_switch", {branch = switch_branch, create = true, start_point = "HEAD"}))
check("git_switch creates and switches branch", switched, switched_data)
local switched_status, switched_status_data = tool_ok(call_mcp("git_status"))
check("git_switch branch is active", switched_status and contains(switched_status_data, switch_branch), switched_status_data)
local switch_back, switch_back_data = tool_ok(call_mcp("git_switch", {branch = original_branch}))
check("git_switch switches back", switch_back, switch_back_data)
local bad_start, bad_start_data = call_mcp("git_switch", {branch = "another-branch", start_point = "HEAD"})
check("git_switch rejects start_point without create", bad_start and bad_start.responseCode == 200 and contains(decode(bad_start), "requires create=true"), bad_start_data)
local bad_branch, bad_branch_data = call_mcp("git_switch", {branch = "bad branch"})
local bad_branch_text = error_text(bad_branch):lower()
check("git_switch rejects unsafe branch", bad_branch ~= nil
    and (not tool_ok(bad_branch)
        or bad_branch_text:find("invalid", 1, true) ~= nil
        or bad_branch_text:find("unsafe", 1, true) ~= nil
        or bad_branch_text:find("error", 1, true) ~= nil), bad_branch_data)

local escape_status = call_mcp("git_status", {dir = "../.."})
local escape_status_data = decode(escape_status)
check("git_status blocks parent traversal", escape_status and escape_status.responseCode == 200 and contains(escape_status_data, "traversal"), escape_status and escape_status.body)
local absolute_status = call_mcp("git_status", {dir = "/tmp"})
check("git_status blocks absolute path outside workspace", absolute_status and absolute_status.responseCode == 200 and not tool_ok(absolute_status), absolute_status and absolute_status.body)

local worktree_list = call_mcp("git_worktree", {action = "list"})
check("git_worktree list succeeds", tool_ok(worktree_list), worktree_list and worktree_list.body)
local worktree_add = call_mcp("git_worktree", {action = "add", path = "lua-wt", branch = "lua-wt-branch", detach = false})
local worktree_add_value = decode(worktree_add)
check("git_worktree add succeeds", tool_ok(worktree_add), worktree_add and worktree_add.body)
check("git_worktree add reports workspace path", contains(worktree_add_value, "lua-wt"), worktree_add and worktree_add.body)
local worktree_log = call_mcp("git_log", {count = 3, dir = "lua-wt"})
check("git_log works through worktree path", tool_ok(worktree_log), worktree_log and worktree_log.body)
local worktree_remove = call_mcp("git_worktree", {action = "remove", path = "lua-wt"})
check("git_worktree remove succeeds", tool_ok(worktree_remove), worktree_remove and worktree_remove.body)
local worktree_escape = call_mcp("git_worktree", {action = "add", path = "../escape-wt"})
local worktree_escape_data = decode(worktree_escape)
check("git_worktree blocks parent traversal", worktree_escape and worktree_escape.responseCode == 200 and contains(worktree_escape_data, "traversal"), worktree_escape and worktree_escape.body)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
