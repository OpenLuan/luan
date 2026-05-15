local json = require "fan.json"
local error_utils = require "providers.error_utils"

local M = {}

local function has_non_empty_content(content)
    if type(content) == "string" then return content ~= "" end
    if type(content) ~= "table" or #content == 0 then return false end
    for _, block in ipairs(content) do
        if type(block) ~= "table" or block.type ~= "text" or block.text ~= "" then
            return true
        end
    end
    return false
end

local STOP_REASON_MAP = {
    end_turn = "stop",
    tool_use = "tool_calls",
    max_tokens = "length",
    stop_sequence = "stop",
    -- Anthropic policy refusal (no content blocks, only message_delta.stop_reason).
    refusal = "content_filter",
}

local function convert_tools(tools)
    if not tools or #tools == 0 then return nil end
    local result = {}
    for _, t in ipairs(tools) do
        local fn = t["function"] or t
        table.insert(result, {
            name = fn.name,
            description = fn.description,
            input_schema = fn.parameters,
        })
    end
    return result
end

-- Decode stored reasoning blocks (JSON string or table) into a list, or nil.
local function decode_blocks(v)
    if type(v) == "string" and v:sub(1, 1) == "[" then
        local ok, t = pcall(json.decode, v)
        if ok and type(t) == "table" then return t end
        return nil
    end
    if type(v) == "table" then return v end
    return nil
end
M.decode_blocks = decode_blocks

local function convert_messages(messages, opts)
    opts = opts or {}
    local system_parts = {}
    local converted = {}
    local pending_tool_results = {}
    local has_user_cache_control = false

    for _, msg in ipairs(messages) do
        if msg.role == "system" then
            local part = {type = "text", text = msg.content}
            if msg.cache_control then
                part.cache_control = msg.cache_control
                has_user_cache_control = true
            end
            table.insert(system_parts, part)
        elseif msg.role == "user" then
            if #pending_tool_results > 0 then
                table.insert(converted, {role = "user", content = pending_tool_results})
                pending_tool_results = {}
            end
            local mm = require "multimodal"
            local content
            if type(msg.content) == "string" then
                if msg.cache_control then
                    content = {{type = "text", text = msg.content, cache_control = msg.cache_control}}
                else
                    content = msg.content
                end
            elseif type(msg.content) == "table" then
                content = mm.to_anthropic_content(msg.content)
            else
                content = msg.content
            end
            if has_non_empty_content(content) then
                table.insert(converted, {role = "user", content = content})
                -- Only a KEPT user cache_control marker may suppress the automatic
                -- mark_user_caches() pass. Setting this for a message that is then
                -- dropped (empty content) would silently disable prompt caching for
                -- the whole request.
                if msg.cache_control then has_user_cache_control = true end
            end
        elseif msg.role == "assistant" then
            if #pending_tool_results > 0 then
                table.insert(converted, {role = "user", content = pending_tool_results})
                pending_tool_results = {}
            end
            local content = {}
            -- Replay signed thinking blocks first (required by Anthropic when
            -- thinking is enabled and the turn continues after tool_use).
            local tblocks = opts.thinking_blocks_for and opts.thinking_blocks_for(msg) or nil
            if type(tblocks) == "table" then
                for _, b in ipairs(tblocks) do
                    if type(b) == "table" and b.type == "thinking" and type(b.signature) == "string" then
                        table.insert(content, {type = "thinking", thinking = b.thinking or "", signature = b.signature})
                    elseif type(b) == "table" and b.type == "redacted_thinking" and type(b.data) == "string" then
                        table.insert(content, {type = "redacted_thinking", data = b.data})
                    end
                end
            end
            if msg.content and msg.content ~= "" then
                local block = {type = "text", text = msg.content}
                if msg.cache_control then
                    block.cache_control = msg.cache_control
                    has_user_cache_control = true
                end
                table.insert(content, block)
            end
            if msg.tool_calls then
                for _, tc in ipairs(msg.tool_calls) do
                    local input = json.object()
                    if tc["function"] and tc["function"].arguments then
                        local ok, parsed = pcall(json.decode, tc["function"].arguments)
                        if ok then input = parsed end
                    end
                    table.insert(content, {
                        type = "tool_use",
                        id = tc.id,
                        name = tc["function"].name,
                        input = input,
                    })
                end
            end
            local has_visible = false
            for _, b in ipairs(content) do
                if b.type == "text" or b.type == "tool_use" then has_visible = true break end
            end
            if not has_visible then
                -- thinking-only assistant turns are not valid on their own
            elseif #content == 1 and content[1].type == "text" and not content[1].cache_control then
                table.insert(converted, {role = "assistant", content = content[1].text})
            elseif #content > 0 then
                table.insert(converted, {role = "assistant", content = content})
            end
        elseif msg.role == "tool" then
            table.insert(pending_tool_results, {
                type = "tool_result",
                tool_use_id = msg.tool_call_id,
                content = msg.content or "",
            })
        end
    end

    if #pending_tool_results > 0 then
        table.insert(converted, {role = "user", content = pending_tool_results})
    end

    local system = nil
    if #system_parts > 0 then
        system = system_parts
    end

    return converted, system, has_user_cache_control
