local fan_http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local slug = "chat_lua_" .. run_id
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

local function connect_history()
    local response = request("POST", "/_api/sites/" .. slug .. "/chat", {history = true})
    return response, decode(response)
end

local function list_history()
    local response = request("POST", "/_api/sites/" .. slug .. "/chat", {list_history = true})
    return response, decode(response)
end

local function get_history(filename)
    local response = request("POST", "/_api/sites/" .. slug .. "/chat", {get_history = filename})
    return response, decode(response)
end

local function has_message(payload, content)
    if not payload or type(payload.messages) ~= "table" then return false end
    for _, message in ipairs(payload.messages) do
        if type(message) == "table" and (not content or tostring(message.content or ""):find(content, 1, true)) then
            return true
        end
    end
    return false
end

local function find_role(payload, role)
    if not payload or type(payload.messages) ~= "table" then return nil end
    for _, message in ipairs(payload.messages) do
        if type(message) == "table" and message.role == role then return message end
    end
    return nil
end

local function rollback_archives(payload)
    local out = {}
    for _, item in ipairs((payload and payload.history) or {}) do
        if type(item) == "table" and type(item.filename) == "string"
            and item.filename:match("^rollback_.*%.json$") then
            table.insert(out, item.filename)
        end
    end
    return out
end

return function()
print("=== Lua Chat Integration Tests ===")

local username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
local password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
local login = request("POST", "/_api/auth/login", {
    username = username,
    password = password,
}, false)
local login_data = decode(login)
if not login_data or not login_data.token then
    local registered = request("POST", "/_api/auth/register", {
        username = username,
        password = password,
        activation_key = os.getenv("ACTIVATION_KEY") or "testkey123",
    }, false)
    local registered_data = decode(registered)
    if registered_data and registered_data.token then
        login = registered
        login_data = registered_data
    else
        login = request("POST", "/_api/auth/login", {
            username = username,
            password = password,
        }, false)
        login_data = decode(login)
    end
end
token = login_data and login_data.token or nil
check("login returns token", login and (login.responseCode == 200 or login.responseCode == 201) and token ~= nil, login and login.body)

