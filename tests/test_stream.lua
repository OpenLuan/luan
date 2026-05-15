local json = require "fan.json"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function collect(mode)
    local events = {}
    local buffer = ""
    local response = fan_http.get({
        url = base_url .. "/_test/stream?mode=" .. mode,
        timeout = 30,
        onreceive = function(chunk)
            buffer = buffer .. (chunk or "")
            while true do
                local newline = buffer:find("\n", 1, true)
                if not newline then break end
                local line = buffer:sub(1, newline - 1):gsub("\r$", "")
                buffer = buffer:sub(newline + 1)
                local payload = line:match("^data:%s*(.+)$")
                if payload and payload ~= "[DONE]" then
                    local ok, event = pcall(json.decode, payload)
                    if ok and type(event) == "table" then table.insert(events, event) end
                end
            end
        end,
    })
    return response, events
end

local function index_events(events)
    local indexed = {}
    for _, event in ipairs(events) do
        indexed[event.type] = event
    end
    return indexed
end

return function()
print("=== Lua Streaming Integration Tests ===")

local text_response, text_events = collect("text")
local text = index_events(text_events)
check("text stream completes", text_response and not text_response.error, text_response and text_response.error)
check("text stream sends connected", text.connected ~= nil)
local chunks = {}
for _, event in ipairs(text_events) do
    if event.type == "chunk" then table.insert(chunks, event.content or "") end
end
check("text stream sends multiple chunks", #chunks > 1, #chunks)
check("text stream sends assistant_end", text.assistant_end ~= nil)
check("text stream sends result", text.result ~= nil)
check("text result assembles content", text.result and text.result.message and text.result.message.content == "Hello from streaming AI response!", text.result and text.result.message and text.result.message.content)
check("text result finish reason is stop", text.result and text.result.finish_reason == "stop", text.result and text.result.finish_reason)
check("text stream sends done", text.done ~= nil)

local tool_response, tool_events = collect("tool")
local tool = index_events(tool_events)
check("tool stream completes", tool_response and not tool_response.error, tool_response and tool_response.error)
check("tool stream sends content chunks", tool.chunk ~= nil)
check("tool stream sends result", tool.result ~= nil)
local tool_call = tool.result and tool.result.message and tool.result.message.tool_calls and tool.result.message.tool_calls[1]
check("tool call name assembles", tool_call and tool_call["function"] and tool_call["function"].name == "list_files", tool_call and tool_call["function"] and tool_call["function"].name)
check("tool call arguments assemble", tool_call and tool_call["function"] and tool_call["function"].arguments == '{"path":"/"}', tool_call and tool_call["function"] and tool_call["function"].arguments)
check("tool call id is preserved", tool_call and tool_call.id == "call_test1", tool_call and tool_call.id)
check("tool result finish reason is tool_calls", tool.result and tool.result.finish_reason == "tool_calls", tool.result and tool.result.finish_reason)
check("tool stream sends done", tool.done ~= nil)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
