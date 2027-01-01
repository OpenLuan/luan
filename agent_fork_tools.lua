-- agent_fork_tools.lua: main-thread fork collaboration tool closures
-- (split from handle/api.lua build_fork_tool_closures).
--
-- Wire deps after load (see handle/api.lua):
--   M._DEFAULT_THREAD_ID, M._MAX_RUNNING_THREADS,
--   M._normalize_thread_id, M._get_chat_session, M._clear_chat_session,
--   M._count_running_threads_for_slug, M._persist_message, M._broadcast_event,
--   M._clear_slug_pending, M._stopped_sessions (shared table),
--   M._run_slug_agent_via_chat
--
-- Only built for interactive main; WA/cron/forks leave closures nil → "unavailable".

local json = require "fan.json"
local chat_history = require "chat_history"
local multimodal = require "multimodal"
local agent_tools = require "agent_tools"
local api_helpers = require "api_helpers"
local providers_mod = require "providers"
local fork_completion = require "fork_completion"

local M = {}

-- Soft cap for tool-created ephemeral forks (keep in sync with agent_tools.MAX_EPHEMERAL_FORKS).
M.MAX_EPHEMERAL_FORKS = (agent_tools and agent_tools.MAX_EPHEMERAL_FORKS) or 3

local function default_thread_id()
    return M._DEFAULT_THREAD_ID
        or (chat_history and chat_history.DEFAULT_THREAD_ID)
        or "main"
end

local function max_running()
    return tonumber(M._MAX_RUNNING_THREADS) or 3
end