local site = request("POST", "/_api/sites", {name = "Lua Chat", slug = slug})
check("create isolated chat site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)

local first_connect, first_events = connect_history()
check("empty connect returns response", first_connect and first_connect.responseCode == 200, first_connect and (first_connect.error or first_connect.responseCode))
check("empty history has no messages", first_events and type(first_events.messages) == "table" and #first_events.messages == 0, first_connect and first_connect.body)
check("empty history payload is valid", first_events ~= nil, first_connect and first_connect.body)
check("empty history has no message packets", not has_message(first_events))

local saved = request("POST", "/_api/sites/" .. slug .. "/chat", {
    save = true,
    messages = {
        {role = "user", content = "Lua chat message"},
        {role = "assistant", content = "Lua chat reply"},
    },
})
local saved_data = decode(saved)
check("save messages returns JSON response", saved and saved.responseCode == 200 and saved_data ~= nil, saved and saved.body)

local usage_saved = request("POST", "/_api/sites/" .. slug .. "/chat", {
    save = true,
    messages = {
        {role = "user", content = "usage user"},
        {role = "assistant", content = "usage reply"},
        {role = "usage", model = "test-model", duration_ms = 10000, usage = {prompt_tokens = 349000, completion_tokens = 245, cached_tokens = 348000}},
    },
})
check("save role=usage message succeeds", usage_saved and usage_saved.responseCode == 200, usage_saved and usage_saved.body)
local usage_restored, usage_events = connect_history()
local usage_message = find_role(usage_events, "usage")
check("role=usage message restores model and duration",
    usage_message and usage_message.model == "test-model" and usage_message.duration_ms == 10000,
    usage_restored and usage_restored.body)
check("role=usage message is restored with token fields",
    usage_restored and usage_restored.responseCode == 200 and usage_message
        and usage_message.usage and usage_message.usage.prompt_tokens == 349000
        and usage_message.usage.completion_tokens == 245
        and usage_message.usage.cached_tokens == 348000,
    usage_restored and usage_restored.body)

local restored, restored_events = connect_history()
check("connect after save succeeds", restored and restored.responseCode == 200, restored and restored.responseCode)
check("saved user message appears in history", has_message(restored_events, "usage user"), restored and restored.body)
check("saved assistant message appears in history", has_message(restored_events, "usage reply"), restored and restored.body)

local invalid_index = request("POST", "/_api/sites/" .. slug .. "/chat", {rollback_to = "1.5"})
check("rollback rejects fractional index", invalid_index and invalid_index.responseCode == 400, invalid_index and invalid_index.body)
local invalid_messages = request("POST", "/_api/sites/" .. slug .. "/chat", {save = true, messages = "not-an-array"})
check("save rejects non-array messages", invalid_messages and invalid_messages.responseCode == 400, invalid_messages and invalid_messages.body)

local seeded = request("POST", "/_api/sites/" .. slug .. "/chat", {
    save = true,
    messages = {
        {role = "user", content = "rollback user one"},
        {role = "assistant", content = "rollback assistant one"},
        {role = "user", content = "rollback user two"},
        {role = "assistant", content = "rollback assistant two"},
    },
})
check("seed rollback conversation", seeded and seeded.responseCode == 200, seeded and seeded.body)

local rolled = request("POST", "/_api/sites/" .. slug .. "/chat", {rollback_to = 2})
local rolled_data = decode(rolled)
check("rollback truncates current conversation", rolled and rolled.responseCode == 200 and rolled_data and rolled_data.ok == true, rolled and rolled.body)
check("rollback returns removed user content", rolled_data and rolled_data.removed_content == "rollback user two", rolled and rolled.body)
local after_rollback, after_rollback_events = connect_history()
check("rollback keeps prefix messages", has_message(after_rollback_events, "rollback user one") and has_message(after_rollback_events, "rollback assistant one"), after_rollback and after_rollback.body)
check("rollback removes tail messages", not has_message(after_rollback_events, "rollback user two") and not has_message(after_rollback_events, "rollback assistant two"), after_rollback and after_rollback.body)

local listed, listed_data = list_history()
local rollback_files = rollback_archives(listed_data)
check("rollback creates history archive", listed and listed.responseCode == 200 and #rollback_files >= 1, listed and listed.body)
local first_rollback_file = rollback_files[1]
local archived, archived_data = first_rollback_file and get_history(first_rollback_file) or nil, nil
if archived then archived_data = decode(archived) end
check("rollback archive is readable", archived and archived.responseCode == 200 and archived_data and archived_data.messages and #archived_data.messages == 4, archived and archived.body)
check("rollback archive contains removed tail", archived_data and has_message(archived_data, "rollback assistant two"), archived and archived.body)

local count_before_repeat = #rollback_files
local repeated = request("POST", "/_api/sites/" .. slug .. "/chat", {rollback_to = 2})
check("second rollback succeeds", repeated and repeated.responseCode == 200, repeated and repeated.body)
local listed_repeat, listed_repeat_data = list_history()
local count_after_repeat = #rollback_archives(listed_repeat_data)
check("unchanged rollback state skips duplicate archive", count_after_repeat == count_before_repeat, listed_repeat and listed_repeat.body)

local replaced = request("POST", "/_api/sites/" .. slug .. "/chat", {
    save = true,
    messages = {{role = "user", content = "replacement one"}},
})
check("archive-based save replaces current conversation", replaced and replaced.responseCode == 200, replaced and replaced.body)
local replaced_again = request("POST", "/_api/sites/" .. slug .. "/chat", {
    save = true,
    messages = {{role = "user", content = "replacement two"}},
})
local replaced_again_data = decode(replaced_again)
check("archive-based save archives before replacement", replaced_again and replaced_again.responseCode == 200
    and replaced_again_data and replaced_again_data.archived_path ~= nil, replaced_again and replaced_again.body)

local clear = request("POST", "/_api/sites/" .. slug .. "/chat", {clear = true})
check("clear conversation returns 200", clear and clear.responseCode == 200, clear and clear.body)
local after_clear, after_clear_events = connect_history()
check("connect after clear succeeds", after_clear and after_clear.responseCode == 200, after_clear and after_clear.responseCode)
check("cleared history has no old user message", not has_message(after_clear_events, "Lua chat message"), after_clear and after_clear.body)
check("cleared history has no old assistant message", not has_message(after_clear_events, "Lua chat reply"), after_clear and after_clear.body)

local empty_compact = request("POST", "/_api/sites/" .. slug .. "/chat", {compact = true})
check("empty manual compact request is accepted", empty_compact and empty_compact.responseCode == 200,
    empty_compact and empty_compact.body)
require("fan").sleep(0.2)
local after_empty_compact, after_empty_compact_events = connect_history()
check("empty manual compact clears active session", after_empty_compact_events
    and after_empty_compact_events.active == false, after_empty_compact and after_empty_compact.body)

request("DELETE", "/_api/sites/" .. slug)
print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
