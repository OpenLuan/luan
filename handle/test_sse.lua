local fan = require "fan"
local json = require "fan.json"

-- Shared state for pending tool results (keyed by tool_call_id)
local pending_results = {}

function onGet(req, resp)
    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:addheader("Connection", "keep-alive")
    resp:reply_start(200, "OK")

    local session_id = tostring(os.time()) .. tostring(math.random(10000))
    resp:reply_chunk("data: " .. json.encode({type = "connected", session_id = session_id}) .. "\n\n")

    fan.sleep(1)

    -- Simulate server tool execution
    resp:reply_chunk("data: " .. json.encode({type = "tool_call", name = "list_files", server = true}) .. "\n\n")
    fan.sleep(0.5)
    resp:reply_chunk("data: " .. json.encode({type = "tool_result", content = "[file1.lua, file2.html]"}) .. "\n\n")

    -- Now simulate a client-side tool: send pending_tool and wait for client to POST result
    local tool_call_id = "tc_" .. session_id
    pending_results[tool_call_id] = nil

    resp:reply_chunk("data: " .. json.encode({
        type = "pending_tool",
        tool_call_id = tool_call_id,
        name = "run_js",
        arguments = json.encode({code = "document.title"})
    }) .. "\n\n")

    -- Wait for client to submit tool result (poll with timeout)
    local waited = 0
    local timeout = 30
    while pending_results[tool_call_id] == nil and waited < timeout do
        fan.sleep(0.2)
        waited = waited + 0.2
    end

    local client_result = pending_results[tool_call_id]
    pending_results[tool_call_id] = nil

    if client_result then
        resp:reply_chunk("data: " .. json.encode({type = "client_tool_result", content = client_result}) .. "\n\n")
        resp:reply_chunk("data: " .. json.encode({type = "assistant", content = "Client returned: " .. client_result}) .. "\n\n")
    else
        resp:reply_chunk("data: " .. json.encode({type = "client_tool_result", content = "[timeout] client offline"}) .. "\n\n")
        resp:reply_chunk("data: " .. json.encode({type = "assistant", content = "Client may have disconnected"}) .. "\n\n")
    end

    resp:reply_chunk("data: " .. json.encode({type = "done"}) .. "\n\n")
    resp:reply_end()
end

-- Client posts tool result here
function onPost(req, resp)
    local body = req.body
    if not body or #body == 0 then
        resp:reply(400, "Bad Request", '{"error":"empty body"}')
        return
    end
    local ok, data = pcall(json.decode, body)
    -- JSON null is truthy userdata; require a real non-empty string before table key use.
    if not ok or type(data) ~= "table" or not json.is_nonempty_string(data.tool_call_id) then
        resp:reply(400, "Bad Request", '{"error":"invalid request"}')
        return
    end

    pending_results[data.tool_call_id] = data.content or ""
    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", '{"ok":true}')
end

return {
    route = "/_test/sse",
    onGet = onGet,
    onPost = onPost,
}
