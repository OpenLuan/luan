local fan = require "fan"
local json = require "fan.json"
local providers_mod = require "providers"
local http = require "http_compat"

local function mock_anthropic(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    local messages = data.messages or {}
    local last_msg = messages[#messages]
    local user_text = ""
    if last_msg then
        if type(last_msg.content) == "string" then
            user_text = last_msg.content
        elseif type(last_msg.content) == "table" then
            for _, block in ipairs(last_msg.content) do
                if block.type == "tool_result" then
                    user_text = "tool_result"
                    break
                elseif block.type == "text" and block.text then
                    user_text = block.text
                end
            end
        end
    end

    resp:addheader("Content-Type", "text/event-stream")
    resp:reply_start(200, "OK")

    if user_text:match("use_tool") then
        local events = {
            'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_test1","type":"message","role":"assistant","content":[],"model":"claude-test","stop_reason":null,"usage":{"input_tokens":50,"output_tokens":1}}}',
            'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me "}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"list files."}}',
            'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}',
            'event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_test1","name":"list_files","input":{}}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\""}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":": \\"/\\"}"}}',
            'event: content_block_stop\ndata: {"type":"content_block_stop","index":1}',
            'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":30}}',
            'event: message_stop\ndata: {"type":"message_stop"}',
        }
        for _, evt in ipairs(events) do
            resp:reply_chunk(evt .. "\n\n")
            fan.sleep(0.03)
        end
    else
        local events = {
            'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_test2","type":"message","role":"assistant","content":[],"model":"claude-test","stop_reason":null,"usage":{"input_tokens":25,"output_tokens":1}}}',
            'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" from"}}',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" Anthropic!"}}',
            'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}',
            'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":10}}',
            'event: message_stop\ndata: {"type":"message_stop"}',
        }
        for _, evt in ipairs(events) do
            resp:reply_chunk(evt .. "\n\n")
            fan.sleep(0.03)
        end
    end

    resp:reply_end()
end

local function mock_gemini(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    local contents = data.contents or {}
    local last_content = contents[#contents]
    local user_text = ""
    if last_content and last_content.parts then
        for _, part in ipairs(last_content.parts) do
            if part.text then user_text = part.text end
            if part.functionResponse then user_text = "tool_result" end
        end
    end

    resp:addheader("Content-Type", "text/event-stream")
    resp:reply_start(200, "OK")

    if user_text:match("use_tool") then
        local chunks = {
            'data: {"candidates":[{"content":{"parts":[{"text":"Let me list files."}],"role":"model"}}]}',
            'data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"list_files","args":{"path":"/"}}}],"role":"model"},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":40,"candidatesTokenCount":20,"totalTokenCount":60}}',
        }
        for _, chunk in ipairs(chunks) do
            resp:reply_chunk(chunk .. "\n\n")
            fan.sleep(0.03)
        end
    else
        local chunks = {
            'data: {"candidates":[{"content":{"parts":[{"text":"Hello"}],"role":"model"}}]}',
            'data: {"candidates":[{"content":{"parts":[{"text":" from Gemini!"}],"role":"model"},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":25,"candidatesTokenCount":10,"totalTokenCount":35}}',
        }
        for _, chunk in ipairs(chunks) do
            resp:reply_chunk(chunk .. "\n\n")
            fan.sleep(0.03)
        end
    end

    resp:reply_end()
end

local function test_provider(req, resp, provider_type)
    local port = os.getenv("SERVICE_PORT") or "8080"
    local mock_base
    if provider_type == "anthropic" then
        mock_base = "http://127.0.0.1:" .. port .. "/_test/providers/mock_anthropic"
    elseif provider_type == "gemini" then
        mock_base = "http://127.0.0.1:" .. port .. "/_test/providers/mock_gemini"
    else
        return
    end

    local config = {
        ai_model = "test-model",
        ai_max_tokens = 8000,
        ai_api_key = "test-key",
        ai_base_url = mock_base,
        ai_provider_type = provider_type,
    }

    local mode = req.params and req.params.mode or "text"
    local messages = {{role = "user", content = mode == "tool" and "use_tool" or "hello"}}
    local tools = {{type = "function", ["function"] = {name = "list_files", description = "List files", parameters = {type = "object", properties = {path = {type = "string"}}}}}}

    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:reply_start(200, "OK")

    local function send_event(event_data)
        resp:reply_chunk("data: " .. json.encode(event_data) .. "\n\n")
    end

    send_event({type = "connected"})

    local adapter = providers_mod.get(provider_type)
    local url, headers, body_tbl = adapter.build_request(config, messages, tools, true)
    local state = adapter.new_state()

    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body_tbl),
        timeout = 30,
        onreceive = function(chunk)
            local events = adapter.process_chunk(chunk, state)
            for _, evt in ipairs(events) do
                if evt.type == "content" then
                    send_event({type = "chunk", content = evt.text})
                end
            end
        end,
    })

    if r and r.error then
        send_event({type = "error", content = "request failed: " .. r.error})
    elseif r and r.responseCode and r.responseCode ~= 200 then
        send_event({type = "error", content = "returned " .. tostring(r.responseCode)})
    end

    send_event({type = "assistant_end"})

    local msg, _, finish_reason, usage = adapter.build_response(state)
    send_event({type = "result", message = msg, finish_reason = finish_reason, usage = usage})
    send_event({type = "done"})
    resp:reply_end()
