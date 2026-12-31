-- Streaming AI call module.
-- Unified retry loop for all provider types (single provider, provider_group, etc).
--
-- Architecture:
--   M.call (unified retry wrapper)
--     → call_once (single HTTP streaming attempt for normal providers)
--     → adapter.call (one failover pass for provider_group)
--
-- Usage:
--     local ai_stream = require "ai_streaming"
--     local msg, err, finish, usage = ai_stream.call(config, messages, tools, send_event, is_stopped)

local json = require "fan.json"
local http = require "http_compat"
local fan = require "fan"
local providers_mod = require "providers"
local iconv = require "iconv"
local utils = require "fan.utils"
local llm_trace = require "llm_trace"

local M = {}

local TERMINAL_ERROR_PREFIX = "__terminal__:"
local STREAM_INCOMPLETE_PREFIX = "__stream_incomplete__:"
local SSL_SKIP_VERIFY = os.getenv("SSL_SKIP_VERIFY") == "1" and 0 or nil

local sanitize_utf8 = require("utf8_util").sanitize_utf8

local function noop_event() end

local function sorted_keys(tbl)
    local keys = {}
    if type(tbl) ~= "table" then return keys end
    for k in pairs(tbl) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    return keys
end

local function safe_text(value)
    local kind = type(value)
    if kind == "string" then return value end
    if kind == "number" then return string.format("%g", value) end
    if kind == "boolean" then return value and "true" or "false" end
    if value == nil then return "nil" end
    return "<" .. kind .. ">"
end

local function shorten(s, max_len)
    s = safe_text(s)
    max_len = max_len or 240
    if #s <= max_len then return s end
    return s:sub(1, max_len - 3) .. "..."
end

local function redact_url(url)
    url = safe_text(url)
    url = url:gsub("([?&][Kk][Ee][Yy]=)[^&]+", "%1<redacted>")
    url = url:gsub("([?&][Aa][Pp][Ii]_[Kk][Ee][Yy]=)[^&]+", "%1<redacted>")
    url = url:gsub("([?&][Aa][Cc][Cc][Ee][Ss][Ss]_[Tt][Oo][Kk][Ee][Nn]=)[^&]+", "%1<redacted>")
    url = url:gsub("([?&][Tt][Oo][Kk][Ee][Nn]=)[^&]+", "%1<redacted>")
    return url
end

local function jsonish(value)
    if type(value) == "table" then
        local ok, enc = pcall(json.encode, value)
        if ok then return enc end
    end
    return safe_text(value)
end

-- Some proxies return HTTP 200 with an error envelope and encode the real
-- OpenAI error object as JSON inside errorMessage.
local function extract_200_error(data)
    if type(data) ~= "table" then return nil end
    local err = data.error
    if type(err) == "table" then
        return err.message or jsonish(err), err.code, err.type
    elseif err ~= nil then
        return tostring(err)
    end

    local outer = data.errorMessage
    if type(outer) ~= "string" or outer == "" then return nil end
    local ok, nested = pcall(json.decode, outer)
    if ok and type(nested) == "table" then
        local inner = nested.error
        if type(inner) == "table" then
            return inner.message or outer, inner.code, inner.type
        elseif inner ~= nil then
            return tostring(inner)
        end
    end
    return outer, data.errorCode
end

