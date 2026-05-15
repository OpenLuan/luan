local json = require "fan.json"
local error_utils = require "providers.error_utils"
local request_options = require "providers.request_options"

local M = {}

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
    local clean = table.concat(out)
    local reasoning = table.concat(thoughts, "\n")
    if reasoning == "" then reasoning = nil end
    return clean, reasoning
end

-- OpenAI-compatible gateways may return content as either a string or an
-- array of typed content parts. Keep extraction in one place so streaming and
-- non-streaming responses do not disagree. Log only an unrecognized non-empty
-- content node; do not dump the surrounding response or tool arguments.
local function extract_content_text(value, source)
    if type(value) == "string" then return value end
    if type(value) ~= "table" then
        if value ~= nil then
            local ok, encoded = pcall(json.encode, value)
            print("[openai] ignored content node (" .. tostring(source) .. "): "
                .. (ok and encoded or "<unencodable>"))
        end
        return ""
    end

    local parts = {}
    for _, part in ipairs(value) do
        if type(part) == "string" then
            table.insert(parts, part)
        elseif type(part) == "table" and type(part.text) == "string" then
            table.insert(parts, part.text)
        end
    end
    local text = table.concat(parts)
    if text == "" and next(value) ~= nil then
        local ok, encoded = pcall(json.encode, value)
        print("[openai] ignored content node (" .. tostring(source) .. "): "
            .. (ok and encoded or "<unencodable>"))
    end
    return text
end