end

local function test_provider_nonstream(req, resp, provider_type)
    local port = os.getenv("SERVICE_PORT") or "8080"
    local mock_base
    if provider_type == "anthropic" then
        mock_base = "http://127.0.0.1:" .. port .. "/_test/providers/mock_anthropic_sync"
    elseif provider_type == "gemini" then
        mock_base = "http://127.0.0.1:" .. port .. "/_test/providers/mock_gemini_sync"
    else
        return
    end

    local config = {
        ai_model = "test-model",
        ai_max_tokens = 8000,
        ai_api_key = "test-key",
        ai_base_url = mock_base,
        ai_provider_type = provider_type,
    }

    local mode = req.params and req.params.mode or "text"
    local messages = {{role = "user", content = mode == "tool" and "use_tool" or "hello"}}
    local tools = {{type = "function", ["function"] = {name = "list_files", description = "List files", parameters = {type = "object", properties = {path = {type = "string"}}}}}}

    local adapter = providers_mod.get(provider_type)
    local url, headers, body_tbl = adapter.build_request(config, messages, tools, false)

    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body_tbl),
        timeout = 30,
    })

    if r.error then
        resp:addheader("Content-Type", "application/json")
        resp:reply(200, "OK", json.encode({error = r.error}))
        return
    end

    local msg, usage, err = adapter.parse_response(r.body)
    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", json.encode({message = msg, usage = usage, error = err}))
end

