-- github-copilot chat/completions usage: cache_write lives only in the
-- sibling copilot_usage.token_details; it must reach cache_creation_tokens.
local copilot = require "providers.github-copilot"
local responses = require "providers.openai-responses"
local json = require "fan.json"
local function json_arr() return json.array() end

return function()

local function sse(obj)
    return "data: " .. require("fan.json").encode(obj) .. "\n\n"
end

local state = copilot.new_state({ ai_copilot_api_mode = "completions" })
local stream = table.concat({
    sse({ id = "msg_1", model = "claude-opus-5.5", created = 1,
        choices = {{ index = 0, delta = { role = "assistant", reasoning_text = "think" } }} }),
    sse({ id = "msg_1", model = "claude-opus-5.5", created = 1,
        choices = {{ index = 0, delta = { role = "assistant", content = "hi" } }} }),
    sse({ id = "msg_1", model = "claude-opus-5.5", created = 1,
        choices = {{ index = 0, finish_reason = "stop", delta = {} }},
        usage = { prompt_tokens = 251978, completion_tokens = 2683, total_tokens = 254661,
            prompt_tokens_details = { cached_tokens = 20359 } },
        copilot_usage = { total_nano_aiu = 121524380000, token_details = {
            { token_type = "input", token_count = 583 },
            { token_type = "cache_read", token_count = 20359 },
            { token_type = "cache_write", token_count = 231036 },
            { token_type = "output", token_count = 2683 },
        } } }),
    "data: [DONE]\n\n",
})
copilot.process_chunk(stream, state)
local msg, err, finish, usage = copilot.build_response(state)
assert(msg and msg.content == "hi", "content must stream through: " .. tostring(err))
assert(msg.reasoning == "think", "reasoning_text must be captured")
assert(finish == "stop", "finish_reason must propagate")
assert(usage.cached_tokens == 20359, "cached_tokens from prompt_tokens_details")
assert(usage.cache_creation_tokens == 231036, "cache_write from copilot_usage must be reported")
assert(usage.raw_stats and usage.raw_stats.copilot_usage
    and usage.raw_stats.copilot_usage.total_nano_aiu == 121524380000,
    "copilot AIU diagnostics should be attached")

-- Responses mode keeps Copilot's extension usage from response.completed.
local rs = copilot.new_state({ ai_copilot_api_mode = "responses" })
copilot.process_chunk(table.concat({
    sse({ type = "response.output_item.added", output_index = 0, item = {
        type = "reasoning", id = "rs_1", summary = json_arr(), content = json_arr(), encrypted_content = "opaque-rs"
    } }),
    sse({ type = "response.output_text.delta", delta = "hello" }),
    sse({ type = "response.output_item.done", output_index = 0, item = {
        type = "reasoning", id = "rs_1", summary = json_arr(), content = json_arr(), encrypted_content = "opaque-rs"
    } }),
    sse({ type = "response.completed", response = {
        model = "gpt-4o", usage = { input_tokens = 3, output_tokens = 2, cost = 0.42 },
        copilot_usage = { total_nano_aiu = 342088000 },
    } }),
}), rs)
local rm, re, rf, ru = copilot.build_response(rs)
assert(not re and rm.content == "hello" and rf == "stop", "Responses response should complete")
assert(rm.reasoning_opaque == "opaque-rs", "Responses encrypted reasoning must survive final assembly")
assert(ru.raw_stats and ru.raw_stats.copilot_usage.total_nano_aiu == 342088000,
    "Responses Copilot AIU diagnostics should be attached")
assert(ru.cost == 0.42, "explicit model-price cost must remain alongside AIU")

-- Responses gateways may embed visible reasoning in an unclosed <think> block.
local tagged = copilot.new_state({ ai_copilot_api_mode = "responses" })
copilot.process_chunk(table.concat({
    sse({ type = "response.output_text.delta", delta = "prefix <thi" }),
    sse({ type = "response.output_text.delta", delta = "nk>internal reasoning" }),
    sse({ type = "response.completed", response = { model = "gpt-4o" } }),
}), tagged)
local tagged_msg, tagged_err = copilot.build_response(tagged)
assert(not tagged_err and tagged_msg.content == "prefix "
    and tagged_msg.reasoning == "internal reasoning",
    "Responses <think> content must be persisted as reasoning")