local function extract_stream_tagged_thinking(text, state)
    if type(text) ~= "string" or text == "" then return "", nil end
    local clean = {}
    local thoughts = {}
    local pos = 1
    local lower = text:lower()

    while pos <= #text do
        if state.tagged_thinking_tag then
            local close_tag = "</" .. state.tagged_thinking_tag .. ">"
            local cs, ce = lower:find(close_tag, pos, true)
            if cs then
                local thought = text:sub(pos, cs - 1)
                if thought ~= "" then thoughts[#thoughts + 1] = thought end
                state.tagged_thinking_tag = nil
                pos = ce + 1
            else
                local thought = text:sub(pos)
                if thought ~= "" then thoughts[#thoughts + 1] = thought end
                return table.concat(clean), table.concat(thoughts, "\n")
            end
        else
            local s, e, tag = lower:find("<([%w_:%-]*think[%w_:%-]*)[^>]*>", pos)
            if not s then
                clean[#clean + 1] = text:sub(pos)
                break
            end
            if s > pos then clean[#clean + 1] = text:sub(pos, s - 1) end
            state.tagged_thinking_tag = tag
            pos = e + 1
        end
    end
    return table.concat(clean), table.concat(thoughts, "\n")
end

-- Some OpenAI-compatible gateways serialize an internal UI event array as a
-- JSON string inside delta.content, e.g. [{type="thinking", thinking=[{type="text", text="..."}], closed=true}].
-- Return handled=false for ordinary JSON/text so valid provider content is unchanged.
local function extract_embedded_thinking(value)
    local items = value
    if type(items) == "string" then
        if items:sub(1, 1) ~= "[" and items:sub(1, 1) ~= "{" then
            return false, nil, nil
        end
        local ok, decoded = pcall(json.decode, items)
        if not ok then return false, nil, nil end
        items = decoded
        -- A few gateways JSON-encode delta.content twice.
        if type(items) == "string" then
            local ok_again, decoded_again = pcall(json.decode, items)
            if ok_again then items = decoded_again end
        end
    end
    if type(items) ~= "table" then return false, nil, nil end

    -- GLM-compatible gateways may put the reasoning delta directly in the
    -- content object instead of wrapping it in a typed event array.
    local direct_reasoning = items.reasoning_content or items.reasoning_text
        or items.thinking_content or items.thinking
    if type(direct_reasoning) == "string" and direct_reasoning ~= "" then
        return true, type(items.content) == "string" and items.content or "", direct_reasoning
    end

    if items.type ~= nil then items = {items} end
    if #items == 0 then return false, nil, nil end

    local handled = false
    local content_parts = {}
    local thinking_parts = {}
    for _, item in ipairs(items) do
        if type(item) ~= "table" then return false, nil, nil end
        local item_type = item.type
        local thinking = item.thinking or item.reasoning
        if item_type == "thinking" or item_type == "reasoning" then
            if type(thinking) == "string" and thinking ~= "" then
                thinking_parts[#thinking_parts + 1] = thinking
                handled = true
            elseif type(thinking) == "table" then
                local found_text = false
                for _, part in ipairs(thinking) do
                    if type(part) == "table" and type(part.text) == "string" then
                        thinking_parts[#thinking_parts + 1] = part.text
                        found_text = true
                    end
                end
                if found_text then handled = true end
            elseif type(item.text) == "string" and item.text ~= "" then
                thinking_parts[#thinking_parts + 1] = item.text
                handled = true
            end
        elseif item_type == "text" and type(item.text) == "string" then
            content_parts[#content_parts + 1] = item.text
        else
            return false, nil, nil
        end
    end
    if not handled then return false, nil, nil end
    return true, table.concat(content_parts), table.concat(thinking_parts)
end

-- Some upstream models (deepseek reasoner / v4-flash / v4-pro thinking variants,
-- explicit "*-thinking-*") require the previous assistant `reasoning_content`
-- to be echoed back or they return 400. When our stored history has no
-- reasoning (older turns produced by a non-thinking provider, or before we
-- started saving it), fall back to an empty string so the request goes
-- through instead of retrying 1000 times.
local function model_requires_reasoning_echo(model)
    if type(model) ~= "string" then return false end
    local m = model:lower()
    if m:find("thinking", 1, true) then return true end
    if m:find("reasoner", 1, true) then return true end
    -- deepseek-r1 / deepseek-v4-flash / deepseek-v4-pro thinking family
    if m:find("deepseek%-r%d") then return true end
    if m:find("deepseek%-v[34]%-flash") then return true end
    if m:find("deepseek%-v[34]%-pro") then return true end
    return false
end

function M.build_request(config, messages, tools, stream, opts)
    if type(config.ai_model) ~= "string" or config.ai_model == "" then
        print("[openai] BUG: ai_model invalid: " .. tostring(config.ai_model) .. " type=" .. type(config.ai_model))
        print("[openai] trace: " .. debug.traceback())
    end
    opts = opts or {}
    local url = config.ai_base_url .. "/chat/completions"
    local headers = {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["Accept"] = stream and "text/event-stream" or "application/json",
        ["Authorization"] = "Bearer " .. config.ai_api_key,
    }
    -- Convert canonical multimodal parts to OpenAI image_url shape, and replay
    -- assistant reasoning as `reasoning_content` — thinking models (e.g.
    -- deepseek via litellm) reject follow-up turns whose prior reasoning was
    -- dropped ("reasoning_content must be passed back"). Copy before mutating
    -- so chat history / cache prefixes stay intact.
    local mm = require "multimodal"
    local needs_echo = model_requires_reasoning_echo(config.ai_model)
    local out_msgs = messages
    if type(messages) == "table" then
        out_msgs = json.array()
        for _, msg in ipairs(messages) do
            if type(msg) == "table" then
                local copy = {}
                for k, v in pairs(msg) do copy[k] = v end
                local has_tool_calls = type(copy.tool_calls) == "table" and #copy.tool_calls > 0
                local is_multimodal = copy.role == "user" and type(copy.content) == "table"
                local has_invalid_assistant_content = copy.role == "assistant"
                    and not has_tool_calls and copy.content ~= nil
                    and type(copy.content) ~= "string"

                -- Do not let legacy/history nulls reach strict chat gateways.
                -- User/tool content is required to be text; assistant tool-call
                -- messages may omit content, while an assistant with neither
                -- content nor tools is not a valid chat-completions message.
                if has_invalid_assistant_content then
                    copy = nil
                elseif is_multimodal then
                    copy.content = mm.to_openai_chat_content(copy.content)
                elseif copy.content ~= nil and type(copy.content) ~= "string" then
                    copy.content = has_tool_calls and nil or ""
                end
                if copy and (copy.role == "tool" or copy.role == "system"
                    or (copy.role == "user" and not is_multimodal))
                    and type(copy.content) ~= "string" then
                    copy.content = ""
                end
                if copy and copy.role == "assistant" and not has_tool_calls
                    and type(copy.content) ~= "string" then
                    copy = nil
                end

                if copy and copy.role == "assistant" then
                    if needs_echo then
                        -- Preserve the existing thinking-model compatibility path.
                        local reasoning = msg.reasoning
                        if type(reasoning) ~= "string" then
                            reasoning = msg.reasoning_content
                        end
                        copy.reasoning = nil
                        copy.reasoning_content = type(reasoning) == "string" and reasoning or ""
                    elseif type(msg.reasoning) == "string" and msg.reasoning ~= "" then
                        -- Preserve the existing behavior for non-thinking providers.
                        copy.reasoning = nil
                        copy.reasoning_content = msg.reasoning
                    end
                end
                if copy then table.insert(out_msgs, copy) end
            end
        end
    end
    local body = {
        model = config.ai_model,
        messages = out_msgs,
        tools = tools,
        stream = stream,
    }
    request_options.apply(body, config.ai_request_options)
    body.model = config.ai_model
    body.messages = out_msgs
    body.tools = tools
    body.stream = stream
    local max_tokens_key = config.ai_max_tokens_key or "max_completion_tokens"
    body[max_tokens_key] = config.ai_max_tokens or 128000
    if opts.temperature then body.temperature = opts.temperature end
    if opts.top_p then body.top_p = opts.top_p end
    if stream then
        body.stream_options = {include_usage = true}
    end
    return url, headers, body
end

function M.new_state()
    return {
        buffer = "",
        content_parts = {},
        reasoning_parts = {},
        tagged_thinking_tag = nil,
        tool_calls_map = {},
        finish_reason = nil,
        stream_terminal = false,
        stream_started = false,
        usage = nil,
        -- Provider-specific extra stats surfaced in the final chunk (e.g. MTPLX
        -- local server's mtplx_stats: tok/s, TTFT, MTP draft accept stats, ...).
        stats = nil,
    }
end

local function process_sse_line(line, state, events)
    if line == "" then return end
    local payload = line:match("^data:%s*(.*)$")
    if not payload then return end
    if payload == "[DONE]" then return end

    local ok, chunk = pcall(json.decode, payload)
    if not ok or type(chunk) ~= "table" then return end
    state.stream_started = true
    -- Optional hook for wrapping providers (e.g. github-copilot) to read
    -- vendor-specific fields of each decoded chunk.
    if state.on_chunk then state.on_chunk(chunk, state, events) end

    if chunk.model and not state.model then
        state.model = chunk.model
    end

    if type(chunk.usage) == "table" then
        state.usage = chunk.usage
        -- Keep the whole usage chunk so wrapping providers (e.g. github-copilot's
        -- copilot_usage) can read vendor-specific siblings of `usage`.
        state.usage_chunk = chunk
    end

    -- MTPLX local server surfaces rich per-request diagnostics (tok/s, TTFT,
    -- MTP draft acceptance, session cache...) in a top-level mtplx_stats field
    -- on the final chunk. Keep it for the UI info popover.
    if type(chunk.mtplx_stats) == "table" then
        state.stats = chunk.mtplx_stats
    end

    if type(chunk.choices) ~= "table" or #chunk.choices == 0 then return end

    local choice = chunk.choices[1]
    local delta = choice.delta or choice.message
    if not delta then return end

    local finish_reason = choice.finish_reason
    if type(finish_reason) == "string" and finish_reason ~= "" then
        state.finish_reason = finish_reason
        state.stream_terminal = true
    end

    local reasoning = delta.reasoning_content or delta.reasoning or delta.reasoning_text
    if type(reasoning) == "string" and reasoning ~= "" then
        table.insert(state.reasoning_parts, reasoning)
        table.insert(events, {type = "thinking", text = reasoning})
    end

    if delta.content ~= nil then
        local embedded, embedded_content, embedded_thinking = extract_embedded_thinking(delta.content)
        if embedded then
            if embedded_thinking ~= "" then
                table.insert(state.reasoning_parts, embedded_thinking)
                table.insert(events, {type = "thinking", text = embedded_thinking})
            end
            if embedded_content ~= "" then
                table.insert(state.content_parts, embedded_content)
                table.insert(events, {type = "content", text = embedded_content})
            end
        else
            local text = extract_content_text(delta.content, "stream delta.content")
            if text ~= "" then
                local clean_text, tagged_reasoning = extract_stream_tagged_thinking(text, state)
                if tagged_reasoning and tagged_reasoning ~= "" then
                    table.insert(state.reasoning_parts, tagged_reasoning)
                    table.insert(events, {type = "thinking", text = tagged_reasoning})
                end
                if clean_text ~= "" then
                    table.insert(state.content_parts, clean_text)
                    table.insert(events, {type = "content", text = clean_text})
                end
            end
        end
    end

    if type(delta.tool_calls) == "table" then
        for _, tc_delta in ipairs(delta.tool_calls) do
            local idx = tc_delta.index or 0
            local tc = state.tool_calls_map[idx]
            -- Some providers reuse `index` across distinct tool calls (spec violation)
            -- and also re-emit the full name on each chunk. If we see a fresh `id` that
            -- differs from the slot's existing id, or we see another full name arriving
            -- after the name buffer is already non-empty, treat it as a new tool call
            -- and reallocate the slot at a synthesized index.
            local function fresh_slot()
                state._next_synth_idx = (state._next_synth_idx or 1000)
                while state.tool_calls_map[state._next_synth_idx] do
                    state._next_synth_idx = state._next_synth_idx + 1
                end
                local new_idx = state._next_synth_idx
                state._next_synth_idx = state._next_synth_idx + 1
                state.tool_calls_map[new_idx] = {id = "", type = "function", ["function"] = {name = "", arguments = ""}}
                return state.tool_calls_map[new_idx]
            end

            if not tc then
                state.tool_calls_map[idx] = {id = "", type = "function", ["function"] = {name = "", arguments = ""}}
                tc = state.tool_calls_map[idx]
            elseif type(tc_delta.id) == "string" and tc_delta.id ~= "" and tc.id ~= "" and tc_delta.id ~= tc.id then
                tc = fresh_slot()
            elseif type(tc_delta["function"]) == "table"
                   and type(tc_delta["function"].name) == "string"
                   and tc_delta["function"].name ~= ""
                   and tc["function"].name ~= ""
                   and tc_delta["function"].name ~= tc["function"].name then
                -- A second non-empty name arrives that is different from what's buffered:
                -- the provider is starting a new tool call under the same index.
                tc = fresh_slot()
            end

            if type(tc_delta.id) == "string" and tc_delta.id ~= "" then tc.id = tc_delta.id end
            if type(tc_delta["function"]) == "table" then
                if type(tc_delta["function"].name) == "string" and tc_delta["function"].name ~= "" then
                    if tc["function"].name == "" then
                        tc["function"].name = tc_delta["function"].name
                    elseif tc_delta["function"].name ~= tc["function"].name then
                        -- genuine name fragmentation: append
                        tc["function"].name = tc["function"].name .. tc_delta["function"].name
                    end
                    -- duplicate full name: ignore
                end
                if type(tc_delta["function"].arguments) == "string" then
                    tc["function"].arguments = tc["function"].arguments .. tc_delta["function"].arguments
                end
            end
        end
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

    local tool_calls_list = {}
    local indices = {}
    for k in pairs(state.tool_calls_map) do
        table.insert(indices, k)
    end
    table.sort(indices)
    for _, idx in ipairs(indices) do
        local tc = state.tool_calls_map[idx]
        if type(tc) == "table" then
            if type(tc["function"]) ~= "table" then
                tc["function"] = { name = "", arguments = "{}" }
            elseif type(tc["function"].arguments) ~= "string" or tc["function"].arguments == "" then
                tc["function"].arguments = "{}"
            end
        end
        table.insert(tool_calls_list, tc)
    end

    local clean_content, tagged_reasoning = extract_tagged_thinking(full_content)
    if clean_content ~= "" then
        msg.content = clean_content
    end
    if #tool_calls_list > 0 then
        msg.tool_calls = tool_calls_list
    end

    local reasoning = table.concat(state.reasoning_parts)
    if tagged_reasoning and tagged_reasoning ~= "" then
        if reasoning ~= "" then reasoning = reasoning .. "\n" .. tagged_reasoning else reasoning = tagged_reasoning end
    end
    if reasoning ~= "" then
        msg.reasoning = reasoning
    end

    local usage = state.usage
    if type(usage) == "table" then
        local details = usage.prompt_tokens_details
        local cached = 0
        local cache_creation = usage.cache_creation_input_tokens or usage.created_cache_tokens or 0
        if type(details) == "table" then
            cached = details.cached_tokens or usage.cache_read_input_tokens or 0
            cache_creation = details.created_cache_tokens or cache_creation
        elseif usage.cache_read_input_tokens then
            cached = usage.cache_read_input_tokens
        end
        local reasoning_tokens
        local cd = usage.completion_tokens_details
        if type(cd) == "table" and cd.reasoning_tokens then
            reasoning_tokens = cd.reasoning_tokens
        end
        usage = {
            prompt_tokens = usage.prompt_tokens,
            completion_tokens = usage.completion_tokens,
            total_tokens = usage.total_tokens,
            cached_tokens = cached,
            cache_creation_tokens = cache_creation,
            reasoning_tokens = reasoning_tokens,
            cost = usage.cost or usage.total_cost or usage.cost_usd,
        }
        -- Attach provider-specific diagnostics (e.g. MTPLX mtplx_stats) so the
        -- chat UI can show an info popover with the full per-request picture.
        if state.stats then
            usage.raw_stats = state.stats
        end
    end

    return msg, nil, state.finish_reason, usage
end

function M.parse_response(body)
    local ok, data = pcall(json.decode, body)
    if not ok then
        print("[openai] invalid AI response body: " .. tostring(body))
        return nil, nil, "invalid AI response"
    end
    if error_utils.is_error(data) then
        return nil, nil, error_utils.message(data, nil, data.statusCode)
    end
    if not data.choices or #data.choices == 0 then return nil, nil, "empty AI response" end

    local msg = data.choices[1].message
    if not msg then return nil, nil, "empty message" end
    if msg.content ~= nil then
        local raw_content = extract_content_text(msg.content, "response message.content")
        local embedded, embedded_content, embedded_thinking = extract_embedded_thinking(raw_content)
        if embedded then
            raw_content = embedded_content
            if embedded_thinking ~= "" then
                msg.reasoning = msg.reasoning and (msg.reasoning .. "\n" .. embedded_thinking) or embedded_thinking
            end
        end
        local clean_content, tagged_reasoning = extract_tagged_thinking(raw_content)
        msg.content = clean_content ~= "" and clean_content or nil
        if tagged_reasoning and tagged_reasoning ~= "" then
            msg.reasoning = msg.reasoning and (msg.reasoning .. "\n" .. tagged_reasoning) or tagged_reasoning
        end
    end
    -- Preserve reasoning under the canonical internal field (same as the
    -- streaming path) so multi-turn replay can pass it back; drop raw API
    -- aliases to keep stored history clean.
    local response_reasoning = msg.reasoning_content or msg.reasoning_text
    if type(response_reasoning) == "string" and response_reasoning ~= "" then
        msg.reasoning = msg.reasoning and (msg.reasoning .. "\n" .. response_reasoning) or response_reasoning
    end
    msg.reasoning_content = nil
    msg.reasoning_text = nil

    local usage = data.usage
    if type(usage) == "table" then
        local details = usage.prompt_tokens_details
        local cached = 0
        local cache_creation = usage.cache_creation_input_tokens or usage.created_cache_tokens or 0
        if type(details) == "table" then
            cached = details.cached_tokens or usage.cache_read_input_tokens or 0
            cache_creation = details.created_cache_tokens or cache_creation
        elseif usage.cache_read_input_tokens then
            cached = usage.cache_read_input_tokens
        end
        local reasoning_tokens
        local cd = usage.completion_tokens_details
        if type(cd) == "table" and cd.reasoning_tokens then
            reasoning_tokens = cd.reasoning_tokens
        end
        usage = {
            prompt_tokens = usage.prompt_tokens,
            completion_tokens = usage.completion_tokens,
            total_tokens = usage.total_tokens,
            cached_tokens = cached,
            cache_creation_tokens = cache_creation,
            reasoning_tokens = reasoning_tokens,
            cost = usage.cost or usage.total_cost or usage.cost_usd,
        }
        -- Same raw_stats attachment as the streaming path (non-streaming
        -- OpenAI-compatible responses may also carry mtplx_stats top-level).
        if type(data.mtplx_stats) == "table" then
            usage.raw_stats = data.mtplx_stats
        end
    end

    return msg, usage, nil
end

-- ---------------------------------------------------------------------------
-- Media: Images API + Videos API (Sora)
-- Unified contract with glm / grok-console adapters.
--
-- Images (sync):
--   POST {base}/images/generations
--   Authorization: Bearer
--   body: model, prompt, n?, size?, quality?, response_format? (url|b64_json), ...
--   response: { created, data: [ { url? , b64_json? , revised_prompt? } ] }
--
-- Videos (async, OpenAI Videos / Sora):
--   POST {base}/videos
--     body: model (sora-2 | sora-2-pro), prompt, size?, seconds?, input_reference?
--     response: { id, object:"video", status, progress?, model, ... }
--   GET  {base}/videos/{id}          — poll job (status: queued|in_progress|completed|failed)
--   GET  {base}/videos/{id}/content  — binary mp4 when completed (Content-Type: video/mp4)
-- ---------------------------------------------------------------------------

local http = require "fan.http"

M.DEFAULT_IMAGE_MODEL = "gpt-image-1"
M.DEFAULT_VIDEO_MODEL = "sora-2"

local function media_base_url(config)
    local b = config and config.ai_base_url
    if type(b) == "string" and b ~= "" then
        return (b:gsub("/+$", ""))
    end
    return "https://api.openai.com/v1"
end

local function media_auth_headers(config)
    local key = config and config.ai_api_key or ""
    return {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["Authorization"] = "Bearer " .. tostring(key),
        ["Accept"] = "application/json",
    }
end

local function media_merge_headers(config, headers)
    if config and type(config.ai_headers) == "table" then
        for k, v in pairs(config.ai_headers) do
            headers[k] = v
        end
    end
    return headers
end

local function media_decode_json(r)
    if not r then return nil, "no response" end
    if r.error then return nil, tostring(r.error) end
    local code = r.responseCode or r.status or 0
    local body = r.body or ""
    local data = nil
    if type(body) == "string" and body ~= "" then
        local ok, decoded = pcall(json.decode, body)
        if ok then data = decoded end
    end
    if code < 200 or code >= 300 then
        local msg = error_utils.message(data, body, code)
        return nil, msg:sub(1, 500), code, data
    end
    return data, nil, code
end

--- Generate image(s) via OpenAI Images API.
-- req: { prompt, model?, n?, size?, quality?, response_format?, ... }
-- Returns urls as https://… or data:image/…;base64,… (when only b64_json).
function M.generate_image(config, req)
    req = type(req) == "table" and req or {}
    local prompt = req.prompt
    if type(prompt) ~= "string" or prompt:match("^%s*$") then
        return nil, "prompt is required"
    end
    local model = req.model
    if type(model) ~= "string" or model == "" then
        model = config and config.ai_model or M.DEFAULT_IMAGE_MODEL
    end
    if type(model) ~= "string" or model == "" then
        model = M.DEFAULT_IMAGE_MODEL
    end

    local body = {
        model = model,
        prompt = prompt,
        n = tonumber(req.n) or 1,
    }
    if type(req.size) == "string" and req.size ~= "" then
        body.size = req.size
    end
    -- Prefer URL when the API allows it; gpt-image-* often returns b64_json only.
    if type(req.response_format) == "string" and req.response_format ~= "" then
        body.response_format = req.response_format
    end
    for k, v in pairs(req) do
        if k ~= "prompt" and k ~= "model" and k ~= "n" and k ~= "size"
            and k ~= "response_format" and k ~= "provider" and k ~= "wait"
            and k ~= "timeout" then
            if body[k] == nil then body[k] = v end
        end
    end

    local url = media_base_url(config) .. "/images/generations"
    local headers = media_merge_headers(config, media_auth_headers(config))
    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body),
        timeout = tonumber(req.timeout) or 120,
    })
    local data, err, code = media_decode_json(r)
    if not data then return nil, err end

    local urls = json.array()
    local list = data.data
    if type(list) == "table" then
        for _, item in ipairs(list) do
            if type(item) == "table" then
                if type(item.url) == "string" and item.url ~= "" then
                    table.insert(urls, item.url)
                elseif type(item.b64_json) == "string" and item.b64_json ~= "" then
                    -- Normalize to data-URL so downloaders / <img src> still work.
                    table.insert(urls, "data:image/png;base64," .. item.b64_json)
                end
            end
        end
    end
    if #urls == 0 then
        return nil, "image response missing data[].url or data[].b64_json"
    end
    return {
        ok = true,
        model = model,
        urls = urls,
        data = list,
        id = data.id or data.created,
        created = data.created,
        raw = data,
        http_status = code,
    }
end

--- Create video job: POST /videos
-- req: { prompt, model?, size?, seconds?, image_url? → input_reference, ... }
function M.create_video(config, req)
    req = type(req) == "table" and req or {}
    local prompt = req.prompt
    if type(prompt) ~= "string" or prompt:match("^%s*$") then
        return nil, "prompt is required"
    end
    local model = req.model
    if type(model) ~= "string" or model == "" then
        model = config and config.ai_model or M.DEFAULT_VIDEO_MODEL
    end
    if type(model) ~= "string" or model == "" then
        model = M.DEFAULT_VIDEO_MODEL
    end

    local body = {
        model = model,
        prompt = prompt,
    }
    -- Map common image_url field to OpenAI input_reference if present.
    if type(req.input_reference) == "string" and req.input_reference ~= "" then
        body.input_reference = req.input_reference
    elseif type(req.image_url) == "string" and req.image_url ~= "" then
        body.input_reference = req.image_url
    end
    for k, v in pairs(req) do
        if k ~= "prompt" and k ~= "model" and k ~= "provider" and k ~= "wait"
            and k ~= "poll_interval" and k ~= "timeout" and k ~= "max_wait"
            and k ~= "image_url" and k ~= "input_reference" then
            if body[k] == nil then body[k] = v end
        end
    end

    local url = media_base_url(config) .. "/videos"
    local headers = media_merge_headers(config, media_auth_headers(config))
    local r = http.post({
        url = url,
        headers = headers,
        body = json.encode(body),
        timeout = tonumber(req.timeout) or 60,
    })
    local data, err = media_decode_json(r)
    if not data then return nil, err end
    local id = data.id
    if type(id) ~= "string" or id == "" then
        return nil, "video create response missing id"
    end
    local status = data.status or "queued"
    return {
        ok = true,
        id = id,
        request_id = id,
        model = data.model or model,
        task_status = status,
        progress = tonumber(data.progress),
        raw = data,
    }
end

local function video_status_done(status)
    local s = type(status) == "string" and status:lower() or ""
    return s == "completed" or s == "failed" or s == "cancelled" or s == "canceled"
        or s == "error" or s == "success" -- tolerate aliases
end

local function video_status_success(status)
    local s = type(status) == "string" and status:lower() or ""
    return s == "completed" or s == "success"
end

--- Poll video job: GET /videos/{id}
-- When completed, expose content URL as {base}/videos/{id}/content (Bearer required to fetch).
function M.poll_video(config, id)
    if type(id) ~= "string" or id == "" then
        return nil, "video task id is required"
    end
    local base = media_base_url(config)
    local url = base .. "/videos/" .. id
    local headers = media_merge_headers(config, media_auth_headers(config))
    local r = http.get({
        url = url,
        headers = headers,
        timeout = 30,
    })
    local data, err, code = media_decode_json(r)
    if not data then return nil, err end

    local status = data.status or data.task_status or "UNKNOWN"
    local progress = tonumber(data.progress)
    local videos = json.array()
    local covers = json.array()

    -- Prefer any public URL fields; fall back to authenticated content endpoint.
    if type(data.url) == "string" and data.url ~= "" then
        table.insert(videos, data.url)
    end
    if type(data.video_url) == "string" and data.video_url ~= "" then
        table.insert(videos, data.video_url)
    end
    local vr = data.video_result or data.videos
    if type(vr) == "table" then
        for _, item in ipairs(vr) do
            if type(item) == "table" then
                if type(item.url) == "string" and item.url ~= "" then
                    table.insert(videos, item.url)
                end
                if type(item.cover_image_url) == "string" and item.cover_image_url ~= "" then
                    table.insert(covers, item.cover_image_url)
                end
            elseif type(item) == "string" and item ~= "" then
                table.insert(videos, item)
            end
        end
    end
    -- Official content is GET /videos/{id}/content (mp4, Bearer required).
    -- Only flag content_auth when that is what we surface (not public CDN urls).
    local content_auth = nil
    if #videos == 0 and video_status_success(status) then
        table.insert(videos, base .. "/videos/" .. id .. "/content")
        content_auth = true
    end

    return {
        ok = true,
        id = data.id or id,
        model = data.model,
        task_status = status,
        progress = progress,
        video_urls = videos,
        cover_urls = covers,
        video_result = vr,
        raw = data,
        http_status = code,
        done = video_status_done(status),
        success = video_status_success(status),
        content_auth = content_auth,
    }
end

--- Create + optional poll until completed/failed/timeout.
function M.generate_video(config, req)
    req = type(req) == "table" and req or {}
    local created, cerr = M.create_video(config, req)
    if not created then return nil, cerr end
    if req.wait ~= true then
        return created
    end

    local max_wait = tonumber(req.max_wait) or 180
    if max_wait < 5 then max_wait = 5 end
    if max_wait > 600 then max_wait = 600 end
    local interval = tonumber(req.poll_interval) or 5
    if interval < 2 then interval = 2 end
    if interval > 30 then interval = 30 end

    local fan = require "fan"
    local waited = 0
    local last = created
    while waited < max_wait do
        fan.sleep(interval)
        waited = waited + interval
        local polled, perr = M.poll_video(config, created.id)
        if not polled then
            return nil, perr, created
        end
        last = polled
        last.create = created
        last.waited = waited
        if polled.done then
            return last
        end
    end
    last.timed_out = true
    last.waited = waited
    return last
end

return M
