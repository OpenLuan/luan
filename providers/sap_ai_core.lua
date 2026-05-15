local json = require "fan.json"
local error_utils = require "providers.error_utils"
local http = require "http_compat"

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

local token_cache = require("cache_manager").new("sap.tokens", {
    label = "SAP access tokens", default = 128, measure_bytes = true,
    description = "Temporary access tokens; credentials are preserved. Clearing may authenticate again.",
})
local SSL_SKIP_VERIFY = os.getenv("SSL_SKIP_VERIFY") == "1" and 0 or nil

local STOP_REASON_MAP = {
    end_turn = "stop",
    tool_use = "tool_calls",
    max_tokens = "length",
    stop_sequence = "stop",
    refusal = "content_filter",
}

local function get_access_token(config)
    local cache_key = require("md5").new():update(table.concat({config.ai_auth_url or "", config.ai_client_id or "", config.ai_client_secret or ""}, "\0")):digest(false)
    local cached = token_cache:get(cache_key)
    if cached and cached.expires_at > os.time() + 60 then
        return cached.token
    end

    local auth_url = config.ai_auth_url:gsub("/+$", "") .. "/oauth/token"
    local body = "grant_type=client_credentials"
        .. "&client_id=" .. (config.ai_client_id or "")
        .. "&client_secret=" .. (config.ai_client_secret or "")

    local r = http.post({
        url = auth_url,
        headers = {["Content-Type"] = "application/x-www-form-urlencoded"},
        body = body,
        timeout = 15,
        ssl_verifypeer = SSL_SKIP_VERIFY,
    })

    if r.error or r.responseCode ~= 200 then
        print("[sap_ai_core] token request failed: " .. (r.error or tostring(r.responseCode)))
        return nil
    end

    local ok, data = pcall(json.decode, r.body)
    if not ok or type(data) ~= "table" or type(data.access_token) ~= "string" or data.access_token == "" then
        print("[sap_ai_core] invalid token response")
        return nil
    end
    local lifetime = tonumber(data.expires_in) or 3600
    if lifetime ~= lifetime or lifetime == math.huge or lifetime == -math.huge then lifetime = 3600 end
    token_cache:set(cache_key, {
        token = data.access_token,
        expires_at = os.time() + lifetime,
    }, #data.access_token, math.max(0, lifetime - 60))
    return data.access_token
end

local function resolve_deployment_id(config)
    local deployments = config.ai_deployments
    if deployments and deployments[config.ai_model] then
        return deployments[config.ai_model]
    end
    return nil
end

local function copy_value(value)
    if type(value) ~= "table" then return value end
    local ok, encoded = pcall(json.encode, value)
    if ok then
        local decoded_ok, decoded = pcall(json.decode, encoded)
        if decoded_ok then return decoded end
    end
    local out = {}
    for k, v in pairs(value) do out[k] = copy_value(v) end
    return out
end

local function orchestration_template(messages)
    local template = json.array()
    for _, message in ipairs(messages or {}) do
        if type(message) == "table" then
            local role = message.role
            local content = message.content
            if type(content) == "table" then
                local text_parts = {}
                for _, part in ipairs(content) do
                    if type(part) == "table" and type(part.text) == "string" then
                        table.insert(text_parts, part.text)
                    end
                end
                content = table.concat(text_parts, "\\n")
            end
            if role == "tool" then
                if type(content) ~= "string" then content = tostring(content or "") end
                local tool_message = {role = "tool", content = content}
                if message.tool_call_id then tool_message.tool_call_id = message.tool_call_id end
                table.insert(template, tool_message)
            elseif role == "assistant" then
                local assistant_message = json.object()
                assistant_message.role = "assistant"
                if type(content) == "string" and content ~= "" then
                    assistant_message.content = content
                end
                if type(message.tool_calls) == "table" and #message.tool_calls > 0 then
                    assistant_message.tool_calls = copy_value(message.tool_calls)
                end
                if assistant_message.content ~= nil or assistant_message.tool_calls ~= nil then
                    table.insert(template, assistant_message)
                end
            elseif role == "system" or role == "user" then
                if type(content) == "string" and content ~= "" then
                    table.insert(template, {role = role, content = content})
                end
            end
        end
    end
    return template
end

function M.fetch_deployments(config)
    local token = get_access_token(config)
    if not token then
        return nil, "failed to get access token"
    end

    local base = config.ai_base_url:gsub("/+$", "")
    local resource_group = config.ai_resource_group or "default"
    local url = base .. "/v2/lm/deployments"

    local r = http.get({
        url = url,
        headers = {
            ["Authorization"] = "Bearer " .. token,
            ["AI-Resource-Group"] = resource_group,
            ["Accept"] = "application/json",
        },
        timeout = 30,
        ssl_verifypeer = SSL_SKIP_VERIFY,
    })

    if r.error then
        return nil, "request failed: " .. r.error
    end
    if r.responseCode ~= 200 then
        return nil, "HTTP " .. tostring(r.responseCode)
    end

    local ok, data = pcall(json.decode, r.body)
    if not ok or type(data) ~= "table" then
        return nil, "invalid response"
    end

    local deployments = {}
    local orchestration_deployments = json.array()
    local resources = data.resources or data
    if type(resources) ~= "table" then
        return nil, "unexpected response format"
    end

    for _, dep in ipairs(resources) do
        if dep.status == "RUNNING" and dep.details and dep.details.resources then
            local bd = dep.details.resources.backendDetails or dep.details.resources.backend_details
            if bd and bd.model and bd.model.name then
                deployments[bd.model.name] = dep.id
            end
        end
        if dep.status == "RUNNING" and dep.scenarioId == "orchestration" and dep.deploymentUrl then
            orchestration_deployments[#orchestration_deployments + 1] = {
                id = dep.id,
                configuration_name = dep.configurationName,
                deployment_url = dep.deploymentUrl,
                scenario_id = dep.scenarioId,
            }
        end
    end

    return deployments, nil, orchestration_deployments
end

local function is_claude_model(model)
    if type(model) ~= "string" then return false end
    local normalized = model:lower()
    return normalized:match("^anthropic%-%-") ~= nil or normalized:match("^claude%-") ~= nil
end

local function apply_reasoning_effort(body, options, model)
    if is_claude_model(model) or type(body) ~= "table" or type(options) ~= "table" then return body end
    local effort = options.reasoning_effort
    if type(effort) == "string" and effort ~= "" then
        body.reasoning_effort = effort
    end
    return body
end

local function convert_tools_anthropic(tools)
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

local function convert_messages_anthropic(messages)
    local system_parts = {}
    local converted = {}
    local pending_tool_results = {}

    local mm = require "multimodal"
    for _, msg in ipairs(messages) do
        if msg.role == "system" then
            table.insert(system_parts, msg.content)
        elseif msg.role == "user" then
            if #pending_tool_results > 0 then
                table.insert(converted, {role = "user", content = pending_tool_results})
                pending_tool_results = {}
            end
            local c = msg.content
            if type(c) == "table" then
                c = mm.to_anthropic_content(c)
            end
            if has_non_empty_content(c) then
                table.insert(converted, {role = "user", content = c})
            end
        elseif msg.role == "assistant" then
            if #pending_tool_results > 0 then
                table.insert(converted, {role = "user", content = pending_tool_results})
                pending_tool_results = {}
            end
            local content = {}
            if msg.content and msg.content ~= "" then
                table.insert(content, {type = "text", text = msg.content})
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
            if #content == 1 and content[1].type == "text" then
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
        system = table.concat(system_parts, "\n\n")
    end

    return converted, system
end

-- Tag the last two user messages with cache_control: ephemeral.
-- Anthropic supports up to 4 cache breakpoints; system + last tool already use 2.
-- The remaining 2 go on the trailing user/tool_result messages so each round's
-- prefix (everything up to the previous turn) can be cached and reused.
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

local function convert_messages_chat(messages)
    local mm = require "multimodal"
    if type(messages) ~= "table" then return messages end
    local converted = json.array()
    for _, msg in ipairs(messages) do
        if type(msg) == "table" then
            local copy = json.object()
            for k, v in pairs(msg) do copy[k] = v end
            if copy.role == "user" and type(copy.content) == "table" then
                copy.content = mm.to_openai_chat_content(copy.content)
            end
            table.insert(converted, copy)
        end
    end
    return converted
end

function M.build_request(config, messages, tools, stream, opts)
    opts = opts or {}
    local token = get_access_token(config)
    if not token then
        return nil, nil, nil
    end

    local base = config.ai_base_url:gsub("/+" .. "$", "")
    local resource_group = config.ai_resource_group or "default"
    local headers = {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["Authorization"] = "Bearer " .. token,
        ["AI-Resource-Group"] = resource_group,
    }

    if config.ai_sap_api_mode == "orchestration" then
        local orchestration_base = config.ai_orchestration_url
        if type(orchestration_base) ~= "string" or orchestration_base == "" then
            orchestration_base = base
        else
            orchestration_base = orchestration_base:gsub("/+" .. "$", "")
        end
        local modules = copy_value(config.ai_orchestration_config)
        if type(modules) ~= "table" then modules = json.object() end
        local templating = type(modules.prompt_templating) == "table"
            and modules.prompt_templating or json.object()
        local prompt = type(templating.prompt) == "table" and templating.prompt or json.object()
        prompt.template = orchestration_template(messages)
        local model = type(templating.model) == "table" and templating.model or json.object()
        model.name = config.ai_model
        local params = type(model.params) == "table" and model.params or json.object()
        params.max_completion_tokens = config.ai_max_tokens or params.max_completion_tokens or 128000
        if opts.temperature then params.temperature = opts.temperature end
        if opts.top_p then params.top_p = opts.top_p end
        apply_reasoning_effort(params, config.ai_request_options, config.ai_model)
        if tools and #tools > 0 then params.tools = tools end
        if stream then
            params.stream_options = type(params.stream_options) == "table" and params.stream_options or json.object()
            params.stream_options.include_usage = true
            headers["Accept"] = "text/event-stream"
        end
        model.params = params
        templating.prompt = prompt
        templating.model = model
        modules.prompt_templating = templating
        return orchestration_base .. "/v2/completion", headers, {
            config = {modules = modules, stream = stream and {enabled = true} or nil},
            placeholder_values = copy_value(config.ai_orchestration_placeholders) or json.object(),
        }
    end

    local deployment_id = resolve_deployment_id(config)
    if not deployment_id then
        print("[sap_ai_core] no deployment_id for model: " .. tostring(config.ai_model))
        return nil, nil, nil
    end

    if is_claude_model(config.ai_model) then
        local subpath = stream and "/invoke-with-response-stream" or "/invoke"
        local url = base .. "/v2/inference/deployments/" .. deployment_id .. subpath

        local converted_msgs, system = convert_messages_anthropic(messages)
        mark_user_caches(converted_msgs)
        local body = {
            anthropic_version = "bedrock-2023-05-31",
            max_tokens = config.ai_max_tokens or 128000,
            messages = converted_msgs,
        }
        if system then
            body.system = {{type = "text", text = system, cache_control = {type = "ephemeral"}}}
        end
        if opts.temperature then body.temperature = opts.temperature end
        if opts.top_p then body.top_p = opts.top_p end
        local converted_tools = convert_tools_anthropic(tools)
        if converted_tools then
            converted_tools[#converted_tools].cache_control = {type = "ephemeral"}
            body.tools = converted_tools
        end
        return url, headers, body
    else
        local url = base .. "/v2/inference/deployments/" .. deployment_id
            .. "/chat/completions?api-version=2024-02-01"

        local body = {
            messages = convert_messages_chat(messages),
            max_completion_tokens = config.ai_max_tokens or 128000,
            stream = stream,
        }
        if opts.temperature then body.temperature = opts.temperature end
        if opts.top_p then body.top_p = opts.top_p end
        apply_reasoning_effort(body, config.ai_request_options, config.ai_model)
        if tools and #tools > 0 then
            body.tools = tools
        end
        if stream then
            body.stream_options = {include_usage = true}
        end
        return url, headers, body
    end
end

function M.new_state(config)
    return {
        buffer = "",
        content_parts = {},
        tool_calls = {},
        tool_calls_map = {},
        current_block_type = nil,
        current_tool_id = nil,
        current_tool_name = nil,
        input_json_buffer = "",
        finish_reason = nil,
        refusal_details = nil,
        usage = {input_tokens = 0, output_tokens = 0, total_tokens = nil, reasoning_tokens = 0, cache_creation_input_tokens = 0, cache_read_input_tokens = 0},
        is_orchestration = config and config.ai_sap_api_mode == "orchestration",
        is_claude = is_claude_model(config and config.ai_model) == true
            and not (config and config.ai_sap_api_mode == "orchestration"),
    }
end

local function process_sse_line_claude(line, state, events)
    if line == "" then return end
    if not line:match("^data: ") then return end
    local payload = line:sub(7)

    local ok, data = pcall(json.decode, payload)
    if not ok then return end

    local evt_type = data.type

    if evt_type == "message_start" then
        state.is_claude = true
        if data.message then
            if data.message.model then
                state.model = data.message.model
            end
            if type(data.message.usage) == "table" then
                local u = data.message.usage
                state.usage.input_tokens = u.input_tokens or 0
                state.usage.cache_creation_input_tokens = u.cache_creation_input_tokens or 0
                state.usage.cache_read_input_tokens = u.cache_read_input_tokens or 0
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
            end
        end
    elseif evt_type == "content_block_delta" then
        local delta = data.delta
        if not delta then return end
        if delta.type == "text_delta" and type(delta.text) == "string" and delta.text ~= "" then
            table.insert(state.content_parts, delta.text)
            table.insert(events, {type = "content", text = delta.text})
        elseif delta.type == "input_json_delta" and type(delta.partial_json) == "string" then
            state.input_json_buffer = state.input_json_buffer .. delta.partial_json
        end
    elseif evt_type == "content_block_stop" then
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
            local details = data.delta.stop_details
            if type(details) == "table" then
                state.refusal_details = details
            end
        end
        if type(data.usage) == "table" then
            state.usage.output_tokens = data.usage.output_tokens or state.usage.output_tokens
        end
    elseif evt_type == "error" then
        local text = error_utils.message(data, nil, data.statusCode)
        if text and text ~= "" then
            state.error = text
            table.insert(events, {type = "error", text = text})
        end
    end
end

local function process_sse_line_openai(line, state, events)
    if line == "" then return end
    local payload = line:match("^data:%s?(.*)$")
    if not payload then return end
    if payload == "[DONE]" then return end

    local ok, chunk = pcall(json.decode, payload)
    if not ok then return end

    if type(chunk) ~= "table" then return end
    if error_utils.is_error(chunk) then
        state.error = error_utils.message(chunk, nil, chunk.statusCode)
        return
    end
    if state.is_orchestration then
        -- Only final_result is user-visible; intermediate module results may be unfiltered.
        if type(chunk.final_result) ~= "table" then return end
        chunk = chunk.final_result
        if error_utils.is_error(chunk) then
            state.error = error_utils.message(chunk, nil, chunk.statusCode)
            return
        end
    end
    if chunk.model and not state.model then
        state.model = chunk.model
    end

    if type(chunk.usage) == "table" then
        local prompt_details = chunk.usage.prompt_tokens_details or {}
        local completion_details = chunk.usage.completion_tokens_details or {}
        state.usage = {
            input_tokens = chunk.usage.prompt_tokens or 0,
            output_tokens = chunk.usage.completion_tokens or 0,
            total_tokens = chunk.usage.total_tokens,
            cache_read_input_tokens = prompt_details.cached_tokens or 0,
            cache_creation_input_tokens = prompt_details.cache_write_tokens or 0,
            reasoning_tokens = completion_details.reasoning_tokens or 0,
        }
    end

    if not chunk.choices or #chunk.choices == 0 then return end

    if chunk.choices[1].finish_reason then state.finish_reason = chunk.choices[1].finish_reason end
    local delta = chunk.choices[1].delta
    if type(delta) ~= "table" then return end
    local reasoning = delta.reasoning_content
    if type(reasoning) == "string" and reasoning ~= "" then
        table.insert(events, {type = "thinking", text = reasoning})
    elseif type(reasoning) == "table" then
        for _, block in ipairs(reasoning) do
            if type(block) == "table" and type(block.content) == "string" and block.content ~= "" then
                table.insert(events, {type = "thinking", text = block.content})
            end
        end
    end

    if type(delta.content) == "string" and delta.content ~= "" then
        table.insert(state.content_parts, delta.content)
        table.insert(events, {type = "content", text = delta.content})
    end

    if delta.tool_calls then
        for _, tc_delta in ipairs(delta.tool_calls) do
            local idx = tc_delta.index or 0
            local tc = state.tool_calls_map[idx]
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
            elseif tc_delta["function"]
                   and type(tc_delta["function"].name) == "string"
                   and tc_delta["function"].name ~= ""
                   and tc["function"].name ~= ""
                   and tc_delta["function"].name ~= tc["function"].name then
                tc = fresh_slot()
            end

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
            if state.is_claude == true then
                process_sse_line_claude(line, state, events)
            else
                process_sse_line_openai(line, state, events)
            end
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

    if state.error then
        return full_content ~= "" and msg or nil, "__stream_incomplete__:" .. state.error, nil, nil
    end

    if type(state.tool_calls) == "table" and #state.tool_calls > 0 then
        local tool_calls_list = json.array()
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
    elseif type(state.tool_calls_map) == "table" and next(state.tool_calls_map) then
        local tool_calls_list = json.array()
        local indices = json.array()
        for k in pairs(state.tool_calls_map) do
            table.insert(indices, k)
        end
        table.sort(indices)
        for _, idx in ipairs(indices) do
            table.insert(tool_calls_list, state.tool_calls_map[idx])
        end
        msg.tool_calls = tool_calls_list
    end

    local finish_reason
    if state.is_claude == true then
        finish_reason = STOP_REASON_MAP[state.finish_reason] or state.finish_reason
    else
        finish_reason = state.finish_reason
    end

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

    -- Anthropic-native usage keeps its existing cache semantics. The OpenAI-
    -- compatible SAP path also preserves prompt cache details and provider totals.
    local usage = {
        prompt_tokens = state.usage.input_tokens,
        completion_tokens = state.usage.output_tokens,
    }
    if state.is_claude == true then
        if state.usage.cache_read_input_tokens > 0 then
            usage.cached_tokens = state.usage.cache_read_input_tokens
        end
        if state.usage.cache_creation_input_tokens > 0 then
            usage.cache_creation_tokens = state.usage.cache_creation_input_tokens
        end
    else
        usage.total_tokens = state.usage.total_tokens
            or (state.usage.input_tokens + state.usage.output_tokens)
        if state.usage.cache_read_input_tokens > 0 then
            usage.cached_tokens = state.usage.cache_read_input_tokens
        end
        if state.usage.cache_creation_input_tokens > 0 then
            usage.cache_creation_tokens = state.usage.cache_creation_input_tokens
        end
        if state.usage.reasoning_tokens > 0 then
            usage.reasoning_tokens = state.usage.reasoning_tokens
        end
    end

    return msg, nil, finish_reason, usage
end

function M.parse_response(body)
    local ok, data = pcall(json.decode, body)
    if not ok then
        print("[sap_ai_core] invalid AI response body: " .. tostring(body))
        return nil, nil, "invalid AI response"
    end

    if error_utils.is_error(data) then
        return nil, nil, error_utils.message(data, nil, data.statusCode)
    end

    -- Orchestration v2 wraps the model result in final_result. Keep the
    -- existing Chat Completions and Anthropic parsers reusable underneath.
    if type(data.final_result) == "table" then
        data = data.final_result
    elseif type(data.result) == "table" then
        data = data.result
    end

    if data.type == "message" then
        local msg = {role = "assistant"}
        local content_parts = {}
        local tool_calls_list = {}

        if type(data.content) == "table" then
            for _, block in ipairs(data.content) do
                if block.type == "text" and type(block.text) == "string" then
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
            }
        end
        return msg, usage, nil
    end

    if data.choices and #data.choices > 0 then
        local msg = data.choices[1].message
        if not msg then return nil, nil, "empty message" end
        local usage = data.usage
        if type(usage) == "table" then
            local prompt_details = usage.prompt_tokens_details or {}
            local completion_details = usage.completion_tokens_details or {}
            usage = {
                prompt_tokens = usage.prompt_tokens,
                completion_tokens = usage.completion_tokens,
                total_tokens = usage.total_tokens,
                cached_tokens = prompt_details.cached_tokens,
                cache_creation_tokens = prompt_details.cache_write_tokens,
                reasoning_tokens = completion_details.reasoning_tokens,
            }
        else
            usage = nil
        end
        return msg, usage, nil
    end

    return nil, nil, "unrecognized response format"
end

return M
