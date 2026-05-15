local AgentCompact = require "agent_compact"

return function()

assert(AgentCompact.compact_output_tokens(262144) == 16384,
    "large contexts must cap compact output budget")
assert(AgentCompact.compact_output_tokens(10000) == 800,
    "compact output budget should use the configured context ratio")
assert(AgentCompact.compact_output_tokens(nil) == 4096,
    "compact output budget needs a safe fallback without context")
local compact_threshold_262k = AgentCompact.auto_compact_threshold(262144)
assert(compact_threshold_262k == 243139,
    "auto compact threshold must reserve output budget and safety margin")
local compact_threshold_with_64k_request = AgentCompact.auto_compact_threshold(262144, 64000)
assert(compact_threshold_with_64k_request == 195523,
    "auto compact threshold must reserve the larger of compact and normal output budgets")
assert(198145 >= compact_threshold_with_64k_request,
    "a 198145-token prompt must compact before requesting 64000 output tokens")
assert(AgentCompact.auto_compact_threshold(262144, 32000) == 227523,
    "threshold must reserve the larger normal output budget")
assert(AgentCompact.auto_compact_threshold(262144, nil) == compact_threshold_262k,
    "missing request output budget must preserve the compact-only fallback")

local calls = {}
local attempt = 0
AgentCompact._call_ai_api_streaming = function(config, messages, tools)
    attempt = attempt + 1
    table.insert(calls, {config = config, messages = messages, tools = tools})
    if attempt == 1 then
        return nil
    end
    return {content = "summary"}
end

local tools = {{["function"] = {name = "read_file"}}}
local original = {
    {role = "system", content = "stable system"},
    {role = "user", content = "old request"},
    {role = "assistant", content = "old tool turn", tool_calls = {{id = "tc1"}}},
    {role = "tool", tool_call_id = "tc1", content = "old result"},
    {role = "user", content = "latest request"},
}

local replaced = false
local fake_ch = {
    count = function() return 0 end,
    build_json_array = function() return "[]" end,
    replace_all = function() replaced = true end,
}

local result = AgentCompact.do_compact(
    original,
    fake_ch,
    {ai_context_length = 1000},
    nil,
    {thread_id = "main", tools = tools}
)
assert(result and result[1].content == "summary", "recovery compact should succeed")
assert(calls[1] and calls[1].tools == tools, "first compact attempt must preserve tools")
assert(calls[2] and calls[2].tools == nil, "recovery compact attempt must omit tools")
assert(calls[1].config.ai_max_tokens == 80,
    "compact request must use its dedicated output budget")
assert(calls[2].config.ai_max_tokens == 80,
    "compact recovery must keep its dedicated output budget")
assert(original[3].tool_calls ~= nil, "failed first attempt must not mutate original history")
assert(replaced, "conversation replacement occurs only after a successful compact")

-- Mid-loop compact must summarize with the exact old system prefix, then rebuild
-- dynamic memory/todo context only for the continuation request.
local compact_prefix
AgentCompact._call_ai_api_streaming = function(_, messages)
    compact_prefix = messages[1] and messages[1].content
    return {content = "mid-loop summary"}, nil, nil, {
        prompt_tokens = 80,
        completion_tokens = 12,
        total_tokens = 92,
        cached_tokens = 64,
        cache_creation_tokens = 8,
    }
end
AgentCompact._build_system_prompt = function()
    return "rebuilt system with latest todo"
end
local mid_result, mid_usage = AgentCompact.mid_loop(
    {
        {role = "system", content = "exact previous request system"},
        {role = "user", content = "work"},
    },
    fake_ch,
    {ai_context_length = 1000},
    nil,
    "exact previous request system",
    {user_id = 1, slug = "test", thread_id = "main"}
)
assert(compact_prefix == "exact previous request system",
    "compact request must preserve the previous model request prefix")
assert(mid_result and mid_result[1] and mid_result[1].content == "rebuilt system with latest todo",
    "continuation must receive the rebuilt dynamic system prompt")
assert(mid_usage and mid_usage.cached_tokens == 64 and mid_usage.cache_creation_tokens == 8,
    "compact usage must preserve provider cache fields")

