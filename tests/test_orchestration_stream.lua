-- Orchestration v2 request/SSE/TTFT regression without external provider calls.
local json = require "fan.json"
return function()
    local sap = require "providers.sap_ai_core"
    local http = require "http_compat"
    local saved = http.post
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local config = {ai_provider_type = "sap_ai_core", ai_model = "anthropic--claude-test",
        ai_base_url = "https://orch.invalid", ai_orchestration_url = "https://orch.invalid",
        ai_auth_url = "https://auth.invalid", ai_client_id = "orch-stream-fixture", ai_client_secret = "fixture-secret",
        ai_sap_api_mode = "orchestration", ai_max_tokens = 100,
        ai_orchestration_config = {filtering = {input = {filters = json.array()}}}}
    local ok, err = pcall(function()
        http.post = function() return {responseCode = 200, body = '{"access_token":"fixture-token","expires_in":3600}'} end
        local url, headers, body = sap.build_request(config, {{role = "user", content = "hello"}}, nil, true)
        check("stream switch and usage", body.config.stream.enabled and body.config.modules.prompt_templating.model.params.stream_options.include_usage)
        check("SSE endpoint and accept", url == "https://orch.invalid/v2/completion" and headers.Accept == "text/event-stream")
        check("configuration preserved", config.ai_orchestration_config.prompt_templating == nil and body.config.modules.filtering ~= nil)
        local _, _, sync = sap.build_request(config, {{role = "user", content = "hello"}}, nil, false)
        check("sync stays nonstream", sync.config.stream == nil)
        local state = sap.new_state(config)
        check("Claude orchestration uses normalized parser", state.is_orchestration and not state.is_claude)
        local frames = {
            {intermediate_results = {choices = {{delta = {content = "unfiltered-secret"}}}}},
            {final_result = {model = config.ai_model, choices = {{index = 0, delta = {reasoning_content = {{content = "Thinking"}}}}}}},
            {final_result = {choices = {{index = 0, delta = {content = "Hello "}}}}},
            {final_result = {choices = {{index = 0, delta = {content = "world"}}}}},
            {final_result = {choices = {{index = 0, delta = {tool_calls = {{index = 0, id = "call-1", ["function"] = {name = "lookup", arguments = '{"q":'}}}}}}}},
            {final_result = {choices = {{index = 0, delta = {tool_calls = {{index = 0, ["function"] = {arguments = '"x"}'}}}}, finish_reason = "tool_calls"}}}},
            {final_result = {choices = json.array(), usage = {prompt_tokens = 10, completion_tokens = 5, total_tokens = 15,
                prompt_tokens_details = {cached_tokens = 3}, completion_tokens_details = {reasoning_tokens = 2}}}},
        }
        local wire = ""
        for _, frame in ipairs(frames) do wire = wire .. "data:" .. json.encode(frame) .. "\r\n\r\n" end
        wire = wire .. "data: [DONE]\n\n"
        local emitted = json.array()
        for i = 1, #wire, 7 do
            for _, event in ipairs(sap.process_chunk(wire:sub(i, i + 6), state)) do emitted[#emitted + 1] = event end
        end
        local msg, parse_err, finish, usage = sap.build_response(state)
        check("chunk boundaries preserve text", msg and msg.content == "Hello world" and not parse_err)
        check("reasoning emitted", emitted[1].type == "thinking" and emitted[1].text == "Thinking")
        check("tool fragments assembled", msg.tool_calls[1]["function"].arguments == '{"q":"x"}' and finish == "tool_calls")
        check("usage preserved", usage.prompt_tokens == 10 and usage.completion_tokens == 5 and usage.cached_tokens == 3)
        check("intermediate content excluded", not json.encode(emitted):find("unfiltered-secret", 1, true))
        local failure = sap.new_state(config)
        sap.process_chunk('data: {"error":{"message":"fixture denied"}}\n\n', failure)
        check("error envelope propagated", failure.error and failure.error:find("fixture denied", 1, true))
        local nested_failure = sap.new_state(config)
        sap.process_chunk('data: {"final_result":{"error":{"message":"nested fixture denied"}}}\n\n', nested_failure)
        local nested_message, nested_error = sap.build_response(nested_failure)
        check("nested final error propagated", not nested_message and nested_error and nested_error:find("nested fixture denied", 1, true))
        local malformed = sap.new_state(config)
        sap.process_chunk('data: not-json\n\ndata: {"final_result":false}\n\n', malformed)
        check("malformed envelopes do not emit content", #malformed.content_parts == 0 and not malformed.error)
        http.post = function(request)
            if request.url:find("oauth/token", 1, true) then return {responseCode = 200, body = '{"access_token":"fixture-token","expires_in":3600}'} end
            local sent = json.decode(request.body)
            check("stream pipeline sends enabled", sent.config.stream.enabled)
            for _, frame in ipairs(frames) do
                require("fan").sleep(0.01)
                request.onreceive("data: " .. json.encode(frame) .. "\n\n")
            end
            request.onreceive("data: [DONE]\n\n")
            return {responseCode = 200, body = ""}
        end
        local events = json.array()
        local message, stream_error, reason, stream_usage = require("ai_streaming").call(config,
            {{role = "user", content = "hello"}}, nil, function(event) events[#events + 1] = event end)
        check("shared stream returns response", message and message.content == "Hello world" and not stream_error and reason == "tool_calls")
        check("shared TTFT measured", stream_usage and stream_usage.ttft_s and stream_usage.ttft_s > 0)
        print("PASS orchestration_stream: " .. count .. " checks")
    end)
    http.post = saved
    assert(ok, err)
    return true
end
