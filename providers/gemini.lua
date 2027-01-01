local json = require "fan.json"
local error_utils = require "providers.error_utils"

local M = {}

-- Preserve upstream identity; fallback IDs must not restart at 1 each response.
-- IDs are shared by persisted pairs and keyed UI cells across all model turns.
local call_sequence = 0
local call_epoch = tostring(require("fan").gettime()):gsub("%W", "")
local function tool_call_id(upstream_id)
    if type(upstream_id) == "string" and upstream_id ~= "" then return upstream_id end
    call_sequence = call_sequence + 1
    return "call_gemini_" .. call_epoch .. "_" .. tostring(call_sequence)
end

function M.build_headers(config)
    local headers = {["Content-Type"] = "application/json; charset=utf-8"}
    local name, value = config.ai_gemini_header_name, config.ai_gemini_header_value
    if name and name ~= "" and value and value ~= ""
        and not require("providers_helper").validate_gemini_header(name, value) then
        headers[name] = value
    end
    return headers
end

local FINISH_REASON_MAP = {
    STOP = "stop",
    MAX_TOKENS = "length",
    SAFETY = "stop",
    RECITATION = "stop",
}

-- Official Gemini 2.5+/3 dummy signature for historical function calls that
-- originated from another provider (or pre-thinking turns) without a signature.
local SKIP_THOUGHT_SIGNATURE = "skip_thought_signature_validator"

local function should_inject_skip_thought_signature(config, opts)
    if opts and opts.gemini_disable_thinking then return false end
    local model = string.lower(tostring((config and config.ai_model) or ""))
    if model:match("^gemini%-1%.") or model:match("^gemini%-2%.0") then
        return false
    end
    return true
end

local function encode_gemini_thought_signature(sig)
    if type(sig) ~= "string" or sig == "" then return nil end
    return json.encode({gemini_thought_signature = sig})
end

local function decode_gemini_thought_signature(reasoning_opaque)
    if type(reasoning_opaque) ~= "string" or reasoning_opaque == "" then return nil end
    local ok, parsed = pcall(json.decode, reasoning_opaque)
    if ok and type(parsed) == "table"
        and type(parsed.gemini_thought_signature) == "string"
        and parsed.gemini_thought_signature ~= "" then
        return parsed.gemini_thought_signature
    end
    return nil
end

local function convert_tools(tools)
    if not tools or #tools == 0 then return nil end
    local declarations = {}
    for _, t in ipairs(tools) do
        local fn = t["function"] or t
        if type(fn) == "table" and type(fn.name) == "string" and fn.name ~= "" then
            table.insert(declarations, {
                name = fn.name,
                description = fn.description,
                parameters = fn.parameters,
            })
        end
    end
    if #declarations == 0 then return nil end
    return {{functionDeclarations = declarations}}
end

local function is_synthetic_process_call(id)
    return type(id) == "string" and id:match("^process_") ~= nil
end