local _, _, mid_duration = AgentCompact.mid_loop(
    {{role = "system", content = "system"}, {role = "user", content = "work"}},
    fake_ch,
    {ai_context_length = 1000},
    nil,
    "system",
    {user_id = 1, slug = "test", thread_id = "main"}
)
assert(type(mid_duration) == "number", "compact must return request duration for tok/s")

local AgentRuntime = require "agent_runtime"
local executed = false
local sent_tools = nil
local runtime_result = AgentRuntime.run_turn({
    messages = {
        {role = "system", content = "runtime exact system"},
        {role = "user", content = "compact"},
    },
    config = {agent_max_iterations = 1},
    send_event = function() end,
    call_ai = function(_, _, request_tools)
        sent_tools = request_tools
        return {
            role = "assistant",
            content = "summary",
            tool_calls = {{id = "tc2", ["function"] = {name = "read_file", arguments = "{}"}}},
        }, nil, "tool_calls", {
            prompt_tokens = 80,
            completion_tokens = 12,
            total_tokens = 92,
            cached_tokens = 64,
            cache_creation_tokens = 8,
        }
    end,
    is_stopped = function() return false end,
    execute_tool = function()
        executed = true
        return "unexpected"
    end,
    get_tools = function() return tools end,
    no_tools = true,
    include_tools_when_no_tools = true,
    max_iterations = 1,
})
assert(sent_tools == tools, "compact runtime must send schemas for cache stability")
assert(not executed, "compact runtime must never execute tools")
assert(runtime_result and runtime_result.done, "compact runtime should finish as text")
assert(runtime_result.last_usage and runtime_result.last_usage.prompt_tokens == 80,
    "compact runtime must expose the last provider usage for durable history")

local lfs = require "lfs"
local ChatHistory = require "chat_history"
local tmp_dir = os.tmpname() .. "_compact_prompt"
os.remove(tmp_dir)
assert(lfs.mkdir(tmp_dir), "create compact prompt temp directory")
local prompt_ch = ChatHistory.open_slug(tmp_dir)
assert(prompt_ch:set_last_system_prompt("main", "persisted exact system"),
    "system prompt snapshot should persist")
assert(prompt_ch:get_last_system_prompt("main") == "persisted exact system",
    "system prompt snapshot should round-trip")
prompt_ch:release()
os.remove(tmp_dir .. "/.chat.db-wal")
os.remove(tmp_dir .. "/.chat.db-shm")
os.remove(tmp_dir .. "/.chat.db")
lfs.rmdir(tmp_dir)

-- Compact must hydrate path images exactly like normal turns, otherwise the
-- request prefix diverges at the first image message and the provider cache
-- misses from there on.
do
    local media_store = require "media_store"
    local orig_hydrate = media_store.hydrate_messages
    local seen_args = nil
    media_store.hydrate_messages = function(msgs, uid, slug)
        seen_args = {uid = uid, slug = slug}
        local out = {}
        for i, m in ipairs(msgs) do
            if type(m.content) == "table" then
                out[i] = {role = m.role, content = {{type = "image", path = "media/x.png", data = "QUJD"}}}
            else
                out[i] = m
            end
        end
        return out
    end
    local sent = nil
    AgentCompact._call_ai_api_streaming = function(_, messages)
        sent = messages
        return {content = "summary"}
    end
    local img_msgs = {
        {role = "system", content = "sys"},
        {role = "user", content = {{type = "image", path = "media/x.png"}}},
        {role = "assistant", content = "ok"},
    }
    local res = AgentCompact.call_once(img_msgs, {}, nil, "budget", nil, nil,
        {user_id = 7, slug = "demo"})
    media_store.hydrate_messages = orig_hydrate
    assert(res and res[1].content == "summary", "compact with images should succeed")
    assert(seen_args and seen_args.uid == 7 and seen_args.slug == "demo",
        "compact must hydrate with the caller's user/slug")
    assert(sent[2].content[1].data == "QUJD",
        "compact request must carry hydrated image data, not path placeholders")
    assert(img_msgs[2].content[1].data == nil, "hydration must not mutate stored history")
    assert(sent[#sent].role == "user" and type(sent[#sent].content) == "string",
        "compact prompt must stay last")
end

print("PASS compact cache prefix, dynamic rebuild split, snapshot persistence, recovery, image hydration, and no-tool execution")
return true

end