end

-- Tag the last two user messages with cache_control: ephemeral, so each round's
-- prefix (system + tools + history up to the previous turn) can be cached.
local function mark_user_caches(converted)
    local indices = {}
    for i = #converted, 1, -1 do
        if converted[i].role == "user" then
            table.insert(indices, i)
            if #indices == 2 then break end
        end
    end
    for _, idx in ipairs(indices) do
        local m = converted[idx]
        if type(m.content) == "string" then
            m.content = {{type = "text", text = m.content, cache_control = {type = "ephemeral"}}}
        elseif type(m.content) == "table" and #m.content > 0 then
            m.content[#m.content].cache_control = {type = "ephemeral"}
        end
    end
end

function M.build_request(config, messages, tools, stream, opts)
    opts = opts or {}
    local base = config.ai_base_url:gsub("/+$", "")
    local url = base .. "/v1/messages"
    local headers = {
        ["content-type"] = "application/json; charset=utf-8",
        ["x-api-key"] = config.ai_api_key,
        ["anthropic-version"] = "2023-06-01",
    }

    local converted_msgs, system, has_user_cache_control = convert_messages(messages, opts)
    if not has_user_cache_control then
        mark_user_caches(converted_msgs)
    end
    local body = {
        model = config.ai_model,
        messages = converted_msgs,
        max_tokens = config.ai_max_tokens or 128000,
        stream = stream,
    }
    if system then
        -- If user didn't specify cache_control, ensure last system block is cached.
        local last = system[#system]
        if last and not last.cache_control then
            last.cache_control = {type = "ephemeral"}
        end
        body.system = system
    end
    if opts.temperature then body.temperature = opts.temperature end
    if opts.top_p then body.top_p = opts.top_p end

    local converted_tools = convert_tools(tools)
    if converted_tools then
        -- Cache the tools list (also stable across a session).
        converted_tools[#converted_tools].cache_control = {type = "ephemeral"}
        body.tools = converted_tools
        -- Anthropic defaults to auto selection when tools are present; make the
        -- behavior explicit so provider gateways preserve the same semantics.
        body.tool_choice = {type = "auto"}
    end

    return url, headers, body
end

function M.new_state()
    return {
        buffer = "",
        content_parts = {},
        tool_calls = {},
        current_block_type = nil,
        current_tool_id = nil,
        current_tool_name = nil,
        input_json_buffer = "",
        finish_reason = nil,
        refusal_details = nil,
        usage = {input_tokens = 0, output_tokens = 0, cache_creation_input_tokens = 0, cache_read_input_tokens = 0},
    }
end

local function process_sse_line(line, state, events)
    if line == "" then return end
    local payload = line:match("^data:%s?(.*)$")
    if not payload then return end
    payload = payload:gsub("\r$", "")

    local ok, data = pcall(json.decode, payload)
    if not ok or type(data) ~= "table" then return end

    local evt_type = data.type

    if evt_type == "message_start" then
        if data.message then
            if data.message.model then
                state.model = data.message.model
            end
            if type(data.message.usage) == "table" then
                local u = data.message.usage
                state.usage.input_tokens = u.input_tokens or 0
                state.usage.cache_creation_input_tokens = u.cache_creation_input_tokens or 0
                state.usage.cache_read_input_tokens = u.cache_read_input_tokens or 0
                if u.cost ~= nil then state.usage.cost = u.cost end
            end
        end

    elseif evt_type == "content_block_start" then
        local block = data.content_block
        if block then
            state.current_block_type = block.type
            if block.type == "tool_use" then
                state.current_tool_id = block.id
                state.current_tool_name = block.name
                state.input_json_buffer = ""
            elseif block.type == "thinking" then
                state.current_thinking = {type = "thinking", thinking = block.thinking or "", signature = block.signature or ""}
            elseif block.type == "redacted_thinking" and type(block.data) == "string" then
                state.thinking_blocks = state.thinking_blocks or {}
                table.insert(state.thinking_blocks, {type = "redacted_thinking", data = block.data})
            end
        end

    elseif evt_type == "content_block_delta" then
        local delta = data.delta
        if not delta then return end

        if delta.type == "text_delta" and delta.text then
            table.insert(state.content_parts, delta.text)
            table.insert(events, {type = "content", text = delta.text})
        elseif delta.type == "input_json_delta" and delta.partial_json then
            state.input_json_buffer = state.input_json_buffer .. delta.partial_json
        elseif delta.type == "thinking_delta" and type(delta.thinking) == "string" then
            state.reasoning_parts = state.reasoning_parts or {}
            table.insert(state.reasoning_parts, delta.thinking)
            if state.current_thinking then
                state.current_thinking.thinking = state.current_thinking.thinking .. delta.thinking
            end
            table.insert(events, {type = "thinking", text = delta.thinking})
        elseif delta.type == "signature_delta" and type(delta.signature) == "string" then
            if state.current_thinking then
                state.current_thinking.signature = state.current_thinking.signature .. delta.signature
            end
        end

    elseif evt_type == "content_block_stop" then
        if state.current_block_type == "thinking" and state.current_thinking then
            if state.current_thinking.signature ~= "" then
                state.thinking_blocks = state.thinking_blocks or {}
                table.insert(state.thinking_blocks, state.current_thinking)
            end
            state.current_thinking = nil
        end
        if state.current_block_type == "tool_use" then
            local input = json.object()
            if state.input_json_buffer ~= "" then
                local parse_ok, parsed = pcall(json.decode, state.input_json_buffer)
                if parse_ok then input = parsed end
            end
            table.insert(state.tool_calls, {
                id = state.current_tool_id,
                name = state.current_tool_name,
                input = input,
            })
        end
        state.current_block_type = nil
        state.current_tool_id = nil
        state.current_tool_name = nil
        state.input_json_buffer = ""

    elseif evt_type == "message_delta" then
        if data.delta then
            if data.delta.stop_reason then
                state.finish_reason = data.delta.stop_reason
            end
            -- stop_details is present on policy refusals (category + explanation).
            local details = data.delta.stop_details
            if type(details) == "table" then
                state.refusal_details = details
            end
        end
        if type(data.usage) == "table" then
            local u = data.usage
            state.usage.output_tokens = u.output_tokens or state.usage.output_tokens
            -- message_delta carries the most accurate final counts when present.
            if tonumber(u.input_tokens) then state.usage.input_tokens = u.input_tokens end
            if tonumber(u.cache_creation_input_tokens) then
                state.usage.cache_creation_input_tokens = u.cache_creation_input_tokens
            end
            if tonumber(u.cache_read_input_tokens) then
                state.usage.cache_read_input_tokens = u.cache_read_input_tokens
            end
            if u.cost ~= nil then state.usage.cost = u.cost end
        end

    elseif evt_type == "error" then
        local err = error_utils.message(data, "Anthropic stream error")
        state.error = state.error or err
        table.insert(events, {type = "error", text = err})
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

function M.build_response(state)
    local msg = {role = "assistant"}
    if state.model then msg.model = state.model end
    local full_content = table.concat(state.content_parts)

    if full_content ~= "" then
        msg.content = full_content
    end
    if state.reasoning_parts and #state.reasoning_parts > 0 then
        local r = table.concat(state.reasoning_parts)
        if r ~= "" then msg.reasoning = r end
    end
    if state.thinking_blocks and #state.thinking_blocks > 0 then
        -- Signed thinking blocks; persisted (JSON) as reasoning_opaque so the
        -- next tool-loop request can replay them verbatim.
        msg.reasoning_opaque = json.encode(state.thinking_blocks)
    end

    if #state.tool_calls > 0 then
        local tool_calls_list = {}
        for _, tc in ipairs(state.tool_calls) do
            table.insert(tool_calls_list, {
                id = tc.id,
                type = "function",
                ["function"] = {
                    name = tc.name,
                    arguments = json.encode(tc.input),
                },
            })
        end
        msg.tool_calls = tool_calls_list
    end

    local finish_reason = STOP_REASON_MAP[state.finish_reason] or state.finish_reason
    -- Refusal streams often have empty content[]; surface explanation so the UI/agent
    -- does not treat this as an empty success or invalid body.
    if (not msg.content or msg.content == "") and state.finish_reason == "refusal" then
        local details = state.refusal_details
        local explanation = type(details) == "table" and details.explanation or nil
        local category = type(details) == "table" and details.category or nil
        if type(explanation) == "string" and explanation ~= "" then
            msg.content = explanation
        elseif type(category) == "string" and category ~= "" then
            msg.content = "Request refused by provider policy (" .. category .. ")."
        else
            msg.content = "Request refused by provider policy."
        end
        if type(details) == "table" then
            msg.refusal = details
        end
    end
    -- Anthropic-native: prompt_tokens is the *new* (uncached) input. Leave total_tokens
    -- absent so the downstream extract_usage() falls into the Anthropic branch and folds
    -- cache reads/writes back into the prompt total.
    local usage = {
        prompt_tokens = state.usage.input_tokens,
        completion_tokens = state.usage.output_tokens,
        cached_tokens = state.usage.cache_read_input_tokens > 0 and state.usage.cache_read_input_tokens or nil,
        cache_creation_tokens = state.usage.cache_creation_input_tokens > 0 and state.usage.cache_creation_input_tokens or nil,
        cost = state.usage.cost,
    }
    -- Preserve partial text for recovery, but never treat an errored stream as
    -- successful or execute its tool calls. Reuse the runtime's incomplete
    -- stream contract; no-output errors retain the normal retry policy.
    if state.error then
        if msg.content or msg.tool_calls or msg.reasoning or msg.reasoning_opaque
            or (state.current_thinking ~= nil) or state.current_block_type == "tool_use" then
            local err = "__stream_incomplete__:" .. tostring(state.error)
            if msg.tool_calls then err = err .. " [tools_withheld]" end
            msg.tool_calls = nil
            return msg, err, finish_reason, usage
        end
        return nil, state.error, finish_reason, usage
    end
    -- A normal end_turn with neither text nor tool calls is not a successful
    -- assistant turn. Keep it out of durable history so callers can retry rather
    -- than persisting an invisible empty assistant message.
    if (not msg.content or msg.content == "") and not msg.tool_calls and finish_reason == "stop" then
        return nil, "empty Anthropic response", finish_reason, usage
    end

    return msg, nil, finish_reason, usage
end

function M.parse_response(body)
    local ok, data = pcall(json.decode, body)
    if not ok then
        print("[anthropic] invalid AI response body: " .. tostring(body))
        return nil, nil, "invalid AI response"
    end

    if error_utils.is_error(data) then
        return nil, nil, error_utils.message(data, nil, data.statusCode)
    end

    local msg = {role = "assistant"}
    local content_parts = {}
    local tool_calls_list = {}

    if data.content then
        for _, block in ipairs(data.content) do
            if block.type == "text" then
                table.insert(content_parts, block.text)
            elseif block.type == "tool_use" then
                table.insert(tool_calls_list, {
                    id = block.id,
                    type = "function",
                    ["function"] = {
                        name = block.name,
                        arguments = json.encode(block.input or json.object()),
                    },
                })
            end
        end
    end

    local full_content = table.concat(content_parts)
    if full_content ~= "" then msg.content = full_content end
    if #tool_calls_list > 0 then msg.tool_calls = tool_calls_list end

    -- Non-stream refusals may arrive with empty content + stop_reason=refusal.
    if (not msg.content or msg.content == "") and data.stop_reason == "refusal" then
        local details = data.stop_details
        local explanation = type(details) == "table" and details.explanation or nil
        local category = type(details) == "table" and details.category or nil
        if type(explanation) == "string" and explanation ~= "" then
            msg.content = explanation
        elseif type(category) == "string" and category ~= "" then
            msg.content = "Request refused by provider policy (" .. category .. ")."
        else
            msg.content = "Request refused by provider policy."
        end
        if type(details) == "table" then
            msg.refusal = details
        end
        msg.finish_reason = STOP_REASON_MAP.refusal
    elseif data.stop_reason then
        msg.finish_reason = STOP_REASON_MAP[data.stop_reason] or data.stop_reason
    end

    local usage = nil
    if type(data.usage) == "table" then
        local u = data.usage
        -- Anthropic-native: omit total_tokens so extract_usage() correctly folds cache.
        usage = {
            prompt_tokens = u.input_tokens or 0,
            completion_tokens = u.output_tokens or 0,
            cached_tokens = u.cache_read_input_tokens and u.cache_read_input_tokens > 0 and u.cache_read_input_tokens or nil,
            cache_creation_tokens = u.cache_creation_input_tokens and u.cache_creation_input_tokens > 0 and u.cache_creation_input_tokens or nil,
            cost = u.cost,
        }
    end

    return msg, usage, nil
end

return M