local rs2 = responses.new_state()
responses.process_chunk(sse({ type = "response.completed", copilot_usage = {
    total_nano_aiu = 1000000000,
}, response = { usage = { input_tokens = 1, output_tokens = 1 } } }), rs2)
assert(rs2.copilot_usage.total_nano_aiu == 1000000000,
    "top-level Responses Copilot usage should be retained")

local parsed = copilot.parse_copilot_usage(nil)
assert(parsed == nil, "missing copilot_usage is ignored")

print("PASS copilot usage cache_write mapping")

-- reasoning_opaque capture + stop→tool_calls normalization
local s2 = copilot.new_state({ ai_copilot_api_mode = "completions" })
copilot.process_chunk(table.concat({
    sse({ choices = json_arr(), prompt_filter_results = {{ prompt_index = 0 }} }),
    sse({ choices = {{ index = 0, delta = { reasoning_text = "a" } }} }),
    sse({ choices = {{ index = 0, delta = { reasoning_text = "b", reasoning_opaque = "SIG1" } }} }),
    sse({ choices = {{ index = 0, delta = { tool_calls = {{ index = 0, id = "c1", type = "function",
        ["function"] = { name = "ls", arguments = "{}" } }} } }} }),
    sse({ choices = {{ index = 0, finish_reason = "stop", delta = {} }} }),
}), s2)
local m2, e2, f2 = copilot.build_response(s2)
assert(not e2, tostring(e2))
assert(m2.reasoning == "ab" and m2.reasoning_opaque == "SIG1", "opaque must be captured")
assert(f2 == "tool_calls", "stop with tool calls → tool_calls")

-- mid-stream error with null choices
local s3 = copilot.new_state({ ai_copilot_api_mode = "completions" })
copilot.process_chunk(sse({ choices = json.null, error = { message = "boom" } }), s3)
local _, e3 = copilot.build_response(s3)
assert(e3 == "boom", "mid-stream error must surface: " .. tostring(e3))

-- copilot_errors
local s4 = copilot.new_state({ ai_copilot_api_mode = "completions" })
copilot.process_chunk(sse({ choices = json_arr(), copilot_errors = {{ message = "quota" }} }), s4)
local _, e4 = copilot.build_response(s4)
assert(e4 == "quota", "copilot_errors must surface")

-- request: headers + reasoning replay only for current-turn tool rounds
local tc_old = {{ id = "o1", type = "function", ["function"] = { name = "ls", arguments = "{}" } }}
local tc_new = {{ id = "n1", type = "function", ["function"] = { name = "ls", arguments = "{}" } }}
local history = {
    { role = "system", content = "sys" },
    { role = "user", content = "first" },
    { role = "assistant", tool_calls = tc_old, reasoning = "old", reasoning_opaque = "OLD" },
    { role = "tool", tool_call_id = "o1", content = "x" },
    { role = "assistant", content = "done", reasoning = "old2", reasoning_opaque = "OLD2" },
    { role = "user", content = "second" },
    { role = "assistant", tool_calls = tc_new, reasoning = "new", reasoning_opaque = "NEW" },
    { role = "tool", tool_call_id = "n1", content = "y" },
}
local cfg = { ai_copilot_token = "t", ai_copilot_api_mode = "completions", ai_model = "claude" }
local url, h, body = copilot.build_request(cfg, history, nil, true, {})
assert(url:find("/chat/completions", 1, true), url)
assert(h["X-Initiator"] == "agent", "tool follow-up is agent-initiated")
assert(h["OpenAI-Intent"] == "conversation-agent")
assert(h["X-GitHub-Api-Version"] == "2025-05-01")
assert(h["X-Request-Id"] and h["X-Agent-Task-Id"] == h["X-Request-Id"])
assert(h["Copilot-Vision-Request"] == nil)
local _, h2 = copilot.build_request(cfg, { history[1], history[2] }, nil, true, {})
assert(h2["X-Initiator"] == "user")
assert(h2["X-Interaction-Id"] == h["X-Interaction-Id"], "interaction id stable per thread")
local asst = {}
for _, m in ipairs(body.messages) do
    if m.role == "assistant" then table.insert(asst, m) end