local function find_cache_fields(value, prefix, out, seen)
    out = out or {}
    if type(value) ~= "table" then return out end
    seen = seen or {}
    if seen[value] then return out end
    seen[value] = true
    for k, v in pairs(value) do
        local key = tostring(k)
        local path = prefix and (prefix .. "." .. key) or key
        if key:lower():find("cache", 1, true) then
            out[#out + 1] = path .. "=" .. shorten(jsonish(v), 160)
        end
        if type(v) == "table" then find_cache_fields(v, path, out, seen) end
    end
    table.sort(out)
    return out
end

local function make_cache_info(raw, usage)
    local found = find_cache_fields(raw)
    if #found > 0 then return table.concat(found, ";") end
    found = find_cache_fields(usage)
    if #found > 0 then return table.concat(found, ";") end
    if type(raw) == "table" then
        return "no-cache-field top_keys=" .. table.concat(sorted_keys(raw), ",")
    end
    if type(usage) == "table" then
        return "no-cache-field top_keys=" .. table.concat(sorted_keys(usage), ",")
    end
    return "no-cache-field top_keys=(none)"
end

local function usage_cache_fields(usage)
    if type(usage) ~= "table" then return nil end
    local out = {}
    for _, key in ipairs({"cached_tokens", "cache_creation_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"}) do
        if usage[key] ~= nil then out[#out + 1] = key .. "=" .. tostring(usage[key]) end
    end
    if #out == 0 then return nil end
    return table.concat(out, ";")
end

-- provider_name identifies the configured provider (not a secret); it lets
-- multi-account setups (e.g. several Copilot logins) be told apart in logs.
-- credential_fp is a truncated one-way hash of the bearer credential, so logs
-- can show which account actually authenticated without exposing the token.
local function credential_fingerprint(token)
    if type(token) ~= "string" or token == "" then return nil end
    local ok_hex, hex = pcall(function()
        return require("openssl").digest.digest("sha256", token)
    end)
    if not ok_hex or type(hex) ~= "string" then return nil end
    return hex:sub(1, 8)
end

local function log_ai_access(url, requested_model, actual_model, status, raw, usage, provider_name, credential_fp)
    local cache_info = make_cache_info(raw, usage)
    local usage_cache = usage_cache_fields(usage)
    if usage_cache
        and not cache_info:find("cached_tokens", 1, true)
        and not cache_info:find("cache_creation_tokens", 1, true)
        and not cache_info:find("cache_read_input_tokens", 1, true)
        and not cache_info:find("cache_creation_input_tokens", 1, true) then
        cache_info = cache_info .. ";usage." .. usage_cache
    end
    print("[ai-access] url=" .. redact_url(url)
        .. " provider=" .. tostring(provider_name or "")
        .. (credential_fp and (" credential=" .. credential_fp) or "")
        .. " requested_model=" .. tostring(requested_model)
        .. " actual_model=" .. tostring(actual_model or requested_model)
        .. " status=" .. tostring(status or "")
        .. " cache=" .. cache_info)
end

-- Normalize tool schemas before sending to providers.
-- Strict OpenAI-compatible validators reject `required: null` and missing
-- `required` arrays. Also coerce bare empty tables (ambiguous {}) that would
-- fail our json.encode, and strip JSON-null values that reappear after decode.
local function sanitize_schema_value(v, seen)
    if type(v) ~= "table" then return v end
    seen = seen or {}
    if seen[v] then return v end
    seen[v] = true
    local mt = getmetatable(v)
    if mt == nil and next(v) == nil then
        return json.object()
    end
    for k, val in pairs(v) do
        if val == json.null then
            v[k] = nil
        else
            local coerced = sanitize_schema_value(val, seen)
            if coerced ~= val then v[k] = coerced end
        end
    end
    return v
end

local function sanitize_tools(tools)
    if type(tools) ~= "table" then return tools end
    for _, t in ipairs(tools) do
        local fn = t and (t["function"] or t)
        if type(fn) == "table" then
            local params = fn.parameters or fn.input_schema or fn.inputSchema
            if type(params) == "table" then
                sanitize_schema_value(params)
                if type(params.required) ~= "table" then
                    params.required = json.array()
                else
                    params.required = json.array(params.required)
                end
                if type(params.properties) ~= "table" then
                    params.properties = json.object()
                end
            end
        end
    end
    return tools
end

function M.sanitize_request_messages(messages)
    if type(messages) ~= "table" then return messages end
    local clean_messages = json.array()
    for _, m in ipairs(messages) do
        if type(m) == "table" then
            local out = json.object()
            for k, v in pairs(m) do out[k] = v end
            out.id = nil
            out.created_at = nil
            out.thread_id = nil
            out.duration_ms = nil
            out.usage = nil
            out.model = nil
            out.reasoning = nil

            local has_tool_calls = type(out.tool_calls) == "table" and #out.tool_calls > 0
            -- `content` as a table is a provider-native block list: Anthropic
            -- converts assistant/user messages into [{type="text"...}, {type="tool_use"...}]
            -- /[{type="tool_result"...}] blocks, and multimodal users carry parts.
            -- Those blocks are already valid; never coerce or drop them here, or a
            -- converted empty-text assistant would be recreated as an illegal
            -- non-final empty message (Anthropic 400 "messages.N: non-empty content").
            local has_block_content = type(out.content) == "table" and out.content ~= json.null
            local is_multimodal = out.role == "user" and has_block_content
            if has_block_content and out.role == "assistant" and #out.content == 0 and not has_tool_calls then
                out = nil
            elseif not has_block_content and (out.content == nil or out.content == json.null) then
                if out.role == "assistant" and not has_tool_calls then
                    out = nil
                elseif out.role == "user" or out.role == "tool" or out.role == "system" then
                    out.content = ""
                end
            elseif not has_block_content and out.content == "" and out.role == "assistant" and not has_tool_calls then
                out = nil
            end

            if out and out.tool_calls then
                local clean = json.array()
                for _, tc in ipairs(out.tool_calls) do
                    if type(tc) == "table" then
                        local tc_out = json.object()
                        for k, v in pairs(tc) do tc_out[k] = v end
                        local fn = tc_out["function"]
                        if type(fn) ~= "table" then
                            tc_out["function"] = json.object({ name = "", arguments = "{}" })
                        else
                            local fn_out = json.object()
                            for k, v in pairs(fn) do fn_out[k] = v end
                            local args = fn_out.arguments
                            if type(args) ~= "string" or args == "" then
                                if type(args) == "table" and args ~= json.null then
                                    local ok_a, enc = pcall(json.encode, args)
                                    fn_out.arguments = (ok_a and type(enc) == "string" and enc ~= "") and enc or "{}"
                                else
                                    fn_out.arguments = "{}"
                                end
                            end
                            tc_out["function"] = fn_out
                        end
                        table.insert(clean, tc_out)
                    end
                end
                out.tool_calls = clean
                if out.role == "assistant" and #clean == 0 and (out.content == nil or out.content == "") then
                    out = nil
                end
            end
            if out then table.insert(clean_messages, out) end
        end
    end

    local filtered_messages = json.array()
    local seen_tool_call_ids = {}
    for _, out in ipairs(clean_messages) do
        if out.role == "assistant" and type(out.tool_calls) == "table" then
            for _, tc in ipairs(out.tool_calls) do
                if type(tc) == "table" and type(tc.id) == "string" and tc.id ~= "" then
                    seen_tool_call_ids[tc.id] = true
                end
            end
            table.insert(filtered_messages, out)
        elseif out.role ~= "tool" then
            table.insert(filtered_messages, out)
        else
            local call_id = out.tool_call_id
            if type(call_id) == "string" and seen_tool_call_ids[call_id] then
                table.insert(filtered_messages, out)
            end
        end
    end
    return filtered_messages
end

--- Single HTTP streaming attempt. No retry — caller handles that.
-- Returns: msg, err, finish, usage
--   msg non-nil = success (or partial content on disconnect)
--   msg nil + err = retryable failure
local function call_once(config, messages, tools, send_event, is_stopped, attempt, copilot_refreshed, gemini_thinking_fallback)
    send_event = send_event or noop_event
    attempt = attempt or 0
    tools = sanitize_tools(tools)

    if config.provider then
        -- Refresh GitHub Copilot token if near expiry (writes back to user prefs/global config).
        -- Provider groups carry _user_id; direct providers carry user_id.
        local refresh_user_id = config.user_id or config._user_id
        if config.provider.type == "github-copilot" and _G._copilot_refresh_hook and refresh_user_id then
            local refresh_err = _G._copilot_refresh_hook(refresh_user_id, config.provider)
            if refresh_err then return nil, TERMINAL_ERROR_PREFIX .. refresh_err end
        end
        local _, apply_err = providers_mod.apply_to_config(config.provider, config, config.ai_model)
        if apply_err then return nil, apply_err end
    end
    local adapter = providers_mod.get(config.ai_provider_type)
    local ai_opts = {}
    if config.ai_temperature then ai_opts.temperature = config.ai_temperature end
    if config.ai_top_p then ai_opts.top_p = config.ai_top_p end
    local request_options = type(config.ai_request_options) == "table" and config.ai_request_options or nil
    local client_options = type(config.ai_opts) == "table" and config.ai_opts or nil
    local reasoning_effort = (request_options and request_options.reasoning_effort)
        or (client_options and client_options.reasoning_effort)
    if reasoning_effort then ai_opts.reasoning_effort = reasoning_effort end
    if gemini_thinking_fallback and config.ai_provider_type == "gemini" then
        ai_opts.gemini_disable_thinking = true
    end
    local url, headers, body_tbl, build_err = adapter.build_request(config, messages, tools, true, ai_opts)
    if build_err then
        return nil, TERMINAL_ERROR_PREFIX .. build_err
    end
    if not url or not body_tbl then
        return nil, "provider configuration error (check credentials/model/deployment)"
    end
    if config.ai_headers and type(config.ai_headers) == "table" then
        for k, v in pairs(config.ai_headers) do headers[k] = v end
    end
    -- Ensure message tool_calls are dense arrays (json.decode may produce
    -- tables with json.null sentinels that the encoder rejects as sparse).
    -- Also require function.arguments as a string — some gateways reject missing/
    -- null arguments with 400 InvalidParameter (e.g. Algo.InvalidParameter).
    -- Strip internal metadata fields (id, created_at, thread_id, duration_ms,
    -- usage, model, reasoning) that leak from persist_message / chat_history into
    -- the messages array — strict providers reject them as extra_forbidden.
    if body_tbl.messages then
        body_tbl.messages = M.sanitize_request_messages(body_tbl.messages)
    end
    local ok_enc, encoded_body = pcall(json.encode, body_tbl)
    if not ok_enc then
        print("[ai-stream] encode failed: " .. tostring(encoded_body))
        return nil, "request encode error: " .. tostring(encoded_body)
    end
    encoded_body = sanitize_utf8(encoded_body)

    local base_timeout = tonumber(config.ai_timeout) or 300
    local ai_timeout = base_timeout + attempt * 60
    local state = adapter.new_state(config)
    local has_content = false
    local stream_t0 = utils.gettime()
    local ttft_s = nil
    local tool_call_count = 0
    local function count_tool_calls()
        local total = 0
        if type(state.tool_calls) == "table" then
            total = total + #state.tool_calls
        end
        if type(state.tool_calls_map) == "table" then
            for _ in pairs(state.tool_calls_map) do total = total + 1 end
        end
        return total
    end
    local function mark_ttft()
        if not ttft_s then
            ttft_s = math.max(0, utils.gettime() - stream_t0)
        end
    end
    local function attach_ttft(usage)
        if type(usage) == "table" and ttft_s and ttft_s > 0 and usage.ttft_s == nil then
            usage.ttft_s = ttft_s
        end
        return usage
    end
    local function stream_incomplete_error()
        if adapter.retryable_stream_error and adapter.retryable_stream_error(state) then return nil end
        if state.stream_terminal ~= nil and state.stream_started then
            if state.stream_terminal then return nil end
            return STREAM_INCOMPLETE_PREFIX .. "response stream ended before finish_reason"
        end
        if not state.requires_completed or state.completed then return nil end
        local _, parse_err = adapter.build_response(state)
        if type(parse_err) == "string"
            and parse_err:sub(1, #STREAM_INCOMPLETE_PREFIX) == STREAM_INCOMPLETE_PREFIX then
            return parse_err
        end
        return STREAM_INCOMPLETE_PREFIX .. "response stream ended before response.completed"
    end

    local raw_response_for_log = nil
    local trace_id = llm_trace.start({
        user_id = config.user_id or config._user_id,
        context = config._context or "",
        provider = config.ai_provider_type,
        model = body_tbl.model or config.ai_model,
        url = url,
        headers = headers,
        body = encoded_body,
    })
    local trace_seq = 0
    local trace_response = {}
    local trace_headers = nil
    local trace_status = 0
    local function maybe_capture_raw_for_log(chunk)
        if type(chunk) ~= "string" or chunk == "" then return end
        for payload in chunk:gmatch("data:%s*([^\r\n]+)") do
            if payload ~= "[DONE]" then
                local ok_dec, decoded = pcall(json.decode, payload)
                if ok_dec and type(decoded) == "table" then
                    if #find_cache_fields(decoded) > 0 or raw_response_for_log == nil then
                        raw_response_for_log = decoded
                    end
                end
            end
        end
    end
    local function log_access(status, msg, usage)
        local actual_model = msg and msg.model or state.model or body_tbl.model or config.ai_model
        llm_trace.finish(trace_id, {
            status = trace_status,
            headers = trace_headers,
            body = table.concat(trace_response),
            error = state.error or ((type(status) == "string" and status:find("error", 1, true)) and status or ""),
            chunk_count = trace_seq,
        })
        log_ai_access(url, body_tbl.model or config.ai_model, actual_model, status, raw_response_for_log, usage or state.usage,
            config.ai_provider_name,
            config.ai_provider_type == "github-copilot" and credential_fingerprint(config.ai_copilot_token) or nil)
    end


    local raw_chunks = {}
    local stream_chunk_count = 0
    local stream_bytes = 0
    local thinking_event_count = 0
    local content_event_count = 0
    local first_chunk_s = nil
    local last_chunk_s = nil
    local r = http.post({
        url = url,
        headers = headers,
        body = encoded_body,
        timeout = ai_timeout,
        conntimeout = ai_timeout + 30,
        ssl_verifypeer = SSL_SKIP_VERIFY,
        onprogress = function(dltotal, dlnow, ultotal, ulnow)
            if is_stopped and is_stopped() then return 1 end
            return 0
        end,
        onheader = function(response)
            if response and response.headers then
                trace_status = tonumber(response.responseCode) or tonumber(response.status) or 0
                trace_headers = response.headers
            elseif type(response) == "table" then
                trace_headers = response
            end
        end,
        onreceive = function(chunk)
            if is_stopped and is_stopped() then return 0 end
            stream_chunk_count = stream_chunk_count + 1
            stream_bytes = stream_bytes + #chunk
            trace_seq = trace_seq + 1
            trace_response[#trace_response + 1] = chunk
            llm_trace.chunk(trace_id, trace_seq, "response", chunk)
            local now_s = utils.gettime()
            first_chunk_s = first_chunk_s or now_s
            last_chunk_s = now_s
            table.insert(raw_chunks, chunk)
            maybe_capture_raw_for_log(chunk)
            local events = adapter.process_chunk(chunk, state)
            for _, evt in ipairs(events) do
                if evt.type == "content" then
                    content_event_count = content_event_count + 1
                    has_content = true
                    if type(evt.text) == "string" and evt.text ~= "" then mark_ttft() end
                    send_event({type = "chunk", content = evt.text})
                elseif evt.type == "thinking" then
                    thinking_event_count = thinking_event_count + 1
                    if type(evt.text) == "string" and evt.text ~= "" then mark_ttft() end
                    send_event({type = "thinking_content", content = evt.text})
                end
            end
            local current_tool_calls = count_tool_calls()
            if current_tool_calls > tool_call_count then
                tool_call_count = current_tool_calls
                mark_ttft()
            end
        end,
    })

    local rc = r and r.responseCode
    if rc then trace_status = tonumber(rc) or trace_status end
    if r and not r.error and type(state.buffer) == "string" and state.buffer ~= "" then
        adapter.process_chunk("\n\n", state)
    end
    -- Replay only when metadata is still missing; use a separate state so
    -- content/tool events never emit twice.
    if r and not r.error and #raw_chunks > 0 and (not state.model or not state.usage) then
        local replay_state = adapter.new_state(config)
        adapter.process_chunk(table.concat(raw_chunks), replay_state)
        if not state.model then state.model = replay_state.model end
        if not state.usage then state.usage = replay_state.usage end
        if not state.finish_reason then state.finish_reason = replay_state.finish_reason end
        if state.stream_terminal == false then state.stream_terminal = replay_state.stream_terminal end
        if state.stream_started == false then state.stream_started = replay_state.stream_started end
        if not state.error then
            state.error = replay_state.error
            state.error_code = replay_state.error_code
            state.error_type = replay_state.error_type
        end
    end
    -- Emit safe stream diagnostics for provider/transport diagnosis without payloads.
    if r then
        print("[ai-stream-summary] status=" .. tostring(rc)
            .. " chunks=" .. tostring(stream_chunk_count)
            .. " bytes=" .. tostring(stream_bytes)
            .. " thinking=" .. tostring(thinking_event_count)
            .. " content=" .. tostring(content_event_count)
            .. " first_chunk_ms=" .. tostring(first_chunk_s and math.floor(first_chunk_s * 1000) or "nil")
            .. " last_chunk_ms=" .. tostring(last_chunk_s and math.floor(last_chunk_s * 1000) or "nil"))
        if adapter.stream_diagnostics then
            print("[ai-stream-diagnostics] " .. json.encode(adapter.stream_diagnostics(state)))
        end
    end
    -- Tool-call responses can legitimately contain no ordinary text content.
    -- Keep normal logs limited to status/model/size metadata; full payloads
    -- remain available in the persisted LLM Trace record.
    if r and #raw_chunks > 0 and not has_content then
        local raw_response = table.concat(raw_chunks)
        print("[ai-raw-response] no-content status=" .. tostring(rc)
            .. " model=" .. tostring(body_tbl.model or config.ai_model)
            .. " bytes=" .. tostring(#raw_response)
            .. " payload=omitted")
    end
    local function try_gemini_malformed_fallback()
        local _, current_parse_err = adapter.build_response(state)
        if config.ai_provider_type == "gemini"
            and not gemini_thinking_fallback
            and attempt == 0
            and (state.finish_reason == "MALFORMED_RESPONSE"
                or current_parse_err == "Gemini upstream returned MALFORMED_RESPONSE")
            and body_tbl.generationConfig
            and body_tbl.generationConfig.thinkingConfig then
            log_access("malformed-response-fallback", nil, state.usage)
            print("[ai] Gemini MALFORMED_RESPONSE; retrying once without thinkingConfig")
            local fallback_msg, fallback_err, fallback_finish, fallback_usage = call_once(config, messages, tools,
                send_event, is_stopped, attempt, copilot_refreshed, true)
            return fallback_msg, fallback_err, fallback_finish, fallback_usage, true
        end
        return nil
    end
    local fallback_msg, fallback_err, fallback_finish, fallback_usage, used_fallback = try_gemini_malformed_fallback()
    if used_fallback then
        return fallback_msg, fallback_err, fallback_finish, fallback_usage, true
    end
    if r and r.error then
        if is_stopped and is_stopped() then
            local msg, parse_err, finish, usage = adapter.build_response(state)
            usage = attach_ttft(usage)
            if parse_err and type(parse_err) == "string"
                and parse_err:sub(1, #STREAM_INCOMPLETE_PREFIX) == STREAM_INCOMPLETE_PREFIX then
                return nil, "stopped"
            end
            if has_content then
                log_access("stopped-partial", msg, usage)
                return msg, parse_err, finish, usage
            end
            log_access("stopped", nil, nil)
            return nil, "stopped"
        end
        local transport_error = type(r.error) == "string" and r.error ~= "" and r.error or nil
        local throttle_error = adapter.retryable_stream_error and adapter.retryable_stream_error(state)
        if throttle_error then
            log_access("stream-throttle-error", nil, nil)
            return nil, throttle_error
        end
        if has_content then
            local incomplete_err = stream_incomplete_error()
            if incomplete_err then
                log_access("partial-stream-incomplete", nil, nil)
                local partial_msg, partial_err, partial_finish, partial_usage = adapter.build_response(state)
                local returned_err = partial_err or incomplete_err
                if transport_error then returned_err = returned_err .. " [transport_error] " .. transport_error end
                return partial_msg, returned_err, partial_finish, attach_ttft(partial_usage)
            end
            print("[agent] connection lost after partial content: " .. r.error .. ", returning partial response")
            local msg, parse_err, finish, usage = adapter.build_response(state)
            usage = attach_ttft(usage)
            log_access("partial-error", msg, usage)
            if transport_error then
                return msg, parse_err or ("AI request failed: " .. transport_error), finish, usage
            end
            return msg, parse_err, finish, usage
        end
        if stream_chunk_count > 0 then
            local incomplete_err = stream_incomplete_error()
            if incomplete_err then
                log_access("stream-incomplete:" .. tostring(r.error), nil, nil)
                local partial_msg, partial_err, partial_finish, partial_usage = adapter.build_response(state)
                local returned_err = partial_err or incomplete_err
                if transport_error then returned_err = returned_err .. " [transport_error] " .. transport_error end
                return partial_msg, returned_err, partial_finish, attach_ttft(partial_usage)
            end
        end
        log_access("error:" .. tostring(r.error), nil, nil)
        return nil, "AI request failed: " .. r.error
    elseif not r then
        -- No HTTP response means the connection never produced a stream. Do not
        -- classify this as a provider-protocol truncation: the caller should retry.
        log_access("no-response", nil, nil)
        return nil, "AI request failed: no response"
    elseif rc and rc ~= 200 then
        local err_body = r.body or (#raw_chunks > 0 and table.concat(raw_chunks)) or state.buffer or ""
        local ok_raw, raw_decoded = pcall(json.decode, err_body)
        if ok_raw and type(raw_decoded) == "table" then raw_response_for_log = raw_decoded end
        local friendly_msg
        local error_code
        local eok, edata = pcall(json.decode, err_body)
        if eok and type(edata) == "table" and type(edata.error) == "table" then
            friendly_msg = edata.error.message
            error_code = edata.error.code or edata.error.type
        elseif eok and type(edata) == "table" and type(edata.message) == "string" then
            friendly_msg = edata.message
            error_code = edata.code or edata.type
        end
        local reason = friendly_msg or (err_body ~= "" and ("HTTP " .. rc .. ": " .. err_body) or ("HTTP " .. rc))
        local lower_reason = tostring(reason):lower()
        local is_context_error = error_code == "context_length_exceeded"
            or lower_reason:find("maximum context", 1, true) ~= nil
            or lower_reason:find("requested output tokens", 1, true) ~= nil
            or lower_reason:find("input tokens", 1, true) ~= nil
            or lower_reason:find("context length", 1, true) ~= nil
        if is_context_error then
            print("[ai] context limit error; do not retry: " .. tostring(reason))
            log_access("context-limit", nil, nil)
            return nil, TERMINAL_ERROR_PREFIX .. reason
        end
        if rc == 401 and config.provider and config.provider.type == "github-copilot" then
            log_access("http-401", nil, nil)
            local refresh_user_id = config.user_id or config._user_id
            if not copilot_refreshed and _G._copilot_refresh_hook and refresh_user_id then
                local refresh_err = _G._copilot_refresh_hook(refresh_user_id, config.provider, true)
                if refresh_err then
                    return nil, TERMINAL_ERROR_PREFIX .. refresh_err
                end
                print("[github-copilot] token rejected; forced refresh and retrying once")
                return call_once(config, messages, tools, send_event, is_stopped, attempt, true, gemini_thinking_fallback)
            end
            return nil, TERMINAL_ERROR_PREFIX .. reason
        end
        local is_retryable = rc == 429 or rc >= 500
        if is_retryable and not has_content then
            -- Always log full error body for retryable errors to aid debugging
            local detail = err_body ~= "" and err_body or "(empty body)"
            print("[ai] HTTP " .. tostring(rc) .. " body: " .. detail)
            log_access("http-" .. tostring(rc), nil, nil)
            return nil, reason  -- caller will retry
        end
        print("[agent] " .. reason)
        -- Keep the full request body for HTTP 400 diagnostics.
        if rc == 400 then
            print("[agent-debug] 400 request body: " .. encoded_body)
        end
        log_access("http-" .. tostring(rc), nil, nil)
        return nil, reason
    else
        -- Success HTTP status still requires a complete Responses stream.
        local incomplete_err = stream_incomplete_error()
        if incomplete_err then
            log_access("stream-incomplete", nil, nil)
            local partial_msg, partial_err, partial_finish, partial_usage = adapter.build_response(state)
            return partial_msg, partial_err or incomplete_err, partial_finish, partial_usage
        end
        local no_stream_content = #(state.content_parts or {}) == 0 and #(state.tool_calls or {}) == 0 and not next(state.tool_calls_map or {})
        -- OpenAI Chat Completions must have a non-null finish_reason before a
        -- 200 stream is considered complete. Other adapters retain their
        -- provider-specific legacy terminal detection.
        local stream_terminal
        if state.stream_terminal ~= nil then
            stream_terminal = state.stream_terminal
        else
            stream_terminal = state.finish_reason ~= nil or state.model ~= nil
                or state.refusal_details ~= nil or state.error ~= nil
        end
        if no_stream_content and not stream_terminal then
            local full_body = r.body or (#raw_chunks > 0 and table.concat(raw_chunks)) or ""
            if full_body ~= "" then
                local ok_raw, raw_decoded = pcall(json.decode, full_body)
                if ok_raw and type(raw_decoded) == "table" then raw_response_for_log = raw_decoded end
                adapter.process_chunk(full_body, state)
                no_stream_content = #(state.content_parts or {}) == 0 and #(state.tool_calls or {}) == 0 and not next(state.tool_calls_map or {})
                if state.stream_terminal ~= nil then
                    stream_terminal = state.stream_terminal
                else
                    stream_terminal = state.finish_reason ~= nil or state.model ~= nil
                        or state.refusal_details ~= nil or state.error ~= nil
                end
                if no_stream_content and not stream_terminal then
                    local result_msg, usage, parse_err = adapter.parse_response(full_body)
                    if result_msg then
                        log_access("200", result_msg, usage)
                        return result_msg, nil, result_msg.finish_reason or "stop", usage
                    end
                    -- Parse standard errors and proxy envelopes such as
                    -- {errorMessage="{\"error\":{...}}", statusCode=400}.
                    local bok, bdata = pcall(json.decode, full_body)
                    local err_msg, err_code
                    if bok and type(bdata) == "table" then
                        err_msg, err_code = extract_200_error(bdata)
                    end
                    if err_msg then
                        raw_response_for_log = bdata
                        print("[ai] HTTP 200 error: " .. tostring(err_msg)
                            .. " body: " .. sanitize_utf8(full_body))
                        log_access("200-error", nil, usage)
                        if err_code == "context_length_exceeded" then
                            return nil, TERMINAL_ERROR_PREFIX .. err_msg
                        end
                        return nil, err_msg
                    end
                    -- Surface the upstream payload itself: adapter errors such as
                    -- "invalid AI response" hide the only useful diagnostic details.
                    if parse_err then
                        local body_error = sanitize_utf8(full_body)
                        print("[ai] HTTP 200 parse error: " .. tostring(parse_err)
                            .. " body: " .. body_error)
                        log_access("200-parse-error", nil, usage)
                        return nil, body_error
                    end
                end
            end
        end
        local msg, parse_err, finish, usage = adapter.build_response(state)
        usage = attach_ttft(usage)
        local incomplete_err = stream_incomplete_error()
        if incomplete_err then
            log_access("stream-incomplete", nil, nil)
            return msg, parse_err or incomplete_err, finish, usage
        end
        log_access(parse_err and "200-error" or "200", msg, usage)
        return msg, parse_err, finish, usage
    end
end

--- Unified entry point with retry. Works for all provider types.
function M.call(config, messages, tools, send_event, is_stopped)
    send_event = send_event or noop_event
    local adapter = providers_mod.get(config.ai_provider_type)
    local max_retries = tonumber(config.ai_retries) or 10
    local has_adapter_call = adapter.call ~= nil

    local last_err
    local gemini_thinking_fallback = false
    for attempt = 0, max_retries do
        if is_stopped and is_stopped() then return nil, "stopped" end

        local msg, err, finish, usage, used_gemini_fallback
        if has_adapter_call then
            -- provider_group 等: adapter.call 做一轮 failover, call_once 作为单次调用传入
            msg, err, finish, usage, used_gemini_fallback = adapter.call(config, messages, tools, send_event, is_stopped,
                call_once, attempt, gemini_thinking_fallback)
        else
            -- 普通 provider: 单次 HTTP 请求
            msg, err, finish, usage, used_gemini_fallback = call_once(config, messages, tools, send_event, is_stopped,
                attempt, false, gemini_thinking_fallback)
        end
        if used_gemini_fallback then gemini_thinking_fallback = true end

        if type(err) == "string"
            and err:sub(1, #STREAM_INCOMPLETE_PREFIX) == STREAM_INCOMPLETE_PREFIX then
            -- A partial Responses stream must not be retried: the provider may have
            -- already charged the request, and replaying it would duplicate cost.
            return msg, err, finish, usage
        end
        if msg then return msg, err, finish, usage end
        if err == "stopped" then return nil, "stopped" end
        if type(err) == "string" and err:sub(1, #TERMINAL_ERROR_PREFIX) == TERMINAL_ERROR_PREFIX then
            return nil, err:sub(#TERMINAL_ERROR_PREFIX + 1)
        end
        last_err = err

        -- Failure → retry. A positive configured delay overrides the quadratic backoff.
        if attempt < max_retries then
            local fixed_delay_ms = tonumber(config.ai_retry_delay_ms)
            if fixed_delay_ms and fixed_delay_ms > 0 then
                fixed_delay_ms = math.max(100, math.floor(fixed_delay_ms))
            else
                fixed_delay_ms = nil
            end
            local delay_ms = fixed_delay_ms or (math.min((attempt + 1) * (attempt + 1), 60) * 1000)
            local retry_at_ms = os.time() * 1000 + delay_ms
            print("[ai] " .. (config._context or "") .. " " .. (err or "failed") .. ", retry " .. (attempt + 1) .. "/" .. max_retries .. " in " .. delay_ms .. "ms")
            send_event({type = "retrying", attempt = attempt + 1, max_retries = max_retries,
                retry_at = math.floor(retry_at_ms / 1000), retry_at_ms = retry_at_ms, reason = err})
            local remaining = delay_ms
            while remaining > 0 do
                if is_stopped and is_stopped() then return nil, "stopped" end
                local slice = math.min(remaining, 100)
                fan.sleep(slice / 1000)
                remaining = remaining - slice
            end
        end
    end
    return nil, (last_err or "AI request failed") .. " (after " .. max_retries .. " retries)"
end

M.call_impl = call_once
M.sanitize_utf8 = sanitize_utf8

--- Passthrough mode: forward a raw request body to an upstream provider
--- and pipe chunks directly without adapter processing.
--- opts.path: URL path to append (default "/v1/messages")
--- Returns: true on success, or nil + error_string + status_code on failure.
function M.call_passthrough(config, raw_body, on_raw_chunk, is_stopped, opts)
    opts = opts or {}
    if config.provider then
        -- Refresh GitHub Copilot token if near expiry (same as call_once),
        -- BEFORE apply so config.ai_copilot_token is fresh.
        if config.provider.type == "github-copilot" and _G._copilot_refresh_hook and config.user_id then
            local refresh_err = _G._copilot_refresh_hook(config.user_id, config.provider)
            if refresh_err then return nil, refresh_err end
        end
        local _, apply_err = providers_mod.apply_to_config(config.provider, config, config.ai_model)
        if apply_err then return nil, apply_err end
    end

    local base = (config.ai_base_url or ""):gsub("/+$", "")
    local ptype = config.ai_provider_type or "openai"
    local headers
    local path
    if ptype == "github-copilot" then
        -- Copilot auth is injected by the adapter normally; replicate it here
        -- since passthrough bypasses build_request. Token refreshed in the
        -- provider block above (before apply), so ai_copilot_token is fresh.
        local token = config.ai_copilot_token
        if not token or token == "" then
            return nil, "Copilot token missing — re-authorize in Settings"
        end
        local mode = config.ai_copilot_api_mode or "responses"
        path = opts.path or providers_mod.get("github-copilot").path_for(mode)
        if base == "" then base = "https://api.githubcopilot.com" end
        headers = {
            ["Content-Type"] = "application/json; charset=utf-8",
            ["Authorization"] = "Bearer " .. token,
            ["Accept"] = "*/*",
            ["User-Agent"] = "GitHubCopilotChat/0.31.0",
            ["Copilot-Integration-Id"] = "vscode-chat",
            ["Editor-Version"] = "vscode/1.104.0",
            ["Editor-Plugin-Version"] = "copilot-chat/0.31.0",
            ["X-GitHub-Api-Version"] = "2025-05-01",
            ["OpenAI-Intent"] = "conversation-agent",
            ["Openai-Organization"] = "github-copilot",
            ["X-Request-Id"] = tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999)),
        }
        if mode == "messages" then headers["anthropic-version"] = "2023-06-01" end
    elseif ptype == "anthropic" then
        path = opts.path or "/v1/messages"
        headers = {
            ["content-type"] = "application/json; charset=utf-8",
            ["x-api-key"] = config.ai_api_key,
            ["anthropic-version"] = "2023-06-01",
        }
    else
        path = opts.path or "/v1/messages"
        headers = {
            ["content-type"] = "application/json; charset=utf-8",
            ["authorization"] = "Bearer " .. (config.ai_api_key or ""),
        }
    end
    local url = base .. path
    if config.ai_headers and type(config.ai_headers) == "table" then
        for k, v in pairs(config.ai_headers) do headers[k] = v end
    end

    local ai_timeout = tonumber(config.ai_timeout) or 300
    local raw_chunks = {}
    local trace_id = llm_trace.start({
        user_id = config.user_id or config._user_id,
        context = config._context or "passthrough",
        provider = ptype,
        model = config.ai_model,
        url = url,
        headers = headers,
        body = raw_body,
    })
    local trace_seq = 0
    local trace_headers = nil
    local trace_status = 0
    local function finish_trace(status, err, body)
        llm_trace.finish(trace_id, {
            status = trace_status,
            headers = trace_headers,
            body = body or table.concat(raw_chunks),
            error = err or "",
            chunk_count = trace_seq,
        })
    end

    local r = http.post({
        url = url,
        headers = headers,
        body = raw_body,
        timeout = ai_timeout,
        conntimeout = ai_timeout + 30,
        ssl_verifypeer = SSL_SKIP_VERIFY,
        onprogress = function()
            if is_stopped and is_stopped() then return 1 end
            return 0
        end,
        onheader = function(response)
            if response and response.headers then
                trace_status = tonumber(response.responseCode) or tonumber(response.status) or 0
                trace_headers = response.headers
            elseif type(response) == "table" then
                trace_headers = response
            end
        end,
        onreceive = function(chunk)
            if is_stopped and is_stopped() then return 0 end
            table.insert(raw_chunks, chunk)
            trace_seq = trace_seq + 1
            llm_trace.chunk(trace_id, trace_seq, "response", chunk)
            if on_raw_chunk then on_raw_chunk(chunk) end
        end,
    })

    local rc = r and r.responseCode
    if rc then trace_status = tonumber(rc) or trace_status end
    if r and r.error then
        if is_stopped and is_stopped() then finish_trace(0, "stopped"); return nil, "stopped" end
        finish_trace(rc or 0, r.error)
        return nil, "AI request failed: " .. r.error
    elseif not r then
        finish_trace(0, "no response")
        return nil, "AI request failed: no response"
    elseif rc and rc ~= 200 then
        local err_body = r.body or (#raw_chunks > 0 and table.concat(raw_chunks)) or ""
        local friendly_msg
        local eok, edata = pcall(json.decode, err_body)
        if eok and type(edata) == "table" and type(edata.error) == "table" then
            friendly_msg = edata.error.message
        end
        local reason = friendly_msg or ("HTTP " .. rc .. ": " .. err_body)
        finish_trace(rc, reason, err_body)
        return nil, reason, rc
    end

    finish_trace(rc or 200)
    return true
end

return M
