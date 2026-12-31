local json = require "fan.json"
local error_utils = require "providers.error_utils"
local ai_streaming = require "ai_streaming"

local failures = 0
local function check(name, condition, detail)
    if condition then
        print("PASS " .. name)
    else
        failures = failures + 1
        print("FAIL " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

return function()
    local sanitized = ai_streaming.sanitize_request_messages({
        {role = "system", content = json.null},
        {role = "user", content = json.null},
        {role = "assistant", content = json.null},
        {role = "assistant", content = ""},
        {role = "tool", tool_call_id = "orphan", content = "stale"},
        {role = "assistant", content = json.null, tool_calls = json.array({
            {id = "call-null", ["function"] = {name = "probe", arguments = json.null}},
        })},
        {role = "tool", tool_call_id = "call-null", content = "done"},
        {role = "user", content = json.array({{type = "text", text = "keep parts"}})},
    })
    check("request sanitizer replaces null text content", sanitized[1].content == ""
        and sanitized[2].content == "" and sanitized[4].content == "done", sanitized)
    check("request sanitizer drops null and empty assistant plus orphan tool",
        #sanitized == 5 and sanitized[3].role == "assistant" and sanitized[5].role == "user", sanitized)
    check("request sanitizer keeps assistant tool call", sanitized[3].tool_calls
        and sanitized[3].tool_calls[1]["function"].arguments == "{}", sanitized)
    check("request sanitizer preserves paired tool result", sanitized[4].role == "tool"
        and sanitized[4].tool_call_id == "call-null", sanitized)
    check("request sanitizer preserves multimodal content", type(sanitized[5].content) == "table"
        and sanitized[5].content[1].text == "keep parts", sanitized)

    -- Anthropic convert_messages produces provider-native block lists. The final
    -- sanitizer runs AFTER that conversion, so it must not coerce block arrays
    -- (that recreated a non-final empty assistant → Claude 400
    -- "messages.1: all messages must have non-empty content").
    local anthropic_converted = ai_streaming.sanitize_request_messages({
        {role = "user", content = json.array({{type = "text", text = "clone and analyze"}})},
        {role = "assistant", content = json.array({
            {type = "text", text = ""},
            {type = "tool_use", id = "toolu_1", name = "ssh_test", input = json.object()},
        })},
        {role = "user", content = json.array({
            {type = "tool_result", tool_use_id = "toolu_1", content = "ok"},
        })},
        {role = "assistant", content = json.array({{type = "text", text = ""}})},
    })
    check("sanitizer preserves anthropic assistant tool_use block list",
        #anthropic_converted == 4
            and type(anthropic_converted[2].content) == "table"
            and anthropic_converted[2].content[2].type == "tool_use", anthropic_converted)
    check("sanitizer preserves anthropic tool_result block list",
        type(anthropic_converted[3].content) == "table"
            and anthropic_converted[3].content[1].type == "tool_result", anthropic_converted)
    check("sanitizer keeps final anthropic empty-text block message",
        #anthropic_converted == 4 and anthropic_converted[4].role == "assistant", anthropic_converted)

    local sap_style = {
        errorMessage = "The model gpt-5.6-luna is temporarily unavailable due to high demand across all users.",
        errorCode = "PROVIDER_RATE_LIMIT_EXCEEDED",
        statusCode = 429,
    }
    local msg = error_utils.message(sap_style)
    check("extracts SAP-style errorMessage", msg:find("temporarily unavailable", 1, true) ~= nil, msg)
    check("includes HTTP status prefix", msg:match("^HTTP 429: ") ~= nil, msg)
    check("includes provider error code", msg:find("PROVIDER_RATE_LIMIT_EXCEEDED", 1, true) ~= nil, msg)
    check("accepts string status code", error_utils.is_error({errorMessage = "busy", statusCode = "429"}), "string status code")

    check("openai nested error message",
        error_utils.message({error = {message = "quota exceeded", code = 429}}):find("quota exceeded", 1, true) ~= nil,
        error_utils.message({error = {message = "quota exceeded", code = 429}}))
    check("string error field",
        error_utils.message({error = "bad token"}):find("bad token", 1, true) ~= nil,
        error_utils.message({error = "bad token"}))
    check("fallback on plain body",
        error_utils.message("gateway timeout", "gateway timeout", 504):find("gateway timeout", 1, true) ~= nil,
        error_utils.message("gateway timeout", "gateway timeout", 504))
    check("numeric error code is not a prefix",
        error_utils.message({error = {message = "x", code = 429}}):find("%[429%]") == nil,
        error_utils.message({error = {message = "x", code = 429}}))

    local openai = require "providers.openai"
    local o_msg, o_usage, o_err = openai.parse_response(json.encode(sap_style))
    check("openai parse_response reports rate limit error",
        o_err and o_err:find("PROVIDER_RATE_LIMIT_EXCEEDED", 1, true) ~= nil, o_err)
    check("openai parse_response keeps status code", o_err and o_err:match("^HTTP 429") ~= nil, o_err)

    local openai_cost_msg, openai_cost_usage, openai_cost_err = openai.parse_response(json.encode({
        choices = json.array({{message = {role = "assistant", content = "ok"}}}),
        usage = {
            prompt_tokens = 10,
            completion_tokens = 3,
            total_tokens = 13,
            cost = 0.0042,
        },
    }))
    check("openai sync usage preserves cost",
        openai_cost_err == nil and openai_cost_usage and openai_cost_usage.cost == 0.0042,
        openai_cost_err or openai_cost_usage)

    local openai_stream_state = openai.new_state()
    openai.process_chunk("data: " .. json.encode({
        id = "chatcmpl-cost",
        model = "test",
        choices = json.array({{delta = {content = "ok"}, finish_reason = "stop"}}),
        usage = {prompt_tokens = 10, completion_tokens = 3, total_tokens = 13, total_cost = 0.0051},
    }) .. "\n\n", openai_stream_state)
    local openai_stream_msg, _, _, openai_stream_usage = openai.build_response(openai_stream_state)
    check("openai stream usage preserves total_cost",
        openai_stream_msg and openai_stream_usage and openai_stream_usage.cost == 0.0051,
        openai_stream_usage)

    local openai_reasoning_state = openai.new_state()
    local reasoning_events = openai.process_chunk("data: " .. json.encode({
        id = "chatcmpl-reasoning",
        model = "qwen3.8-27b-dev-preview",
        choices = json.array({{delta = {reasoning = "Now"}, finish_reason = nil}}),
    }) .. "\n\n", openai_reasoning_state)
    local openai_reasoning_msg = openai.build_response(openai_reasoning_state)
    check("openai stream reasoning alias maps to thinking",
        reasoning_events[1] and reasoning_events[1].type == "thinking"
            and reasoning_events[1].text == "Now"
            and openai_reasoning_state.reasoning_parts[1] == "Now",
        openai_reasoning_state)
    check("openai stream reasoning is preserved in message",
        openai_reasoning_msg and openai_reasoning_msg.reasoning == "Now",
        openai_reasoning_msg)

    local openai_reasoning_response_msg, _, openai_reasoning_response_err = openai.parse_response(json.encode({
        choices = json.array({{message = {role = "assistant", content = "ok", reasoning_text = "Think"}}}),
    }))
    check("openai sync reasoning_text maps to message reasoning",
        openai_reasoning_response_err == nil and openai_reasoning_response_msg
            and openai_reasoning_response_msg.reasoning == "Think",
        openai_reasoning_response_err or openai_reasoning_response_msg)

    local openai_cache_msg, openai_cache_usage, openai_cache_err = openai.parse_response(json.encode({
        choices = json.array({{message = {role = "assistant", content = "ok"}}}),
        usage = {
            prompt_tokens = 53192,
            completion_tokens = 57,
            total_tokens = 53249,
            prompt_tokens_details = {cached_tokens = 0, created_cache_tokens = 51744},
        },
    }))
    check("openai sync usage maps created cache tokens",
        openai_cache_msg and openai_cache_err == nil and openai_cache_usage
            and openai_cache_usage.cached_tokens == 0
            and openai_cache_usage.cache_creation_tokens == 51744,
        openai_cache_err or openai_cache_usage)

    local openai_cache_state = openai.new_state()
    openai.process_chunk("data: " .. json.encode({
        id = "chatcmpl-cache-create",
        model = "qwen3.8-27b-dev-preview",
        choices = json.array({{delta = {content = ""}, finish_reason = "stop"}}),
        usage = {
            prompt_tokens = 53192,
            completion_tokens = 57,
            total_tokens = 53249,
            prompt_tokens_details = {cached_tokens = 0, created_cache_tokens = 51744},
        },
    }) .. "\n\n", openai_cache_state)
    local _, _, _, openai_stream_cache_usage = openai.build_response(openai_cache_state)
    check("openai stream usage maps created cache tokens",
        openai_stream_cache_usage and openai_stream_cache_usage.cache_creation_tokens == 51744,
        openai_stream_cache_usage)

    local anthropic = require "providers.anthropic"
    local a_msg, a_usage, a_err = anthropic.parse_response(json.encode(sap_style))
    check("anthropic parse_response reports rate limit error",
        a_err and a_err:find("PROVIDER_RATE_LIMIT_EXCEEDED", 1, true) ~= nil, a_err)

    local anthropic_empty_state = anthropic.new_state()
    anthropic.process_chunk("data: " .. json.encode({
        type = "message_start",
        message = {model = "claude-test", usage = {input_tokens = 1}},
    }) .. "\n\n", anthropic_empty_state)
    anthropic.process_chunk("data: " .. json.encode({
        type = "message_delta",
        delta = {stop_reason = "end_turn"},
        usage = {output_tokens = 3},
    }) .. "\n\n", anthropic_empty_state)
    anthropic.process_chunk("data: " .. json.encode({type = "message_stop"}) .. "\n\n", anthropic_empty_state)
    local empty_msg, empty_err = anthropic.build_response(anthropic_empty_state)
    check("anthropic rejects empty end_turn response", empty_msg == nil and empty_err == "empty Anthropic response", empty_err)

    local anthropic_tool_state = anthropic.new_state()
    anthropic.process_chunk("data: " .. json.encode({
        type = "content_block_start",
        index = 0,
        content_block = {type = "tool_use", id = "toolu_empty_text", name = "todo", input = json.object()},
    }) .. "\n\n", anthropic_tool_state)
    anthropic.process_chunk("data: " .. json.encode({type = "content_block_stop", index = 0}) .. "\n\n", anthropic_tool_state)
    anthropic.process_chunk("data: " .. json.encode({
        type = "message_delta",
        delta = {stop_reason = "tool_use"},
    }) .. "\n\n", anthropic_tool_state)
    local tool_msg, tool_err = anthropic.build_response(anthropic_tool_state)
    check("anthropic keeps tool-only response", tool_msg and tool_msg.tool_calls and #tool_msg.tool_calls == 1 and tool_err == nil, tool_err)

    local gemini = require "providers.gemini"
    local g_msg, g_usage, g_err = gemini.parse_response(json.encode(sap_style))
    check("gemini parse_response reports rate limit error",
        g_err and g_err:find("PROVIDER_RATE_LIMIT_EXCEEDED", 1, true) ~= nil, g_err)

    local sap = require "providers.sap_ai_core"
    local s_msg, s_usage, s_err = sap.parse_response(json.encode(sap_style))
    check("sap_ai_core parse_response reports rate limit error",
        s_err and s_err:find("PROVIDER_RATE_LIMIT_EXCEEDED", 1, true) ~= nil, s_err)

    local responses = require "providers.openai-responses"
    local r_msg, r_usage, r_err = responses.parse_response(json.encode(sap_style))
    check("openai responses parse_response reports rate limit error",
        r_err and r_err:find("PROVIDER_RATE_LIMIT_EXCEEDED", 1, true) ~= nil, r_err)

    -- Synthetic equivalents of tool-only and text+tool truncated Responses streams.
    -- No live provider calls or trace payloads are used in these regressions.
    local function feed(state, event, separator)
        responses.process_chunk("data: " .. json.encode(event) .. (separator or "\n\n"), state)
    end
    local function tool_stream(with_text, item_done)
        local state = responses.new_state()
        if with_text then
            feed(state, {type = "response.output_item.added", output_index = 0, item = {type = "message"}})
            feed(state, {type = "response.output_text.delta", delta = "Partial reply"})
            feed(state, {type = "response.output_item.done", output_index = 0, item = {type = "message"}})
        end
        feed(state, {type = "response.output_item.added", output_index = 2,
            item = {type = "function_call", call_id = "call_synthetic", name = "probe"}})
        feed(state, {type = "response.function_call_arguments.delta", output_index = 2,
            delta = '{"private":"synthetic-value"}'})
        if item_done then
            feed(state, {type = "response.function_call_arguments.done", output_index = 2,
                arguments = '{"private":"synthetic-value"}'})
            feed(state, {type = "response.output_item.done", output_index = 2,
                item = {type = "function_call", status = "completed"}}, "\r\n\r\n")
        end
        return state
    end
    local runtime = require "agent_runtime"
    for _, with_text in ipairs({false, true}) do
        local state = tool_stream(with_text, true)
        local msg, err = responses.build_response(state)
        local label = with_text and "text+tool" or "tool-only"
        local d = responses.stream_diagnostics(state)
        check(label .. " missing terminal is classified", d.reason == "missing_response_completed"
            and d.terminal_event == "none" and d.last_event == "response.output_item.done", err)
        check(label .. " counts completed observed items", d.output_items == (with_text and 2 or 1)
            and d.completed_items == d.output_items and d.tool_calls == 1 and d.completed_tool_calls == 1)
        check(label .. " rejects completed item without response.completed", not state.completed
            and err and err:find("[tools_withheld]", 1, true) ~= nil
            and (not msg or not msg.tool_calls), err)
        check(label .. " preserves only partial text", with_text and msg and msg.content == "Partial reply"
            or not with_text and msg == nil)
        local safe = json.encode(d) .. err
        check(label .. " diagnostics omit payloads", not safe:find("synthetic-value", 1, true)
            and not safe:find("call_synthetic", 1, true) and not safe:find("Partial reply", 1, true))

        local executed, ai_calls = 0, 0
        local persisted, emitted = json.array(), json.array()
        local function options(messages, call_ai)
            return {
                messages = messages, config = {agent_max_iterations = 3},
                tools = {{type = "function", ["function"] = {name = "probe"}}},
                call_ai = call_ai, is_stopped = function() return false end,
                execute_tool = function() executed = executed + 1; return "{}" end,
                persist_message = function(m) persisted[#persisted + 1] = m end,
                send_event = function(e) emitted[#emitted + 1] = e end,
            }
        end
        local turn = runtime.run_turn(options({{role = "user", content = "probe"}}, function()
            ai_calls = ai_calls + 1
            return responses.build_response(state)
        end))
        check(label .. " runtime stops without executing tools", turn.stream_incomplete
            and executed == 0 and ai_calls == 1 and turn.ai_error
            and turn.ai_error:find("were not executed", 1, true) ~= nil, turn.ai_error)
        local partial_count, marker_count, tool_rows = 0, 0, 0
        for _, row in ipairs(persisted) do
            if row.role == "assistant" and row.content == "Partial reply" then partial_count = partial_count + 1 end
            if row.role == "notification" and row.content == "__stream_incomplete__" then marker_count = marker_count + 1 end
            if row.tool_calls or row.role == "tool" then tool_rows = tool_rows + 1 end
        end
        check(label .. " history has no withheld tool calls", partial_count == (with_text and 1 or 0)
            and marker_count == 1 and tool_rows == 0)
        check(label .. " emits recovery error", emitted[#emitted] and emitted[#emitted].type == "error"
            and emitted[#emitted].content == turn.ai_error)
        local next_messages = turn.messages
        next_messages[#next_messages + 1] = {role = "user", content = "continue"}
        local resumed = runtime.run_turn(options(next_messages, function()
            ai_calls = ai_calls + 1
            return {role = "assistant", content = "Fresh response"}, nil, "stop"
        end))
        check(label .. " resume requests new response without replaying old tool", resumed.done
            and not resumed.stream_incomplete and ai_calls == 2 and executed == 0)
    end
    local original_call = responses.call
    local attempts = 0
    responses.call = function()
        attempts = attempts + 1
        return responses.build_response(tool_stream(false, true))
    end
    local retry_ok, retry_msg, retry_err = pcall(ai_streaming.call,
        {ai_provider_type = "openai-responses", ai_retries = 3}, {{role = "user", content = "probe"}})
    responses.call = original_call
    check("incomplete Responses stream is never automatically retried", retry_ok and attempts == 1
        and retry_msg == nil and type(retry_err) == "string"
        and retry_err:find("[missing_response_completed]", 1, true) ~= nil, retry_err)

    -- Explicit SSE throttling/capacity rejection is safe to retry only before output.
    for _, failure_code in ipairs({"rate_limit_exceeded", "no_capacity"}) do
    local failure_type = failure_code == "no_capacity" and json.null or "too_many_requests"
    local base_check = check
    local function check(name, condition, detail)
        base_check(failure_code .. ": " .. name, condition, detail)
    end
    local function limited_state(event_type, output_kind)
        local state = responses.new_state()
        feed(state, {type = "response.created", response = {status = "in_progress"}})
        if output_kind == "text" then
            feed(state, {type = "response.output_text.delta", delta = "Partial"})
        elseif output_kind == "thinking" then
            feed(state, {type = "response.reasoning_summary_text.delta", delta = "Thinking"})
        elseif output_kind == "tool" then
            feed(state, {type = "response.output_item.added", output_index = 0,
                item = {type = "function_call", call_id = "synthetic", name = "probe"}})
        end
        local err = {code = failure_code, type = failure_type, message = "synthetic throttle/capacity rejection"}
        feed(state, event_type == "response.failed"
            and {type = event_type, response = {error = err}}
            or {type = "error", error = err})
        return state
    end
    for _, event_type in ipairs({"error", "response.failed"}) do
        local state = limited_state(event_type)
        local msg, err = responses.build_response(state)
        check(event_type .. " no-output throttle keeps structured classification", msg == nil
            and state.error_code == failure_code and state.error_type == failure_type
            and err:find("[" .. failure_code .. "]", 1, true)
            and not err:find("__stream_incomplete__", 1, true), err)
    end
    for _, kind in ipairs({"text", "thinking", "tool"}) do
        local state = limited_state("error", kind)
        local _, err = responses.build_response(state)
        check("throttle after " .. kind .. " never replays", responses.retryable_stream_error(state) == nil
            and err:find("__stream_incomplete__:", 1, true) == 1, err)
    end
    local observed_item = limited_state("error")
    feed(observed_item, {type = "response.output_item.added", output_index = 0, item = {type = "reasoning"}})
    check("throttle after output item is not replayed", responses.retryable_stream_error(observed_item) == nil)
    for _, event_type in ipairs({"error", "response.failed"}) do
        for _, token_field in ipairs({"output_tokens", "completion_tokens"}) do
            local billed_output = responses.new_state()
            local failure = {error = {code = failure_code, message = "synthetic billed failure"},
                usage = {[token_field] = 1}}
            feed(billed_output, event_type == "response.failed"
                and {type = event_type, response = failure}
                or {type = event_type, error = failure.error, usage = failure.usage})
            local _, billed_err = responses.build_response(billed_output)
            check(event_type .. " with " .. token_field .. " is not replayed",
                billed_output.usage and billed_output.usage[token_field] == 1
                and responses.retryable_stream_error(billed_output) == nil
                and billed_err:find("__stream_incomplete__:", 1, true) == 1, billed_err)
        end
    end
    for _, field in ipairs({"code", "type"}) do
        local classified = responses.new_state()
        feed(classified, {type = "error", error = {message = "synthetic independent classification",
            [field] = field == "code" and failure_code or "too_many_requests"}})
        check("throttle classification accepts " .. field .. " independently",
            responses.retryable_stream_error(classified) ~= nil)
    end
    local unknown_failure = limited_state("error")
    unknown_failure.error_code, unknown_failure.error_type = "invalid_request", "invalid_request_error"
    check("non-throttling SSE failure stays protected", responses.retryable_stream_error(unknown_failure) == nil)
    attempts = 0
    local retry_events = json.array()
    responses.call = function()
        attempts = attempts + 1
        if attempts == 1 then return responses.build_response(limited_state("error")) end
        return {role = "assistant", content = "Recovered"}, nil, "stop"
    end
    local retry_success, recovered, recovered_err = pcall(ai_streaming.call,
        {ai_provider_type = "openai-responses", ai_retries = 1, ai_retry_delay_ms = 100},
        {{role = "user", content = "synthetic"}}, nil,
        function(event) retry_events[#retry_events + 1] = event end)
    responses.call = original_call
    check("SSE rejection enters automatic retry and recovers", retry_success and attempts == 2
        and recovered and recovered.content == "Recovered" and recovered_err == nil, recovered_err)
    check("retry event retains actual throttling reason", retry_events[1] and retry_events[1].type == "retrying"
        and retry_events[1].reason:find(failure_code, 1, true))

    attempts = 0
    responses.call = function()
        attempts = attempts + 1
        return responses.build_response(limited_state("error"))
    end
    local exhausted_ok, exhausted_msg, exhausted_err = pcall(ai_streaming.call,
        {ai_provider_type = "openai-responses", ai_retries = 1, ai_retry_delay_ms = 100},
        {{role = "user", content = "synthetic"}})
    local stop_retry = false
    local stopped_ok, stopped_msg, stopped_err = pcall(ai_streaming.call,
        {ai_provider_type = "openai-responses", ai_retries = 3, ai_retry_delay_ms = 100},
        {{role = "user", content = "synthetic"}}, nil,
        function(event) if event.type == "retrying" then stop_retry = true end end,
        function() return stop_retry end)
    responses.call = original_call
    check("SSE throttle obeys configured retry limit", exhausted_ok and exhausted_msg == nil
        and exhausted_err:find("after 1 retries", 1, true) and attempts == 3, exhausted_err)
    check("Stop cancels throttle backoff", stopped_ok and stopped_msg == nil and stopped_err == "stopped", stopped_err)

    -- Exercise the actual HTTP-200 SSE path and trace recording without network IO.
    local test_http = require "http_compat"
    local trace = require "llm_trace"
    local old_post, old_start, old_chunk, old_finish = test_http.post, trace.start, trace.chunk, trace.finish
    local trace_results = json.array()
    local http_attempts = 0
    trace.start = function() return 1 end
    trace.chunk = function() end
    trace.finish = function(_, meta) trace_results[#trace_results + 1] = meta end
    local transport_failure = false
    test_http.post = function(opts)
        http_attempts = http_attempts + 1
        local payload
        if http_attempts == 1 then
            payload = 'data: {"type":"response.created","response":{"status":"in_progress"}}\n\n'
                .. "data: " .. json.encode({type = "response.failed", response = {
                    error = {code = failure_code, type = failure_type, message = "synthetic throttling"},
                    output = json.array(), usage = json.null}}) .. "\n\n"
        else
            payload = 'data: {"type":"response.output_text.delta","delta":"Recovered HTTP"}\n\n'
                .. 'data: {"type":"response.completed","response":{"model":"synthetic"}}\n\n'
        end
        opts.onheader({responseCode = 200, headers = json.object()})
        -- Split frames to exercise buffering like a real trace.
        opts.onreceive(payload:sub(1, 23))
        opts.onreceive(payload:sub(24))
        return {responseCode = 200, body = payload,
            error = transport_failure and http_attempts == 1 and "synthetic connection reset" or nil}
    end
    local http_config = {ai_provider_type = "openai-responses", ai_model = "synthetic",
        ai_base_url = "http://invalid.local", ai_api_key = "fake", ai_retries = 1, ai_retry_delay_ms = 100}
    local http_ok, http_msg, http_err = pcall(ai_streaming.call,
        http_config, {{role = "user", content = "synthetic"}})
    local normal_http_attempts = http_attempts
    transport_failure, http_attempts = true, 0
    local transport_events = json.array()
    local transport_ok, transport_msg, transport_err = pcall(ai_streaming.call,
        http_config, {{role = "user", content = "synthetic"}}, nil,
        function(event) transport_events[#transport_events + 1] = event end)
    test_http.post, trace.start, trace.chunk, trace.finish = old_post, old_start, old_chunk, old_finish
    check("HTTP 200 SSE throttling retries through call_once", http_ok and normal_http_attempts == 2
        and http_msg and http_msg.content == "Recovered HTTP" and http_err == nil, http_err)
    check("trace retains HTTP 200 plus actual SSE error", trace_results[1]
        and trace_results[1].status == 200 and trace_results[1].error == "synthetic throttling")
    check("successful retry trace has no error", trace_results[2] and trace_results[2].error == "")
    check("SSE throttle followed by transport failure retries", transport_ok and http_attempts == 2
        and transport_msg and transport_msg.content == "Recovered HTTP" and transport_err == nil, transport_err)
    check("transport failure does not replace explicit throttle reason", transport_events[1]
        and transport_events[1].reason:find(failure_code, 1, true)
        and not transport_events[1].reason:find("connection reset", 1, true))
    check("transport failure trace retains SSE error", trace_results[3]
        and trace_results[3].status == 200 and trace_results[3].error == "synthetic throttling")
    end

    local unfinished = tool_stream(false, false)
    local unfinished_d = responses.stream_diagnostics(unfinished)
    check("unfinished tool differs from completed observed tool", unfinished_d.tool_calls == 1
        and unfinished_d.completed_tool_calls == 0 and unfinished_d.completed_items == 0)
    feed(unfinished, {type = "response.incomplete", response = {incomplete_details = {reason = "max_output_tokens"}}})
    local _, incomplete_err = responses.build_response(unfinished)
    check("explicit incomplete is not mislabeled missing terminal",
        responses.stream_diagnostics(unfinished).reason == "response_incomplete"
            and incomplete_err:find("[response_incomplete]", 1, true) ~= nil)
    local failed_state = tool_stream(false, true)
    feed(failed_state, {type = "response.failed", response = {error = {message = "synthetic failure"}}})
    local failed_msg, failed_err = responses.build_response(failed_state)
    check("explicit failed preserves error and withholds tools", failed_msg == nil
        and failed_err:find("synthetic failure", 1, true) ~= nil
        and responses.stream_diagnostics(failed_state).reason == "response_failed")
    local complete = tool_stream(true, true)
    -- Duplicate item-done does not inflate observed-item counts.
    feed(complete, {type = "response.output_item.done", output_index = 2, item = {type = "function_call"}})
    local final = "data: " .. json.encode({type = "response.completed", response = {
        model = "synthetic", usage = {input_tokens = 3, output_tokens = 2}}})
    responses.process_chunk(final:sub(1, 17), complete)
    responses.process_chunk(final:sub(18), complete)
    -- Match ai_streaming's EOF flush for an unterminated final SSE frame.
    responses.process_chunk("\n\n", complete)
    local complete_msg, complete_err, complete_finish, complete_usage = responses.build_response(complete)
    check("completed fragmented stream retains normal tool behavior", complete_err == nil
        and complete_finish == "tool_calls" and complete_msg.tool_calls
        and #complete_msg.tool_calls == 1 and complete_msg.content == "Partial reply"
        and complete_usage.prompt_tokens == 3 and complete_usage.completion_tokens == 2)
    check("duplicate item done is counted once", responses.stream_diagnostics(complete).completed_items == 2)
    local multiple = tool_stream(false, true)
    feed(multiple, {type = "response.output_item.added", output_index = 3,
        item = {type = "function_call", call_id = "call_later", name = "probe"}})
    local multiple_msg, multiple_err = responses.build_response(multiple)
    local multiple_d = responses.stream_diagnostics(multiple)
    check("later unfinished output cannot release earlier completed tool", multiple_msg == nil
        and multiple_err ~= nil and multiple_d.tool_calls == 2 and multiple_d.completed_tool_calls == 1)
    local text_only = responses.new_state()
    feed(text_only, {type = "response.output_text.delta", delta = "Text only"})
    local text_msg, text_err = responses.build_response(text_only)
    check("text-only truncation retains text without tool marker", text_msg and text_msg.content == "Text only"
        and not text_err:find("[tools_withheld]", 1, true))
    local legacy_turn = runtime.run_turn({
        messages = {{role = "user", content = "probe"}}, config = {agent_max_iterations = 3},
        send_event = function() end, is_stopped = function() return false end,
        execute_tool = function() error("legacy incomplete stream must not execute tools") end,
        call_ai = function() return nil, "__stream_incomplete__:legacy provider error" end,
    })
    check("other providers retain existing recovery guidance",
        legacy_turn.ai_error == "Response stream ended early. Resume to continue.")
    local transport_events = json.array()
    local transport_turn = runtime.run_turn({
        messages = {{role = "user", content = "probe"}}, config = {agent_max_iterations = 3},
        send_event = function(event) transport_events[#transport_events + 1] = event end,
        is_stopped = function() return false end,
        execute_tool = function() error("transport error must not execute tools") end,
        call_ai = function()
            return {role = "assistant", content = "partial"},
                "__stream_incomplete__:response stream ended before response.completed [transport_error] connection reset by peer"
        end,
    })
    check("transport error remains visible with partial response",
        transport_turn.ai_error and transport_turn.ai_error:find("Transport error: connection reset by peer", 1, true) ~= nil,
        transport_turn.ai_error)
    check("transport error emits an error event",
        transport_events[#transport_events] and transport_events[#transport_events].type == "error"
            and transport_events[#transport_events].content == transport_turn.ai_error,
        transport_events[#transport_events])
    local invalid_completed = tool_stream(false, true)
    feed(invalid_completed, {type = "response.completed"})
    local invalid_msg, invalid_err = responses.build_response(invalid_completed)
    check("malformed completed event is classified without releasing tools", invalid_msg == nil
        and responses.stream_diagnostics(invalid_completed).reason == "invalid_response_completed"
        and invalid_err:find("[invalid_response_completed]", 1, true) ~= nil
        and not invalid_err:find("[missing_response_completed]", 1, true))
    local unknown = responses.new_state()
    feed(unknown, {type = "private-untrusted-event"})
    check("unknown event names are sanitized", responses.stream_diagnostics(unknown).last_event == "other")

    local sap_state = sap.new_state({ai_model = "anthropic--claude-test"})
    sap.process_chunk('data: {"type":"message_start","message":{"model":"claude-test","usage":{"input_tokens":1}}}\n\n', sap_state)
    sap.process_chunk('data: {"type":"error","error":{"message":"deployment terminated"}}\n\n', sap_state)
    local sap_partial, sap_stream_err = sap.build_response(sap_state)
    check("sap stream error is retained in state", sap_state.error == "deployment terminated", sap_state.error)
    check("sap stream error is reported as incomplete", sap_stream_err and sap_stream_err:find("deployment terminated", 1, true) ~= nil, sap_stream_err)

    local sap_openai_state = sap.new_state({ai_model = "gpt-test"})
    local first_tool_delta = {index = 0, id = "call_probe", type = "function", ["function"] = {name = "probe_tool", arguments = "{\"value\":\"ok\""}}
    local first_choice = {index = 0, delta = {tool_calls = json.array({first_tool_delta})}, finish_reason = json.null}
    local sap_openai_first = {id = "chatcmpl-test", model = "gpt-test", choices = json.array({first_choice})}
    local second_tool_delta = {index = 0, ["function"] = {arguments = "}"}}
    local second_choice = {index = 0, delta = {tool_calls = json.array({second_tool_delta})}, finish_reason = "tool_calls"}
    local sap_openai_second = {id = "chatcmpl-test", model = "gpt-test", choices = json.array({second_choice}), usage = {prompt_tokens = 1, completion_tokens = 2}}
    sap.process_chunk("data: " .. json.encode(sap_openai_first) .. "\n\n", sap_openai_state)
    sap.process_chunk("data: " .. json.encode(sap_openai_second) .. "\n\n", sap_openai_state)
    local sap_openai_msg, _, sap_openai_finish = sap.build_response(sap_openai_state)
    local sap_openai_args_ok = false
    if sap_openai_msg and sap_openai_msg.tool_calls and sap_openai_msg.tool_calls[1] then
        local fn = sap_openai_msg.tool_calls[1]["function"]
        local args_ok, args = pcall(json.decode, fn and fn.arguments or "")
        sap_openai_args_ok = args_ok and type(args) == "table"
    end
    check("sap OpenAI stream is identified as non-Claude", sap_openai_state.is_claude == false, tostring(sap_openai_state.is_claude))
    check("sap OpenAI stream returns tool calls", sap_openai_msg and sap_openai_msg.tool_calls and #sap_openai_msg.tool_calls == 1, sap_openai_msg)
    check("sap OpenAI stream maps finish reason", sap_openai_finish == "tool_calls", sap_openai_finish)
    check("sap OpenAI stream joins valid arguments", sap_openai_args_ok, sap_openai_msg)

    local sap_usage_state = sap.new_state({ai_model = "gpt-test"})
    local sap_usage_chunk = {
        id = "chatcmpl-usage",
        model = "gpt-test",
        choices = json.array(),
        usage = {
            completion_tokens = 28,
            completion_tokens_details = {reasoning_tokens = 7},
            prompt_tokens = 24996,
            prompt_tokens_details = {cache_write_tokens = 24993, cached_tokens = 1024},
            total_tokens = 25024,
        },
    }
    sap.process_chunk("data: " .. json.encode(sap_usage_chunk) .. "\n\n", sap_usage_state)
    local sap_usage_msg, _, sap_usage_finish, sap_usage = sap.build_response(sap_usage_state)
    check("sap OpenAI final empty-choices chunk preserves usage", sap_usage and sap_usage.prompt_tokens == 24996
        and sap_usage.completion_tokens == 28 and sap_usage.total_tokens == 25024, sap_usage)
    check("sap OpenAI final chunk maps cache read/write", sap_usage and sap_usage.cached_tokens == 1024
        and sap_usage.cache_creation_tokens == 24993, sap_usage)
    check("sap OpenAI final chunk maps reasoning tokens", sap_usage and sap_usage.reasoning_tokens == 7, sap_usage)

    local sap_claude_usage_state = sap.new_state({ai_model = "anthropic--claude-test"})
    sap_claude_usage_state.usage.input_tokens = 10
    sap_claude_usage_state.usage.output_tokens = 3
    sap_claude_usage_state.usage.cache_read_input_tokens = 6
    sap_claude_usage_state.usage.cache_creation_input_tokens = 4
    local _, _, _, sap_claude_usage = sap.build_response(sap_claude_usage_state)
    check("sap Anthropic cache mapping remains unchanged", sap_claude_usage
        and sap_claude_usage.cached_tokens == 6 and sap_claude_usage.cache_creation_tokens == 4
        and sap_claude_usage.total_tokens == nil, sap_claude_usage)

    local sap_null_state = sap.new_state({ai_model = "gpt-test"})
    sap.process_chunk('data: {"id":"chatcmpl-null","model":"gpt-test","choices":[{"index":0,"delta":{"content":null},"finish_reason":"tool_calls"}]}\n\n', sap_null_state)
    local null_msg, null_err = sap.build_response(sap_null_state)
    check("sap OpenAI null content does not crash", null_err == nil and null_msg ~= nil, null_err)

    -- A Gemini malformed fallback must survive the outer retry loop. The first
    -- request keeps thinkingConfig, the fallback removes it, and a later retry
    -- must not restore it after the fallback itself fails.
    local test_http = require "http_compat"
    local old_gemini_post = test_http.post
    local gemini_attempts = 0
    local gemini_bodies = json.array()
    local malformed_sse = 'data: {"candidates":[{"content":{"role":"model"},"finishReason":"MALFORMED_RESPONSE"}]}\n\n'
    local success_sse = 'data: {"candidates":[{"content":{"role":"model","parts":[{"text":"recovered"}]},"finishReason":"STOP"}]}\n\n'
    test_http.post = function(opts)
        gemini_attempts = gemini_attempts + 1
        local ok_body, body = pcall(json.decode, opts.body)
        if ok_body then gemini_bodies[#gemini_bodies + 1] = body end
        local payload = gemini_attempts < 3 and malformed_sse or success_sse
        opts.onheader({responseCode = 200, headers = json.object()})
        opts.onreceive(payload)
        return {responseCode = 200, body = payload}
    end
    local fallback_ok, fallback_msg, fallback_err = pcall(ai_streaming.call, {
        ai_provider_type = "gemini",
        ai_base_url = "http://invalid.local",
        ai_api_key = "fake",
        ai_model = "gemini-test",
        ai_max_tokens = 65536,
        ai_request_options = {reasoning_effort = "low"},
        ai_retries = 1,
        ai_retry_delay_ms = 100,
    }, {{role = "user", content = "probe"}})
    test_http.post = old_gemini_post
    check("Gemini malformed fallback recovers after retry", fallback_ok and fallback_msg
        and fallback_msg.content == "recovered" and fallback_err == nil, fallback_err)
    check("Gemini malformed fallback performs original, fallback, and retry", gemini_attempts == 3, gemini_attempts)
    check("Gemini first malformed request keeps thinkingConfig", gemini_bodies[1]
        and gemini_bodies[1].generationConfig and gemini_bodies[1].generationConfig.thinkingConfig ~= nil)
    check("Gemini fallback request removes thinkingConfig", gemini_bodies[2]
        and gemini_bodies[2].generationConfig and gemini_bodies[2].generationConfig.thinkingConfig == nil)
    check("Gemini retry keeps thinkingConfig disabled", gemini_bodies[3]
        and gemini_bodies[3].generationConfig and gemini_bodies[3].generationConfig.thinkingConfig == nil)

    if failures > 0 then
        error("provider error mapping checks failed: " .. tostring(failures))
    end
    return true
end