local function mock_anthropic_sync(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    local messages = data.messages or {}
    local last_msg = messages[#messages]
    local user_text = ""
    if last_msg then
        if type(last_msg.content) == "string" then
            user_text = last_msg.content
        elseif type(last_msg.content) == "table" then
            for _, block in ipairs(last_msg.content) do
                if block.type == "text" and block.text then
                    user_text = block.text
                end
            end
        end
    end

    local response
    if user_text:match("use_tool") then
        response = {
            id = "msg_sync1",
            type = "message",
            role = "assistant",
            model = "claude-test",
            stop_reason = "tool_use",
            content = {
                {type = "text", text = "Let me check."},
                {type = "tool_use", id = "toolu_sync1", name = "list_files", input = {path = "/"}},
            },
            usage = {input_tokens = 50, output_tokens = 20},
        }
    else
        response = {
            id = "msg_sync2",
            type = "message",
            role = "assistant",
            model = "claude-test",
            stop_reason = "end_turn",
            content = {
                {type = "text", text = "Hello from Anthropic sync!"},
            },
            usage = {input_tokens = 25, output_tokens = 8},
        }
    end

    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", json.encode(response))
end

local function mock_gemini_sync(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    local contents = data.contents or {}
    local last_content = contents[#contents]
    local user_text = ""
    if last_content and last_content.parts then
        for _, part in ipairs(last_content.parts) do
            if part.text then user_text = part.text end
        end
    end

    local response
    if user_text:match("use_tool") then
        response = {
            candidates = {{
                content = {
                    parts = {
                        {text = "Let me check."},
                        {functionCall = {name = "list_files", args = {path = "/"}}},
                    },
                    role = "model",
                },
                finishReason = "STOP",
            }},
            usageMetadata = {promptTokenCount = 40, candidatesTokenCount = 15, totalTokenCount = 55},
        }
    else
        response = {
            candidates = {{
                content = {
                    parts = {{text = "Hello from Gemini sync!"}},
                    role = "model",
                },
                finishReason = "STOP",
            }},
            usageMetadata = {promptTokenCount = 25, candidatesTokenCount = 8, totalTokenCount = 33},
        }
    end

    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", json.encode(response))
end

local function mock_sap_token(req, resp)
    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", json.encode({access_token = "mock_sap_token_123", expires_in = 3600, token_type = "bearer"}))
end

local function mock_sap_claude(req, resp)
    local auth = req.headers["Authorization"] or req.headers["authorization"] or ""
    if auth ~= "Bearer mock_sap_token_123" then
        resp:addheader("Content-Type", "application/json")
        resp:reply(401, "Unauthorized", json.encode({error = "invalid token"}))
        return
    end

    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    local messages = data.messages or {}
    local last_msg = messages[#messages]
    local user_text = ""
    if last_msg then
        if type(last_msg.content) == "string" then
            user_text = last_msg.content
        elseif type(last_msg.content) == "table" then
            for _, block in ipairs(last_msg.content) do
                if block.type == "tool_result" then
                    user_text = "tool_result"
                    break
                elseif block.type == "text" and block.text then
                    user_text = block.text
                end
            end
        end
    end

    resp:addheader("Content-Type", "text/event-stream")
    resp:reply_start(200, "OK")

    if user_text:match("use_tool") then
        local events = {
            'data: {"type":"message_start","message":{"id":"msg_sap_t","type":"message","role":"assistant","content":[],"model":"claude-sonnet-4-6","stop_reason":null,"usage":{"input_tokens":50,"output_tokens":1,"cache_creation_input_tokens":2048,"cache_read_input_tokens":1024}}}',
            'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
            'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me check."}}',
            'data: {"type":"content_block_stop","index":0}',
            'data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_bdrk_sap1","name":"list_files","input":{}}}',
            'data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\""}}',
            'data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":": \\"/home\\"}"}}',
            'data: {"type":"content_block_stop","index":1}',
            'data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":35}}',
            'data: {"type":"message_stop"}',
        }
        for _, evt in ipairs(events) do
            resp:reply_chunk(evt .. "\n\n")
            fan.sleep(0.03)
        end
    else
        local events = {
            'data: {"type":"message_start","message":{"id":"msg_sap1","type":"message","role":"assistant","content":[],"model":"claude-sonnet-4-6","stop_reason":null,"usage":{"input_tokens":15,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}',
            'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
            'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello from"}}',
            'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" SAP AI Core!"}}',
            'data: {"type":"content_block_stop","index":0}',
            'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":8}}',
            'data: {"type":"message_stop"}',
        }
        for _, evt in ipairs(events) do
            resp:reply_chunk(evt .. "\n\n")
            fan.sleep(0.03)
        end
    end
    resp:reply_end()
end

local function mock_sap_claude_sync(req, resp)
    local auth = req.headers["Authorization"] or req.headers["authorization"] or ""
    if auth ~= "Bearer mock_sap_token_123" then
        resp:addheader("Content-Type", "application/json")
        resp:reply(401, "Unauthorized", json.encode({error = "invalid token"}))
        return
    end

    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    local messages = data.messages or {}
    local last_msg = messages[#messages]
    local user_text = ""
    if last_msg then
        if type(last_msg.content) == "string" then
            user_text = last_msg.content
        elseif type(last_msg.content) == "table" then
            for _, block in ipairs(last_msg.content) do
                if block.type == "text" and block.text then
                    user_text = block.text
                end
            end
        end
    end

    local response
    if user_text:match("use_tool") then
        response = {
            id = "msg_bdrk_sap_sync1",
            type = "message",
            role = "assistant",
            model = "claude-sonnet-4-6",
            stop_reason = "tool_use",
            content = {
                {type = "text", text = "Let me check."},
                {type = "tool_use", id = "toolu_bdrk_sap_s1", name = "list_files", input = {path = "/home"}},
            },
            usage = {input_tokens = 50, output_tokens = 30, cache_creation_input_tokens = 2048, cache_read_input_tokens = 1024},
        }
    else
        response = {
            id = "msg_bdrk_sap_sync2",
            type = "message",
            role = "assistant",
            model = "claude-sonnet-4-6",
            stop_reason = "end_turn",
            content = {
                {type = "text", text = "Hello from SAP sync!"},
            },
            usage = {input_tokens = 15, output_tokens = 8, cache_creation_input_tokens = 0, cache_read_input_tokens = 0},
        }
    end

    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", json.encode(response))
end

local function test_sap_ai_core(req, resp)
    local port = os.getenv("SERVICE_PORT") or "8080"
    local mock_base = "http://127.0.0.1:" .. port .. "/_test/providers"

    local config = {
        ai_model = "claude-opus-4-7",
        ai_max_tokens = 8000,
        ai_base_url = mock_base,
        ai_auth_url = mock_base .. "/mock_sap_token",
        ai_client_id = "test_client",
        ai_client_secret = "test_secret",
        ai_resource_group = "default",
        ai_deployments = {["claude-opus-4-7"] = "mock_deploy_id"},
        ai_provider_type = "sap_ai_core",
    }

    local mode = req.params and req.params.mode or "text"
    local messages = {{role = "user", content = mode == "tool" and "use_tool" or "hello"}}
    local tools = {{type = "function", ["function"] = {name = "list_files", description = "List files", parameters = {type = "object", properties = {path = {type = "string"}}}}}}

    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:reply_start(200, "OK")

    local function send_event(event_data)
        resp:reply_chunk("data: " .. json.encode(event_data) .. "\n\n")
    end

    send_event({type = "connected"})

    local adapter = providers_mod.get("sap_ai_core")
    local url, headers, body_tbl = adapter.build_request(config, messages, tools, true)
    if not url then
        send_event({type = "error", content = "build_request returned nil"})
        send_event({type = "done"})
        resp:reply_end()
        return
    end

    local state = adapter.new_state(config)

    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body_tbl),
        timeout = 30,
        onreceive = function(chunk)
            local events = adapter.process_chunk(chunk, state)
            for _, evt in ipairs(events) do
                if evt.type == "content" then
                    send_event({type = "chunk", content = evt.text})
                end
            end
        end,
    })

    if r and r.error then
        send_event({type = "error", content = "request failed: " .. r.error})
    elseif r and r.responseCode and r.responseCode ~= 200 then
        send_event({type = "error", content = "returned " .. tostring(r.responseCode) .. ": " .. (r.body or "")})
    end

    send_event({type = "assistant_end"})
    local msg, _, finish_reason, usage = adapter.build_response(state)
    send_event({type = "result", message = msg, finish_reason = finish_reason, usage = usage})
    send_event({type = "done"})
    resp:reply_end()
end

local function test_sap_ai_core_sync(req, resp)
    local port = os.getenv("SERVICE_PORT") or "8080"
    local mock_base = "http://127.0.0.1:" .. port .. "/_test/providers"

    local config = {
        ai_model = "claude-opus-4-7",
        ai_max_tokens = 8000,
        ai_base_url = mock_base,
        ai_auth_url = mock_base .. "/mock_sap_token",
        ai_client_id = "test_client",
        ai_client_secret = "test_secret",
        ai_resource_group = "default",
        ai_deployments = {["claude-opus-4-7"] = "mock_deploy_id"},
        ai_provider_type = "sap_ai_core",
    }

    local mode = req.params and req.params.mode or "text"
    local messages = {{role = "user", content = mode == "tool" and "use_tool" or "hello"}}
    local tools = {{type = "function", ["function"] = {name = "list_files", description = "List files", parameters = {type = "object", properties = {path = {type = "string"}}}}}}

    local adapter = providers_mod.get("sap_ai_core")
    local url, headers, body_tbl = adapter.build_request(config, messages, tools, false)
    if not url then
        resp:addheader("Content-Type", "application/json")
        resp:reply(200, "OK", json.encode({error = "build_request returned nil"}))
        return
    end

    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body_tbl),
        timeout = 30,
    })

    if r.error then
        resp:addheader("Content-Type", "application/json")
        resp:reply(200, "OK", json.encode({error = r.error}))
        return
    end

    local msg, usage, err = adapter.parse_response(r.body)
    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", json.encode({message = msg, usage = usage, error = err}))