local function append_text_content(contents, text)
    if type(text) ~= "string" or text == "" then return end
    local prev = contents[#contents]
    if prev and prev.role == "user" and prev.parts and prev.parts[1] and prev.parts[1].text then
        prev.parts[1].text = prev.parts[1].text .. "\n\n" .. text
    else
        table.insert(contents, {role = "user", parts = {{text = text}}})
    end
end

local function convert_messages(messages, inject_skip_signature)
    local system_parts = {}
    local contents = {}
    local tool_name_map = {}

    local mm = require "multimodal"
    for _, msg in ipairs(messages) do
        if msg.role == "system" then
            table.insert(system_parts, msg.content)
        elseif msg.role == "user" then
            local parts = mm.to_gemini_parts(msg.content)
            if #parts > 0 then
                table.insert(contents, {role = "user", parts = parts})
            end
        elseif msg.role == "assistant" then
            local parts = {}
            local text_sig = decode_gemini_thought_signature(msg.reasoning_opaque)
            if msg.content and msg.content ~= "" then
                local text_part = {text = msg.content}
                if text_sig then text_part.thoughtSignature = text_sig end
                table.insert(parts, text_part)
            end
            if msg.tool_calls then
                local function_parts = {}
                local any_sig = false
                for _, tc in ipairs(msg.tool_calls) do
                    local fn = tc["function"] or {}
                    local args = {}
                    if fn.arguments then
                        local ok, parsed = pcall(json.decode, fn.arguments)
                        if ok then args = parsed end
                    end
                    local name = fn.name or "unknown"
                    if tc.id then tool_name_map[tc.id] = name end
                    if not is_synthetic_process_call(tc.id) then
                        local function_call = {name = name, args = args}
                        if type(tc.id) == "string" and tc.id ~= "" then function_call.id = tc.id end
                        local signature = tc.thought_signature or tc.thoughtSignature
                        local function_part = {functionCall = function_call}
                        if type(signature) == "string" and signature ~= "" then
                            function_part.thoughtSignature = signature
                            any_sig = true
                        end
                        table.insert(function_parts, function_part)
                    end
                end
                if inject_skip_signature and not any_sig and #function_parts > 0 then
                    function_parts[1].thoughtSignature = SKIP_THOUGHT_SIGNATURE
                end
                for _, fp in ipairs(function_parts) do
                    table.insert(parts, fp)
                end
            end
            if #parts > 0 then
                table.insert(contents, {role = "model", parts = parts})
            end
        elseif msg.role == "tool" then
            local name = tool_name_map[msg.tool_call_id] or "unknown"
            local response_data = msg.content or ""
            if is_synthetic_process_call(msg.tool_call_id) then
                append_text_content(contents, "Automatic process completion (" .. tostring(name) .. "):\n" .. response_data)
            else
                local response_obj
                local ok, parsed = pcall(json.decode, response_data)
                if ok and type(parsed) == "table" then
                    -- Gemini FunctionResponse.response is an object, never an array.
                    if getmetatable(parsed) == getmetatable(json.array()) or parsed[1] ~= nil then
                        response_obj = {result = parsed}
                    else
                        response_obj = parsed
                    end
                else
                    response_obj = {result = response_data}
                end
                local response_part = {functionResponse = {name = name, response = response_obj}}
                if type(msg.tool_call_id) == "string" and msg.tool_call_id ~= "" then
                    response_part.functionResponse.id = msg.tool_call_id
                end
                local prev = contents[#contents]
                if prev and prev.role == "user" and prev.parts[1] and prev.parts[1].functionResponse then
                    table.insert(prev.parts, response_part)
                else
                    table.insert(contents, {role = "user", parts = {response_part}})
                end
            end
        end
    end

    local system_instruction = nil
    if #system_parts > 0 then
        system_instruction = {parts = {{text = table.concat(system_parts, "\n\n")}}}
    end

    return contents, system_instruction
end

function M.build_request(config, messages, tools, stream, opts)
    opts = opts or {}
    local base = config.ai_base_url:gsub("/+$", "")
    local model = config.ai_model
    local action = stream and "streamGenerateContent" or "generateContent"

    local url
    if base:find("?key=") then
        url = base .. "/v1beta/models/" .. model .. ":" .. action .. "&alt=sse"
    else
        url = base .. "/v1beta/models/" .. model .. ":" .. action .. "?key=" .. config.ai_api_key
        if stream then
            url = url .. "&alt=sse"
        end
    end

    local headers = M.build_headers(config)

    local contents, system_instruction = convert_messages(messages, should_inject_skip_thought_signature(config, opts))
    local body = {
        contents = contents,
        generationConfig = {
            maxOutputTokens = config.ai_max_tokens or 128000,
        },
    }
    local reasoning_effort = opts.reasoning_effort
    if not opts.gemini_disable_thinking
        and (reasoning_effort == "minimal" or reasoning_effort == "low"
        or reasoning_effort == "medium" or reasoning_effort == "high"
        or reasoning_effort == "xhigh") then
        body.generationConfig.thinkingConfig = {
            thinkingLevel = string.upper(reasoning_effort),
            includeThoughts = true,
        }
    end
    if opts.temperature then body.generationConfig.temperature = opts.temperature end
    if opts.top_p then body.generationConfig.topP = opts.top_p end
    if system_instruction then
        body.systemInstruction = system_instruction
    end

    local converted_tools = convert_tools(tools)
    if converted_tools then
        body.tools = converted_tools
    end

    return url, headers, body
end

local function extract_usage(meta)
    if type(meta) ~= "table" then return nil end
    local usage = {
        prompt_tokens = meta.promptTokenCount or 0,
        completion_tokens = meta.candidatesTokenCount or 0,
        total_tokens = meta.totalTokenCount or 0,
        cached_tokens = meta.cachedContentTokenCount or 0,
        reasoning_tokens = meta.thoughtsTokenCount or 0,
    }
    if type(meta.trafficType) == "string" and meta.trafficType ~= "" then
        usage.traffic_type = meta.trafficType
    end
    return usage
end

function M.new_state()
    return {
        buffer = "",
        content_parts = {},
        reasoning_parts = {},
        text_thought_signature = nil,
        tool_calls = {},
        finish_reason = nil,
        usage = nil,
    }
end

local function consume_parts(parts, state, events)
    for _, part in ipairs(parts) do
        local sig = part.thoughtSignature or part.thought_signature
        if type(sig) ~= "string" or sig == "" then sig = nil end

        if part.functionCall then
            table.insert(state.tool_calls, {
                id = tool_call_id(part.functionCall.id),
                name = part.functionCall.name,
                args = part.functionCall.args or json.object(),
                thought_signature = sig,
            })
        elseif part.thought == true then
            if type(part.text) == "string" and part.text ~= "" then
                table.insert(state.reasoning_parts, part.text)
                if events then
                    table.insert(events, {type = "thinking", text = part.text})
                end
            end
            if sig then
                state.text_thought_signature = sig
            end
        elseif type(part.text) == "string" then
            if part.text ~= "" then
                table.insert(state.content_parts, part.text)
                if events then
                    table.insert(events, {type = "content", text = part.text})
                end
            end
            if sig then
                state.text_thought_signature = sig
            end
        elseif sig then
            -- Standalone signature part (common on trailing SSE chunks).
            if #state.tool_calls > 0 and #state.content_parts == 0 and not state.tool_calls[1].thought_signature then
                state.tool_calls[1].thought_signature = sig
            else
                state.text_thought_signature = sig
            end
        end
    end
end

local function process_candidate(candidate, state, events)
    if not candidate then return end
    if candidate.finishReason then
        state.finish_reason = candidate.finishReason
    end
    if not candidate.content or not candidate.content.parts then return end
    consume_parts(candidate.content.parts, state, events)
end

local function process_sse_line(line, state, events)
    if line == "" then return end
    if not line:match("^data: ") then return end
    local payload = line:sub(7)
    if payload == "[DONE]" then return end

    local ok, data = pcall(json.decode, payload)
    if not ok then return end

    if data.modelVersion and not state.model then
        state.model = data.modelVersion
    end

    if data.candidates and #data.candidates > 0 then
        process_candidate(data.candidates[1], state, events)
    end

    local usage = extract_usage(data.usageMetadata)
    if usage then
        state.usage = usage
    end
end

function M.process_chunk(raw_chunk, state)
    local events = {}
    state.buffer = state.buffer .. raw_chunk
    while true do
        local newline_pos = state.buffer:find("\n")
        if not newline_pos then break end
        local line = state.buffer:sub(1, newline_pos - 1)
        state.buffer = state.buffer:sub(newline_pos + 1)
        if line ~= "" and line ~= "\r" then
            line = line:gsub("\r$", "")
            process_sse_line(line, state, events)
        end
    end
    return events
end

local function build_assistant_message(state)
    local msg = {role = "assistant"}
    if state.model then msg.model = state.model end
    local full_content = table.concat(state.content_parts)
    if full_content ~= "" then
        msg.content = full_content
    end
    local full_reasoning = table.concat(state.reasoning_parts)
    if full_reasoning ~= "" then
        msg.reasoning = full_reasoning
    end
    if state.text_thought_signature then
        msg.reasoning_opaque = encode_gemini_thought_signature(state.text_thought_signature)
    end
    if #state.tool_calls > 0 then
        local tool_calls_list = {}
        for _, tc in ipairs(state.tool_calls) do
            table.insert(tool_calls_list, {
                id = tc.id,
                type = "function",
                thought_signature = tc.thought_signature,
                ["function"] = {
                    name = tc.name,
                    arguments = json.encode(tc.args),
                },
            })
        end
        msg.tool_calls = tool_calls_list
    end
    return msg
end

function M.build_response(state)
    if state.finish_reason == "MALFORMED_RESPONSE" then
        return nil, "Gemini upstream returned MALFORMED_RESPONSE", nil, state.usage
    end

    local msg = build_assistant_message(state)
    local finish_reason = FINISH_REASON_MAP[state.finish_reason] or state.finish_reason or "stop"
    return msg, nil, finish_reason, state.usage
end

function M.parse_response(body)
    local ok, data = pcall(json.decode, body)
    if not ok then
        print("[gemini] invalid AI response body: " .. tostring(body))
        return nil, nil, "invalid AI response"
    end

    if error_utils.is_error(data) then
        return nil, nil, error_utils.message(data, nil, data.statusCode)
    end

    if not data.candidates or #data.candidates == 0 then
        return nil, nil, "empty AI response"
    end

    local candidate = data.candidates[1]
    if candidate.finishReason == "MALFORMED_RESPONSE" then
        return nil, nil, "Gemini upstream returned MALFORMED_RESPONSE"
    end

    local state = M.new_state()
    if data.modelVersion then state.model = data.modelVersion end
    if candidate.content and candidate.content.parts then
        consume_parts(candidate.content.parts, state, nil)
    end
    local msg = build_assistant_message(state)
    local usage = extract_usage(data.usageMetadata)
    return msg, usage, nil
end

return M
