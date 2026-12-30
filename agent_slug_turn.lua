-- agent_slug_turn.lua: site (slug) agent turn loop wrappers
-- (split from handle/api.lua run_slug_agent_core_turn + run_slug_agent_via_chat).
--
-- Wire deps after load (see handle/api.lua):
--   Session / bus:
--     M._DEFAULT_THREAD_ID, M._MAX_RUNNING_THREADS, M._stopped_sessions,
--     M._pending_tool_results, M._active_server_tools, M._CLIENT_TOOLS, M._chat_session,
--     M._normalize_thread_id, M._session_key, M._set_chat_session,
--     M._clear_chat_session, M._count_running_threads_for_slug,
--     M._get_slug_chat_db, M._persist_message, M._message_event_after_persist,
--     M._broadcast_event, M._is_replayable_event, M._prune_stream_generation_events,
--     M._drain_slug_pending_into, M._maybe_broadcast_todo_from_tool
--   AI / tools:
--     M._call_ai_api_streaming, M._execute_tool, M._add_function_calls,
--     M._accumulate_iter_usage, M._mid_loop_compact, M._track_token_usage,
--     M._build_system_prompt, M._get_user_config
--   Utils:
--     M._write_json_file, M._gen_id, M._prepare_history_message
--     M._active_server_tools tracks server tool calls through history flush.
--
-- api.lua keeps interactive agent_chat HTTP; this module owns the shared loop glue.

local json = require "fan.json"
local fan = require "fan"
local ctxpool = require "ctxpool"
local agent_tools = require "agent_tools"
local AgentCompact = require "agent_compact"
local agent_runtime = require "agent_runtime"
local chat_history = require "chat_history"
local H = require "api_helpers"

local M = {}

local function default_thread_id()
    return M._DEFAULT_THREAD_ID
        or (chat_history and chat_history.DEFAULT_THREAD_ID)
        or "main"
end

local function max_running()
    return tonumber(M._MAX_RUNNING_THREADS) or 3
end

