local json = require "fan.json"
local fan = require "fan"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local events = {}
local pending_id
local client_content
local post_started = false
local stream_response

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function parse_event(line)
    local payload = line:match("^data:%s*(.+)$")
    if not payload then return end
    local ok, event = pcall(json.decode, payload)
    if ok and type(event) == "table" then
        table.insert(events, event)
        if event.type == "pending_tool" then pending_id = event.tool_call_id end
        if event.type == "client_tool_result" then client_content = event.content end
    end
end

local function post_result(id)
    local response = fan_http.post({
        url = base_url .. "/_test/sse",
        timeout = 20,
        headers = {["Content-Type"] = "application/json; charset=utf-8"},
        body = json.encode({tool_call_id = id, content = "Lua SSE result"}),
    })
    check("POST tool result returns 200", response and response.responseCode == 200, response and response.body)
    local ok, value = pcall(json.decode, response and response.body or "")
    check("POST tool result returns ok", ok and value and value.ok == true, response and response.body)
end

return function()
print("=== Lua SSE Integration Tests ===")

    local stream_co = coroutine.create(function()
        stream_response = fan_http.get({
            url = base_url .. "/_test/sse",
            timeout = 40,
            onreceive = function(chunk)
                for line in (chunk or ""):gmatch("[^\n]+") do
                    line = line:gsub("\r$", "")
                    parse_event(line)
                end
            end,
        })
    end)
    coroutine.resume(stream_co)

    local waited = 0
    while not pending_id and waited < 15 do
        fan.sleep(0.1)
        waited = waited + 0.1
    end
    if pending_id and not post_started then
        post_started = true
        post_result(pending_id)
    end
    while coroutine.status(stream_co) ~= "dead" and waited < 45 do
        fan.sleep(0.1)
        waited = waited + 0.1
    end

    local response = stream_response

check("SSE request completes", response and not response.error, response and response.error)
local seen = {}
for _, event in ipairs(events) do seen[event.type] = true end
check("SSE sends connected event", seen.connected == true)
check("SSE sends server tool call", seen.tool_call == true)
check("SSE sends server tool result", seen.tool_result == true)
check("SSE sends pending tool", seen.pending_tool == true)
check("SSE receives client tool result", seen.client_tool_result == true)
check("SSE propagates client content", client_content == "Lua SSE result", client_content)
check("SSE stream sends done", seen.done == true)

local empty = fan_http.post({url = base_url .. "/_test/sse", timeout = 10})
check("empty SSE POST returns 400", empty and empty.responseCode == 400, empty and empty.responseCode)
local invalid = fan_http.post({
    url = base_url .. "/_test/sse",
    timeout = 10,
    headers = {["Content-Type"] = "application/json; charset=utf-8"},
    body = json.encode({bad = "data"}),
})
check("invalid SSE POST returns 400", invalid and invalid.responseCode == 400, invalid and invalid.responseCode)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