end

local function test_openai_truncated(req, resp)
    local port = os.getenv("SERVICE_PORT") or "8080"
    local mock_base = "http://127.0.0.1:" .. port .. "/_test/providers/openai_trunc"

    local config = {
        ai_model = "test-model",
        ai_max_tokens = 8000,
        ai_api_key = "test-key",
        ai_base_url = mock_base,
        ai_provider_type = "openai",
    }

    local messages = {{role = "user", content = "use_tool"}}
    local tools = {{type = "function", ["function"] = {name = "create_file", description = "Create a file", parameters = {type = "object", properties = {path = {type = "string"}, content = {type = "string"}}}}}}

    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:reply_start(200, "OK")

    local function send_event(event_data)
        resp:reply_chunk("data: " .. json.encode(event_data) .. "\n\n")
    end

    send_event({type = "connected"})

    local adapter = providers_mod.get("openai")
    local url, headers, body_tbl = adapter.build_request(config, messages, tools, true)
    local state = adapter.new_state()

    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body_tbl),
        timeout = 30,
        onreceive = function(chunk)
            local events = adapter.process_chunk(chunk, state)
            for _, evt in ipairs(events) do
                if evt.type == "content" then
                    send_event({type = "chunk", content = evt.text})
                end
            end
        end,
    })

    if r and r.error then
        send_event({type = "error", content = "request failed: " .. r.error})
    end

    send_event({type = "assistant_end"})

    local msg, _, finish_reason, usage = adapter.build_response(state)
    send_event({type = "result", message = msg, finish_reason = finish_reason, usage = usage})
    send_event({type = "done"})
    resp:reply_end()