--- Shared site-agent AI loop (interactive + background dispatch).
-- Profile differences:
--   background=true  → tools_for background, client tools stub, no pending/fork
--   is_compact       → no tools, no mid compact/pending
--   fork_tool_fns    → main interactive only
function M.core_turn(opts)
    opts = opts or {}
    local user_id = opts.user_id
    local slug = opts.slug
    local tid = opts.thread_id or default_thread_id()
    local session_id = opts.session_id
    local session = opts.session
    local config = opts.config
    local send_event = opts.send_event
    local ch = opts.ch
    local messages = opts.messages
    local site_name = opts.site_name or slug
    local language = opts.language
    local base = opts.base
    local background = opts.background == true
    local is_compact = opts.is_compact == true
    local compact_recovery = opts.compact_recovery == true
    local compact_can_retry = opts.compact_can_retry == true
    local task = opts.task
    local client_tools = opts.client_tools or json.array()
    local user_token = opts.user_token
    local fork_tool_fns = opts.fork_tool_fns
    local is_orphan = opts.is_orphan

    local stopped_sessions = M._stopped_sessions
    local pending_tool_results = M._pending_tool_results
    local CLIENT_TOOLS = M._CLIENT_TOOLS or {}
    local call_ai_api_streaming = M._call_ai_api_streaming
    local execute_tool = M._execute_tool or agent_tools.execute_tool
    local message_event_after_persist = M._message_event_after_persist
    local add_function_calls = M._add_function_calls
    local accumulate_iter_usage = M._accumulate_iter_usage
    local mid_loop_compact = M._mid_loop_compact
    local system_prompt_matches_root_agents = M._system_prompt_matches_root_agents
    local drain_slug_pending_into = M._drain_slug_pending_into
    local maybe_broadcast_todo_from_tool = M._maybe_broadcast_todo_from_tool
    local agent_todo = agent_tools.agent_todo
    local write_json_file = M._write_json_file
    local write_agent_usage = M._write_agent_usage or H.write_agent_usage
    local prepare_history_message = M._prepare_history_message

    if not is_compact and ch and type(drain_slug_pending_into) == "function" then
        drain_slug_pending_into(user_id, slug, messages, ch, send_event, tid)
    end
    local system_prompt_ref = { value = messages[1] and messages[1].content or nil }
    local fork_cut_msg_id = nil

    local tools_list
    if background then
        tools_list = agent_tools.tools_for(user_id, { background = true, thread_id = tid, slug = slug })
    else
        tools_list = agent_tools.tools_for(user_id, { background = false, thread_id = tid, slug = slug })
    end

    local function build_turn_tools()
        if compact_recovery then return nil end
        local base_tools = tools_list or json.array()
        local im_core = package.loaded["im_core"] or require("im_core")
        if im_core and type(im_core.build_turn_tools) == "function" then
            return im_core.build_turn_tools(user_id, base_tools, { thread_id = tid }) or base_tools
        end
        return base_tools
    end

    if not is_compact and ch and type(ch.set_last_system_prompt) == "function" then
        local first = type(messages) == "table" and messages[1] or nil
        if first and first.role == "system" and type(first.content) == "string" and first.content ~= "" then
            local ok_save, save_err = ch:set_last_system_prompt(tid, first.content)
            if not ok_save then
                print("[chat] system prompt snapshot failed: " .. tostring(save_err))
            end
        end
    end

    local todo_updated_this_turn = false
    local todo_reminder_sent = false

    local function persist_msg(msg)
        if not ch then return end
        if type(message_event_after_persist) ~= "function" then return end
        local ev = message_event_after_persist(ch, msg, tid)
        if ev then send_event(ev) end
    end

    local function stopped_now()
        if session_id and type(stopped_sessions) == "table" and stopped_sessions[session_id] then
            return true
        end
        if task and task.cancelled then return true end
        return false
    end

    local result = agent_runtime.run_turn({
        messages = messages,
        config = config,
        send_event = send_event,
        call_ai = call_ai_api_streaming,
        session_id = session_id,
        user_id = user_id,
        slug = slug,
        thread_id = tid,
        ch = ch,
        total_usage = opts.total_usage,
        max_iterations = config and config.agent_max_iterations or 100,
        no_tools = is_compact,
        include_tools_when_no_tools = is_compact,
        emit_length_warning = not background and not is_compact,
        allow_suspicious_tool_arguments = opts.allow_suspicious_tool_arguments == true,
        user_confirmed_tool_arguments = opts.user_confirmed_tool_arguments == true,
        is_stopped = stopped_now,
        clear_stopped = function()
            if session_id and type(stopped_sessions) == "table" then
                stopped_sessions[session_id] = nil
            end
        end,
        get_tools = function()
            -- Compact never executes tools (agent_runtime.no_tools), but its first
            -- request carries the normal schema so the provider can reuse cache.
            return build_turn_tools()
        end,
        persist_message = persist_msg,
        add_function_calls = add_function_calls,
        accumulate_usage = function(total_usage, iter_usage)
            if type(accumulate_iter_usage) == "function" then
                accumulate_iter_usage(total_usage, iter_usage, {
                    user_id = user_id,
                    slug = slug,
                    provider = config.ai_provider_name,
                    model = config.ai_model,
                })
            end
            -- Persist after EVERY model call (not only turn end) so a stop / mid-turn
            -- failure still leaves the current thread's usage fresh for reconnect.
            if base then
                if type(write_agent_usage) == "function" then
                    pcall(write_agent_usage, base, total_usage, tid, ch)
                elseif type(write_json_file) == "function" then
                    local usage_path = H.agent_usage_path(base, tid)
                    if usage_path then pcall(write_json_file, usage_path, total_usage) end
                end
            end
        end,
        prepare_final_assistant = function(h)
            if type(prepare_history_message) == "function" then
                pcall(prepare_history_message, user_id, slug, h)
            end
        end,
        on_ai_error = function()
            -- Suppress only when the caller can actually run the recovery attempt.
            if is_compact and compact_can_retry and not compact_recovery then return false end
            if is_orphan and is_orphan() then return false end
        end,
        on_before_iteration = function(_iter, state)
            if is_compact then return false end
            if type(drain_slug_pending_into) ~= "function" then return false end
            local msgs = (state and state.messages) or messages
            -- Pending is keyed by (user, slug, thread), so a turn only drains its own
            -- thread's queue; background / auto-hook turns share the default thread
            -- with the user, so they must drain as well, not just interactive turns.
            if drain_slug_pending_into(user_id, slug, msgs, ch, send_event, tid) then
                -- Signal the runtime: a user message was injected this iteration.
                return true
            end
            return false
        end,
        should_compact = function(total_usage, cfg, msgs)
            if is_compact or not base then return false end
            -- Leave room for compact output, the next normal response, and safety margin.
            local ctx_len = cfg and cfg.ai_context_length
            local request_output_tokens = cfg and (tonumber(cfg.ai_max_tokens) or 128000) or 128000
            local threshold = AgentCompact.auto_compact_threshold(ctx_len, request_output_tokens)
            if threshold and (total_usage.prompt_tokens or 0) >= threshold then
                return true
            end
            -- Item cap: some providers reject > N messages ("messages exceeds N
            -- items"). Compact at 90% of the cap so the next tool_calls/tool
            -- pair still fits under it.
            local max_items = cfg and tonumber(cfg.ai_max_items)
            if max_items and max_items > 0 and type(msgs) == "table"
               and #msgs >= math.floor(max_items * 0.9) then
                return true
            end
            return false
        end,
        run_compact = function(msgs, state)
            if type(mid_loop_compact) ~= "function" then return msgs end
            return mid_loop_compact(msgs, ch, config, send_event, system_prompt_ref.value, {
                session = session,
                user_id = user_id,
                slug = slug,
                scope = "slug",
                site_name = site_name,
                language = language,
                thread_id = tid,
                tools = build_turn_tools(),
                is_stopped = stopped_now,
            })
        end,
        on_after_compact = function(new_msgs, state)
            system_prompt_ref.value = new_msgs[1] and new_msgs[1].content or system_prompt_ref.value
            if ch and type(ch.set_last_system_prompt) == "function" and system_prompt_ref.value then
                local ok_save, save_err = ch:set_last_system_prompt(tid, system_prompt_ref.value)
                if not ok_save then
                    print("[chat] compact system prompt snapshot failed: " .. tostring(save_err))
                end
            end
            state.total_usage.prompt_tokens = 0
            state.total_usage.completion_tokens = 0
            state.total_usage.total_tokens = 0
            state.total_usage.cached_tokens = 0
            state.total_usage.cache_creation_tokens = 0
            if base then
                if type(write_agent_usage) == "function" then
                    write_agent_usage(base, state.total_usage, tid, ch)
                elseif type(write_json_file) == "function" then
                    local usage_path = H.agent_usage_path(base, tid)
                    if usage_path then write_json_file(usage_path, state.total_usage) end
                end
            end
            -- Keep caller's messages ref in sync when compact replaces the array.
            messages = new_msgs
        end,
        on_tool_calls_prepared = function(ordered_tcs, history_msg, state)
            if fork_tool_fns then
                fork_cut_msg_id = history_msg.id
                state.fork_cut_msg_id = fork_cut_msg_id
            end
        end,
        on_server_tool_start = function(tool_name, tc, state)
            if CLIENT_TOOLS[tool_name] then return false end
            local active = M._active_server_tools
            if type(active) ~= "table" then return end
            local key = tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(tid)
            local entry = active[key]
            if type(entry) ~= "table" then
                entry = { count = 0, sessions = {} }
                active[key] = entry
            end
            entry.sessions = entry.sessions or {}
            local sid = tostring(session_id)
            entry.sessions[sid] = (tonumber(entry.sessions[sid]) or 0) + 1
            entry.count = (tonumber(entry.count) or 0) + 1
            entry.session_id = session_id
            entry.last_tool = tool_name
            entry.last_tool_call_id = tc and tc.id
            entry.started_at = os.time()
            entry.active_tool = {
                id = tc and tc.id,
                name = tool_name,
                arguments = tc and tc["function"] and tc["function"].arguments or "{}",
                started_at = entry.started_at,
            }
        end,
        should_flush_server_tool_batch = function(ordered_tcs, batch, history_msg, state)
            local active = M._active_server_tools
            local key = tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(tid)
            local entry = type(active) == "table" and active[key] or nil
            local interrupted = entry and entry.interrupted_sessions
            return not (interrupted and session_id and interrupted[tostring(session_id)])
        end,
        on_server_tool_batch_flushed = function(ordered_tcs, batch, history_msg, state)
            local active = M._active_server_tools
            if type(active) ~= "table" then return end
            local key = tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(tid)
            local entry = active[key]
            if type(entry) ~= "table" then return end
            local finished = 0
            for _, tc in ipairs(ordered_tcs or {}) do
                local fn = tc["function"] or {}
                if not CLIENT_TOOLS[fn.name] then finished = finished + 1 end
            end
            local sid = tostring(session_id)
            entry.sessions = entry.sessions or {}
            entry.sessions[sid] = math.max(0, (tonumber(entry.sessions[sid]) or 0) - finished)
            if entry.sessions[sid] <= 0 then entry.sessions[sid] = nil end
            entry.count = math.max(0, (tonumber(entry.count) or 0) - finished)
            if entry.count <= 0 then
                active[key] = nil
            else
                entry.active_tool = nil
                entry.started_at = nil
            end
        end,
        execute_tool = function(tool_name, tool_args, ctx)
            local tool_args_str = (ctx and ctx.tool_args_str) or "{}"
            local tc = ctx and ctx.tc
            if CLIENT_TOOLS[tool_name] then
                if background then
                    return json.encode({ ok = true, note = "no client connected" })
                end
                local client_has_tool = false
                for _, ct in ipairs(client_tools) do
                    if ct == tool_name then client_has_tool = true; break end
                end
                if not client_has_tool then
                    return json.encode({ error = "client unavailable" })
                end
                local key = tostring(session_id) .. ":" .. tostring(tc and tc.id)
                if type(pending_tool_results) == "table" then
                    pending_tool_results[key] = nil
                end
                send_event({
                    type = "pending_tool",
                    tool_call_id = tc and tc.id,
                    name = tool_name,
                    arguments = tool_args_str,
                    session_id = session_id,
                    thread_id = tid,
                })
                local waited = 0
                while type(pending_tool_results) == "table"
                    and pending_tool_results[key] == nil
                    and waited < 5 do
                    fan.sleep(0.2)
                    waited = waited + 0.2
                end
                local client_result = type(pending_tool_results) == "table"
                    and pending_tool_results[key] or nil
                if type(pending_tool_results) == "table" then
                    pending_tool_results[key] = nil
                end
                if client_result then
                    return client_result
                end
                return json.encode({
                    error = "client tool timed out waiting for browser result (session_id mismatch, tab not live, or approval not returned)",
                })
            end
            local tool_opts = {
                user_token = user_token,
                user_id = user_id,
                provider_name = config.ai_provider_name,
                context_length = config.ai_context_length,
                thread_id = tid,
                is_stopped = stopped_now,
                session_id = session_id,
                -- Carry tool_call_id so long-running tools (bash) can tag their
                -- process_manager owner for tool-cell right-click Kill.
                tool_call_id = tc and tc.id or nil,
            }
            if fork_tool_fns then
                tool_opts.fork_cut_msg_id = fork_cut_msg_id
                tool_opts.fork_list = fork_tool_fns.fork_list
                tool_opts.fork_create = fork_tool_fns.fork_create
                tool_opts.fork_dispatch = fork_tool_fns.fork_dispatch
                tool_opts.fork_result = fork_tool_fns.fork_result
                tool_opts.fork_delete = fork_tool_fns.fork_delete
            end
            -- IM deliver tools on IM forks (business slug or WA via slug path).
            do
                local im_core = package.loaded["im_core"] or require("im_core")
                if im_core and type(im_core.is_im_tool) == "function"
                    and im_core.is_im_tool(tool_name) then
                    if type(im_core.execute_im_tool) == "function" then
                        local tok_im, res_im = pcall(
                            im_core.execute_im_tool, user_id, tool_name, tool_args,
                            { thread_id = tid })
                        if tok_im then return res_im end
                        return json.encode({ error = tostring(res_im) })
                    end
                end
            end
            local tok, res = pcall(execute_tool, slug, tool_name, tool_args, tool_opts)
            if tok then
                if tool_name == "todo" and tool_args and tool_args.action == "update" then
                    local requested_status = tool_args.status
                    if requested_status == "done" or requested_status == "complete"
                        or requested_status == "completed" then
                        local ok_res, decoded = pcall(json.decode, res)
                        if ok_res and type(decoded) == "table" and decoded.ok == true then
                            todo_updated_this_turn = true
                        end
                    end
                end
                return res
            end
            print("[chat] tool error (" .. tostring(tool_name) .. "): " .. tostring(res))
            return json.encode({ error = tostring(res) })
        end,
        after_each_tool = function(tool_name)
            if type(maybe_broadcast_todo_from_tool) == "function" then
                maybe_broadcast_todo_from_tool(user_id, slug, tool_name, send_event, tid)
            end
        end,
        on_final_text = function(state)
            if not is_compact and not todo_reminder_sent and not todo_updated_this_turn
                and agent_todo and type(agent_todo.current) == "function" then
                local ok_current, current = pcall(agent_todo.current, {
                    user_id = user_id,
                    slug = slug,
                    ch = ch,
                    thread_id = tid,
                })
                if ok_current and type(current) == "table" then
                    todo_reminder_sent = true
                    table.insert(state.messages, {
                        role = "user",
                        content = "Internal completion check: the current task is still marked in_progress. "
                            .. "If this turn completed the task, call todo with action=update, its id, and status=done "
                            .. "before giving the final answer. If it is not complete, continue the work instead.",
                    })
                    return true
                end
            end
            -- Background turns (auto-hook chains, dispatch, IM) share the default
            -- thread with the user's queued messages, so they must drain too.
            if is_compact then return false end
            if type(drain_slug_pending_into) ~= "function" then return false end
            -- Pending follow-up: continue same session.
            return drain_slug_pending_into(user_id, slug, state.messages, ch, send_event, tid)
        end,
        on_stopped_partial = function(msg, state)
            local h = { role = "assistant", content = msg.content }
            if msg.reasoning then h.reasoning = msg.reasoning end
            if msg.reasoning_opaque then h.reasoning_opaque = msg.reasoning_opaque end
            table.insert(state.messages, h)
            persist_msg(h)
        end,
    })

    if session_id and type(stopped_sessions) == "table" then
        stopped_sessions[session_id] = nil
    end
    -- Compact may replace messages array inside runtime; expose final list.
    if result and result.messages then
        messages = result.messages
    end
    return result
end

--- Dispatch entry: load history, optional new user prompt, run core_turn.
--- The asynchronous dispatch path is separate from the tool profile. Callers may
--- pass opts.background; omitted values preserve the legacy background default.
-- task optional; opts may include thread_id (default main). WA tasks stay on main.
-- prompt may be nil/empty when the target thread already has a user turn to continue
-- (e.g. fork_dispatch appended the user message before calling).
function M.via_chat(user_id, slug, prompt, config, task, opts)
    -- Shallow-copy config so parallel dispatches do not clobber _context / provider fields.
    local cfg = {}
    for k, v in pairs(config or {}) do cfg[k] = v end
    config = cfg
    opts = opts or {}

    local DEFAULT_THREAD_ID = default_thread_id()
    local MAX_RUNNING_THREADS_PER_SLUG = max_running()
    local normalize_thread_id = M._normalize_thread_id
    local session_key = M._session_key
    local chat_session = M._chat_session
    local count_running_threads_for_slug = M._count_running_threads_for_slug
    local get_user_config = M._get_user_config
    local build_system_prompt = M._build_system_prompt
    local get_slug_chat_db = M._get_slug_chat_db
    local persist_message = M._persist_message
    local message_event_after_persist = M._message_event_after_persist
    local set_chat_session = M._set_chat_session
    local clear_chat_session = M._clear_chat_session
    local is_replayable_event = M._is_replayable_event
    local prune_stream_generation_events = M._prune_stream_generation_events
    local broadcast_event = M._broadcast_event
    local track_token_usage = M._track_token_usage
    local gen_id = M._gen_id
    local pending_snapshot = M._pending_snapshot

    local raw_tid = opts.thread_id or DEFAULT_THREAD_ID
    local tid, tid_err
    if type(normalize_thread_id) == "function" then
        tid, tid_err = normalize_thread_id(raw_tid)
    else
        tid = raw_tid or DEFAULT_THREAD_ID
    end
    if not tid then return nil, tid_err or "invalid thread_id" end

    local sk = type(session_key) == "function" and session_key(user_id, slug, tid)
        or (tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(tid))
    if type(chat_session) == "table" and chat_session[sk] then
        return nil, "slug '" .. slug .. "' thread '" .. tid .. "' chat session is active, wait for it to complete"
    end
    local n_running = 0
    if type(count_running_threads_for_slug) == "function" then
        n_running = count_running_threads_for_slug(user_id, slug) or 0
    end
    -- Cron agent jobs run on dedicated fork threads and must not compete with
    -- interactive chat for the slug's running-thread budget.
    if not opts.skip_running_check and n_running >= MAX_RUNNING_THREADS_PER_SLUG then
        return nil, "slug '" .. slug .. "' already has " .. MAX_RUNNING_THREADS_PER_SLUG
            .. " running threads (limit)"
    end

    local base = agent_tools.workspace_base(user_id, slug)
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    local site_name = site and site.name or slug

    local uc = type(get_user_config) == "function" and get_user_config(user_id) or {}
    local messages = {}

    local ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
    if not ch then
        return nil, "chat db unavailable"
    end
    local ensured_tid, ensure_err = ch:ensure_thread(tid)
    if not ensured_tid then return nil, ensure_err or "failed to create chat thread" end
    -- A new scheduled turn revives its durable tab; history/reconnect never does.
    if opts.reopen_thread == true and tid ~= DEFAULT_THREAD_ID then
        local visible, visibility_err = ch:make_thread_visible(tid)
        if not visible then return nil, visibility_err or "failed to reopen chat thread" end
    end

    -- System prompt is a stable conversation prefix: reuse the last snapshot so
    -- todo/memory changes (already visible in this conversation's tool history) do
    -- not rebuild the prefix and invalidate provider prompt caching on background /
    -- fork / auto-hook resume turns. Only build fresh when no snapshot exists yet
    -- (first turn) or after a compact replaces the conversation (compact refreshes it).
    local sp
    if opts.reuse_system_prompt then
        sp = opts.system_prompt
        if not sp and type(ch.get_last_system_prompt) == "function" then
            sp = ch:get_last_system_prompt(tid)
        end
    else
        if type(ch.get_last_system_prompt) == "function" then
            sp = ch:get_last_system_prompt(tid)
            if sp and type(system_prompt_matches_root_agents) == "function"
                and not system_prompt_matches_root_agents(sp, user_id, slug)
            then
                sp = nil
            end
        end
        if not sp and type(build_system_prompt) == "function" then
            sp = build_system_prompt(site_name, slug, uc.language, user_id, config.ai_context_length, tid)
        end
    end
    if opts.fork_mode == true then
        local fork_tip = "\n\n## Fork execution mode\n"
            .. "You are running as a fork sub-agent. Do not create another fork. "
            .. "Complete the assigned task and return a concise result to the parent agent."
        if not sp or not sp:find("## Fork execution mode", 1, true) then
            sp = (sp or "") .. fork_tip
        end
        if type(ch.set_last_system_prompt) == "function" and sp and sp ~= "" then
            ch:set_last_system_prompt(tid, sp)
        end
    end
    table.insert(messages, { role = "system", content = sp or "" })

    local hdata = ch:load_for_ai(tid)
    if hdata then
        -- Sanity: DB rows can carry a dangling assistant tool_calls whose tool
        -- rows never landed (crash / kill / racy Stop). Feeding that raw to the
        -- LLM triggers "tool_calls / tool messages don't match" 400s. Mirror
        -- the filter+repair pass the main handler runs before core_turn.
        local ok_ac, ac = pcall(require, "agent_compact")
        if ok_ac and type(ac.filter_and_repair_history_messages) == "function" then
            hdata = ac.filter_and_repair_history_messages(hdata) or hdata
        end
        for _, msg in ipairs(hdata) do
            table.insert(messages, msg)
        end
    end

    -- When prompt is provided, append as new user turn. Persist + broadcast are
    -- done together below via message_event_after_persist (which itself persists),
    -- once send_event is ready — mirrors the manual send path so the user bubble
    -- renders live. fork_dispatch may already have persisted the user message;
    -- pass prompt=nil then.
    local appended_user_msg = nil
    if type(prompt) == "string" and prompt ~= "" then
        appended_user_msg = { role = "user", content = prompt, thread_id = tid }
        table.insert(messages, appended_user_msg)
        if type(message_event_after_persist) ~= "function"
            and type(persist_message) == "function" then
            -- Fallback: no event helper injected, at least persist the row.
            persist_message(ch, appended_user_msg, tid)
            appended_user_msg = nil
        end
    end

    -- Keep the runtime session stable for a reused dispatch thread. This prevents
    -- reconnects and repeated tasks from looking like new dispatch tabs.
    local session_id = "dispatch_" .. tostring(tid)
    config._context = slug .. "/" .. session_id
    local session = { id = session_id, event_buffer = {}, thread_id = tid }
    if type(set_chat_session) == "function" then
        set_chat_session(user_id, slug, session, tid)
    elseif type(chat_session) == "table" then
        chat_session[sk] = session
    end

    local function is_orphan()
        if type(chat_session) ~= "table" then return false end
        return chat_session[sk] ~= session
    end

    local function send_event(event_data)
        if type(event_data) == "table" and event_data.thread_id == nil then
            event_data.thread_id = tid
        end
        -- Optional external event sink (overrides default site-bus broadcast).
        if opts.send_event then
            opts.send_event(event_data)
            return
        end
        if is_orphan() then return end
        local evt_str = "data: " .. json.encode(event_data) .. "\n\n"
        -- Only non-durable stream/control events are replayed; messages re-read from DB.
        if type(is_replayable_event) == "function" and is_replayable_event(event_data)
            and not (event_data.type == "connected" and event_data.thread_visible == true) then
            table.insert(session.event_buffer, evt_str)
        elseif type(event_data) == "table" and event_data.type == "message" and event_data.role == "assistant" then
            -- Generation is durable; drop stream chunks so reconnect does not re-type reasoning.
            if type(prune_stream_generation_events) == "function" then
                prune_stream_generation_events(session)
            end
        end
        if type(broadcast_event) == "function" then
            broadcast_event(user_id, slug, evt_str)
        end
    end

    send_event({ type = "connected", session_id = session_id, thread_id = tid,
        thread_visible = (opts.reopen_thread == true and tid ~= DEFAULT_THREAD_ID) or nil })

    -- Persist + broadcast the appended user turn (auto-hook / drained-pending /
    -- dispatch) so clients render its bubble live, matching the manual send path.
    -- message_event_after_persist persists the row then returns the event;
    -- send_event handles orphan filtering.
    if appended_user_msg and type(message_event_after_persist) == "function" then
        local ev = message_event_after_persist(ch, appended_user_msg, tid)
        if ev then send_event(ev) end
    end

    -- Dispatch is asynchronous by default, but the caller may preserve the
    -- originating turn profile (for example, an auto-hook continuation).
    local background = opts.background
    if background == nil then background = true end

    local turn = M.core_turn({
        user_id = user_id,
        slug = slug,
        thread_id = tid,
        session_id = session_id,
        session = session,
        config = config,
        send_event = send_event,
        ch = ch,
        messages = messages,
        site_name = site_name,
        language = uc.language,
        base = base,
        background = background,
        task = task,
        client_tools = opts.client_tools,
        fork_tool_fns = opts.fork_tool_fns,
        is_orphan = is_orphan,
    })
    messages = (turn and turn.messages) or messages
    local total_usage = (turn and turn.total_usage) or {
        prompt_tokens = 0, completion_tokens = 0, total_tokens = 0,
    }
    local last_content = (turn and turn.last_content) or ""
    local max_iterations = (turn and turn.max_iterations) or (config.agent_max_iterations or 100)

    if is_orphan() then
        -- Stop API clears the chat session immediately for UI recovery. That makes
        -- this background turn an orphan before normal cleanup below, but auto-hook
        -- still needs an explicit "cancelled" return to stop its chain.
        if (turn and turn.was_stopped) or (task and task.cancelled) then
            return nil, "cancelled"
        end
        return last_content
    end


    -- AI failure: mirror old path (done + track + clear, then error return).
    -- Order matters: send_event() is a no-op once clear_chat_session() has
    -- removed our session from chat_session (is_orphan() would return true),
    -- so the "done" event must be broadcast BEFORE clearing. Auto-hook chains
    -- depend on the done frame reaching subscribed SSE clients.
    if turn and turn.ai_error then
        local err_done = {
            type = "done", final = true, usage = total_usage,
            provider = config.ai_provider_display or config.ai_provider_name,
            model = config.ai_model,
            last_id = ch:last_id(tid), thread_id = tid,
        }
        if type(pending_snapshot) == "function" then
            local p = pending_snapshot(sk)
            if p then err_done.pending = p end
        end
        send_event(err_done)
        total_usage.inc_turn = true
        if type(track_token_usage) == "function" then
            track_token_usage(user_id, config.ai_provider_name, config.ai_model, total_usage, slug)
        end
        if type(clear_chat_session) == "function" then
            clear_chat_session(user_id, slug, tid)
        end
        return nil, turn.ai_error
    end

    local done_evt = {
        type = "done", final = true, usage = total_usage,
        provider = config.ai_provider_display or config.ai_provider_name,
        model = config.ai_model,
        prompt_cache_ttl = tonumber(config.ai_prompt_cache_ttl or config.prompt_cache_ttl
            or (type(config.ai_request_options) == "table" and config.ai_request_options.prompt_cache_ttl)) or nil,
        last_id = ch:last_id(tid), thread_id = tid,
    }
    if type(pending_snapshot) == "function" then
        local p = pending_snapshot(sk)
        if p then done_evt.pending = p end
    end
    send_event(done_evt)
    total_usage.inc_turn = true
    if type(track_token_usage) == "function" then
        track_token_usage(user_id, config.ai_provider_name, config.ai_model, total_usage, slug)
    end
    if type(M._schedule_expiry_compact) == "function" and not (task and task.cancelled) then
        M._schedule_expiry_compact(user_id, slug, tid, config, total_usage)
    end
    if type(clear_chat_session) == "function" then
        clear_chat_session(user_id, slug, tid)
    end

    -- User pressed Stop mid-turn: run_turn reports was_stopped (and already cleared
    -- the stop flag). Surface it as "cancelled" so the auto-hook chain in
    -- api_agent_chat treats it as explicit user intervention and stops looping —
    -- was_stopped alone (without this) would fall through to a normal last_content
    -- return, letting auto-hook fire the next message despite the Stop.
    if (turn and turn.was_stopped) or (task and task.cancelled) then
        return nil, "cancelled"
    end
    if turn and turn.hit_max_iterations then
        return nil, "Reached max iterations (" .. max_iterations .. "), task incomplete"
    end
    return last_content
end

-- Historical names used by api.lua call sites / fork tools wire.
M.run_slug_agent_core_turn = M.core_turn
M.run_slug_agent_via_chat = M.via_chat

return M