--- Build fork_* callbacks injected into execute_tool opts for main interactive turns.
-- @param user_id number|string
-- @param slug string
-- @param ch chat_history db handle
-- @param config table AI config (shallow-copied per dispatch)
-- @return table { fork_list, fork_create, fork_dispatch, fork_result, fork_delete }
function M.build_closures(user_id, slug, ch, config)
    local DEFAULT_THREAD_ID = default_thread_id()
    local MAX_RUNNING_THREADS_PER_SLUG = max_running()
    local MAX_EPHEMERAL_FORKS = M.MAX_EPHEMERAL_FORKS
    do
        local ok_cfg, api_config = pcall(require, "api_config")
        if ok_cfg and type(api_config.get_user_config) == "function" then
            local ok_uc, uc = pcall(api_config.get_user_config, user_id)
            local configured = ok_uc and type(uc) == "table" and tonumber(uc.max_ephemeral_forks) or nil
            if configured and configured >= 0 and configured <= 100 and configured == math.floor(configured) then
                MAX_EPHEMERAL_FORKS = configured
            end
        end
    end

    local normalize_thread_id = M._normalize_thread_id
    local get_chat_session = M._get_chat_session
    local clear_chat_session = M._clear_chat_session
    local count_running_threads_for_slug = M._count_running_threads_for_slug
    local persist_message = M._persist_message
    local broadcast_event = M._broadcast_event
    local clear_slug_pending = M._clear_slug_pending
    local stopped_sessions = M._stopped_sessions
    local run_slug_agent_via_chat = M._run_slug_agent_via_chat

    -- Fork defaults are profile settings; explicit tool arguments take precedence.
    local fork_default_provider = ""
    do
        local ok_cfg, api_config = pcall(require, "api_config")
        if ok_cfg and type(api_config.get_user_config) == "function" then
            local ok_uc, uc = pcall(api_config.get_user_config, user_id)
            if ok_uc and type(uc) == "table" then
                fork_default_provider = type(uc.default_provider_fork) == "string"
                    and uc.default_provider_fork or ""
            end
        end
    end

    local function resolve_fork_choice(provider, model)
        local p = type(provider) == "string" and provider ~= "" and provider or fork_default_provider
        local m = type(model) == "string" and model ~= "" and model or ""
        return p, m
    end

    -- Persist an explicit provider/model choice for a fork thread (best-effort).
    -- Only writes when at least one of provider/model is a non-empty string;
    -- fills the missing one from the current config so the pair is coherent.
    local function remember_fork_provider(fork_tid, provider, model)
        local has_p = type(provider) == "string" and provider ~= ""
        local has_m = type(model) == "string" and model ~= ""
        if not has_p and not has_m then return end
        local prov = has_p and provider or (config and config.ai_provider_name) or ""
        local mdl = has_m and model or ""
        if not has_m then
            -- Model of the chosen provider, not the parent's (which may belong
            -- to a different provider and would not exist in its model list).
            if has_p and provider ~= (config and config.ai_provider_name) then
                for _, cand in ipairs((config and config.ai_providers) or {}) do
                    if cand.name == provider then
                        mdl = providers_mod.model_for(cand, "text") or ""
                        break
                    end
                end
            else
                mdl = (config and config.ai_model) or ""
            end
        end
        local ok_cfg, api_config = pcall(require, "api_config")
        if ok_cfg and type(api_config.set_thread_provider) == "function" then
            pcall(api_config.set_thread_provider, user_id, slug, fork_tid, prov, mdl)
        end
    end

    local function clear_fork_provider(fork_tid)
        local ok_cfg, api_config = pcall(require, "api_config")
        if ok_cfg and type(api_config.clear_thread_provider) == "function" then
            pcall(api_config.clear_thread_provider, user_id, slug, fork_tid)
        end
    end

    -- Keep DB thread, live usage, and remembered provider cleanup in one path;
    -- auxiliary state is removed only after DB deletion succeeds.
    local function delete_fork_state(fork_tid)
        local ok_d, derr = ch:delete_thread(fork_tid)
        if not ok_d then return nil, derr or "delete failed" end
        api_helpers.clear_agent_usage(agent_tools.workspace_base(user_id, slug), fork_tid, ch)
        clear_fork_provider(fork_tid)
        return true
    end

    -- Apply an explicit provider/model to a per-dispatch config copy so the fork
    -- turn actually runs with that choice. Returns nil, err on failure.
    local function apply_fork_provider(cfg, provider, model)
        local has_p = type(provider) == "string" and provider ~= ""
        local has_m = type(model) == "string" and model ~= ""
        local providers = cfg.ai_providers or {}
        local target_name = has_p and provider or cfg.ai_provider_name
        if type(target_name) ~= "string" or target_name == "" then return true end
        local p = nil
        for _, cand in ipairs(providers) do
            if cand.name == target_name then p = cand; break end
        end
        if not p then return nil, "provider not found: " .. tostring(target_name) end
        if has_p or has_m then
            local model_override = has_m and model or nil
            local ok_a, aerr = providers_mod.apply_to_config(p, cfg, model_override, { modality = "text" })
            if not ok_a then return nil, aerr or "failed to apply provider" end
        end
        -- Keep the source provider so ai_streaming can refresh Copilot tokens.
        -- The copied parent config may still point at a different (e.g.
        -- Copilot) provider; ai_streaming re-applies config.provider per call,
        -- so a stale one would silently switch the fork back to it.
        if p.type == "github-copilot" then
            cfg.provider = p
            cfg._user_id = user_id
        else
            cfg.provider = nil
        end
        return true
    end

    local function normalize_fork_tid(raw)
        if type(raw) ~= "string" or raw == "" then
            return nil, "thread_id required"
        end
        local tid, err = nil, nil
        if chat_history and chat_history.normalize_thread_id then
            tid, err = chat_history.normalize_thread_id(raw)
        elseif type(normalize_thread_id) == "function" then
            tid = normalize_thread_id(raw)
        else
            tid = raw
        end
        if not tid then return nil, err or "invalid thread_id" end
        if tid == DEFAULT_THREAD_ID then
            return nil, "cannot use main as a fork"
        end
        return tid
    end

    local function create_ephemeral_fork(p)
        p = p or {}
        p.provider, p.model = resolve_fork_choice(p.provider, p.model)
        if not ch then
            return { error = "chat db unavailable" }
        end
        local n_ephem = 0
        if ch.count_ephemeral_threads then
            n_ephem = tonumber(ch:count_ephemeral_threads()) or 0
        end
        if n_ephem >= MAX_EPHEMERAL_FORKS then
            return {
                error = "ephemeral fork limit reached (" .. MAX_EPHEMERAL_FORKS
                    .. "); fork_delete finished forks first",
            }
        end
        local keep = p.keep_history == true
        local cut = tonumber(p.fork_cut_msg_id)
        if cut and cut < 1 then cut = nil end
        local title = p.title
        if type(title) ~= "string" or title == "" then
            title = "agent-fork"
        end
        local opts = {
            from_thread_id = DEFAULT_THREAD_ID,
            title = title,
            ephemeral = true,
            copy_history = false,
        }
        local note = nil
        if keep then
            if cut then
                opts.copy_history = true
                opts.before_msg_id = cut
            else
                -- Prefer empty over dirty (would include dangling tool_calls).
                note = "keep_history requested but fork_cut_msg_id missing; created empty fork"
            end
        end
        local new_id, ferr, n_copy = ch:fork_thread(opts)
        if not new_id then
            return { error = ferr or "fork_create failed" }
        end
        -- Remember an explicit provider/model choice for this fork thread so the
        -- UI select reflects it when the fork tab is opened.
        remember_fork_provider(new_id, p.provider, p.model)
        local out = {
            ok = true,
            thread_id = new_id,
            ephemeral = true,
            keep_history = keep and opts.copy_history == true,
            copied = n_copy or 0,
            parent_thread_id = DEFAULT_THREAD_ID,
        }
        if cut and out.keep_history then
            out.before_msg_id = cut
        end
        if note then out.note = note end
        return out
    end

    local function fork_list(p)
        p = p or {}
        if not ch then
            return { error = "chat db unavailable" }
        end
        local threads = ch:list_threads({ include_hidden = p.include_hidden == true })
        local items = json.array()
        for _, t in ipairs(threads or {}) do
            if t.id ~= DEFAULT_THREAD_ID then
                local running_sess = get_chat_session and get_chat_session(user_id, slug, t.id)
                local item = {
                    id = t.id,
                    title = t.title or t.id,
                    ephemeral = t.ephemeral == true,
                    running = running_sess ~= nil,
                    ui_hidden = t.ui_hidden == true,
                    archived = t.archived == true,
                }
                if running_sess and running_sess.id then
                    item.session_id = running_sess.id
                end
                if t.parent_thread_id then
                    item.parent_thread_id = t.parent_thread_id
                end
                if t.forked_from_msg_id then
                    item.forked_from_msg_id = t.forked_from_msg_id
                end
                items[#items + 1] = item
            end
        end
        local running_count = 0
        if type(count_running_threads_for_slug) == "function" then
            running_count = count_running_threads_for_slug(user_id, slug) or 0
        end
        return {
            ok = true,
            threads = items,
            ephemeral_count = ch.count_ephemeral_threads and (ch:count_ephemeral_threads() or 0) or 0,
            max_ephemeral = MAX_EPHEMERAL_FORKS,
            running_count = running_count,
            max_running = MAX_RUNNING_THREADS_PER_SLUG,
        }
    end

    local function fork_create(p)
        return create_ephemeral_fork(p)
    end

    local function fork_dispatch(p)
        p = p or {}
        p.provider, p.model = resolve_fork_choice(p.provider, p.model)
        local prompt = p.prompt
        if type(prompt) ~= "string" or prompt == "" then
            return { error = "prompt required" }
        end
        local user_content, content_err = multimodal.build_user_content(prompt, p.images)
        if not user_content then
            return { error = content_err or "invalid images" }
        end
        if not ch then
            return { error = "chat db unavailable" }
        end
        if not config then
            return { error = "AI config unavailable" }
        end

        local fork_tid = nil
        local created = false
        local create_meta = nil
        if type(p.thread_id) == "string" and p.thread_id ~= "" then
            local tid, terr = normalize_fork_tid(p.thread_id)
            if not tid then return { error = terr } end
            local meta = ch.get_thread and ch:get_thread(tid) or nil
            if not meta then
                return { error = "fork thread not found: " .. tid }
            end
            if get_chat_session and get_chat_session(user_id, slug, tid) then
                return { error = "fork is already running: " .. tid }
            end
            fork_tid = tid
            -- Dispatching to an existing fork with an explicit choice updates it.
            remember_fork_provider(fork_tid, p.provider, p.model)
        else
            create_meta = create_ephemeral_fork({
                title = p.title,
                keep_history = p.keep_history == true,
                fork_cut_msg_id = p.fork_cut_msg_id,
                provider = p.provider,
                model = p.model,
            })
            if create_meta.error then return create_meta end
            fork_tid = create_meta.thread_id
            created = true
        end

        -- Cap includes main; fail fast before writing the user turn.
        local n_running = 0
        if type(count_running_threads_for_slug) == "function" then
            n_running = count_running_threads_for_slug(user_id, slug) or 0
        end
        if n_running >= MAX_RUNNING_THREADS_PER_SLUG then
            if created and fork_tid then
                pcall(delete_fork_state, fork_tid)
            end
            return {
                error = "too many running threads for this site (max "
                    .. MAX_RUNNING_THREADS_PER_SLUG .. ")",
            }
        end

        ch:ensure_thread(fork_tid)
        -- Build the per-dispatch config (shallow copy so parallel dispatches do
        -- not clobber each other) and apply any explicit provider/model before
        -- persisting the user turn, so a bad choice fails fast (and cleans up a
        -- freshly created fork) without leaving a stranded user message.
        local dispatch_cfg = {}
        for k, v in pairs(config) do dispatch_cfg[k] = v end
        do
            local ok_ap, ap_err = apply_fork_provider(dispatch_cfg, p.provider, p.model)
            if not ok_ap then
                if created and fork_tid then
                    pcall(delete_fork_state, fork_tid)
                end
                return { error = ap_err, thread_id = fork_tid, created = created or nil }
            end
        end
        local function persist_and_broadcast(msg)
            msg.thread_id = fork_tid
            if type(persist_message) == "function" then
                persist_message(ch, msg, fork_tid)
            end
            if type(broadcast_event) == "function" then
                local ev = chat_history.message_event(msg)
                local ok_enc, payload = pcall(json.encode, ev)
                if ok_enc and type(payload) == "string" then
                    broadcast_event(user_id, slug, "data: " .. payload .. "\n\n")
                end
            end
        end

        -- Give a newly created fork an explicit, closed tool-call context. Do
        -- not copy the parent's live fork tool call: it is still open here and
        -- may contain sibling calls without matching tool results.
        if created then
            local context_call_id = "fork_context_" .. tostring(fork_tid)
            local context_args = json.encode({
                action = "dispatch",
                thread_id = fork_tid,
                parent_thread_id = DEFAULT_THREAD_ID,
            })
            local context_result = json.encode({
                ok = true,
                fork_mode = true,
                thread_id = fork_tid,
                parent_thread_id = DEFAULT_THREAD_ID,
                ephemeral = true,
                hint = "You are running as a fork sub-agent. Do not create another fork. Complete the assigned task and return a concise result to the parent agent.",
            })
            persist_and_broadcast({
                role = "assistant",
                content = nil,
                tool_calls = {{
                    id = context_call_id,
                    type = "function",
                    ["function"] = { name = "fork", arguments = context_args },
                }},
            })
            persist_and_broadcast({
                role = "tool",
                content = context_result,
                tool_call_id = context_call_id,
                name = "fork",
            })
        end

        local user_msg = { role = "user", content = user_content, thread_id = fork_tid }
        if type(persist_message) == "function" then
            persist_message(ch, user_msg, fork_tid)
        end
        -- Live clients on the shared bus see the new user row (fork tab / history).
        do
            local ev = chat_history.message_event(user_msg)
            if ev and type(broadcast_event) == "function" then
                local ok_enc, payload = pcall(json.encode, ev)
                if ok_enc and type(payload) == "string" then
                    broadcast_event(user_id, slug, "data: " .. payload .. "\n\n")
                end
            end
        end

        -- Async runner; prompt already persisted → pass nil to avoid double user row.
        -- wrap()() runs until first yield (AI HTTP). Failures before set_chat_session
        -- complete the coroutine fully; surface them instead of lying with running=true.
        -- pcall(fn,...) keeps only the first return, so capture content/err inside.
        local dispatch_tid = fork_tid
        local completion_job = fork_completion.register({
            user_id = user_id,
            slug = slug,
            thread_id = DEFAULT_THREAD_ID,
        }, dispatch_tid, config)
        local start_err = nil
        local completed_sync = false
        if type(run_slug_agent_via_chat) ~= "function" then
            fork_completion.cancel(dispatch_tid)
            return { error = "fork runner unavailable", thread_id = fork_tid, created = created or nil }
        end
        coroutine.wrap(function()
            local cfg = dispatch_cfg
            local ok_r, res_or_err = pcall(function()
                local content, err = run_slug_agent_via_chat(user_id, slug, nil, cfg, nil, {
                    thread_id = dispatch_tid,
                    fork_mode = true,
                })
                if content == nil and err then
                    start_err = err
                else
                    completed_sync = true
                end
                return content
            end)
            if not ok_r then
                start_err = tostring(res_or_err)
                print("[fork_dispatch] runner error on " .. tostring(dispatch_tid)
                    .. ": " .. tostring(res_or_err))
            elseif start_err then
                print("[fork_dispatch] runner failed on " .. tostring(dispatch_tid)
                    .. ": " .. tostring(start_err))
            end
            if completion_job then
                fork_completion.completed(completion_job)
            end
        end)()

        if start_err then
            return { error = tostring(start_err), thread_id = fork_tid, created = created or nil }
        end

        local out = {
            ok = true,
            thread_id = fork_tid,
            running = not completed_sync,
            created = created or nil,
        }
        if completed_sync then
            out.completed = true
        end
        if create_meta then
            out.ephemeral = create_meta.ephemeral
            out.keep_history = create_meta.keep_history
            out.copied = create_meta.copied
            if create_meta.note then out.note = create_meta.note end
        else
            local meta = ch.get_thread and ch:get_thread(fork_tid) or nil
            if meta then
                out.ephemeral = meta.ephemeral == true
            end
        end
        return out
    end

    local function fork_result(p)
        p = p or {}
        local fork_tid, terr = normalize_fork_tid(p.thread_id)
        if not fork_tid then return { error = terr } end
        if not ch then
            return { error = "chat db unavailable" }
        end
        local meta = ch.get_thread and ch:get_thread(fork_tid) or nil
        if not meta then
            return { error = "fork thread not found: " .. fork_tid }
        end
        local claimed = fork_completion.take_result(user_id, slug, DEFAULT_THREAD_ID, fork_tid, ch)
        if claimed then
            claimed.ephemeral = meta.ephemeral == true
            return claimed
        end
        if get_chat_session and get_chat_session(user_id, slug, fork_tid) then
            return {
                ok = true,
                pending = true,
                thread_id = fork_tid,
                ephemeral = meta.ephemeral == true,
                hint = "fork is still running; do not call fork result repeatedly; completion will be actively notified",
            }
        end

        local msgs = ch:load_for_ai(fork_tid) or {}
        local i = #msgs
        while i >= 1 do
            local role = msgs[i] and msgs[i].role
            if role == "notification" then
                i = i - 1
            else
                break
            end
        end
        if i < 1 then
            return {
                ok = true,
                empty = true,
                thread_id = fork_tid,
                ephemeral = meta.ephemeral == true,
                hint = "fork has no messages yet",
            }
        end

        local last = msgs[i]
        local function last_assistant_text()
            for j = i, 1, -1 do
                local m = msgs[j]
                if m and m.role == "assistant" and type(m.content) == "string" and m.content ~= "" then
                    if not (m.tool_calls and #m.tool_calls > 0) then
                        return m.content
                    end
                end
            end
            return nil
        end

        if last.role == "tool"
            or (last.role == "assistant" and last.tool_calls and #last.tool_calls > 0) then
            local partial = last_assistant_text()
            local out = {
                ok = true,
                incomplete = true,
                thread_id = fork_tid,
                ephemeral = meta.ephemeral == true,
                hint = "fork stopped mid-tools; re-dispatch or delete",
            }
            if last.role == "tool" and type(last.tool_call_id) == "string" then
                out.last_tool_call_id = last.tool_call_id
            end
            if partial then out.partial_content = partial end
            return out
        end

        if last.role == "assistant" then
            local content = type(last.content) == "string" and last.content or ""
            return {
                ok = true,
                thread_id = fork_tid,
                ephemeral = meta.ephemeral == true,
                content = content,
            }
        end

        -- Last row is user (dispatched but no assistant yet) or other.
        local partial = last_assistant_text()
        local out = {
            ok = true,
            empty = partial == nil,
            thread_id = fork_tid,
            ephemeral = meta.ephemeral == true,
            hint = "no final assistant message yet",
        }
        if partial then
            out.content = partial
            out.empty = false
        end
        return out
    end

    local function fork_delete(p)
        p = p or {}
        local fork_tid, terr = normalize_fork_tid(p.thread_id)
        if not fork_tid then return { error = terr } end
        if not ch then
            return { error = "chat db unavailable" }
        end
        local meta = ch.get_thread and ch:get_thread(fork_tid) or nil
        if not meta then
            return { error = "fork thread not found: " .. fork_tid }
        end
        local running_sess = get_chat_session and get_chat_session(user_id, slug, fork_tid)
        if running_sess then
            if type(stopped_sessions) == "table" and running_sess.id then
                stopped_sessions[running_sess.id] = true
                require("lua_exec_control").cancel_session(user_id, running_sess.id)
            end
            if type(clear_chat_session) == "function" then
                clear_chat_session(user_id, slug, fork_tid)
            end
        end
        fork_completion.cancel(fork_tid)
        if type(clear_slug_pending) == "function" then
            clear_slug_pending(user_id, slug, fork_tid)
        end
        local ok_d, derr = delete_fork_state(fork_tid)
        if not ok_d then
            return { error = derr or "delete failed" }
        end
        return {
            ok = true,
            thread_id = fork_tid,
            deleted = true,
            was_running = running_sess ~= nil or nil,
            ephemeral = meta.ephemeral == true or nil,
        }
    end

    return {
        fork_list = fork_list,
        fork_create = fork_create,
        fork_dispatch = fork_dispatch,
        fork_result = fork_result,
        fork_delete = fork_delete,
    }
end

-- Alias matching historical name in api.lua call sites.
M.build_fork_tool_closures = M.build_closures

return M