end

local function mock_openai_truncated(req, resp)
    resp:addheader("Content-Type", "text/event-stream")
    resp:reply_start(200, "OK")

    local events = {
        'data: {"id":"chatcmpl-trunc","object":"chat.completion.chunk","created":1000,"model":"test","choices":[{"index":0,"delta":{"role":"assistant","content":"I will create"},"finish_reason":null}]}',
        'data: {"id":"chatcmpl-trunc","object":"chat.completion.chunk","created":1000,"model":"test","choices":[{"index":0,"delta":{"content":" the file."},"finish_reason":null}]}',
        'data: {"id":"chatcmpl-trunc","object":"chat.completion.chunk","created":1000,"model":"test","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_trunc","type":"function","function":{"name":"create_file","arguments":""}}]},"finish_reason":null}]}',
        'data: {"id":"chatcmpl-trunc","object":"chat.completion.chunk","created":1000,"model":"test","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"path\\": \\"test.js"}}]},"finish_reason":null}]}',
        'data: {"id":"chatcmpl-trunc","object":"chat.completion.chunk","created":1000,"model":"test","choices":[{"index":0,"delta":{},"finish_reason":"length"}],"usage":{"prompt_tokens":100,"completion_tokens":4096,"total_tokens":4196}}',
        'data: [DONE]',
    }
    for _, evt in ipairs(events) do
        resp:reply_chunk(evt .. "\n\n")
        fan.sleep(0.02)
    end
    resp:reply_end()
