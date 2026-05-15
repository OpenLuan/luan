-- agent_ws_turn.lua: workspace-agent tool dispatch + core turn loop
-- (split from handle/api.lua make_ws_execute_tool + run_ws_agent_core_turn).
--
-- Wire deps in handle/api.lua after session/bus helpers exist:
--   M._SITE_AGENT_CLIENT_TOOLS, M._pending_tool_results, M._stopped_sessions,
--   M._fallback_client_tool, M._WS_AGENT_TOOLS, M._im_turn_sinks,
--   M._call_ai_api_streaming, M._accumulate_iter_usage, M._add_function_calls,
--   M._mid_loop_compact, M._message_event_after_persist, M._broadcast_tasks_status,
--   M._WORKSPACES, M._write_json_file
-- Optional: M._ws_agent, M._drain_slug_pending_into (interactive mid-turn pending)

local json = require "fan.json"
local fan = require "fan"
local agent_runtime = require "agent_runtime"
local im_core = require "im_core"
local ui_runtime = require "ui_runtime"
local H = require "api_helpers"

local M = {}

local function ws_agent_mod()
    return M._ws_agent or require("workspace_agent")
end

--- Shared WA tool dispatcher (interactive + auto-turn).
-- Client tools wait on browser; canvas tools may fall back when the tab is gone.
function M.make_execute_tool(session, session_id)
    local SITE_AGENT_CLIENT_TOOLS = M._SITE_AGENT_CLIENT_TOOLS or {}
    local pending_tool_results = M._pending_tool_results
    local fallback_client_tool = M._fallback_client_tool
    local ws_agent = ws_agent_mod()

    return function(tool_name, tool_args, ctx)
        local tool_args_str = (ctx and ctx.tool_args_str) or "{}"
        local tc = ctx and ctx.tc
        local tool_result
        if SITE_AGENT_CLIENT_TOOLS[tool_name] then
            local key = tostring(session_id) .. ":" .. tostring(tc and tc.id)
            if type(pending_tool_results) == "table" then
                pending_tool_results[key] = nil
            end
            local send_ev = session and session._send_event
            if send_ev then
                send_ev({
                    type = "pending_tool",
                    tool_call_id = tc and tc.id,
                    name = tool_name,
                    arguments = tool_args_str,
                    session_id = session_id,
                })
            end
            local waited = 0
            while (not pending_tool_results or pending_tool_results[key] == nil) and waited < 5 do
                fan.sleep(0.2)
                waited = waited + 0.2
            end
            tool_result = pending_tool_results and pending_tool_results[key]
            if not tool_result then
                if type(fallback_client_tool) == "function" then
                    tool_result = fallback_client_tool(session.user_id, tool_name, tool_args)
                end
                tool_result = tool_result
                    or json.encode({ error = "client may have disconnected (browser closed, network lost, etc.)" })
            end
            if type(pending_tool_results) == "table" then
                pending_tool_results[key] = nil
            end
        elseif im_core.is_im_tool(tool_name) then
            local im_tid = (session and session.thread_id) or nil
            tool_result = im_core.execute_im_tool(session.user_id, tool_name, tool_args, {
                thread_id = im_tid,
            })
        else
            local tok, res = pcall(ws_agent.execute_tool, tool_name, tool_args, session)
            if tok then
                tool_result = res
            else
                tool_result = json.encode({ error = tostring(res) })
                print("[ws-agent] tool error (" .. tostring(tool_name) .. "): " .. tostring(res))
            end
        end
        if tool_name == "reload_page" then
            local running = json.array()
            for _, t in pairs(session.pending_tasks or {}) do
                if t.status == "running" then
                    table.insert(running, { id = t.id, slug = t.slug, status = "running" })
                end
            end
            if #running > 0 then
                tool_result = json.encode({
                    ok = true,
                    running_tasks = running,
                    note = "These tasks are still running — their results are not yet available.",
                })
            end
        end
        return tool_result
    end
end

