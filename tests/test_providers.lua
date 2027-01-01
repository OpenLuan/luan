local fan_http = require "fan.http"
local json = require "fan.json"
local ai_stream = require "ai_streaming"
local openai_provider = require "providers.openai"
local responses_provider = require "providers.openai-responses"
local anthropic_provider = require "providers.anthropic"
local gemini_provider = require "providers.gemini"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end


local function collect(path)
    local events = {}
    local buffer = ""
    local response = fan_http.get({
        url = base_url .. path,
        timeout = 30,
        onreceive = function(chunk)
            buffer = buffer .. (chunk or "")
            while true do
                local newline = buffer:find("\n", 1, true)
                if not newline then break end
                local line = buffer:sub(1, newline - 1):gsub("\r$", "")
                buffer = buffer:sub(newline + 1)
                local payload = line:match("^data:%s*(.+)$")
                if payload and payload ~= "[DONE]" then
                    local ok, event = pcall(json.decode, payload)
                    if ok and type(event) == "table" then table.insert(events, event) end
                end
            end
        end,
    })
    return response, events
end

local function body_json(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function index(events)
    local result = {}
    for _, event in ipairs(events) do result[event.type] = event end
    return result
end

local function stream_text(path, expected, label)
    local response, events = collect(path .. "?mode=text")
    local indexed = index(events)
    check(label .. " request completes", response and not response.error, response and response.error)
    check(label .. " sends connected", indexed.connected ~= nil)
    check(label .. " sends result", indexed.result ~= nil)
    check(label .. " preserves content", indexed.result and indexed.result.message and indexed.result.message.content == expected, indexed.result and indexed.result.message and indexed.result.message.content)
    check(label .. " maps stop reason", indexed.result and indexed.result.finish_reason == "stop", indexed.result and indexed.result.finish_reason)
    check(label .. " sends done", indexed.done ~= nil)
end

local function stream_tool(path, expected_id, label)
    local response, events = collect(path .. "?mode=tool")
    local indexed = index(events)
    local result = indexed.result
    local calls = result and result.message and result.message.tool_calls
    local call = calls and calls[1]
    local function_field = call and call["function"]
    check(label .. " request completes", response and not response.error, response and response.error)
    check(label .. " preserves text", result and result.message and result.message.content == "Let me list files.", result and result.message and result.message.content)
    check(label .. " builds list_files call", function_field and function_field.name == "list_files", function_field and function_field.name)
    check(label .. " builds call arguments", function_field and function_field.arguments == '{"path":"/"}', function_field and function_field.arguments)
    local id_matches = call and type(call.id) == "string" and (call.id == expected_id or (label == "Gemini tool" and call.id:find("^call_gemini_") ~= nil))
    check(label .. " preserves call id", id_matches, call and call.id)
    if label ~= "Gemini tool" then
        check(label .. " maps tool finish reason", result and result.finish_reason == "tool_calls", result and result.finish_reason)
    end
end

local function stream_sap(path, mode, label)
    local response, events = collect(path .. "?mode=" .. mode)
    local indexed = index(events)
    local result = indexed.result
    check(label .. " request completes", response and not response.error, response and response.error)
    check(label .. " sends connected", indexed.connected ~= nil)
    check(label .. " sends result", result ~= nil)
    check(label .. " sends done", indexed.done ~= nil)
    if mode == "text" then
        check(label .. " preserves content", result and result.message and result.message.content == "Hello from SAP AI Core!", result and result.message and result.message.content)
        check(label .. " maps stop reason", result and result.finish_reason == "stop", result and result.finish_reason)
        check(label .. " maps prompt usage", result and result.usage and tonumber(result.usage.prompt_tokens) == 15, result and result.usage)
    else
        local calls = result and result.message and result.message.tool_calls
        local call = calls and calls[1]
        local function_field = call and call["function"]
        local args_ok = function_field and function_field.arguments and function_field.arguments == '{"path":"/home"}'
        check(label .. " preserves text", result and result.message and result.message.content == "Let me check.", result and result.message and result.message.content)
        check(label .. " builds list_files call", function_field and function_field.name == "list_files", function_field and function_field.name)
        check(label .. " builds call arguments", args_ok, function_field and function_field.arguments)
        check(label .. " preserves call id", call and call.id == "toolu_bdrk_sap1", call and call.id)
        check(label .. " maps tool finish reason", result and result.finish_reason == "tool_calls", result and result.finish_reason)
        check(label .. "maps cached usage", result and result.usage and tonumber(result.usage.cached_tokens) == 1024, result and result.usage)
        check(label .. "maps cache creation usage", result and result.usage and tonumber(result.usage.cache_creation_tokens) == 2048, result and result.usage)
    end
end

return function()
print("=== Lua Provider Adapter Integration Tests ===")

-- Exercise the authenticated model-fetch and connection-test handler chains.
local login = fan_http.post({url = base_url .. "/_api/auth/login", timeout = 10,
    headers = {["Content-Type"] = "application/json; charset=utf-8"},
    body = json.encode({username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin",
        password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"})})
local login_data = body_json(login)
check("Gemini handler regression login succeeds", login_data and type(login_data.token) == "string")
if login_data and type(login_data.token) == "string" then
    local payload = {type = "gemini", base_url = base_url .. "/_test/providers/mock_gemini_header",
        api_key = "fixture", gemini_header_name = "Authorization", gemini_header_value = "Bearer qa-gemini-fixture"}
    local function post(path, value)
        return fan_http.post({url = base_url .. "/_api/config/" .. path, timeout = 15,
            headers = {["Content-Type"] = "application/json; charset=utf-8", Cookie = "luan_token=" .. login_data.token},
            body = json.encode(value)})
    end
    local fetched = post("fetch-models", payload)
    local fetched_data = body_json(fetched)
    check("Gemini fetch forwards header and follows native pagination", fetched and fetched.responseCode == 200
        and fetched_data and #fetched_data.models == 2
        and fetched_data.models[1].id == "gemini-fixture-a" and fetched_data.models[2].id == "gemini-fixture-b"
        and fetched_data.models[1].context_length == 8192)
    payload.model, payload.modality = "gemini-fixture-a", "text"
    local tested = post("test-provider", payload)
    local tested_data = body_json(tested)
    check("Gemini connection test forwards authentication header", tested and tested.responseCode == 200
        and tested_data and tested_data.ok == true)
    payload.gemini_header_name = "Host"
    local rejected = post("fetch-models", payload)
    check("Gemini handler rejects protocol header override", rejected and rejected.responseCode == 400)
end

local chat_config = {
    ai_base_url = "https://chat.invalid/v1",
    ai_api_key = "test",
    ai_model = "gpt-6-luna",
    ai_request_options = {reasoning_effort = "none", max_tokens_key = "bad", stream = false},
}
local _, _, chat_body = openai_provider.build_request(chat_config, {
    {role = "user", content = "continue"},
}, nil, true)
check("Chat Completions forwards reasoning_effort option",
    chat_body and chat_body.reasoning_effort == "none")
check("Chat Completions keeps core fields over options",
    chat_body and chat_body.model == "gpt-6-luna"
        and chat_body.stream == true
        and chat_body.max_tokens_key == nil)

local sap_provider = require "providers.sap_ai_core"
local test_http = require "http_compat"
local saved_test_http_post = test_http.post
local sap_tests_ok, sap_tests_err = xpcall(function()
    test_http.post = function()
        return {responseCode = 200, body = "{\"access_token\":\"test-token\",\"expires_in\":3600}"}
    end
local sap_chat_config = {
    ai_base_url = "https://sap.invalid",
    ai_auth_url = "https://auth.invalid",
    ai_client_id = "unit-sap-reasoning",
    ai_client_secret = "test-secret",
    ai_model = "gpt-4o",
    ai_deployments = { ["gpt-4o"] = "deployment-chat" },
    ai_request_options = {reasoning_effort = "high"},
}
local _, _, sap_chat_body = sap_provider.build_request(sap_chat_config, {
    {role = "user", content = "continue"},
}, nil, true)
check("SAP AI Core Chat Completions forwards reasoning_effort",
    sap_chat_body and sap_chat_body.reasoning_effort == "high")
local sap_claude_config = {
    ai_base_url = "https://sap.invalid",
    ai_auth_url = "https://auth.invalid",
    ai_client_id = "unit-sap-reasoning",
    ai_client_secret = "test-secret",
    ai_model = "anthropic--claude-sonnet-4",
    ai_deployments = { ["anthropic--claude-sonnet-4"] = "deployment-claude" },
    ai_request_options = {reasoning_effort = "high"},
}
local _, _, sap_claude_body = sap_provider.build_request(sap_claude_config, {
    {role = "user", content = "continue"},
}, nil, true)
check("SAP AI Core Claude request omits OpenAI reasoning_effort",
    sap_claude_body and sap_claude_body.reasoning_effort == nil)
local sap_upper_claude_config = {
    ai_base_url = "https://sap.invalid",
    ai_auth_url = "https://auth.invalid",
    ai_client_id = "unit-sap-reasoning",
    ai_client_secret = "test-secret",
    ai_model = "Claude-Sonnet-4",
    ai_deployments = { ["Claude-Sonnet-4"] = "deployment-claude" },
    ai_request_options = {reasoning_effort = "high"},
}
local _, _, sap_upper_claude_body = sap_provider.build_request(sap_upper_claude_config, {
    {role = "user", content = "continue"},
}, nil, true)
check("SAP AI Core case-insensitive Claude detection omits reasoning_effort",
    sap_upper_claude_body and sap_upper_claude_body.reasoning_effort == nil)
local sap_auto_config = {
    ai_base_url = "https://sap.invalid",
    ai_auth_url = "https://auth.invalid",
    ai_client_id = "unit-sap-reasoning",
    ai_client_secret = "test-secret",
    ai_model = "gpt-4o",
    ai_deployments = { ["gpt-4o"] = "deployment-chat" },
    ai_request_options = {reasoning_effort = ""},
}
local _, _, sap_auto_body = sap_provider.build_request(sap_auto_config, {
    {role = "user", content = "continue"},
}, nil, true)
check("SAP AI Core omits automatic reasoning_effort",
    sap_auto_body and sap_auto_body.reasoning_effort == nil)
local sap_orch_config = {
    ai_base_url = "https://api.invalid/",
    ai_orchestration_url = "https://orch.invalid/",
    ai_auth_url = "https://auth.invalid",
    ai_client_id = "unit-sap-orchestration",
    ai_client_secret = "test-secret",
    ai_resource_group = "default",
    ai_sap_api_mode = "orchestration",
    ai_model = "gpt-4o",
    ai_max_tokens = 300,
    ai_request_options = {reasoning_effort = "max"},
    ai_orchestration_config = {
        filtering = {input = {filters = json.array()}},
    },
}
local sap_orch_url, sap_orch_headers, sap_orch_body = sap_provider.build_request(sap_orch_config, {
    {role = "system", content = "You are concise."},
    {role = "user", content = "hello"},
}, nil, true)
check("SAP AI Core Orchestration v2 uses detected URL without changing base URL",
    sap_orch_url == "https://orch.invalid/v2/completion"
        and sap_orch_config.ai_base_url == "https://api.invalid/"
        and sap_orch_headers["AI-Resource-Group"] == "default"
        and sap_orch_body.config.modules.prompt_templating.model.name == "gpt-4o"
        and sap_orch_body.config.modules.prompt_templating.model.params.max_completion_tokens == 300
        and sap_orch_body.config.modules.prompt_templating.model.params.reasoning_effort == "max"
        and #sap_orch_body.config.modules.prompt_templating.prompt.template == 2
        and sap_orch_body.config.modules.filtering ~= nil)
local orch_msg = sap_provider.parse_response(json.encode({
    final_result = {choices = {{message = {role = "assistant", content = "hello"}}}},
}))
check("SAP AI Core Orchestration v2 unwraps final_result", orch_msg and orch_msg.content == "hello")
local _, _, sap_orch_tool_body = sap_provider.build_request(sap_orch_config, {
    {role = "user", content = "Use the weather tool."},
    {role = "assistant", content = "", tool_calls = json.array({
        {id = "call-weather", type = "function", ["function"] = {
            name = "get_weather", arguments = "{\"city\":\"Berlin\"}",
        }},
    })},
    {role = "tool", tool_call_id = "call-weather", content = "18 C and sunny"},
    {role = "user", content = "Summarize the tool result."},
}, nil, true)
local orch_tool_template = sap_orch_tool_body.config.modules.prompt_templating.prompt.template
check("SAP AI Core Orchestration v2 preserves tool call results",
    #orch_tool_template == 4
        and orch_tool_template[2].tool_calls ~= nil
        and orch_tool_template[3].tool_call_id == "call-weather"
        and orch_tool_template[3].content == "18 C and sunny")
end, debug.traceback)
test_http.post = saved_test_http_post
if not sap_tests_ok then
    check("SAP AI Core reasoning request tests execute", false, sap_tests_err)
end

local responses_config = {
    ai_base_url = "https://responses.invalid/v1",
    ai_api_key = "test",
    ai_model = "deepseek-v4-flash-0731",
    ai_request_options = {reasoning_effort = "minimal", max_tokens_key = "bad", model = "wrong"},
}
local _, _, responses_body = responses_provider.build_request(responses_config, {
    {role = "user", content = "continue"},
    {role = "assistant", reasoning = "prior internal reasoning", content = "answer"},
}, nil, false)
local response_input = responses_body and responses_body.input or {}
local response_reasoning = response_input[2]
check("Responses maps reasoning effort to reasoning.effort",
    responses_body and responses_body.reasoning and responses_body.reasoning.effort == "minimal"
        and responses_body.reasoning_effort == nil)
check("Responses keeps core fields over options",
    responses_body and responses_body.model == "deepseek-v4-flash-0731"
        and responses_body.max_tokens_key == nil)
-- Keep newly generated widget tool IDs short without rewriting historical IDs.
do

    local ui_runtime = require "ui_runtime"
    local original = ui_runtime.collect_widget_states
    ui_runtime.collect_widget_states = function()
        return {ok = true, widgets = {{card_id = "id-length-test"}}}
    end
    local ok, assistant, output = pcall(ui_runtime.build_inject_messages, 1, "demo", function() return string.rep("a", 64) end)
    ui_runtime.collect_widget_states = original
    check("Widget injection builds a 38-character ID", ok and assistant and #assistant.tool_calls[1].id == 38)
    check("Widget injection preserves marker and pairing", ok and assistant and output
        and assistant.tool_calls[1].id:sub(1, 6) == "uiobs_"
        and assistant.tool_calls[1].id == output.tool_call_id)
end

responses_config.ai_request_options.reasoning = {summary = "detailed", effort = "low"}
local _, _, summary_body = responses_provider.build_request(responses_config, {
    {role = "user", content = "summarize"},
}, nil, true)
check("Responses preserves summary alongside dedicated effort",
    summary_body.reasoning.summary == "detailed" and summary_body.reasoning.effort == "minimal")
check("Responses does not mutate nested reasoning options",
    responses_config.ai_request_options.reasoning.effort == "low"
        and summary_body.reasoning ~= responses_config.ai_request_options.reasoning)
responses_config.ai_request_options.reasoning_effort = nil
local _, _, summary_only_body = responses_provider.build_request(responses_config, {
    {role = "user", content = "summarize"},
}, nil, true)
check("Responses supports summary without dedicated effort",
    summary_only_body.reasoning.summary == "detailed" and summary_only_body.reasoning.effort == "low")
responses_config.ai_request_options.reasoning = nil
local _, _, no_summary_body = responses_provider.build_request(responses_config, {
    {role = "user", content = "summarize"},
}, nil, true)
check("Responses omits reasoning when no options are selected", no_summary_body.reasoning == nil)
responses_config.ai_request_options.reasoning_effort = "minimal"
check("DeepSeek Responses preserves reasoning_text",
    response_reasoning and response_reasoning.type == "reasoning"
        and response_reasoning.content and response_reasoning.content[1]
        and response_reasoning.content[1].type == "reasoning_text"
        and response_reasoning.content[1].text == "prior internal reasoning")
local _, _, fallback_body = responses_provider.build_request(responses_config, {
    {role = "user", content = "continue"},
    {role = "assistant", content = "answer"},
}, nil, false)
local fallback_input = fallback_body and fallback_body.input or {}
local fallback_reasoning = fallback_input[2]
check("DeepSeek Responses uses N/A for missing historical reasoning",
    fallback_reasoning and fallback_reasoning.type == "reasoning"
        and fallback_reasoning.content and fallback_reasoning.content[1]
        and fallback_reasoning.content[1].type == "reasoning_text"
        and fallback_reasoning.content[1].text == "N/A")
local long_call_id = string.rep("g", 2654)
local _, _, long_id_body = responses_provider.build_request({
    ai_base_url = "https://responses.invalid/v1", ai_api_key = "test", ai_model = "gpt-test",
}, {
    {role = "assistant", tool_calls = {{id = long_call_id, type = "function",
        ["function"] = {name = "process", arguments = "{\\\"action\\\":\\\"get\\\"}"}}}},
    {role = "tool", tool_call_id = long_call_id, content = "done"},
}, nil, false)
local long_call = long_id_body.input[1]
local long_output = long_id_body.input[2]
check("Responses shortens oversized historical call ids consistently",
    long_call and long_output and #long_call.call_id <= 64
        and long_call.call_id == long_output.call_id)

local gemini_state = gemini_provider.new_state()
gemini_provider.process_chunk("data: " .. json.encode({candidates = {{content = {role = "model", parts = {{
    functionCall = {name = "process", args = {action = "get"}}, thoughtSignature = "sig-test"
}}}, finishReason = "STOP"}}}) .. "\n", gemini_state)
local gemini_signature_msg = gemini_provider.build_response(gemini_state)
check("Gemini preserves thought signature in tool calls",
    gemini_signature_msg and gemini_signature_msg.tool_calls
        and gemini_signature_msg.tool_calls[1].thought_signature == "sig-test")

local function gemini_call_fixture(id)
    return {candidates={{content={parts={{functionCall={id=id,name="list_files",args=json.object()}}}},finishReason="STOP"}}}
end
local usage_fixture=gemini_call_fixture("usage-fixture")
usage_fixture.usageMetadata={promptTokenCount=39647,candidatesTokenCount=1223,totalTokenCount=40944,
    cachedContentTokenCount=35438,thoughtsTokenCount=74,trafficType="ON_DEMAND",
    promptTokensDetails={{modality="TEXT",tokenCount=39647}},
    cacheTokensDetails={{modality="TEXT",tokenCount=35438}},
    candidatesTokensDetails={{modality="TEXT",tokenCount=1223}}}
local _,sync_usage=gemini_provider.parse_response(json.encode(usage_fixture))
check("Gemini sync maps cached and reasoning tokens",sync_usage.cached_tokens==35438 and sync_usage.reasoning_tokens==74)
check("Gemini sync preserves trafficType",sync_usage.traffic_type=="ON_DEMAND")
check("Gemini sync preserves upstream totals",sync_usage.prompt_tokens==39647
    and sync_usage.completion_tokens==1223 and sync_usage.total_tokens==40944)
local usage_state=gemini_provider.new_state()
gemini_provider.process_chunk("data: " .. json.encode(usage_fixture) .. "\n",usage_state)
local _,_,_,stream_usage=gemini_provider.build_response(usage_state)
check("Gemini stream maps cached and reasoning tokens",stream_usage.cached_tokens==35438 and stream_usage.reasoning_tokens==74)
check("Gemini stream preserves trafficType",stream_usage.traffic_type=="ON_DEMAND")
check("Gemini stream preserves upstream totals",stream_usage.prompt_tokens==39647
    and stream_usage.completion_tokens==1223 and stream_usage.total_tokens==40944)
do
    local usage_mod = require("usage")
    local folded = usage_mod.extract(sync_usage)
    check("usage.extract folds Gemini separate reasoning into completion_tokens",
        folded.prompt_tokens == 39647 and folded.completion_tokens == 1297
            and folded.tokens_used == 40944 and folded.reasoning_tokens == 74)
    local refolded = usage_mod.extract({
        prompt_tokens = folded.prompt_tokens,
        completion_tokens = folded.completion_tokens,
        total_tokens = folded.tokens_used,
        cached_tokens = folded.cached_tokens,
        reasoning_tokens = folded.reasoning_tokens,
    })
    check("usage.extract Gemini reasoning folding is idempotent",
        refolded.completion_tokens == 1297 and refolded.tokens_used == 40944)
    local openai_folded = usage_mod.extract({
        prompt_tokens = 100, completion_tokens = 50, total_tokens = 150, reasoning_tokens = 20,
    })
    check("usage.extract does not double-count OpenAI inclusive reasoning_tokens",
        openai_folded.completion_tokens == 50 and openai_folded.tokens_used == 150)

    local pt_fixture = gemini_call_fixture("pt-fixture")
    pt_fixture.usageMetadata = {promptTokenCount = 1000, candidatesTokenCount = 500, totalTokenCount = 1500, trafficType = "PROVISIONED_THROUGHPUT"}
    local _, pt_usage = gemini_provider.parse_response(json.encode(pt_fixture))
    local pt_norm = usage_mod.extract(pt_usage)
    check("Gemini PROVISIONED_THROUGHPUT preserves traffic_type",
        pt_usage.traffic_type == "PROVISIONED_THROUGHPUT"
            and pt_norm.traffic_type == "PROVISIONED_THROUGHPUT")
end
usage_fixture.usageMetadata={promptTokenCount=10,candidatesTokenCount=2,totalTokenCount=12}
local _,missing_usage=gemini_provider.parse_response(json.encode(usage_fixture))
check("Gemini sync defaults absent cache and reasoning to zero",
    missing_usage.cached_tokens==0 and missing_usage.reasoning_tokens==0 and missing_usage.traffic_type==nil)
local missing_state=gemini_provider.new_state()
gemini_provider.process_chunk("data: " .. json.encode(usage_fixture) .. "\n",missing_state)
local _,_,_,missing_stream=gemini_provider.build_response(missing_state)
check("Gemini stream defaults absent cache and reasoning to zero",
    missing_stream.cached_tokens==0 and missing_stream.reasoning_tokens==0 and missing_stream.traffic_type==nil)

-- Gemini thought parts, text/standalone thoughtSignature replay, and cross-provider fallback.
do
    local thought_state = gemini_provider.new_state()
    local thought_ev1 = gemini_provider.process_chunk("data: " .. json.encode({candidates = {{content = {role = "model", parts = {
        {thought = true, text = "step 1"},
        {text = "final answer"},
    }}}}}) .. "\n", thought_state)
    gemini_provider.process_chunk("data: " .. json.encode({candidates = {{content = {role = "model", parts = {
        {thoughtSignature = "sig-text-tail"},
    }}, finishReason = "STOP"}}}) .. "\n", thought_state)
    local thought_msg = gemini_provider.build_response(thought_state)
    check("Gemini separates thought=true parts into thinking events and reasoning",
        thought_ev1[1] and thought_ev1[1].type == "thinking" and thought_ev1[1].text == "step 1"
            and thought_ev1[2] and thought_ev1[2].type == "content" and thought_ev1[2].text == "final answer"
            and thought_msg.reasoning == "step 1" and thought_msg.content == "final answer")
    local _, _, replay_text_body = gemini_provider.build_request({
        ai_base_url = "https://gemini.invalid", ai_api_key = "test", ai_model = "gemini-3-pro",
    }, {
        thought_msg,
        {role = "assistant", content = "from anthropic", reasoning_opaque = '[{"type":"thinking","thinking":"x","signature":"ANTH"}]'},
        {role = "assistant", tool_calls = {
            {id = "ext-1", type = "function", ["function"] = {name = "list_files", arguments = "{}"}},
            {id = "ext-2", type = "function", ["function"] = {name = "read_file", arguments = '{"path":"a"}'}},
        }},
    }, nil, false)
    check("Gemini replays text thoughtSignature from reasoning_opaque",
        replay_text_body.contents[1].parts[1].text == "final answer"
            and replay_text_body.contents[1].parts[1].thoughtSignature == "sig-text-tail")
    check("Gemini ignores non-Gemini reasoning_opaque payloads",
        replay_text_body.contents[2].parts[1].thoughtSignature == nil)
    check("Gemini injects skip validator on first unsigned historical tool call only",
        replay_text_body.contents[3].parts[1].thoughtSignature == "skip_thought_signature_validator"
            and replay_text_body.contents[3].parts[2].thoughtSignature == nil)
    local _, _, legacy_gemini_body = gemini_provider.build_request({
        ai_base_url = "https://gemini.invalid", ai_api_key = "test", ai_model = "gemini-2.0-flash",
    }, {
        {role = "assistant", tool_calls = {
            {id = "ext-1", type = "function", ["function"] = {name = "list_files", arguments = "{}"}},
        }},
    }, nil, false)
    check("Gemini omits skip validator on legacy 2.0 models",
        legacy_gemini_body.contents[1].parts[1].thoughtSignature == nil)
    local _, _, nothink_gemini_body = gemini_provider.build_request({
        ai_base_url = "https://gemini.invalid", ai_api_key = "test", ai_model = "gemini-3-pro",
    }, {
        {role = "assistant", tool_calls = {
            {id = "ext-1", type = "function", ["function"] = {name = "list_files", arguments = "{}"}},
        }},
    }, nil, false, {gemini_disable_thinking = true})
    check("Gemini omits skip validator when thinking is disabled",
        nothink_gemini_body.contents[1].parts[1].thoughtSignature == nil)
end

local gemini_reasoning_config = {
    ai_base_url = "https://generativelanguage.googleapis.com",
    ai_api_key = "test",
    ai_model = "gemini-4-hydrogen",
    ai_max_tokens = 1024,
    ai_request_options = {reasoning_effort = "high"},
}
local _, _, gemini_reasoning_body = gemini_provider.build_request(gemini_reasoning_config, {
    {role = "user", content = "think"},
}, nil, false, gemini_reasoning_config.ai_request_options)
check("Gemini maps reasoning effort to thinking level",
    gemini_reasoning_body and gemini_reasoning_body.generationConfig
        and gemini_reasoning_body.generationConfig.thinkingConfig
        and gemini_reasoning_body.generationConfig.thinkingConfig.thinkingLevel == "HIGH"
        and gemini_reasoning_body.generationConfig.thinkingConfig.includeThoughts == true)
gemini_reasoning_config.ai_request_options.reasoning_effort = "minimal"
local _, _, gemini_minimal_body = gemini_provider.build_request(gemini_reasoning_config, {
    {role = "user", content = "think"},
}, nil, false, gemini_reasoning_config.ai_request_options)
check("Gemini maps minimal reasoning to MINIMAL thinking level",
    gemini_minimal_body and gemini_minimal_body.generationConfig
        and gemini_minimal_body.generationConfig.thinkingConfig
        and gemini_minimal_body.generationConfig.thinkingConfig.thinkingLevel == "MINIMAL")
gemini_reasoning_config.ai_request_options.reasoning_effort = "xhigh"
local _, _, gemini_xhigh_body = gemini_provider.build_request(gemini_reasoning_config, {
    {role = "user", content = "think"},
}, nil, false, gemini_reasoning_config.ai_request_options)
check("Gemini maps xhigh reasoning to XHIGH thinking level",
    gemini_xhigh_body and gemini_xhigh_body.generationConfig
        and gemini_xhigh_body.generationConfig.thinkingConfig
        and gemini_xhigh_body.generationConfig.thinkingConfig.thinkingLevel == "XHIGH")
local _, _, gemini_fallback_body = gemini_provider.build_request(gemini_reasoning_config, {
    {role = "user", content = "think"},
}, {{name = "list_files", description = "list files", parameters = {type = "object"}}}, false,
    {reasoning_effort = "low", gemini_disable_thinking = true})
check("Gemini fallback omits thinking config but keeps tools",
    gemini_fallback_body and gemini_fallback_body.generationConfig
        and gemini_fallback_body.generationConfig.thinkingConfig == nil
        and gemini_fallback_body.tools and gemini_fallback_body.tools[1].functionDeclarations
        and gemini_fallback_body.tools[1].functionDeclarations[1].name == "list_files")
gemini_reasoning_config.ai_request_options.reasoning_effort = "none"
local _, _, gemini_no_reasoning_body = gemini_provider.build_request(gemini_reasoning_config, {
    {role = "user", content = "think"},
}, nil, false, gemini_reasoning_config.ai_request_options)
check("Gemini omits unsupported reasoning effort values",
    gemini_no_reasoning_body and gemini_no_reasoning_body.generationConfig.thinkingConfig == nil)

local upstream_state=gemini_provider.new_state()
gemini_provider.process_chunk("data: " .. json.encode(gemini_call_fixture("upstream-unique")) .. "\n",upstream_state)
local upstream_msg=gemini_provider.build_response(upstream_state)
check("Gemini streaming preserves upstream call id",upstream_msg.tool_calls[1].id=="upstream-unique")
local upstream_sync=gemini_provider.parse_response(json.encode(gemini_call_fixture("sync-unique")))
check("Gemini sync preserves upstream call id",upstream_sync.tool_calls[1].id=="sync-unique")
local fallback_a=gemini_provider.parse_response(json.encode(gemini_call_fixture(nil)))
local fallback_b=gemini_provider.parse_response(json.encode(gemini_call_fixture(nil)))
check("Gemini fallback call ids remain unique across responses",
    fallback_a.tool_calls[1].id~=fallback_b.tool_calls[1].id)
local fallback_state=gemini_provider.new_state()
gemini_provider.process_chunk("data: " .. json.encode(gemini_call_fixture(nil)) .. "\n",fallback_state)
local fallback_stream=gemini_provider.build_response(fallback_state)
check("Gemini streaming fallback does not collide with sync fallback",
    fallback_stream.tool_calls[1].id~=fallback_b.tool_calls[1].id)
local no_args_state=gemini_provider.new_state()
gemini_provider.process_chunk('data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"list_files"}}]},"finishReason":"STOP"}]}\n',no_args_state)
local no_args_message=gemini_provider.build_response(no_args_state)
check("Gemini streaming accepts omitted function arguments",no_args_message.tool_calls[1]["function"].arguments=="{}")
local _,_,identity_body=gemini_provider.build_request({ai_base_url="https://gemini.invalid",ai_api_key="test",ai_model="gemini-test"},
    {upstream_msg,{role="tool",tool_call_id="upstream-unique",content="{}"}},nil,false)
check("Gemini replays matching function call and response ids",
    identity_body.contents[1].parts[1].functionCall.id=="upstream-unique"
    and identity_body.contents[2].parts[1].functionResponse.id=="upstream-unique")
local _, _, empty_tools_body = gemini_provider.build_request({ai_base_url="https://gemini.invalid",ai_api_key="test",ai_model="gemini-test"},
    {{role="user",content="hello"}}, {{name=""}, {description="invalid"}}, false)
check("Gemini omits empty tool declarations",
    empty_tools_body.tools == nil)
local _, _, valid_tools_body = gemini_provider.build_request({ai_base_url="https://gemini.invalid",ai_api_key="test",ai_model="gemini-test"},
    {{role="user",content="hello"}}, {{name="list_files",description="list files",parameters={type="object"}}}, false)
check("Gemini preserves valid tool declarations",
    valid_tools_body.tools and valid_tools_body.tools[1].functionDeclarations
        and valid_tools_body.tools[1].functionDeclarations[1].name == "list_files")
local malformed_payload = json.encode({candidates={{content={role="model"},finishReason="MALFORMED_RESPONSE"}},
    usageMetadata={promptTokenCount=10,totalTokenCount=10}})
local malformed_state = gemini_provider.new_state()
gemini_provider.process_chunk("data: " .. malformed_payload .. "\n", malformed_state)
local malformed_msg, malformed_err, _, malformed_usage = gemini_provider.build_response(malformed_state)
check("Gemini stream surfaces malformed response",
    malformed_msg == nil and malformed_err == "Gemini upstream returned MALFORMED_RESPONSE"
        and malformed_usage and malformed_usage.prompt_tokens == 10)
local _, malformed_parse_usage, malformed_parse_err = gemini_provider.parse_response(malformed_payload)
check("Gemini sync surfaces malformed response",
    malformed_parse_usage == nil and malformed_parse_err == "Gemini upstream returned MALFORMED_RESPONSE")

local gemini_default_url, gemini_default_headers, gemini_sig_body = gemini_provider.build_request({
    ai_base_url = "https://gemini.invalid", ai_api_key = "test", ai_model = "gemini-test",
}, {
    {role = "assistant", tool_calls = {{id = "call-gemini", type = "function",
        thought_signature = "sig-test", ["function"] = {name = "process", arguments = "{}"}}}},
}, nil, false)
check("Gemini omits optional authorization by default",
    gemini_default_headers and gemini_default_headers.Authorization == nil)
local _, gemini_proxy_headers = gemini_provider.build_request({
    ai_base_url = "https://gemini.invalid", ai_api_key = "test", ai_model = "gemini-test",
    ai_gemini_header_name = "Authorization", ai_gemini_header_value = "Bearer local-proxy-token",
}, {}, nil, false)
check("Gemini sends optional custom header",
    gemini_proxy_headers and gemini_proxy_headers.Authorization == "Bearer local-proxy-token")
local _, gemini_invalid_headers = gemini_provider.build_request({
    ai_base_url = "https://gemini.invalid", ai_api_key = "test", ai_model = "gemini-test",
    ai_gemini_header_name = "X-Test\nInjected", ai_gemini_header_value = "bad\rvalue",
}, {}, nil, false)
check("Gemini rejects newline in optional custom header",
    gemini_invalid_headers and gemini_invalid_headers["X-Test\nInjected"] == nil)
-- Gemini requires items on every array parameter, including fork attachments.
local schema_tools = require("agent_tool_schemas").TOOLS
local _, _, schema_body = gemini_provider.build_request({ai_base_url = "https://gemini.invalid",
    ai_api_key = "fixture", ai_model = "fixture"}, {{role = "user", content = "hello"}}, schema_tools, false)
local missing_items = 0
local function check_arrays(node)
    if type(node) ~= "table" then return end
    if node.type == "array" and type(node.items) ~= "table" then missing_items = missing_items + 1 end
    for _, value in pairs(node) do if type(value) == "table" then check_arrays(value) end end
end
check_arrays(schema_body.tools)
check("Gemini tool arrays all declare items", missing_items == 0)
local fork_images
for _, tool in ipairs(schema_tools) do
    if tool["function"].name == "fork" then fork_images = tool["function"].parameters.properties.images end
end
check("Fork attachment schema preserves string and object inputs", fork_images and fork_images.items
    and fork_images.items.anyOf[1].type == "string" and fork_images.items.anyOf[2].type == "object")
for _, value in ipairs({'["fixture"]', '[]', '{"ok":true}', '{}'}) do
    local _, _, body = gemini_provider.build_request({ai_base_url = "https://gemini.invalid",
        ai_api_key = "fixture", ai_model = "fixture"}, {
        {role = "user", content = "list"},
        {role = "assistant", tool_calls = {{id = "call-fixture", ["function"] = {name = "list_files", arguments = "{}"}}}},
        {role = "tool", tool_call_id = "call-fixture", content = value},
    }, nil, false)
    local response = body.contents[3].parts[1].functionResponse.response
    local array = value:sub(1, 1) == "["
    check("Gemini tool response is object for " .. value,
        getmetatable(response) ~= getmetatable(json.array())
        and (not array or type(response.result) == "table"))
    if array then
        check("Gemini preserves array result " .. value, json.encode(response.result) == value)
    else
        check("Gemini preserves object result " .. value, json.encode(response) == value)
    end
end
local helper = require "providers_helper"
check("Gemini accepts Authorization and vendor header names",
    not helper.validate_gemini_header("Authorization", "Bearer fixture")
    and not helper.validate_gemini_header("X-Api-Key", "fixture"))
for _, name in ipairs({"Content-Type", "content-type", "Host", "Transfer-Encoding", "Bad Name", "Bad:Name"}) do
    local headers = gemini_provider.build_headers({ai_gemini_header_name = name, ai_gemini_header_value = "fixture"})
    check("Gemini blocks unsafe header " .. name, helper.validate_gemini_header(name, "fixture") ~= nil
        and headers[name] ~= "fixture" and headers["Content-Type"] == "application/json; charset=utf-8")
end
check("Gemini rejects unpaired credentials", helper.validate_gemini_header("Authorization", "") ~= nil)
check("Gemini secrets stay out of sanitized provider", helper.sanitize_one({name = "fixture", type = "gemini",
    api_key = "fixture", gemini_header_name = "Authorization", gemini_header_value = "secret"}, 1).gemini_header_value == nil)
local mapped = {}
require("providers").apply_to_config({name = "fixture", type = "gemini", gemini_header_name = "Authorization",
    gemini_header_value = "fixture"}, mapped)
check("Gemini config mapping preserves optional header", mapped.ai_gemini_header_value == "fixture")
local sig_part = gemini_sig_body.contents[1] and gemini_sig_body.contents[1].parts[1]
check("Gemini sends thought signature at Part level",
    sig_part and sig_part.thoughtSignature == "sig-test")

local agent_compact = require "agent_compact"
local repaired_history = agent_compact.filter_and_repair_history_messages({
    {role = "user", content = "run"},
    {role = "assistant", content = ""},
    {role = "user", content = "continue"},
    {role = "tool", tool_call_id = "orphan", content = "stale"},
})
check("History repair drops empty assistant and orphan tool result",
    #repaired_history == 2
        and repaired_history[1].role == "user"
        and repaired_history[2].role == "user")

local paired_history = agent_compact.filter_and_repair_history_messages({
    {role = "user", content = "use tool"},
    {role = "assistant", content = "Let me"},
    {role = "assistant", tool_calls = {
        {id = "call-1", type = "function", ["function"] = {name = "noop", arguments = "{}"}},
    }},
    {role = "tool", tool_call_id = "call-1", content = "done"},
})
check("History repair preserves split assistant tool call pair",
    #paired_history == 3
        and paired_history[2].role == "assistant"
        and paired_history[2].content == "Let me"
        and paired_history[2].tool_calls
        and paired_history[3].role == "tool"
        and paired_history[3].tool_call_id == "call-1")

-- Errors are turn state, not conversation content: agent_runtime no longer
-- persists "[Error] ..." assistant rows (that left history ending on an
-- assistant turn, which Anthropic rejects as unsupported prefill, and each
-- failed retry appended another row). Legacy rows from older builds must be
-- stripped before a request, wherever they sit in history.
check("assistant error row detects [Error] prefix",
    agent_compact.is_assistant_error_row({role = "assistant", content = "[Error] HTTP 400: boom"}))
check("assistant error row detects Error: prefix",
    agent_compact.is_assistant_error_row({role = "assistant", content = "Error: boom"}))
check("assistant error row detects block-list content",
    agent_compact.is_assistant_error_row({
        role = "assistant",
        content = json.array({{type = "text", text = "[Error] HTTP 400: boom"}}),
    }))
check("assistant error row ignores normal reply",
    not agent_compact.is_assistant_error_row({role = "assistant", content = "All done, no errors."}))
check("assistant error row ignores reply quoting an error",
    not agent_compact.is_assistant_error_row({
        role = "assistant", content = "The tool returned [Error] HTTP 500 and I retried.",
    }))
check("assistant error row ignores assistant tool call",
    not agent_compact.is_assistant_error_row({
        role = "assistant",
        tool_calls = {{id = "call-1", type = "function", ["function"] = {name = "noop", arguments = "{}"}}},
    }))
check("assistant error row ignores user row",
    not agent_compact.is_assistant_error_row({role = "user", content = "[Error] HTTP 400"}))

local stripped_errors, stripped_changed = agent_compact.strip_assistant_error_rows({
    {role = "user", content = "clone and analyze"},
    {role = "assistant", content = "[Error] HTTP 400: claude messages.1"},
    {role = "user", content = "continue"},
    {role = "assistant", content = "working on it"},
    {role = "assistant", content = "[Error] HTTP 400: claude messages.1"},
})
check("strip assistant error rows drops every error row, keeps the rest",
    stripped_changed == true and #stripped_errors == 3
        and stripped_errors[1].content == "clone and analyze"
        and stripped_errors[2].content == "continue"
        and stripped_errors[3].content == "working on it",
    stripped_errors)

local clean_history, clean_changed = agent_compact.strip_assistant_error_rows({
    {role = "user", content = "hi"},
    {role = "assistant", content = "hello"},
})
check("strip assistant error rows is a no-op on clean history",
    clean_changed == false and #clean_history == 2)

local anthropic_empty_config = {
    ai_base_url = "https://anthropic.invalid",
    ai_api_key = "test",
    ai_model = "claude-test",
}
local _, _, anthropic_empty_body = anthropic_provider.build_request(anthropic_empty_config, {
    {role = "user", content = ""},
    {role = "user", content = "", cache_control = {type = "ephemeral"}},
    {role = "user", content = json.array()},
    {role = "user", content = "keep this message"},
}, nil, false)
local anthropic_empty_messages = anthropic_empty_body and anthropic_empty_body.messages or json.array()
check("Anthropic request drops empty user messages", #anthropic_empty_messages == 1)
check("Anthropic request preserves non-empty user message",
    anthropic_empty_messages[1] and anthropic_empty_messages[1].role == "user"
        and type(anthropic_empty_messages[1].content) == "table"
        and anthropic_empty_messages[1].content[1]
        and anthropic_empty_messages[1].content[1].text == "keep this message")

local _, _, anthropic_tool_request = anthropic_provider.build_request(anthropic_empty_config, {
    {role = "user", content = "use a tool"},
}, {{type = "function", ["function"] = {
    name = "list_files",
    description = "List files",
    parameters = {type = "object", properties = {path = {type = "string"}}},
}}}, false)
check("Anthropic request defaults tool_choice to auto",
    anthropic_tool_request and anthropic_tool_request.tool_choice
        and anthropic_tool_request.tool_choice.type == "auto")
check("Anthropic request omits tool_choice without tools",
    anthropic_empty_body and anthropic_empty_body.tool_choice == nil)

local function sync_json(path, mode)
    local response = fan_http.get({url = base_url .. path .. "?mode=" .. mode, timeout = 30})
    return response, body_json(response)
end

local null_guard_config = {
    ai_base_url = "https://openai.invalid/v1",
    ai_api_key = "test",
    ai_model = "test-model",
}
local _, _, null_guard_body = openai_provider.build_request(null_guard_config, {
    {role = "system", content = json.null},
    {role = "assistant", content = json.null},
    {role = "assistant", content = json.null, tool_calls = json.array({
        {id = "tc1", type = "function", ["function"] = {name = "noop", arguments = "{}"}},
    })},
    {role = "tool", tool_call_id = "tc1", content = json.null},
    {role = "user", content = json.array({{type = "text", text = "image description"}})},
}, nil, false)
local null_guard_messages = null_guard_body and null_guard_body.messages or json.array()
check("OpenAI request drops null assistant without tools", #null_guard_messages == 4)
check("OpenAI request keeps assistant tool call without content",
    null_guard_messages[2] and null_guard_messages[2].tool_calls ~= nil)
check("OpenAI request normalizes null tool content",
    null_guard_messages[3] and null_guard_messages[3].content == "")
check("OpenAI request preserves multimodal content",
    null_guard_messages[4] and type(null_guard_messages[4].content) == "table")

local empty_stream_state = openai_provider.new_state()
openai_provider.process_chunk(
    'data: {"choices":[],"created":0,"id":"","model":"","object":"chat.completion.chunk"}\n'
        .. 'data: {"choices":[{"delta":{"content":"","role":"assistant"},"finish_reason":null}]}\n',
    empty_stream_state)
check("OpenAI empty annotation/priming frames are not terminal",
    empty_stream_state.stream_terminal == false and empty_stream_state.finish_reason == nil)
openai_provider.process_chunk(
    'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n',
    empty_stream_state)
check("OpenAI non-null finish reason marks stream terminal",
    empty_stream_state.stream_terminal == true and empty_stream_state.finish_reason == "stop")

local embedded_thinking_state = openai_provider.new_state()
local embedded_chunk = json.encode({choices = {{delta = {
    content = json.encode({{type = "thinking", thinking = {{type = "text", text = "The old process"}}, closed = true}})
}, finish_reason = nil}}})
local embedded_events = openai_provider.process_chunk(
    "data: " .. embedded_chunk .. "\n",
    embedded_thinking_state)
check("OpenAI gateway embedded thinking emits thinking event",
    embedded_events[1] and embedded_events[1].type == "thinking"
        and embedded_events[1].text == "The old process")
local embedded_msg = openai_provider.build_response(embedded_thinking_state)
check("OpenAI gateway embedded thinking is stored as reasoning",
    embedded_msg and embedded_msg.reasoning == "The old process"
        and embedded_msg.content == nil)
local ordinary_json_state = openai_provider.new_state()
local ordinary_json_value = json.encode({{type = "text", text = "plain"}})
local ordinary_json_chunk = json.encode({choices = {{delta = {content = ordinary_json_value}, finish_reason = nil}}})
local ordinary_json_events = openai_provider.process_chunk(
    "data: " .. ordinary_json_chunk .. "\n",
    ordinary_json_state)
check("OpenAI ordinary JSON content is not misclassified as thinking",
    ordinary_json_events[1] and ordinary_json_events[1].type == "content"
        and ordinary_json_events[1].text == ordinary_json_value)

local anthropic_sync_response, anthropic_sync_text = sync_json("/_test/providers/anthropic_sync", "text")
check("Anthropic sync text completes", anthropic_sync_response and anthropic_sync_response.responseCode == 200 and anthropic_sync_text and anthropic_sync_text.message and anthropic_sync_text.message.content == "Hello from Anthropic sync!", anthropic_sync_response and anthropic_sync_response.body)
local anthropic_tool_response, anthropic_sync_tool = sync_json("/_test/providers/anthropic_sync", "tool")
local anthropic_calls = anthropic_sync_tool and anthropic_sync_tool.message and anthropic_sync_tool.message.tool_calls
check("Anthropic sync preserves tool name", anthropic_tool_response and anthropic_tool_response.responseCode == 200 and anthropic_calls and anthropic_calls[1] and anthropic_calls[1]["function"] and anthropic_calls[1]["function"].name == "list_files", anthropic_tool_response and anthropic_tool_response.body)
check("Anthropic sync preserves prompt usage", anthropic_sync_tool and anthropic_sync_tool.usage and tonumber(anthropic_sync_tool.usage.prompt_tokens) == 50, anthropic_tool_response and anthropic_tool_response.body)

local gemini_sync_response, gemini_sync_text = sync_json("/_test/providers/gemini_sync", "text")
check("Gemini sync text completes", gemini_sync_response and gemini_sync_response.responseCode == 200 and gemini_sync_text and gemini_sync_text.message and gemini_sync_text.message.content == "Hello from Gemini sync!", gemini_sync_response and gemini_sync_response.body)
local gemini_tool_response, gemini_sync_tool = sync_json("/_test/providers/gemini_sync", "tool")
local gemini_calls = gemini_sync_tool and gemini_sync_tool.message and gemini_sync_tool.message.tool_calls
check("Gemini sync preserves tool name", gemini_tool_response and gemini_tool_response.responseCode == 200 and gemini_calls and gemini_calls[1] and gemini_calls[1]["function"] and gemini_calls[1]["function"].name == "list_files", gemini_tool_response and gemini_tool_response.body)
check("Gemini sync preserves total usage", gemini_sync_tool and gemini_sync_tool.usage and tonumber(gemini_sync_tool.usage.total_tokens) == 55, gemini_tool_response and gemini_tool_response.body)

stream_text("/_test/providers/anthropic", "Hello from Anthropic!", "Anthropic text")
stream_tool("/_test/providers/anthropic", "toolu_test1", "Anthropic tool")
stream_text("/_test/providers/gemini", "Hello from Gemini!", "Gemini text")
stream_tool("/_test/providers/gemini", "call_gemini_0", "Gemini tool")

stream_sap("/_test/providers/sap_ai_core", "text", "SAP AI Core text")
stream_sap("/_test/providers/sap_ai_core", "tool", "SAP AI Core tool")
local sap_sync_text_response, sap_sync_text = sync_json("/_test/providers/sap_ai_core_sync", "text")
check("SAP AI Core sync text completes", sap_sync_text_response and sap_sync_text_response.responseCode == 200 and sap_sync_text and sap_sync_text.message and sap_sync_text.message.content == "Hello from SAP sync!", sap_sync_text_response and sap_sync_text_response.body)
local sap_sync_tool_response, sap_sync_tool = sync_json("/_test/providers/sap_ai_core_sync", "tool")
local sap_sync_calls = sap_sync_tool and sap_sync_tool.message and sap_sync_tool.message.tool_calls
local sap_sync_call = sap_sync_calls and sap_sync_calls[1]
local sap_sync_function = sap_sync_call and sap_sync_call["function"]
check("SAP AI Core sync preserves tool call", sap_sync_tool_response and sap_sync_tool_response.responseCode == 200 and sap_sync_function and sap_sync_function.name == "list_files", sap_sync_tool_response and sap_sync_tool_response.body)
check("SAP AI Core sync preserves call id", sap_sync_call and sap_sync_call.id == "toolu_bdrk_sap_s1", sap_sync_tool_response and sap_sync_tool_response.body)
check("SAP AI Core sync maps cached usage", sap_sync_tool and sap_sync_tool.usage and tonumber(sap_sync_tool.usage.cached_tokens) == 1024, sap_sync_tool_response and sap_sync_tool_response.body)
check("SAP AI Core sync maps cache creation usage", sap_sync_tool and sap_sync_tool.usage and tonumber(sap_sync_tool.usage.cache_creation_tokens) == 2048, sap_sync_tool_response and sap_sync_tool_response.body)

local port = os.getenv("SERVICE_PORT") or "8081"
local copilot_base = "http://127.0.0.1:" .. port .. "/_test/providers/mock_copilot_refresh"
local function copilot_call(refreshed_token)
    local provider = {
        type = "github-copilot",
        name = "copilot-test",
        model = "copilot-test",
        base_url = copilot_base,
        oauth_token = "oauth-token",
        copilot_token = "old-token",
        copilot_expires_at = os.time() + 3600,
    }
    local force_count = 0
    local retry_events = 0
    local old_hook = _G._copilot_refresh_hook
    _G._copilot_refresh_hook = function(_, p, force)
        if force then
            force_count = force_count + 1
            p.copilot_token = refreshed_token
            p.copilot_expires_at = os.time() + 3600
        end
        return nil
    end
    local msg, err = ai_stream.call({
        provider = provider,
        _user_id = 1,
        ai_provider_type = "github-copilot",
        ai_model = "copilot-test",
        ai_retries = 5,
        ai_timeout = 10,
    }, {{role = "user", content = "hello"}}, nil, function(event)
        if event.type == "retrying" then retry_events = retry_events + 1 end
    end)
    _G._copilot_refresh_hook = old_hook
    return msg, err, force_count, retry_events
end

local copilot_msg, copilot_err, copilot_force_count, copilot_retries = copilot_call("new-token")
check("Copilot 401 forces one token refresh", copilot_force_count == 1, copilot_force_count)
check("Copilot forced refresh retries once and succeeds", copilot_msg and copilot_msg.content == "refreshed ok", copilot_err)
check("Copilot forced refresh bypasses generic retries", copilot_retries == 0, copilot_retries)

local _, rejected_err, rejected_force_count, rejected_retries = copilot_call("rejected-new-token")
check("Copilot repeated 401 forces refresh only once", rejected_force_count == 1, rejected_force_count)
check("Copilot repeated 401 returns auth error", type(rejected_err) == "string" and rejected_err:find("token expired", 1, true) ~= nil, rejected_err)
check("Copilot repeated 401 stops generic retries", rejected_retries == 0, rejected_retries)

local proxy_retry_events = 0
local _, proxy_err = ai_stream.call({
    ai_provider_type = "openai",
    ai_base_url = "http://127.0.0.1:" .. port .. "/_test/providers/mock_openai_200_error",
    ai_api_key = "test",
    ai_model = "test-model",
    ai_retries = 5,
    ai_timeout = 10,
}, {{role = "user", content = "hello"}}, nil, function(event)
    if event.type == "retrying" then proxy_retry_events = proxy_retry_events + 1 end
end)
check("HTTP 200 proxy error exposes nested message", type(proxy_err) == "string"
    and proxy_err:find("Input tokens exceed the configured limit", 1, true) ~= nil, proxy_err)
check("context_length_exceeded stops generic retries", proxy_retry_events == 0, proxy_retry_events)

local _, parse_body_err = ai_stream.call({
    ai_provider_type = "openai",
    ai_base_url = "http://127.0.0.1:" .. port .. "/_test/providers/mock_openai_200_parse_error",
    ai_api_key = "test",
    ai_model = "test-model",
    ai_retries = 0,
    ai_timeout = 10,
}, {{role = "user", content = "hello"}})
check("HTTP 200 parse error returns response body", type(parse_body_err) == "string"
    and parse_body_err:find("upstream returned an unsupported payload", 1, true) ~= nil
    and parse_body_err:find("invalid AI response", 1, true) == nil, parse_body_err)

local provider_group = require "providers.provider_group"
local group_calls = 0
local _, group_err = provider_group.call({
    _group_name = "auth-test",
    _group_members = {"copilot", "fallback"},
    _all_providers = {
        {name = "copilot", type = "github-copilot", model = "copilot-test"},
        {name = "fallback", type = "openai", model = "fallback-test"},
    },
}, {{role = "user", content = "hello"}}, nil, function() end, nil, function(_, _, _, _, _)
    group_calls = group_calls + 1
    if group_calls == 1 then return nil, "__terminal__:token expired" end
    return nil, "fallback unavailable"
end)
check("Provider group tries fallback after Copilot auth failure", group_calls == 2, group_calls)
check("Provider group preserves terminal auth failure", group_err == "__terminal__:token expired", group_err)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