end

local function mock_echo_model(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end
    local model = data.model or "unknown"
    resp:addheader("Content-Type", "application/json")
    resp:reply(200, "OK", json.encode({
        id = "chatcmpl-echo",
        object = "chat.completion",
        model = model,
        choices = {{
            index = 0,
            message = {role = "assistant", content = "model=" .. model},
            finish_reason = "stop",
        }},
        usage = {prompt_tokens = 1, completion_tokens = 1, total_tokens = 2},
    }))
end

-- Slow OpenAI-compatible stream so chat pending-queue tests can race a busy session.
local function mock_slow_model(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end
    local model = data.model or "slow-model"
    local stream = data.stream == true
    if not stream then
        fan.sleep(2.5)
        resp:addheader("Content-Type", "application/json")
        resp:reply(200, "OK", json.encode({
            id = "chatcmpl-slow",
            object = "chat.completion",
            model = model,
            choices = {{
                index = 0,
                message = {role = "assistant", content = "slow ok"},
                finish_reason = "stop",
            }},
            usage = {prompt_tokens = 1, completion_tokens = 1, total_tokens = 2},
        }))
        return
    end
    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:reply_start(200, "OK")
    -- Hold the session busy long enough for a second POST to enqueue.
    fan.sleep(2.0)
    local events = {
        'data: {"id":"chatcmpl-slow","object":"chat.completion.chunk","created":1,"model":"' .. model .. '","choices":[{"index":0,"delta":{"role":"assistant","content":"slow"},"finish_reason":null}]}',
        'data: {"id":"chatcmpl-slow","object":"chat.completion.chunk","created":1,"model":"' .. model .. '","choices":[{"index":0,"delta":{"content":" ok"},"finish_reason":null}]}',
        'data: {"id":"chatcmpl-slow","object":"chat.completion.chunk","created":1,"model":"' .. model .. '","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":2,"total_tokens":3}}',
        'data: [DONE]',
    }
    for _, evt in ipairs(events) do
        resp:reply_chunk(evt .. "\n\n")
        fan.sleep(0.05)
    end
    resp:reply_end()
end

local function mock_copilot_refresh(req, resp)
    local auth = req.headers["Authorization"] or req.headers["authorization"] or ""
    if auth ~= "Bearer new-token" then
        resp:addheader("Content-Type", "application/json; charset=utf-8")
        resp:reply(401, "Unauthorized", json.encode({message = "IDE token expired: unauthorized: token expired"}))
        return
    end
    resp:addheader("Content-Type", "text/event-stream; charset=utf-8")
    resp:reply_start(200, "OK")
    resp:reply_chunk('data: {"type":"response.output_text.delta","delta":"refreshed ok"}\n\n')
    resp:reply_chunk('data: {"type":"response.completed","response":{"model":"copilot-test","usage":{"input_tokens":2,"output_tokens":2,"total_tokens":4}}}\n\n')
    resp:reply_chunk("data: [DONE]\n\n")
    resp:reply_end()
end

local function mock_openai_200_error(_, resp)
    local inner = json.encode({
        error = {
            code = "context_length_exceeded",
            message = "Input tokens exceed the configured limit of 922000 tokens.",
            param = "messages",
            type = "invalid_request_error",
        },
    })
    resp:addheader("Content-Type", "application/json; charset=utf-8")
    resp:reply(200, "OK", json.encode({
        errorMessage = inner .. "\n",
        errorCode = "UPSTREAM_LLM_ERROR",
        statusCode = 400,
        errorArgs = {provider = "openai"},
    }))
end

local function mock_openai_200_parse_error(_, resp)
    resp:addheader("Content-Type", "application/json; charset=utf-8")
    resp:reply(200, "OK", json.encode({
        errorCode = "UNKNOWN_PROXY_ERROR",
        diagnostic = "upstream returned an unsupported payload",
    }))
end

function onGet(req, resp)
    local path = req.path or ""
    if path:match("/mock_gemini_header/v1beta/models$") then
        if req.headers.authorization ~= "Bearer qa-gemini-fixture" then
            resp:reply(401, "Unauthorized", "missing fixture header")
            return
        end
        local second = req.params.pageToken == "second"
        resp:addheader("Content-Type", "application/json; charset=utf-8")
        resp:reply(200, "OK", json.encode({models = {
            {name = second and "models/gemini-fixture-b" or "models/gemini-fixture-a",
                displayName = second and "Fixture B" or "Fixture A", inputTokenLimit = 8192, outputTokenLimit = 1024},
        }, nextPageToken = not second and "second" or nil}))
    elseif path:match("/anthropic$") then
        test_provider(req, resp, "anthropic")
    elseif path:match("/gemini$") then
        test_provider(req, resp, "gemini")
    elseif path:match("/anthropic_sync$") then
        test_provider_nonstream(req, resp, "anthropic")
    elseif path:match("/gemini_sync$") then
        test_provider_nonstream(req, resp, "gemini")
    elseif path:match("/openai_truncated$") then
        test_openai_truncated(req, resp)
    elseif path:match("/sap_ai_core_sync$") then
        test_sap_ai_core_sync(req, resp)
    elseif path:match("/sap_ai_core$") then
        test_sap_ai_core(req, resp)
    else
        resp:addheader("Content-Type", "application/json")
        resp:reply(404, "Not Found", json.encode({error = "unknown provider test path"}))
    end
end

function onPost(req, resp)
    local path = req.path or ""
    if path:match("/mock_gemini_header/v1beta/models/") then
        if req.headers.authorization ~= "Bearer qa-gemini-fixture" then
            resp:reply(401, "Unauthorized", "missing fixture header")
            return
        end
        mock_gemini(req, resp)
    elseif path:match("/mock_copilot_refresh/responses$") then
        mock_copilot_refresh(req, resp)
    elseif path:match("/mock_openai_200_error/chat/completions") then
        mock_openai_200_error(req, resp)
    elseif path:match("/mock_openai_200_parse_error/chat/completions") then
        mock_openai_200_parse_error(req, resp)
    elseif path:match("/echo_model/chat/completions") then
        mock_echo_model(req, resp)
    elseif path:match("/slow_model/chat/completions") then
        mock_slow_model(req, resp)
    elseif path:match("/openai_trunc/chat/completions") then
        mock_openai_truncated(req, resp)
    elseif path:match("/mock_openai_truncated") then
        mock_openai_truncated(req, resp)
    elseif path:match("/mock_sap_token/oauth/token") then
        mock_sap_token(req, resp)
    elseif path:match("/v2/inference/deployments/mock_deploy_id/invoke%-with%-response%-stream") then
        mock_sap_claude(req, resp)
    elseif path:match("/v2/inference/deployments/mock_deploy_id/invoke") then
        mock_sap_claude_sync(req, resp)
    elseif path:match("/mock_anthropic_sync") then
        mock_anthropic_sync(req, resp)
    elseif path:match("/mock_gemini_sync") then
        mock_gemini_sync(req, resp)
    elseif path:match("/mock_anthropic") then
        mock_anthropic(req, resp)
    elseif path:match("/mock_gemini") then
        mock_gemini(req, resp)
    else
        resp:addheader("Content-Type", "application/json")
        resp:reply(404, "Not Found", json.encode({error = "unknown mock path"}))
    end
end

return {
    pattern = "^/_test/providers",
    onGet = onGet,
    onPost = onPost,
}
