-- openai-responses.lua — OpenAI Responses API adapter (/v1/responses)
--
-- Differs from chat/completions:
--   * Endpoint: POST {base_url}/responses
--   * Request: `input` (array of items) + `instructions` (string), not `messages`
--   * Tools: flat {type="function", name, description, parameters} — no `function` wrapper
--   * Tool calls/results live as items in `input`/`output` arrays
--   * Streaming: typed SSE events (response.output_text.delta, response.function_call_arguments.delta, ...)
--
-- Supports function tool calling and streamed reasoning summaries; no server-side
-- conversation state or built-in tools.

local json = require "fan.json"
local error_utils = require "providers.error_utils"
local request_options = require "providers.request_options"
local http = require "fan.http"
local base64 = require "base64"
local md5 = require "md5"

local M = {}

-- Responses-compatible gateways may embed visible reasoning in ordinary output
-- text as <think>...</think>. Keep the final durable message consistent with
-- the live stream parser, including a truncated/unclosed think block.
local function extract_tagged_thinking(text)
    if type(text) ~= "string" or not text:lower():find("think", 1, true) then
        return text, nil
    end
    local lower = text:lower()
    local pos = 1
    local out = {}
    local thoughts = {}
    while true do
        local s, e, tag = lower:find("<([%w_:%-]*think[%w_:%-]*)[^>]*>", pos)
        if not s then break end
        if s > pos then out[#out + 1] = text:sub(pos, s - 1) end
        local close_tag = "</" .. tag .. ">"
        local cs, ce = lower:find(close_tag, e + 1, true)
        if cs then
            local thought = text:sub(e + 1, cs - 1)
            if thought:match("%S") then thoughts[#thoughts + 1] = thought end
            pos = ce + 1
        else
            local thought = text:sub(e + 1)
            if thought:match("%S") then thoughts[#thoughts + 1] = thought end
            pos = #text + 1
            break
        end
    end
    if pos <= #text then out[#out + 1] = text:sub(pos) end
    local reasoning = table.concat(thoughts, "\n")
    if reasoning == "" then reasoning = nil end
    return table.concat(out), reasoning
end

-- Document attachment upload (Responses input_file). Documents are sent to the
-- LLM as-is — no local extraction. Base64 payloads are uploaded once per
-- provider+content hash and referenced by file id afterwards.
local DOC_EXT = {
    ["application/pdf"] = "pdf",
    ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"] = "docx",
    ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"] = "xlsx",
}
local _file_id_cache = require("cache_manager").new("responses.file_ids", {
    label = "Responses uploaded file IDs", default = 512, measure_bytes = true,
    description = "Local upload references only; remote files are not deleted. Clearing may upload again.",
})

local function upload_document(base_url, auth_header, mime, b64)
    local key = md5.new():update(base_url .. "\0" .. auth_header .. "\0" .. mime .. "\0" .. b64):digest(false)
    local cached = _file_id_cache:get(key)
    if cached then return cached end
    local bin = base64.decode(b64)
    if type(bin) ~= "string" or bin == "" then return nil end
    local ext = DOC_EXT[mime] or "pdf"
    local boundary = "----luan" .. tostring(os.time()) .. tostring(math.random(10000, 99999))
    local payload = table.concat({
        "--" .. boundary .. "\r\n",
        'Content-Disposition: form-data; name="purpose"\r\n\r\nassistants\r\n',
        "--" .. boundary .. "\r\n",
        'Content-Disposition: form-data; name="file"; filename="attachment.' .. ext .. '"\r\n',
        "Content-Type: " .. mime .. "\r\n\r\n",
        bin,
        "\r\n--" .. boundary .. "--\r\n",
    })
    local headers = { ["Authorization"] = auth_header }
    headers["Content-Type"] = "multipart/form-data; boundary=" .. boundary
    local r = http.post({
        url = (base_url:gsub("/+$", "")) .. "/files",
        headers = headers,
        body = payload,
        timeout = 60,
    })
    if not r or r.error then
        print("[responses-upload] failed: " .. tostring(r and r.error or "no response"))
        return nil
    end
    local code = r.responseCode or r.status or 0
    local ok, data = pcall(json.decode, r.body or "")
    if code < 200 or code >= 300 or not ok or type(data) ~= "table"
       or type(data.id) ~= "string" or data.id == "" then
        print("[responses-upload] HTTP " .. tostring(code) .. ": " .. tostring(r.body or ""):sub(1, 300))
        return nil
    end
    _file_id_cache:set(key, data.id)
    return data.id
end

-- Replace document parts carrying base64 data with uploaded file_ref parts.
-- Parts that cannot be uploaded stay as-is (to_responses_content then emits a
-- "[document: …]" text placeholder instead of failing the whole request).
local function resolve_documents(content, base_url, auth_header)
    local has_doc = false
    for _, p in ipairs(content) do
        if type(p) == "table" and p.type == "document" and type(p.data) == "string" then
            has_doc = true
            break
        end
    end
    if not has_doc then return content end
    local out = json.array()
    for _, p in ipairs(content) do
        if type(p) == "table" and p.type == "document" and type(p.data) == "string" then
            local file_id = upload_document(base_url, auth_header, p.mime or "application/pdf", p.data)
            if file_id then
                table.insert(out, { type = "file_ref", file_id = file_id, filename = "attachment" })
            else
                table.insert(out, p)
            end
        else
            table.insert(out, p)
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Request building
-- ---------------------------------------------------------------------------

local function convert_tools(tools)
    if not tools or #tools == 0 then return nil end
    local result = {}
    for _, t in ipairs(tools) do
        local fn = t["function"] or t
        table.insert(result, {
            type = "function",
            name = fn.name,
            description = fn.description,
            parameters = fn.parameters,
        })
    end
    return result
end

-- Convert chat-completions style messages into Responses API `input` items.
-- Returns (input_items, instructions_string_or_nil).
local function is_deepseek_model(model)
    return type(model) == "string" and model:lower():find("deepseek", 1, true) ~= nil
end

local function convert_messages(messages, model, base_url, auth_header)
    local mm = require "multimodal"
    local system_parts = {}
    local input = {}
    local deepseek = is_deepseek_model(model)
    local call_id_map = {}
    local next_call_id = 0
    local function responses_call_id(raw_id)
        local id = type(raw_id) == "string" and raw_id or ""
        if id ~= "" and #id <= 64 then return id end
        if id ~= "" and call_id_map[id] then return call_id_map[id] end
        next_call_id = next_call_id + 1
        local short = "call_hist_" .. tostring(next_call_id)
        if id ~= "" then call_id_map[id] = short end
        return short
    end

    for _, msg in ipairs(messages) do
        if msg.role == "system" then
            if type(msg.content) == "string" and msg.content ~= "" then
                table.insert(system_parts, msg.content)
            end
        elseif msg.role == "user" then
            local content = msg.content
            if type(content) == "string" then
                table.insert(input, {
                    type = "message",
                    role = "user",
                    content = {{type = "input_text", text = content}},
                })
            elseif type(content) == "table" then
                -- Canonical multimodal parts → Responses input_text / input_image;
                -- document parts are uploaded first and become input_file items.
                content = resolve_documents(content, base_url, auth_header)
                table.insert(input, {
                    type = "message",
                    role = "user",
                    content = mm.to_responses_content(content),
                })
            end
        elseif msg.role == "assistant" then
            -- Keep the internal history field as msg.reasoning, but use the
            -- provider-specific Responses reasoning shape at the API boundary.
            if deepseek then
                -- DeepSeek thinking mode requires a reasoning item for every
                -- historical assistant turn. Use an explicit marker when the
                -- original internal reasoning is unavailable.
                local reasoning = type(msg.reasoning) == "string" and msg.reasoning or "N/A"
                if reasoning == "" then reasoning = "N/A" end
                table.insert(input, {
                    type = "reasoning",
                    content = {{type = "reasoning_text", text = reasoning}},
                })
            elseif type(msg.reasoning) == "string" and msg.reasoning ~= "" then
                table.insert(input, {
                    type = "reasoning",
                    summary = {{type = "summary_text", text = msg.reasoning}},
                })
            end
            if msg.content and msg.content ~= "" then
                table.insert(input, {
                    type = "message",
                    role = "assistant",
                    content = {{type = "output_text", text = msg.content}},
                })
            end
            if msg.tool_calls then
                for _, tc in ipairs(msg.tool_calls) do
                    local fn = tc["function"] or {}
                    local args = fn.arguments
                    if type(args) ~= "string" or args == "" then
                        if type(args) == "table" then
                            local ok_a, enc = pcall(json.encode, args)
                            args = (ok_a and type(enc) == "string" and enc ~= "") and enc or "{}"
                        else
                            args = "{}"
                        end
                    end
                    table.insert(input, {
                        type = "function_call",
                        call_id = responses_call_id(tc.id),
                        name = fn.name,
                        arguments = args,
                    })
                end
            end
        elseif msg.role == "tool" then
            table.insert(input, {
                type = "function_call_output",
                call_id = responses_call_id(msg.tool_call_id),
                output = msg.content or "",
            })
        end
    end

    local instructions = nil
    if #system_parts > 0 then
        instructions = table.concat(system_parts, "\n\n")
    end
    return input, instructions
end

function M.build_request(config, messages, tools, stream, opts)
    opts = opts or {}
    local base = config.ai_base_url:gsub("/+$", "")
    local url = base .. "/responses"
    local headers = {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["Authorization"] = "Bearer " .. config.ai_api_key,
    }

    local input, instructions = convert_messages(
        messages, config.ai_model, base, headers["Authorization"])
    local body = {
        model = config.ai_model,
        input = input,
        stream = stream,
        store = false,
    }
    if instructions then body.instructions = instructions end
    local converted_tools = convert_tools(tools)
    if converted_tools then body.tools = converted_tools end
    request_options.apply(body, config.ai_request_options, true)
    body.model = config.ai_model
    body.input = input
    body.stream = stream
    body.store = false
    if instructions then body.instructions = instructions end
    if converted_tools then body.tools = converted_tools end
    local reasoning_effort = type(config.ai_request_options) == "table"
        and config.ai_request_options.reasoning_effort
    if reasoning_effort and reasoning_effort ~= "" then
        -- Copy nested options so effort does not discard summary or mutate config.
        local reasoning = json.object()
        if type(body.reasoning) == "table" and body.reasoning ~= json.null then
            for key, value in pairs(body.reasoning) do reasoning[key] = value end
        end
        reasoning.effort = reasoning_effort
        body.reasoning = reasoning
    end
    local max_tokens_key = config.ai_max_tokens_key or "max_output_tokens"
    body[max_tokens_key] = config.ai_max_tokens or 128000
    if opts.temperature then body.temperature = opts.temperature end
    if opts.top_p then body.top_p = opts.top_p end

    return url, headers, body
end

-- ---------------------------------------------------------------------------
-- Streaming
-- ---------------------------------------------------------------------------

function M.new_state()
    return {
        buffer = "",
        content_parts = {},
        reasoning_parts = {},
        reasoning_opaque = nil,
        reasoning_delta_seen = false,
        -- Tool calls are indexed by output_index (the index field on streaming events).
        -- Each entry: {id=call_id, type="function", function={name=, arguments=}}
        tool_calls_map = {},
        output_items = {},
        finish_reason = nil,
        usage = nil,
        completed = false,
        -- Responses streams are successful only after response.completed.
        requires_completed = true,
    }
end

-- Metadata only: never expose item IDs, arguments, or generated text here.
function M.stream_diagnostics(state)
    local total, done, tools, tools_done = 0, 0, 0, 0
    for _, item in pairs(state.output_items) do
        total = total + 1
        if item.done then done = done + 1 end
        if item.type == "function_call" then
            tools = tools + 1
            if item.done then tools_done = tools_done + 1 end
        end
    end
    local reason = "missing_response_completed"
    if state.error then reason = "response_failed"
    elseif state.completed then reason = "completed"
    elseif state.terminal_event == "response.incomplete" then reason = "response_incomplete"
    elseif state.terminal_event == "response.completed" then reason = "invalid_response_completed" end
    return {
        reason = reason,
        last_event = state.last_event or "none",
        terminal_event = state.terminal_event or "none",
        output_items = total, completed_items = done,
        tool_calls = tools, completed_tool_calls = tools_done,
    }
end

local diagnostic_events = {
    ["response.created"] = true, ["response.in_progress"] = true,
    ["response.output_item.added"] = true, ["response.output_item.done"] = true,
    ["response.output_text.delta"] = true, ["response.output_text.done"] = true,
    ["response.function_call_arguments.delta"] = true,
    ["response.function_call_arguments.done"] = true,
    ["response.completed"] = true, ["response.incomplete"] = true,
    ["response.failed"] = true, ["error"] = true,
}

local function process_sse_event(payload, state, events)
    local ok, chunk = pcall(json.decode, payload)
    if not ok or type(chunk) ~= "table" then return end
    local etype = chunk.type
    if type(etype) ~= "string" then return end
    state.last_event = diagnostic_events[etype] and etype or "other"
    if etype == "response.completed" or etype == "response.incomplete"
        or etype == "response.failed" or etype == "error" then
        state.terminal_event = etype
    end
    if (etype == "response.output_item.added" or etype == "response.output_item.done")
        and type(chunk.output_index) == "number" and type(chunk.item) == "table" then
        local idx = chunk.output_index
        local item = state.output_items[idx] or {type = chunk.item.type}
        item.done = item.done or etype == "response.output_item.done"
        state.output_items[idx] = item
    end

    if etype == "response.output_text.delta" then
        local delta = chunk.delta
        if type(delta) == "string" and delta ~= "" then
            table.insert(state.content_parts, delta)
            table.insert(events, {type = "content", text = delta})
        end

    elseif etype == "response.reasoning_summary_text.delta"
        or etype == "response.reasoning_text.delta"
        or etype == "response.reasoning.delta" then
        local delta = chunk.delta
        if type(delta) == "string" and delta ~= "" then
            state.reasoning_delta_seen = true
            table.insert(state.reasoning_parts, delta)
            table.insert(events, {type = "thinking", text = delta})
        end

    elseif etype == "response.output_item.added" then
        local item = chunk.item
        if type(item) == "table" and item.type == "function_call" then
            local idx = chunk.output_index or #state.tool_calls_map
            state.tool_calls_map[idx] = {
                id = item.call_id or item.id or "",
                type = "function",
                ["function"] = {name = item.name or "", arguments = ""},
            }
        end

    elseif etype == "response.function_call_arguments.delta" then
        local idx = chunk.output_index
        local tc = state.tool_calls_map[idx]
        if tc and type(chunk.delta) == "string" then
            tc["function"].arguments = tc["function"].arguments .. chunk.delta
        end

    elseif etype == "response.function_call_arguments.done" then
        -- Final arguments may also arrive as `arguments` (full string). Prefer
        -- the accumulated deltas; only adopt `arguments` if nothing was streamed.
        local idx = chunk.output_index
        local tc = state.tool_calls_map[idx]
        if tc and tc["function"].arguments == "" and type(chunk.arguments) == "string" then
            tc["function"].arguments = chunk.arguments
        end

    elseif etype == "response.output_item.done" then
        local item = chunk.item
        if type(item) == "table" and item.type == "reasoning"
            and type(item.encrypted_content) == "string"
            and item.encrypted_content ~= "" then
            state.reasoning_opaque = item.encrypted_content
        end
        if type(item) == "table" and item.type == "reasoning"
            and not state.reasoning_delta_seen then
            local parts = item.content or item.summary
            if type(parts) == "table" then
                for _, part in ipairs(parts) do
                    if type(part) == "table" and type(part.text) == "string"
                        and part.text ~= "" then
                        table.insert(state.reasoning_parts, part.text)
                        table.insert(events, {type = "thinking", text = part.text})
                    end
                end
            end
        elseif type(item) == "table" and item.type == "function_call" then
            local idx = chunk.output_index
            local tc = state.tool_calls_map[idx]
            if tc then
                if type(item.call_id) == "string" and item.call_id ~= "" then tc.id = item.call_id end
                if type(item.name) == "string" and item.name ~= "" then tc["function"].name = item.name end
                if tc["function"].arguments == "" and type(item.arguments) == "string" then
                    tc["function"].arguments = item.arguments
                end
            end
        end

    elseif etype == "response.completed" then
        local resp = chunk.response
        if type(chunk.copilot_usage) == "table" then state.copilot_usage = chunk.copilot_usage end
        if type(resp) == "table" then
            if type(resp.copilot_usage) == "table" then state.copilot_usage = resp.copilot_usage end
            if type(resp.model) == "string" and not state.model then
                state.model = resp.model
            end
            if type(resp.usage) == "table" then state.usage = resp.usage end
            -- A Responses stream is successful only after this event.
            state.completed = true
            -- Map status to finish_reason if needed
            if next(state.tool_calls_map) ~= nil then
                state.finish_reason = "tool_calls"
            else
                state.finish_reason = "stop"
            end
        end

    elseif etype == "response.incomplete" then
        local resp = chunk.response
        if type(chunk.copilot_usage) == "table" then state.copilot_usage = chunk.copilot_usage end
        if type(resp) == "table" then
            if type(resp.copilot_usage) == "table" then state.copilot_usage = resp.copilot_usage end
            if type(resp.usage) == "table" then state.usage = resp.usage end
        end
        local details = chunk.response and chunk.response.incomplete_details
        if type(details) == "table" and details.reason == "max_output_tokens" then
            state.finish_reason = "length"
        else
            state.finish_reason = "stop"
        end

    elseif etype == "response.failed" or etype == "error" then
        local resp = chunk.response or chunk
        local err = type(resp.error) == "table" and resp.error or {}
        if type(resp.usage) == "table" then state.usage = resp.usage end
        state.error = err.message or "response failed"
        state.error_code = err.code
        state.error_type = err.type
    end
end

function M.process_chunk(raw_chunk, state)
    local events = {}
    state.buffer = state.buffer .. raw_chunk
    while true do
        -- SSE events are delimited by blank lines. Each event may carry a
        -- `data:` payload (single line in OpenAI's streams).
        local sep_pos = state.buffer:find("\n\n", 1, true)
        if not sep_pos then
            -- also accept \r\n\r\n
            sep_pos = state.buffer:find("\r\n\r\n", 1, true)
            if not sep_pos then break end
        end
        local raw_event = state.buffer:sub(1, sep_pos - 1)
        -- advance past separator
        if state.buffer:sub(sep_pos, sep_pos + 3) == "\r\n\r\n" then
            state.buffer = state.buffer:sub(sep_pos + 4)
        else
            state.buffer = state.buffer:sub(sep_pos + 2)
        end

        -- Concatenate any data: lines from this event block.
        local data_parts = {}
        for raw_line in raw_event:gmatch("[^\n]+") do
            local line = raw_line:gsub("\r$", "")
            local prefix, rest = line:match("^(data): ?(.*)$")
            if prefix and rest then
                if rest == "[DONE]" then
                    rest = nil
                end
                if rest then table.insert(data_parts, rest) end
            end
        end
        if #data_parts > 0 then
            local payload = table.concat(data_parts, "\n")
            process_sse_event(payload, state, events)
        end
    end
    return events
end

-- ---------------------------------------------------------------------------
-- Response assembly
-- ---------------------------------------------------------------------------

local function normalize_usage(usage)
    if type(usage) ~= "table" then return nil end
    local input_tokens = usage.input_tokens or usage.prompt_tokens
    local output_tokens = usage.output_tokens or usage.completion_tokens
    local total_tokens = usage.total_tokens or
        ((input_tokens or 0) + (output_tokens or 0))
    local cached = nil
    if type(usage.input_tokens_details) == "table" then
        cached = usage.input_tokens_details.cached_tokens
    end
    cached = cached or usage.cached_tokens
    local reasoning_tokens
    if type(usage.output_tokens_details) == "table" then
        reasoning_tokens = usage.output_tokens_details.reasoning_tokens
    end
    reasoning_tokens = reasoning_tokens or usage.reasoning_tokens
    return {
        prompt_tokens = input_tokens,
        completion_tokens = output_tokens,
        total_tokens = total_tokens,
        cached_tokens = cached,
        reasoning_tokens = reasoning_tokens,
        cost = usage.cost,
    }
end

-- Only explicit throttling/capacity rejection before generated output may replay safely.
function M.retryable_stream_error(state)
    if not state.error or state.completed then return nil end
    if state.error_code ~= "rate_limit_exceeded" and state.error_code ~= "no_capacity"
        and state.error_type ~= "too_many_requests" then return nil end
    if #(state.content_parts or {}) > 0 or #(state.reasoning_parts or {}) > 0
        or next(state.tool_calls_map or {}) or next(state.output_items or {}) then return nil end
    if type(state.usage) == "table" and (tonumber(state.usage.output_tokens or state.usage.completion_tokens) or 0) > 0 then
        return nil
    end
    return error_utils.message({error = {
        message = state.error, code = state.error_code, type = state.error_type,
    }})
end

function M.build_response(state)
    local retryable_err = M.retryable_stream_error(state)
    if retryable_err then return nil, retryable_err end
    local partial = {role = "assistant"}
    if state.model then partial.model = state.model end
    local full_content = table.concat(state.content_parts)
    local clean_content, tagged_reasoning = extract_tagged_thinking(full_content)
    if clean_content ~= "" then partial.content = clean_content end
    local reasoning = table.concat(state.reasoning_parts)
    if tagged_reasoning and tagged_reasoning ~= "" then
        if reasoning ~= "" then reasoning = reasoning .. "\n" .. tagged_reasoning else reasoning = tagged_reasoning end
    end
    if reasoning ~= "" then partial.reasoning = reasoning end
    if type(state.reasoning_opaque) == "string" and state.reasoning_opaque ~= "" then
        partial.reasoning_opaque = state.reasoning_opaque
    end
    local partial_usage = normalize_usage(state.usage)

    if state.error or not state.completed then
        local d = M.stream_diagnostics(state)
        local reason = state.error or (d.reason == "invalid_response_completed"
            and "response.completed did not contain a valid response"
            or "response stream ended before response.completed")
        local detail = string.format(
            " [%s] last_event=%s terminal_event=%s output_items=%d completed_items=%d tool_calls=%d completed_tool_calls=%d",
            d.reason, d.last_event, d.terminal_event, d.output_items, d.completed_items,
            d.tool_calls, d.completed_tool_calls)
        if d.tool_calls > 0 then detail = detail .. " [tools_withheld]" end
        return partial.content and partial or nil, "__stream_incomplete__:" .. reason .. detail, nil, partial_usage
    end

    local indices = {}
    for k in pairs(state.tool_calls_map) do
        table.insert(indices, k)
    end
    table.sort(indices)
    local tool_calls_list = {}
    for _, idx in ipairs(indices) do
        table.insert(tool_calls_list, state.tool_calls_map[idx])
    end

    if #tool_calls_list > 0 then partial.tool_calls = tool_calls_list end
    if partial_usage then
        partial.usage = partial_usage
    end
    if state.model then partial.model = state.model end
    return partial, nil, state.finish_reason, partial_usage
end

function M.parse_response(body)
    local ok, data = pcall(json.decode, body)
    if not ok then
        print("[openai-responses] invalid AI response body: " .. tostring(body))
        return nil, nil, "invalid AI response"
    end
    if error_utils.is_error(data) then
        return nil, nil, error_utils.message(data, nil, data.statusCode)
    end
    if type(data.output) ~= "table" then return nil, nil, "empty AI response" end

    local msg = {role = "assistant"}
    local text_parts = {}
    local tool_calls = {}
    local reasoning_parts = {}

    for _, item in ipairs(data.output) do
        if item.type == "message" and type(item.content) == "table" then
            for _, c in ipairs(item.content) do
                if c.type == "output_text" and type(c.text) == "string" then
                    table.insert(text_parts, c.text)
                end
            end
        elseif item.type == "function_call" then
            table.insert(tool_calls, {
                id = item.call_id or item.id or "",
                type = "function",
                ["function"] = {
                    name = item.name or "",
                    arguments = item.arguments or "{}",
                },
            })
        elseif item.type == "reasoning" then
            if type(item.encrypted_content) == "string" and item.encrypted_content ~= "" then
                msg.reasoning_opaque = item.encrypted_content
            end
            -- DeepSeek Responses uses content[].type=reasoning_text; other
            -- Responses providers normally use summary[].type=summary_text.
            local parts = item.summary or item.content
            if type(parts) == "table" then
                for _, s in ipairs(parts) do
                    if type(s) == "table" and type(s.text) == "string" then
                        table.insert(reasoning_parts, s.text)
                    end
                end
            end
        end
    end

    local content = table.concat(text_parts)
    local clean_content, tagged_reasoning = extract_tagged_thinking(content)
    if clean_content ~= "" then msg.content = clean_content end
    if #tool_calls > 0 then msg.tool_calls = tool_calls end
    local reasoning = table.concat(reasoning_parts)
    if tagged_reasoning and tagged_reasoning ~= "" then
        if reasoning ~= "" then reasoning = reasoning .. "\n" .. tagged_reasoning else reasoning = tagged_reasoning end
    end
    if reasoning ~= "" then msg.reasoning = reasoning end

    return msg, normalize_usage(data.usage), nil
end

-- Media (Images + Videos) share the same OpenAI REST surface as chat/completions
-- adapters — re-export so type=openai-responses can also generate media.
local openai_chat = require "providers.openai"
M.generate_image = openai_chat.generate_image
M.create_video = openai_chat.create_video
M.poll_video = openai_chat.poll_video
M.generate_video = openai_chat.generate_video
M.DEFAULT_IMAGE_MODEL = openai_chat.DEFAULT_IMAGE_MODEL
M.DEFAULT_VIDEO_MODEL = openai_chat.DEFAULT_VIDEO_MODEL

return M