end
assert(#asst == 3, "assistants kept: " .. #asst)
assert(asst[1].reasoning_opaque == nil and asst[1].reasoning_content == nil, "historical turn: no thinking")
assert(asst[2].reasoning_opaque == nil and asst[2].reasoning_text == nil, "historical turn: no thinking")
assert(asst[3].reasoning_opaque == "NEW" and asst[3].reasoning_text == "new", "current turn replays thinking")
assert(asst[3].reasoning_content == nil, "no reasoning_content for copilot")
assert(history[7].reasoning == "new" and history[7].reasoning_content == nil, "source history untouched")

local _, h3 = copilot.build_request(cfg, {
    { role = "user", content = {{ type = "image_url", image_url = { url = "data:x" } }} },
}, nil, true, {})
assert(h3["Copilot-Vision-Request"] == "true", "vision header")

print("PASS copilot protocol")

-- messages mode: Anthropic stream with thinking + signature
local mcfg = { ai_copilot_token = "t", ai_copilot_api_mode = "messages", ai_model = "claude-opus-5.5",
    ai_max_tokens = 32000 }
local function ev(o) return "event: x\ndata: " .. json.encode(o) .. "\n\n" end
local ms = copilot.new_state(mcfg)
copilot.process_chunk(table.concat({
    ev({ type = "message_start", message = { model = "claude-opus-5.5",
        usage = { input_tokens = 10, cache_read_input_tokens = 100 } } }),
    ev({ type = "content_block_start", index = 0, content_block = { type = "thinking", thinking = "" } }),
    ev({ type = "content_block_delta", index = 0, delta = { type = "thinking_delta", thinking = "hm" } }),
    ev({ type = "content_block_delta", index = 0, delta = { type = "signature_delta", signature = "SIGA" } }),
    ev({ type = "content_block_stop", index = 0 }),
    ev({ type = "content_block_start", index = 1, content_block = { type = "tool_use", id = "tu1", name = "ls" } }),
    ev({ type = "content_block_delta", index = 1, delta = { type = "input_json_delta", partial_json = "{}" } }),
    ev({ type = "content_block_stop", index = 1 }),
    ev({ type = "message_delta", delta = { stop_reason = "tool_use" }, usage = { output_tokens = 5 } }),
    ev({ type = "message_stop" }),
    "data: [DONE]\n\ndata: null\n\n",
}), ms)
local mm, me, mf, mu = copilot.build_response(ms)
assert(not me, tostring(me))
assert(mm.reasoning == "hm", "thinking text captured")
assert(mf == "tool_calls" and mm.tool_calls[1].id == "tu1")
local blocks = json.decode(mm.reasoning_opaque)
assert(blocks[1].type == "thinking" and blocks[1].signature == "SIGA" and blocks[1].thinking == "hm")
assert(mu.cached_tokens == 100)

-- messages request: url/headers/thinking + replay only current turn
local mh = {
    { role = "system", content = "sys" },
    { role = "user", content = "first" },
    { role = "assistant", content = "old", reasoning_opaque = json.encode({{ type = "thinking", thinking = "o", signature = "OLD" }}) },
    { role = "user", content = "second" },
    { role = "assistant", tool_calls = {{ id = "tu1", type = "function", ["function"] = { name = "ls", arguments = "{}" } }},
      reasoning = "hm", reasoning_opaque = mm.reasoning_opaque },
    { role = "tool", tool_call_id = "tu1", content = "a b" },
}
local murl, mhd, mb = copilot.build_request(mcfg, mh, {{ type = "function", ["function"] = { name = "ls", parameters = { type = "object" } } }}, true, { temperature = 0.5 })
assert(murl == "https://api.githubcopilot.com/v1/messages", murl)
assert(mhd["anthropic-version"] == "2023-06-01" and mhd["anthropic-beta"] == nil)
assert(mhd["X-Initiator"] == "agent")
assert(mb.thinking and mb.thinking.type == "adaptive", "default adaptive thinking")
assert(mb.output_config == nil, "no effort by default")
local _, _, eb = copilot.build_request({ ai_copilot_token = "t", ai_copilot_api_mode = "messages", ai_model = "c",
    ai_request_options = { reasoning_effort = "high" } }, mh, nil, true, {})
assert(eb.output_config and eb.output_config.effort == "high", "effort forwarded")
local _, bh, bb = copilot.build_request({ ai_copilot_token = "t", ai_copilot_api_mode = "messages", ai_model = "c",
    ai_request_options = { thinking_budget = 16000 } }, mh, nil, true, {})
assert(bb.thinking.type == "enabled" and bb.thinking.budget_tokens == 16000)
assert(bh["anthropic-beta"]:find("interleaved", 1, true))
assert(mb.temperature == nil, "temperature dropped with thinking")
local asst_m = {}
for _, m in ipairs(mb.messages) do if m.role == "assistant" then table.insert(asst_m, m) end end
assert(type(asst_m[1].content) == "string", "historical assistant has no thinking block")
assert(asst_m[2].content[1].type == "thinking" and asst_m[2].content[1].signature == "SIGA", "current turn replays thinking first")
assert(asst_m[2].content[2].type == "tool_use")
assert(mb.messages[#mb.messages].role == "user", "ends with tool_result user")

local off = { ai_copilot_token = "t", ai_copilot_api_mode = "messages", ai_model = "c",
    ai_request_options = { thinking_budget = 0 } }
local _, oh, ob = copilot.build_request(off, mh, nil, true, {})
assert(ob.thinking == nil and oh["anthropic-beta"] == nil, "thinking_budget=0 disables")

-- mid-stream Anthropic error with no content
local es = copilot.new_state(mcfg)
copilot.process_chunk(ev({ type = "error", error = { type = "overloaded_error", message = "Overloaded" } }), es)
local en, ee = copilot.build_response(es)
assert(en == nil and type(ee) == "string" and ee:find("Overloaded", 1, true), "anthropic error surfaces: " .. tostring(ee))

for _, block in ipairs({{type = "thinking", thinking = ""}, {type = "tool_use", id = "pending", name = "ls"}}) do
    local errored = copilot.new_state(mcfg)
    copilot.process_chunk(ev({type = "content_block_start", index = 0, content_block = block})
        .. ev({type = "error", error = {message = "Overloaded"}}), errored)
    local result, err = copilot.build_response(errored)
    assert(result and not result.tool_calls and err:find("__stream_incomplete__:", 1, true) == 1,
        "started thinking/tool block must not be automatically replayed")
end

-- Partial Messages errors must enter recovery, not normal tool execution.
local partial = copilot.new_state(mcfg)
copilot.process_chunk(table.concat({
    ev({type = "content_block_start", index = 0, content_block = {type = "text", text = ""}}),
    ev({type = "content_block_delta", index = 0, delta = {type = "text_delta", text = "partial"}}),
    ev({type = "content_block_stop", index = 0}),
    ev({type = "error", error = {message = "Overloaded"}}),
}), partial)
local pm, pe = copilot.build_response(partial)
assert(pm.content == "partial" and pe:find("__stream_incomplete__:", 1, true) == 1)
assert(pe:find("Overloaded", 1, true))
local tool_error = copilot.new_state(mcfg)
copilot.process_chunk(table.concat({
    ev({type = "content_block_start", index = 0, content_block = {type = "tool_use", id = "tu-error", name = "ls"}}),
    ev({type = "content_block_stop", index = 0}),
    ev({type = "error", error = {message = "Overloaded"}}),
}), tool_error)
local tm, te = copilot.build_response(tool_error)
assert(tm.tool_calls == nil and te:find("[tools_withheld]", 1, true))
assert(te:find("__stream_incomplete__:", 1, true) == 1)

local runtime = require "agent_runtime"
local executed, ai_calls = 0, 0
local persisted = json.array()
local turn = runtime.run_turn({
    messages = {{role = "user", content = "probe"}},
    config = {agent_max_iterations = 3},
    tools = {{type = "function", ["function"] = {name = "ls"}}},
    call_ai = function()
        ai_calls = ai_calls + 1
        return copilot.build_response(tool_error)
    end,
    is_stopped = function() return false end,
    execute_tool = function() executed = executed + 1; return "{}" end,
    persist_message = function(m) persisted[#persisted + 1] = m end,
    send_event = function() end,
})
assert(turn.stream_incomplete and executed == 0 and ai_calls == 1, "errored Messages tools never execute")
local text_turn, text_err = runtime.run_turn({
    messages = {{role = "user", content = "probe"}}, config = {agent_max_iterations = 3},
    tools = {{type = "function", ["function"] = {name = "ls"}}},
    call_ai = function() return copilot.build_response(partial) end,
    is_stopped = function() return false end,
    execute_tool = function() error("partial text must not execute tools") end,
    persist_message = function(m) persisted[#persisted + 1] = m end,
    send_event = function() end,
})
local found_partial = false
for _, m in ipairs(persisted) do
    if m.role == "assistant" and m.content == "partial" then found_partial = true end
    assert(not m.tool_calls and m.role ~= "tool", "no errored tool rows persisted")
end
assert(text_turn and text_turn.stream_incomplete and found_partial, "partial Messages text is retained for recovery: " .. tostring(text_err))

print("PASS copilot messages mode")
return true

end
