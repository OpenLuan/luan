local json = require "fan.json"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local slug = "memory_lua_" .. run_id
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

local function execute_tool(name, args)
    return request("POST", "/_api/sites/" .. slug .. "/execute_tool", {name = name, args = args or json.object()})
end

local function has_content(value, text)
    if type(value) == "string" then return value:find(text, 1, true) ~= nil end
    if type(value) ~= "table" then return false end
    for _, item in pairs(value) do
        if has_content(item, text) then return true end
    end
    return false
end

return function()
print("=== Lua Memory / Todo Integration Tests ===")

local login = request("POST", "/_api/auth/login", {username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin", password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"}, false)
local login_data = decode(login)
token = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

local site = request("POST", "/_api/sites", {name = "Lua Memory Todo", slug = slug})
check("create isolated test site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)

local created = request("POST", "/_api/sites/" .. slug .. "/memory", {key = "stable-key", category = "constraint", importance = 5, content = "Keep this durable"})
local created_data = decode(created)
local memory_id = created_data and created_data.item and created_data.item.id
check("memory HTTP create succeeds", created and created.responseCode == 200 and memory_id ~= nil, created and created.body)

local listed = request("GET", "/_api/sites/" .. slug .. "/memory")
local listed_data = decode(listed)
check("memory HTTP list includes content", listed and listed.responseCode == 200 and has_content(listed_data, "Keep this durable"), listed and listed.body)

local upsert = request("POST", "/_api/sites/" .. slug .. "/memory", {key = "stable-key", category = "constraint", importance = 5, content = "Updated durable value"})
local upsert_data = decode(upsert)
check("memory key upsert keeps id", upsert and upsert.responseCode == 200 and upsert_data and upsert_data.item and upsert_data.item.id == memory_id, upsert and upsert.body)

local fetched = request("GET", "/_api/sites/" .. slug .. "/memory/" .. tostring(memory_id))
check("memory GET returns updated content", fetched and fetched.responseCode == 200 and has_content(decode(fetched), "Updated durable value"), fetched and fetched.body)

local metadata_update = request("PUT", "/_api/sites/" .. slug .. "/memory/" .. tostring(memory_id), {category = "constraint", importance = 3})
local metadata_data = decode(metadata_update)
check("memory metadata-only update preserves content", metadata_update and metadata_update.responseCode == 200 and metadata_data and has_content(metadata_data, "Updated durable value"), metadata_update and metadata_update.body)

local memory_list_budget = decode(request("GET", "/_api/sites/" .. slug .. "/memory"))
check("memory list exposes injection budget", memory_list_budget and tonumber(memory_list_budget.budget or 0) >= 256, json.encode(memory_list_budget or json.object()))

request("POST", "/_api/sites/" .. slug .. "/memory", {key = "budget-fill", content = string.rep("X", 120), context_length = 1, confirm_compress = true})
local over_budget = request("POST", "/_api/sites/" .. slug .. "/memory", {key = "big-note", content = string.rep("Y", 120), context_length = 1})
local over_budget_data = decode(over_budget)
check("over-budget memory create requests compression", over_budget and over_budget_data and over_budget_data.needs_compress_confirm == true, over_budget and over_budget.body)
local confirmed = request("POST", "/_api/sites/" .. slug .. "/memory", {key = "compressed-note", content = "short after compress", confirm_compress = true})
local confirmed_data = decode(confirmed)
check("confirmed compression allows memory write", confirmed and confirmed.responseCode == 200 and confirmed_data and confirmed_data.ok == true, confirmed and confirmed.body)

local tool_add = execute_tool("memory", {action = "add", key = "tool-key", category = "fact", content = "tool durable value", importance = 4})
local tool_add_data = decode(tool_add)
check("memory action add returns slim result", tool_add and tool_add.responseCode == 200 and tool_add_data and tool_add_data.ok == true and tool_add_data.id ~= nil and not has_content(tool_add_data, "tool durable value"), tool_add and tool_add.body)

local tool_search = execute_tool("memory", {action = "search", q = "tool durable"})
check("memory action search finds entry", tool_search and tool_search.responseCode == 200 and has_content(decode(tool_search), "tool durable value"), tool_search and tool_search.body)

local search_or = execute_tool("memory", {action = "search", q = "wiki sync liquid glass tool durable results"})
check("memory search OR-matches whitespace tokens", search_or and search_or.responseCode == 200 and has_content(decode(search_or), "tool durable value"), search_or and search_or.body)

local bulk_ids = json.array()
for i = 1, 5 do
    local bulk = execute_tool("memory", {action = "add", key = "bulk-" .. tostring(i), category = "note", content = "memory body " .. tostring(i), importance = 3})
    local bulk_data = decode(bulk)
    if bulk_data and bulk_data.id then table.insert(bulk_ids, bulk_data.id) end
end
local bulk_list = execute_tool("memory", {action = "list"})
local bulk_data = decode(bulk_list)
local bulk_count = 0
if bulk_data and bulk_data.items then
    for _, item in ipairs(bulk_data.items) do
        if type(item.content) == "string" and item.content:find("memory body ", 1, true) == 1 then bulk_count = bulk_count + 1 end
    end
end
check("memory list retains bulk prompt entries", bulk_list and bulk_list.responseCode == 200 and bulk_count == 5 and has_content(bulk_data, "memory body 1") and has_content(bulk_data, "memory body 5"), bulk_list and bulk_list.body)

local too_long = execute_tool("memory", {action = "add", key = "tool-big", content = string.rep("Z", 129)})
check("memory action rejects over-128-char write", too_long and (has_content(decode(too_long), "128 characters") or has_content(too_long.body, "128 characters")), too_long and too_long.body)
local budget_tool = execute_tool("memory", {action = "add", key = "tool-budget", content = string.rep("B", 120), context_length = 1})
check("memory action rejects over-total-budget write", budget_tool and (has_content(decode(budget_tool), "over budget") or has_content(budget_tool.body, "over budget")), budget_tool and budget_tool.body)
local metadata_tool = execute_tool("memory", {action = "update", key = "tool-key", importance = 2})
check("memory action metadata-only update bypasses budget", metadata_tool and metadata_tool.responseCode == 200 and decode(metadata_tool) and decode(metadata_tool).ok == true, metadata_tool and metadata_tool.body)

local tool_update = execute_tool("memory", {action = "update", key = "tool-key", content = "tool updated value"})
local tool_update_data = decode(tool_update)
check("memory action update returns ok", tool_update and tool_update.responseCode == 200 and tool_update_data and tool_update_data.ok == true, tool_update and tool_update.body)
local tool_get = execute_tool("memory", {action = "get", key = "tool-key"})
check("memory action get returns updated value", tool_get and tool_get.responseCode == 200 and has_content(decode(tool_get), "tool updated value"), tool_get and tool_get.body)

local todo_one = execute_tool("todo", {action = "add", title = "First Lua task", details = "do A"})
local todo_one_data = decode(todo_one)
local todo_one_id = todo_one_data and todo_one_data.id
check("todo add returns slim id", todo_one and todo_one.responseCode == 200 and todo_one_data and todo_one_data.ok == true and todo_one_id ~= nil and not has_content(todo_one_data, "First Lua task"), todo_one and todo_one.body)

local todo_two = execute_tool("todo", {action = "add", title = "Second Lua task"})
local todo_two_data = decode(todo_two)
local todo_two_id = todo_two_data and todo_two_data.id
check("second todo add returns id", todo_two and todo_two.responseCode == 200 and todo_two_id ~= nil, todo_two and todo_two.body)

local todo_list = execute_tool("todo", {action = "list"})
local todo_list_data = decode(todo_list)
local first_status
if todo_list_data and todo_list_data.items then
    for _, item in ipairs(todo_list_data.items) do
        if item.id == todo_one_id then first_status = item.status end
    end
end
check("first todo starts in progress", first_status == "in_progress", todo_list and todo_list.body)

local todo_update = execute_tool("todo", {action = "update", id = todo_one_id, details = "do A updated"})
local todo_update_data = decode(todo_update)
check("todo update returns ok", todo_update and todo_update.responseCode == 200 and todo_update_data and todo_update_data.ok == true, todo_update and todo_update.body)

local todo_done = execute_tool("todo", {action = "update", id = todo_one_id, status = "done"})
local todo_done_data = decode(todo_done)
check("todo done promotes next task", todo_done and todo_done.responseCode == 200 and todo_done_data and todo_done_data.ok == true and todo_done_data.next and todo_done_data.next.id == todo_two_id, todo_done and todo_done.body)

local missing_todo_update = execute_tool("todo", {action = "update", id = "missing-todo-id-" .. run_id, title = " stale"})
local missing_todo_update_data = decode(missing_todo_update)
local missing_todo_update_error = missing_todo_update_data and missing_todo_update_data.error
check("todo update explains missing id", missing_todo_update and missing_todo_update.responseCode == 200 and has_content(missing_todo_update_error, "todo item not found in current thread") and has_content(missing_todo_update_error, "todo action") and has_content(missing_todo_update_error, "list") and not has_content(missing_todo_update_error, "missing-todo-id-"), missing_todo_update and missing_todo_update.body)
local missing_todo_remove = execute_tool("todo", {action = "remove", id = "missing-todo-remove-" .. run_id})
local missing_todo_remove_data = decode(missing_todo_remove)
local missing_todo_remove_error = missing_todo_remove_data and missing_todo_remove_data.error
check("todo remove explains missing id", missing_todo_remove and missing_todo_remove.responseCode == 200 and has_content(missing_todo_remove_error, "todo item not found in current thread") and has_content(missing_todo_remove_error, "todo action") and has_content(missing_todo_remove_error, "list") and not has_content(missing_todo_remove_error, "missing-todo-remove-"), missing_todo_remove and missing_todo_remove.body)

local ws_key = "lua-ws-pref-" .. run_id
local ws_create = request("POST", "/_api/sites/__workspace_agent__/memory", {key = ws_key, category = "preference", content = "Prefer Chinese replies " .. run_id})
local ws_create_data = decode(ws_create)
local ws_memory_id = ws_create_data and ws_create_data.item and ws_create_data.item.id
check("workspace-agent memory unified create succeeds", ws_create and ws_create.responseCode == 200 and ws_memory_id ~= nil, ws_create and ws_create.body)
local ws_list = request("GET", "/_api/sites/__workspace_agent__/memory")
check("workspace-agent memory unified list includes entry", ws_list and ws_list.responseCode == 200 and has_content(decode(ws_list), "Prefer Chinese replies " .. run_id), ws_list and ws_list.body)
local ws_legacy = request("GET", "/_api/workspace-agent/memory")
check("workspace-agent memory legacy alias includes entry", ws_legacy and ws_legacy.responseCode == 200 and has_content(decode(ws_legacy), "Prefer Chinese replies " .. run_id), ws_legacy and ws_legacy.body)

local clear_memory = execute_tool("memory", {action = "add", key = "survive-clear-" .. run_id, content = "must survive clear " .. run_id})
local clear_todo = execute_tool("todo", {action = "add", title = "Clear Lua todo " .. run_id})
local clear_memory_data = decode(clear_memory)
local clear_todo_data = decode(clear_todo)
check("clear fixture creates durable memory", clear_memory and clear_memory.responseCode == 200 and clear_memory_data and clear_memory_data.ok == true, clear_memory and clear_memory.body)
check("clear fixture creates todo", clear_todo and clear_todo.responseCode == 200 and clear_todo_data and clear_todo_data.ok == true, clear_todo and clear_todo.body)
local cleared = request("POST", "/_api/sites/" .. slug .. "/chat", {clear = true})
check("clear conversation request succeeds", cleared and (cleared.responseCode == 200 or cleared.responseCode == 201), cleared and cleared.body)
local todos_after_clear = execute_tool("todo", {action = "list"})
local todos_after_clear_data = decode(todos_after_clear)
local todo_items_after_clear = todos_after_clear_data and todos_after_clear_data.items
check("clear conversation wipes session todos", todos_after_clear and todos_after_clear.responseCode == 200 and type(todo_items_after_clear) == "table" and #todo_items_after_clear == 0, todos_after_clear and todos_after_clear.body)
local memory_after_clear = execute_tool("memory", {action = "get", key = "survive-clear-" .. run_id})
check("clear conversation keeps durable memory", memory_after_clear and memory_after_clear.responseCode == 200 and has_content(decode(memory_after_clear), "must survive clear " .. run_id), memory_after_clear and memory_after_clear.body)
if ws_memory_id then request("DELETE", "/_api/sites/__workspace_agent__/memory/" .. tostring(ws_memory_id)) end

local memory_delete = request("DELETE", "/_api/sites/" .. slug .. "/memory/" .. tostring(memory_id))
check("memory HTTP delete succeeds", memory_delete and memory_delete.responseCode == 200, memory_delete and memory_delete.body)
local tool_delete = execute_tool("memory", {action = "delete", key = "tool-key"})
local tool_delete_data = decode(tool_delete)
check("memory action delete returns ok", tool_delete and tool_delete.responseCode == 200 and tool_delete_data and tool_delete_data.ok == true, tool_delete and tool_delete.body)
request("DELETE", "/_api/sites/" .. slug)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
