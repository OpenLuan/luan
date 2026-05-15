-- Regression: a user message queued while a turn runs must survive the iteration
-- it is injected into, even when auto mid-loop compact would fire in that very
-- iteration (compact replaces the whole history, so the fresh message would be
-- silently dropped).
--
-- Covers the agent_runtime.run_turn contract:
--   on_before_iteration(iter, state) -> truthy  =>  skip should_compact/run_compact
--                                 this iteration.
local AgentRuntime = require "agent_runtime"

local function base_opts(overrides)
    local ai_calls = 0
    local opts = {
        messages = {
            { role = "system", content = "system prompt" },
            { role = "user", content = "first request" },
        },
        config = { agent_max_iterations = 8 },
        send_event = function() end,
        call_ai = function()
            ai_calls = ai_calls + 1
            if ai_calls == 1 then
                return {role="assistant",tool_calls={{id="pending_fixture",type="function",
                    ["function"]={name="fixture",arguments="{}"}}}},nil,"tool_calls",nil
            end
            return { role = "assistant", content = "assistant reply" }, nil, "stop", nil
        end,
        is_stopped = function() return false end,
        execute_tool = function() return "{}" end,
    }
    for k, v in pairs(overrides or {}) do opts[k] = v end
    return opts
end

-- Iteration 1 emits a tool call so iteration 2 reaches the pending/compact hook.

local function compact_result()
    return {
        { role = "system", content = "compact summary" },
        { role = "user", content = "continue" },
    }
end

local function count_user(msgs, text)
    local n = 0
    for _, m in ipairs(msgs or {}) do
        if m.role == "user" and m.content == text then n = n + 1 end
    end
    return n
end

return function()
    -- Case 1: the hook reports an injected queued message -> compact must be skipped
    -- and the injected message must still be in the conversation afterwards.
    local compact_calls = 0
    local compact_checked = 0
    local injected = false
    local result = AgentRuntime.run_turn(base_opts({
        on_before_iteration = function(iter, state)
            if iter == 2 then
                table.insert(state.messages, { role = "user", content = "queued message" })
                injected = true
                return true
            end
            return false
        end,
        should_compact = function() compact_checked = compact_checked + 1; return true end,
        run_compact = function()
            compact_calls = compact_calls + 1
            return compact_result()
        end,
    }))

    assert(injected, "test setup: the pending hook must inject on iteration 2")
    assert(result and result.done, "turn must finish normally")
    assert(result.iterations == 2,
        "turn must run exactly two iterations, got " .. tostring(result and result.iterations))
    assert(compact_calls == 0,
        "auto compact must be skipped on the iteration that injected a queued message")
    assert(compact_checked == 0,
        "should_compact must not even be consulted on the injection iteration")
    assert(count_user(result.messages, "queued message") == 1,
        "the injected queued message must survive the turn")

    -- Case 2: nothing drained (hook returns false/nil, as the workspace-agent turn
    -- does) -> auto compact must keep working exactly as before.
    for _, hook_return in ipairs({ "false", "nil" }) do
        local compact_calls_2 = 0
        local value = hook_return == "false" and false or nil
        local result_2 = AgentRuntime.run_turn(base_opts({
            on_before_iteration = function() return value end,
            should_compact = function() return true end,
            run_compact = function()
                compact_calls_2 = compact_calls_2 + 1
                return compact_result()
            end,
        }))

        assert(compact_calls_2 == 1,
            "auto compact must still run when nothing was injected (hook -> " .. hook_return .. ")")
        assert(result_2 and result_2.messages[2] and result_2.messages[2].content == "continue",
            "the compacted history must be the live history after compact (hook -> " .. hook_return .. ")")
        assert(count_user(result_2.messages, "first request") == 0,
            "the compacted history must replace the old conversation (hook -> " .. hook_return .. ")")
    end

    -- Case 3: control that documents the bug this guards against. If the hook
    -- injects a queued message but reports nothing (the pre-fix background-turn
    -- behavior), the same-iteration auto compact replaces the history and the
    -- fresh message is silently destroyed — this is what returning true prevents.
    local compact_calls_3 = 0
    local result_3 = AgentRuntime.run_turn(base_opts({
        on_before_iteration = function(iter, state)
            if iter == 2 then
                table.insert(state.messages, { role = "user", content = "queued message" })
            end
            return nil
        end,
        should_compact = function() return true end,
        run_compact = function()
            compact_calls_3 = compact_calls_3 + 1
            return compact_result()
        end,
    }))

    assert(compact_calls_3 == 1,
        "control: compact still fires when the hook does not report the injection")
    assert(count_user(result_3.messages, "queued message") == 0,
        "control: without the signal the injected message is destroyed by compact")
end