--- Shared workspace-agent turn body (interactive + auto/IM).
-- opts.persist, emit_length_warning, on_before_iteration, log_tools, thread_id
function M.core_turn(opts)
    opts = opts or {}
    local user_id = opts.user_id
    local session = opts.session
    local session_id = opts.session_id or (session and session.id)
    local config = opts.config
    local send_event = opts.send_event
    local ch = opts.ch
    local messages = opts.messages
    local language = opts.language
    local thread_id = opts.thread_id
        or (session and session.thread_id)
        or nil
    local persist = opts.persist ~= false
    local emit_length_warning = opts.emit_length_warning
    if emit_length_warning == nil then emit_length_warning = true end
    local log_label = opts.log_label or "WA"

    local stopped_sessions = M._stopped_sessions
    local function stopped_now()
        return session_id and type(stopped_sessions) == "table" and stopped_sessions[session_id]
    end

    -- Same stop set as site agents (session_id → true).
    local WS_AGENT_TOOLS = M._WS_AGENT_TOOLS
    local im_turn_sinks = M._im_turn_sinks or {}
    local call_ai_api_streaming = M._call_ai_api_streaming
    local accumulate_iter_usage = M._accumulate_iter_usage
    local add_function_calls = M._add_function_calls
    local mid_loop_compact = M._mid_loop_compact
    local message_event_after_persist = M._message_event_after_persist
    local broadcast_tasks_status = M._broadcast_tasks_status
    local drain_slug_pending_into = M._drain_slug_pending_into
    local WORKSPACES = M._WORKSPACES or ((documentRoot or "/root/") .. "workspaces")
    local write_json_file = M._write_json_file or function(path, data)
        return H.write_json_file(path, data)
    end
    local write_agent_usage = M._write_agent_usage or H.write_agent_usage

    if session then
        session._send_event = send_event
        if thread_id and session.thread_id == nil then
            session.thread_id = thread_id
        end
        -- Expose provider context_length so memory tool budget uses the real
        -- 1%-of-context budget (not the tiny DEFAULT_BUDGET fallback).
        if config and config.ai_context_length and session.ai_context_length == nil then
            session.ai_context_length = config.ai_context_length
        end
    end

    if persist and ch and type(drain_slug_pending_into) == "function" then
        drain_slug_pending_into(user_id, "__workspace_agent__", messages, ch, send_event, thread_id)
    end
    -- IM fork: ensure peer ctx + capability block once (callers may already have appended).
    if type(messages) == "table" and type(messages[1]) == "table"
        and messages[1].role == "system" and type(im_core.append_im_capability) == "function" then
        local sys, _ = im_core.append_im_capability(messages[1].content, user_id, thread_id)
        messages[1].content = sys
    end

    if ch and thread_id and type(messages) == "table"
        and type(messages[1]) == "table"
        and messages[1].role == "system"
        and type(messages[1].content) == "string"
        and messages[1].content ~= ""
        and type(ch.set_last_system_prompt) == "function" then
        ch:set_last_system_prompt(thread_id, messages[1].content)
    end

    local system_prompt_ref = { value = messages[1] and messages[1].content or nil }

    local function build_turn_tools()
        local turn_tools, tool_src = im_core.build_turn_tools(user_id, WS_AGENT_TOOLS, {
            thread_id = thread_id,
        })
        return turn_tools, tool_src
    end

    local function persist_msg(msg)
        if not persist or not ch then return end
        if type(message_event_after_persist) ~= "function" then return end
        if type(msg) == "table" and thread_id and msg.thread_id == nil then
            msg.thread_id = thread_id
        end
        local ev = message_event_after_persist(ch, msg, thread_id)
        if ev then send_event(ev) end
    end

    local result = agent_runtime.run_turn({
        messages = messages,
        config = config,
        send_event = send_event,
        call_ai = call_ai_api_streaming,
        is_stopped = function()
            return session_id and type(stopped_sessions) == "table" and stopped_sessions[session_id]
        end,
        clear_stopped = function()
            if session_id and type(stopped_sessions) == "table" then
                stopped_sessions[session_id] = nil
            end
        end,
        session_id = session_id,
        user_id = user_id,
        slug = "__workspace_agent__",
        ch = persist and ch or nil,
        skip_persist_tool_assistant = not persist,
        persist_message = persist and persist_msg or nil,
        emit_length_warning = emit_length_warning,
        allow_suspicious_tool_arguments = opts.allow_suspicious_tool_arguments == true,
        user_confirmed_tool_arguments = opts.user_confirmed_tool_arguments == true,
        max_iterations = config and config.agent_max_iterations or 100,
        get_tools = function(iteration, state)
            local turn_tools, tool_src = build_turn_tools()
            if iteration == 1 and opts.log_tools ~= false then
                local names = {}
                for _, t in ipairs(turn_tools or {}) do
                    local fn = t["function"] or t
                    if type(fn) == "table" and fn.name then table.insert(names, fn.name) end
                end
                if opts.tool_log_extra then
                    print(string.format(
                        "[im] %s tools profile=%s thread=%s %sn=%d names=%s",
                        log_label, tostring(tool_src), tostring(thread_id),
                        opts.tool_log_extra(tool_src) or "",
                        #turn_tools, table.concat(names, ",")))
                else
                    print(string.format(
                        "[im] %s tools profile=%s thread=%s n=%d names=%s",
                        log_label, tostring(tool_src), tostring(thread_id),
                        #turn_tools, table.concat(names, ",")))
                end
            end
            if iteration == 1 and tool_src == "im" then
                local sink = im_turn_sinks[user_id]
                if type(sink) == "table" and type(sink.on_progress) == "function" then
                    pcall(sink.on_progress, "start")
                end
            end
            state._tool_src = tool_src
            return turn_tools
        end,
        execute_tool = M.make_execute_tool(session, session_id),
        on_server_tool_start = function(tool_name)
            local client_tools = M._SITE_AGENT_CLIENT_TOOLS or {}
            if client_tools[tool_name] then return false end
            return true
        end,
        accumulate_usage = function(total_usage, iter_usage)
            if type(accumulate_iter_usage) == "function" then
                accumulate_iter_usage(total_usage, iter_usage, {
                    user_id = user_id,
                    slug = "__workspace_agent__",
                    provider = config.ai_provider_name,
                    model = config.ai_model,
                })
            end
            -- Persist after EVERY model call so stop / mid-turn failure still
            -- leaves the root usage file fresh for reconnect / site switch.
            local ubase_acc = WORKSPACES .. "/" .. tostring(user_id) .. "/__workspace_agent__"
            if type(write_agent_usage) == "function" then
                pcall(write_agent_usage, ubase_acc, total_usage, thread_id, ch)
            else
                pcall(write_json_file, ubase_acc .. "/.agent_usage.json", total_usage)
            end
        end,
        add_function_calls = add_function_calls,
        prepare_final_assistant = function(h)
            pcall(ui_runtime.prepare_history_message, user_id, "__workspace_agent__", h)
        end,
        on_before_iteration = function(iteration, state)
            if opts.on_before_iteration then
                pcall(opts.on_before_iteration, iteration, state)
            end
            local injected = false
            -- Interactive: same pending drain as site agent (queued while busy).
            if persist and type(drain_slug_pending_into) == "function" then
                local msgs = (state and state.messages) or messages
                injected = drain_slug_pending_into(user_id, "__workspace_agent__", msgs, ch, send_event, thread_id)
            end
            local sink = im_turn_sinks[user_id]
            if type(sink) == "table" and type(sink.on_progress) == "function" then
                pcall(sink.on_progress, "thinking")
            end
            return injected
        end,
        run_compact = function(msgs, state)
            if type(mid_loop_compact) ~= "function" then return msgs end
            local compact_tools = build_turn_tools()
            return mid_loop_compact(msgs, ch, config, send_event, system_prompt_ref.value, {
                session = session,
                user_id = user_id,
                slug = "__workspace_agent__",
                scope = "workspace",
                language = language,
                thread_id = thread_id,
                tools = compact_tools,
                is_stopped = stopped_now,
            })
        end,
        on_after_compact = function(new_msgs, state)
            -- mid_loop (scope=workspace) already runs append_im_capability.
            system_prompt_ref.value = new_msgs[1] and new_msgs[1].content or system_prompt_ref.value
            state.total_usage.prompt_tokens = 0
            state.total_usage.completion_tokens = 0
            state.total_usage.total_tokens = 0
            state.total_usage.cached_tokens = 0
            state.total_usage.cache_creation_tokens = 0
            local ubase_mid = WORKSPACES .. "/" .. tostring(user_id) .. "/__workspace_agent__"
            if type(write_agent_usage) == "function" then
                write_agent_usage(ubase_mid, state.total_usage, thread_id, ch)
            else
                write_json_file(ubase_mid .. "/.agent_usage.json", state.total_usage)
            end
        end,
        after_each_tool = function(tool_name, tool_result, ctx, state)
            if (tool_name == "dispatch_agent_task" or tool_name == "cancel_task")
                and type(broadcast_tasks_status) == "function" then
                broadcast_tasks_status(user_id)
            end
        end,
        on_final_text = function(state)
            -- Interactive only (persist=true). Auto/IM turns keep notification queue path.
            if not persist or type(drain_slug_pending_into) ~= "function" then return false end
            return drain_slug_pending_into(
                user_id, "__workspace_agent__", state.messages, ch, send_event, thread_id)
        end,
        on_stopped_partial = function(msg, state)
            local h = { role = "assistant", content = msg.content }
            if msg.reasoning then h.reasoning = msg.reasoning end
            if msg.reasoning_opaque then h.reasoning_opaque = msg.reasoning_opaque end
            table.insert(state.messages, h)
            if persist then persist_msg(h) end
        end,
    })

    if session then
        session._send_event = nil
    end
    if session_id and type(stopped_sessions) == "table" then
        stopped_sessions[session_id] = nil
    end
    return result
end

return M
