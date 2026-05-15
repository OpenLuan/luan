local fan = require "fan"
local json = require "fan.json"
local http = require "http_compat"

local function utf8_truncate(s, max_bytes)
    if not s or #s <= max_bytes then return s end
    local pos = max_bytes
    while pos > 0 and s:byte(pos) >= 0x80 and s:byte(pos) < 0xC0 do
        pos = pos - 1
    end
    if pos > 0 and s:byte(pos) >= 0xC0 then
        pos = pos - 1
    end
    return s:sub(1, pos)
end

local function mock_provider(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    local messages = data.messages or {}
    local last_msg = messages[#messages]
    local user_text = last_msg and last_msg.content or ""

    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:reply_start(200, "OK")

    if user_text:match("use_tool") then
        local lines = {
            'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":"I\'ll read "},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":"that file."},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_test1","type":"function","function":{"name":"list_","arguments":""}}]},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"files","arguments":"{\\"pa"}}]},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"th\\":\\"/\\"}"}}]},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}',
            'data: [DONE]',
        }
        for _, line in ipairs(lines) do
            resp:reply_chunk(line .. "\n\n")
            fan.sleep(0.05)
        end
    else
        local lines = {
            'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":"Hello"},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":" from"},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":" streaming"},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":" AI"},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":" response"},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{"content":"!"},"finish_reason":null}]}',
            'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}',
            'data: [DONE]',
        }
        for _, line in ipairs(lines) do
            resp:reply_chunk(line .. "\n\n")
            fan.sleep(0.05)
        end
    end

    resp:reply_end()
end

function onGet(req, resp)
    local port = os.getenv("SERVICE_PORT") or "8080"
    local config = {
        ai_model = "test-model",
        ai_api_key = "test-key",
        ai_base_url = "http://127.0.0.1:" .. port .. "/_test/stream/mock",
    }

    local mode = req.params and req.params.mode or "text"
    local messages = {{role = "user", content = mode == "tool" and "use_tool" or "hello"}}
    local tools = {{type = "function", ["function"] = {name = "list_files", parameters = {type = "object", properties = {path = {type = "string"}}}}}}

    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:addheader("Connection", "keep-alive")
    resp:reply_start(200, "OK")

    local function send_event(event_data)
        resp:reply_chunk("data: " .. json.encode(event_data) .. "\n\n")
    end

    send_event({type = "connected"})

    local body = json.encode({
        model = config.ai_model,
        messages = messages,
        tools = tools,
        stream = true,
    })

    local buffer = ""
    local content_parts = {}
    local tool_calls_map = {}
    local finish_reason = nil

    local function process_sse_line(line)
        if line == "" then return end
        if not line:match("^data: ") then return end
        local payload = line:sub(7)
        if payload == "[DONE]" then return end
        local pok, chunk = pcall(json.decode, payload)
        if not pok or not chunk.choices or #chunk.choices == 0 then return end
        local delta = chunk.choices[1].delta
        if not delta then return end
        if chunk.choices[1].finish_reason and chunk.choices[1].finish_reason ~= json.null then
            finish_reason = chunk.choices[1].finish_reason
        end
        if delta.content and delta.content ~= "" then
            table.insert(content_parts, delta.content)
            send_event({type = "chunk", content = delta.content})
        end
        if delta.tool_calls then
            for _, tc_delta in ipairs(delta.tool_calls) do
                local idx = tc_delta.index or 0
                if not tool_calls_map[idx] then
                    tool_calls_map[idx] = {id = "", type = "function", ["function"] = {name = "", arguments = ""}}
                end
                local tc = tool_calls_map[idx]
                if type(tc_delta.id) == "string" and tc_delta.id ~= "" then tc.id = tc_delta.id end
                if tc_delta["function"] then
                    if type(tc_delta["function"].name) == "string" and tc_delta["function"].name ~= "" then
                        if tc["function"].name == "" then
                            tc["function"].name = tc_delta["function"].name
                        elseif tc_delta["function"].name ~= tc["function"].name then
                            tc["function"].name = tc["function"].name .. tc_delta["function"].name
                        end
                    end
                    if tc_delta["function"].arguments then
                        tc["function"].arguments = tc["function"].arguments .. tc_delta["function"].arguments
                    end
                end
            end
        end
    end

    local r = http.post({
        url = config.ai_base_url .. "/chat/completions",
        headers = {
            ["Content-Type"] = "application/json",
            ["Authorization"] = "Bearer " .. config.ai_api_key,
        },
        body = body,
        timeout = 30,
        onreceive = function(chunk)
            buffer = buffer .. chunk
            while true do
                local newline_pos = buffer:find("\n")
                if not newline_pos then break end
                local line = buffer:sub(1, newline_pos - 1)
                buffer = buffer:sub(newline_pos + 1)
                if line ~= "" and line ~= "\r" then
                    line = line:gsub("\r$", "")
                    process_sse_line(line)
                end
            end
        end,
    })

    if r and r.error then
        send_event({type = "error", content = "request failed: " .. r.error})
    elseif r and r.responseCode and r.responseCode ~= 200 then
        local err_body = r.body or buffer
        send_event({type = "error", content = "returned " .. tostring(r.responseCode) .. ": " .. utf8_truncate(err_body, 200)})
    else
        if #content_parts == 0 and not next(tool_calls_map) and r.body and #r.body > 0 then
            for line in r.body:gmatch("[^\n]+") do
                line = line:gsub("\r$", "")
                if line ~= "" then process_sse_line(line) end
            end
        end
    end

    send_event({type = "assistant_end"})

    local msg = {}
    local full_content = table.concat(content_parts)
    if full_content ~= "" then msg.content = full_content end
    local tc_list = {}
    for idx = 0, 99 do
        if tool_calls_map[idx] then table.insert(tc_list, tool_calls_map[idx]) end
    end
    if #tc_list > 0 then msg.tool_calls = tc_list end

    send_event({type = "result", message = msg, finish_reason = finish_reason})
    send_event({type = "done"})
    resp:reply_end()
end

function onPost(req, resp)
    mock_provider(req, resp)
end

return {
    pattern = "^/_test/stream",
    onGet = onGet,
    onPost = onPost,
}
