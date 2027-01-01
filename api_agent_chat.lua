-- api_agent_chat.lua: site chat HTTP (split from handle/api.lua).
--   chat_stop / chat_tool_result
--   try_control: clear / ui_event / pending / history / connect / save / archive /
--                list_history / thread CRUD (fork tabs)
--   agent_chat: interactive AI turn (provider + coroutine + pre-turn compact + core_turn)
--     WA (__workspace_agent__) shares the same skeleton; only profile hooks differ
--     (provider defaults, session tool hooks, system prompt, agent_ws_turn core).
--
-- Wire deps after load (see handle/api.lua):
--   Session: _stopped_sessions, _chat_session, _pending_tool_results,
--            _normalize_thread_id, _session_key, _parse_session_key, _chat_key,
--            _pending_snapshot, _broadcast_event, _clear_chat_session,
--            _set_chat_session, _get_chat_session, _get_slug_chat_db,
--            _clear_slug_chat_history, _clear_slug_pending, _take_slug_pending,
--            _append_slug_pending, _count_running_threads,
--            _DEFAULT_THREAD_ID, _MAX_RUNNING_THREADS
--   Bus/UI:  _stream_history_packets, _todo_snapshot, _send_ui_connect_sync,
--            _handle_ui_client_message, _site_channel,
--            _broadcast_pending_update, _broadcast_todo_update,
--            _message_event_after_persist, _is_replayable_event,
--            _prune_stream_generation_events,
--            _strip_trailing_max_iterations_warn, _emit_max_iterations_warn
--   Turn:    _build_system_prompt, _build_fork_tool_closures,
--            _run_slug_agent_core_turn, _track_token_usage, _active_server_tools
--   WA profile (optional): _run_ws_agent_core_turn, _ws_build_system_prompt,
--            _finish_im_turn_sink, _run_ws_agent_auto_turn,
--            _release_slug_chat_db, _notify_site_deleted, _fallback_client_tool,
--            _run_slug_agent_via_chat, _send_ws_agent_message
--   Queue/tasks/last_provider: ChatSession.wa_* (no table DI)

local H = require "api_helpers"
local Auth = require "api_auth"
local Config = require "api_config"
local Providers = require "api_providers"
local AgentCompact = require "agent_compact"
local ChatSession = require "chat_session"
local json = require "fan.json"
local fan = require "fan"
local lfs = require "lfs"
local ui_runtime = require "ui_runtime"
local chat_history = require "chat_history"
local multimodal = require "multimodal"
local media_store = require "media_store"
local ai_skills = require "ai_skills"
local agent_tools = require "agent_tools"
local im_core = require "im_core"
local usage_mod = require "usage"

local function is_nonempty_string(value)
    return type(value) == "string" and value ~= ""
end

local function has_entries(value)
    if type(value) ~= "table" then return false end
    return next(value) ~= nil
end

local function fold_compact_usage(iter_usage)
    if type(iter_usage) ~= "table" then return nil end
    local folded = usage_mod.extract(iter_usage)
    local merged = {}
    for k, v in pairs(iter_usage) do merged[k] = v end
    merged.prompt_tokens = folded.prompt_tokens
    merged.completion_tokens = folded.completion_tokens
    merged.cached_tokens = folded.cached_tokens
    merged.cache_creation_tokens = folded.cache_creation_tokens
    merged.total_tokens = folded.tokens_used
    return merged
end

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"

local M = {}
local require_login = Auth.require_login

local function default_thread_id()
    return M._DEFAULT_THREAD_ID
        or (chat_history and chat_history.DEFAULT_THREAD_ID)
        or "main"
end

local function canonical_message_part(value)
    if value == nil then return "" end
    if type(value) == "table" then
        local ok, encoded = pcall(json.encode, value)
        return ok and encoded or "<invalid>"
    end
    return tostring(value)
end

local function extract_message_text(value)
    if type(value) == "string" then return value end
    if type(value) ~= "table" then return "" end
    local parts = {}
    for _, part in ipairs(value) do
        if type(part) == "string" then
            table.insert(parts, part)
        elseif type(part) == "table" and type(part.text) == "string" then
            table.insert(parts, part.text)
        end
    end
    return table.concat(parts)
end

local function message_equal(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for _, field in ipairs({"role", "content", "reasoning", "model", "tool_call_id"}) do
        if canonical_message_part(a[field]) ~= canonical_message_part(b[field]) then
            return false
        end
    end
    return canonical_message_part(a.tool_calls) == canonical_message_part(b.tool_calls)
end

local function messages_equal(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
    for i = 1, #a do
        if not message_equal(a[i], b[i]) then return false end
    end
    return true
end

local function messages_prefix_equal(current, archived)
    if type(current) ~= "table" or type(archived) ~= "table" or #current > #archived then return false end
    for i = 1, #current do
        if not message_equal(current[i], archived[i]) then return false end
    end
    return true
end

-- Archive the current thread before replacing it. A current message array that
-- is an unchanged prefix of the latest same-thread rollback archive is already
-- protected, so avoid creating a duplicate archive in that case.
local function archive_before_replace(ch, base, tid, default_tid, replacement)
    if not ch or type(ch.build_json_array) ~= "function" then
        return nil, "chat db unavailable"
    end
    local ok_raw, raw = pcall(ch.build_json_array, ch, tid)
    if not ok_raw or type(raw) ~= "string" then
        return nil, "failed to read current conversation"
    end
    local ok_current, current = pcall(json.decode, raw)
    if not ok_current or type(current) ~= "table" then
        return nil, "failed to decode current conversation"
    end
    if type(replacement) == "table" and messages_equal(current, replacement) then
        return nil, nil
    end
    local archive_dir = base .. "/conversations_history"
    local suffix = (tid ~= default_tid) and ("_" .. tid) or ""
    local attr = lfs.attributes(archive_dir)
    if attr and attr.mode == "directory" then
        for entry in lfs.dir(archive_dir) do
            local stem = entry:match("^(rollback_.+)%.json$")
            if stem then
                local suffix_pattern = suffix:gsub("([%(%)%.%%%+%-%*%?%[%^%$])", "%%%1")
                local matches = stem:match("^rollback_%d%d%d%d%d%d%d%d_%d%d%d%d%d%d" .. suffix_pattern .. "(_%d+)?$") ~= nil
                if matches then
                    local af = io.open(archive_dir .. "/" .. entry, "r")
                    if af then
                        local archived_raw = af:read("*a")
                        af:close()
                        local ok_archived, archived = pcall(json.decode, archived_raw)
                        if ok_archived and messages_prefix_equal(current, archived) then
                            return nil, nil
                        end
                    end
                end
            end
        end
    end
    if raw == "[]" then return nil, nil end
    local mkdir_ok, mkdir_result = pcall(lfs.mkdir, archive_dir)
    local dir_attr = lfs.attributes(archive_dir)
    if (not mkdir_ok or mkdir_result == false)
        and not (dir_attr and dir_attr.mode == "directory") then
        return nil, "failed to create conversation history directory"
    end
    local stem = "rollback_" .. os.date("%Y%m%d_%H%M%S") .. suffix
    local filename = stem .. ".json"
    local n = 1
    while lfs.attributes(archive_dir .. "/" .. filename) do
        filename = stem .. "_" .. tostring(n) .. ".json"
        n = n + 1
    end
    local af = io.open(archive_dir .. "/" .. filename, "w")
    if not af then return nil, "failed to archive current conversation" end
    local ok_write, write_err = pcall(function()
        local wrote, write_err_inner = af:write(raw)
        if not wrote then error(write_err_inner or "write failed") end
        local closed, close_err = af:close()
        if closed == false then error(close_err or "close failed") end
    end)
    if not ok_write then
        pcall(af.close, af)
        return nil, "failed to archive current conversation: " .. tostring(write_err)
    end
    return "conversations_history/" .. filename, nil
end

--- Control-plane ops for POST /sites/:slug/chat (no AI turn).
-- @return true if the request was fully handled (caller must return)
function M.try_control(req, resp, slug, data, tid, sk, ck, base, user_id)
    if type(data) ~= "table" then return false end

    local chat_session = M._chat_session
    local stopped_sessions = M._stopped_sessions
    local normalize_thread_id = M._normalize_thread_id
    local parse_session_key = M._parse_session_key
    local pending_snapshot = M._pending_snapshot
    local broadcast_event = M._broadcast_event
    local clear_chat_session = M._clear_chat_session
    local get_chat_session = M._get_chat_session
    local get_slug_chat_db = M._get_slug_chat_db
    local clear_slug_chat_history = M._clear_slug_chat_history
    local clear_slug_pending = M._clear_slug_pending
    local take_slug_pending = M._take_slug_pending
    local count_running = M._count_running_threads
    local stream_history_packets = M._stream_history_packets
    local todo_snapshot = M._todo_snapshot
    local send_ui_connect_sync = M._send_ui_connect_sync
    local handle_ui_client_message = M._handle_ui_client_message
    local site_channel = M._site_channel
    local DEFAULT_THREAD_ID = default_thread_id()
    local MAX_RUNNING = tonumber(M._MAX_RUNNING_THREADS) or 3

    if data.clear then
        if type(clear_slug_chat_history) == "function" then
            local ok_c, cerr = clear_slug_chat_history(user_id, slug, tid)
            if not ok_c and cerr then
                H.error_resp(resp, 500, cerr)
                return true
            end
        end
        H.json_resp(resp, { ok = true, thread_id = tid })
        return true
    end

    -- HTTP fallback for ui_event_batch / ui_event (SSE path or no WS send).
    if data.type == "ui_event_batch" or data.type == "ui_event" then
        if type(handle_ui_client_message) ~= "function" then
            H.json_resp(resp, { ok = false, error = "ui handler unavailable" })
            return true
        end
        local patch, err = handle_ui_client_message(user_id, slug, data)
        if not patch then
            H.json_resp(resp, { ok = false, error = err or "ui_event failed" })
            return true
        end
        H.json_resp(resp, { ok = true, patch = patch })
        return true
    end

    -- Withdraw the single pending blob (before it is injected into the turn).
    if data.cancel_pending then
        local text = type(take_slug_pending) == "function"
            and take_slug_pending(user_id, slug, false, tid) or nil
        H.json_resp(resp, { ok = true, text = text, thread_id = tid })
        return true
    end

    -- One-shot JSON snapshot of current conversation (no SSE / no archive file).
    if data.history then
        local ch_hist = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch_hist then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        local saved_usage = H.read_agent_usage(base, tid, ch_hist)
        local session = type(chat_session) == "table" and chat_session[sk] or nil
        local pend = type(pending_snapshot) == "function" and pending_snapshot(sk) or nil
        local hist_env = {
            ok = true,
            active = session and true or false,
            session_id = session and session.id or nil,
            usage = saved_usage,
            last_id = ch_hist:last_id(tid),
            last_seq = (session and session.last_seq) or 0,
            thread_id = tid,
        }
        if pend then hist_env.pending = pend end
        if session and type(M._active_server_tools) == "table" then
            local active = M._active_server_tools[sk]
            if type(active) == "table" and type(active.active_tool) == "table" then
                hist_env.active_tool = active.active_tool
            end
        end
        -- WA sidebar: task list + running site agents (same fields as classic WA).
        if tostring(slug) == "__workspace_agent__" then
            if type(M._get_tasks_status) == "function" then
                hist_env.tasks = M._get_tasks_status(user_id)
            end
            if type(M._list_running_slugs_for_user) == "function" then
                hist_env.running_slugs = M._list_running_slugs_for_user(user_id)
            end
            if type(M._list_running_threads_for_user) == "function" then
                hist_env.running_threads = M._list_running_threads_for_user(user_id)
            end
        end
        local payload = H.build_history_payload_from_messages(ch_hist:load_messages(tid), hist_env)
        resp:addheader("Content-Type", "application/json; charset=UTF-8")
        resp:reply(200, "OK", payload)
        return true
    end

    if data.connect then
        resp:addheader("Content-Type", "text/event-stream")
        resp:addheader("Cache-Control", "no-cache")
        resp:addheader("Connection", "keep-alive")
        resp:reply_start(200, "OK")

        local ch_conn = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        local connect_seq = M._chat_connect_sequence
        if type(connect_seq) == "function" then
            connect_seq(user_id, slug, tid, function(line)
                pcall(resp.reply_chunk, resp, line)
            end, ch_conn)
        end

        if site_channel and type(site_channel.subscribe) == "function" and ck then
            site_channel:subscribe(ck, resp)
        end
        return true
    end

    if data.rollback_to ~= nil then
        -- Server-side rollback: truncate DB to keep only messages[0..index-1].
        -- Returns the removed user message content (for composer restore).
        local idx = data.rollback_to
        if type(idx) ~= "number" or idx < 0 or idx ~= math.floor(idx) then
            H.error_resp(resp, 400, "rollback_to must be a non-negative integer (0-based message index)")
            return true
        end
        local ch_rb = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch_rb then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        local msgs = ch_rb:load_messages(tid)
        if not msgs or idx > #msgs then
            H.error_resp(resp, 400, "index out of range")
            return true
        end
        local target = msgs[idx + 1] -- 0-based → 1-based
        local target_content = target and target.content or nil
        local truncated = {}
        for i = 1, idx do
            truncated[i] = msgs[i]
        end
        -- Archive before replacing. A fresh rollback state is already covered by
        -- its latest rollback archive, so the helper skips duplicate protection.
        local archived_path, archive_err = archive_before_replace(
            ch_rb, base, tid, DEFAULT_THREAD_ID, truncated)
        if archive_err then
            H.error_resp(resp, 500, archive_err)
            return true
        end
        pcall(ui_runtime.dispose_conversation, user_id, slug)
        ch_rb:replace_all(truncated, tid)
        if type(stream_history_packets) == "function" and type(broadcast_event) == "function" then
            stream_history_packets(ch_rb, { thread_id = tid }, function(line)
                broadcast_event(user_id, slug, line)
            end, tid)
        end
        local result = { ok = true, thread_id = tid }
        if archived_path then
            result.archived_path = archived_path
        end
        if target_content ~= nil then
            result.removed_content = target_content
        end
        H.json_resp(resp, result)
        return true
    end

    if data.update_user_content then
        local ch_up = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch_up or type(ch_up.update_user_content) ~= "function" then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        local mid = tonumber(data.message_id)
        if not mid then
            H.error_resp(resp, 400, "message_id required")
            return true
        end
        local ok_u, uerr = ch_up:update_user_content(mid, data.content, tid)
        if not ok_u then
            H.error_resp(resp, 400, uerr or "update failed")
            return true
        end
        if type(stream_history_packets) == "function" and type(broadcast_event) == "function" then
            stream_history_packets(ch_up, { thread_id = tid }, function(line)
                broadcast_event(user_id, slug, line)
            end, tid)
        end
        H.json_resp(resp, { ok = true, thread_id = tid })
        return true
    end

    if data.save and data.messages then
        if type(data.messages) ~= "table" then
            H.error_resp(resp, 400, "messages must be an array")
            return true
        end
        -- Archive before replacing current history; unchanged replacements are no-ops.
        local ch_save = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch_save then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        local archived_path, archive_err = archive_before_replace(
            ch_save, base, tid, DEFAULT_THREAD_ID, data.messages)
        if archive_err then
            H.error_resp(resp, 500, archive_err)
            return true
        end
        pcall(ui_runtime.dispose_conversation, user_id, slug)
        ch_save:replace_all(data.messages, tid)
        if type(stream_history_packets) == "function" and type(broadcast_event) == "function" then
            stream_history_packets(ch_save, { thread_id = tid }, function(line)
                broadcast_event(user_id, slug, line)
            end, tid)
        end
        local result = { ok = true, thread_id = tid }
        if archived_path then result.archived_path = archived_path end
        H.json_resp(resp, result)
        return true
    end

    if data.archive then
        local archive_dir = base .. "/conversations_history"
        lfs.mkdir(archive_dir)
        local ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        local raw = ch and ch:build_json_array(tid) or "[]"
        if raw ~= "[]" then
            local suffix = (tid ~= DEFAULT_THREAD_ID) and ("_" .. tid) or ""
            local filename = os.date("%Y%m%d_%H%M%S") .. suffix .. ".json"
            local af = io.open(archive_dir .. "/" .. filename, "w")
            if af then
                af:write(raw)
                af:close()
            end
            H.json_resp(resp, { ok = true, path = "conversations_history/" .. filename, thread_id = tid })
            return true
        end
        H.json_resp(resp, { ok = true, thread_id = tid })
        return true
    end

    if data.list_history then
        local ch_lh = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        H.list_conversation_history(base .. "/conversations_history", resp, ch_lh, tid)
        return true
    end

    if data.get_history then
        H.read_conversation_archive(base .. "/conversations_history", data.get_history, resp)
        return true
    end

    -- Thread management (fork tabs). Actions are mutually exclusive with chat turns.
    if data.list_threads then
        local ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        ch:ensure_thread(DEFAULT_THREAD_ID)
        -- Active forks are always visible. Repair hidden metadata before the
        -- normal list filter runs, including rows hidden by older callers.
        local running = {}
        if type(chat_session) == "table" then
            local prefix = tostring(user_id) .. ":" .. slug .. ":"
            for sk_r, sess in pairs(chat_session) do
                if sess and type(sk_r) == "string" and sk_r:sub(1, #prefix) == prefix then
                    local t_id = nil
                    if type(parse_session_key) == "function" then
                        t_id = select(3, parse_session_key(sk_r))
                    end
                    if t_id then
                        running[t_id] = sess.id
                        if t_id ~= DEFAULT_THREAD_ID and type(ch.make_thread_visible) == "function" then
                            pcall(ch.make_thread_visible, ch, t_id)
                        end
                    end
                end
            end
        end
        local threads = ch:list_threads({ include_hidden = data.include_hidden == true })
        -- Annotate running state for UI green dots (chat_session only).
        for _, t in ipairs(threads or {}) do
            if running[t.id] then
                t.running = true
                t.session_id = running[t.id]
            else
                t.running = false
            end
        end
        local n_run = type(count_running) == "function" and (count_running(user_id, slug) or 0) or 0
        H.json_resp(resp, {
            ok = true,
            threads = threads,
            running_count = n_run,
            max_running = MAX_RUNNING,
        })
        return true
    end

    if data.fork_thread then
        -- from_msg_id optional: omit → full copy of parent thread (tab-bar Fork).
        local from_msg_id = tonumber(data.from_msg_id or data.forked_from_msg_id)
        if from_msg_id and from_msg_id < 1 then from_msg_id = nil end
        local parent = tid
        if type(normalize_thread_id) == "function" then
            parent = normalize_thread_id(data.from_thread_id or data.parent_thread_id or tid)
        end
        local ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        ch:ensure_thread(parent)
        local new_id, ferr, n_copy = ch:fork_thread({
            from_thread_id = parent,
            from_msg_id = from_msg_id,
            thread_id = data.new_thread_id or data.thread_id_new,
            title = data.title,
        })
        if not new_id then
            H.error_resp(resp, 400, ferr or "fork failed")
            return true
        end
        local uc = type(Config.get_user_config) == "function"
            and Config.get_user_config(user_id) or {}
        local fork_provider = type(data.provider) == "string" and data.provider ~= ""
            and data.provider or uc.default_provider_fork or ""
        local fork_model = type(data.model) == "string" and data.model ~= ""
            and data.model or ""
        if fork_provider ~= "" or fork_model ~= "" then
            local current_provider = fork_provider
            local current_model = fork_model ~= "" and fork_model or ""
            if type(Config.set_thread_provider) == "function" then
                pcall(Config.set_thread_provider, user_id, slug, new_id, current_provider, current_model)
            end
        end
        H.json_resp(resp, {
            ok = true,
            thread_id = new_id,
            parent_thread_id = parent,
            forked_from_msg_id = from_msg_id,
            copied = n_copy or 0,
            provider = fork_provider ~= "" and fork_provider or nil,
            model = fork_model ~= "" and fork_model or nil,
        })
        return true
    end

    if data.close_thread or data.hide_thread then
        local target = tid
        if type(normalize_thread_id) == "function" then
            target = normalize_thread_id(data.target_thread_id or data.thread_id)
        end
        if target == DEFAULT_THREAD_ID then
            H.error_resp(resp, 400, "cannot close main thread")
            return true
        end
        local running_sess = type(get_chat_session) == "function" and get_chat_session(user_id, slug, target) or nil
        if running_sess then
            if data.stop == true then
                if type(stopped_sessions) == "table" and running_sess.id then
                    stopped_sessions[running_sess.id] = true
                    require("lua_exec_control").cancel_session(user_id, running_sess.id)
                end
                if type(clear_chat_session) == "function" then
                    clear_chat_session(user_id, slug, target)
                end
            else
                H.error_resp(resp, 409, "thread is running; pass stop=true to stop and close")
                return true
            end
        end
        local ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        local ok_h, herr = ch:set_thread_hidden(target, true)
        if not ok_h then
            H.error_resp(resp, 400, herr or "close failed")
            return true
        end
        H.json_resp(resp, { ok = true, thread_id = target, ui_hidden = true })
        return true
    end

    if data.open_thread or data.unhide_thread then
        local target = tid
        if type(normalize_thread_id) == "function" then
            target = normalize_thread_id(data.target_thread_id or data.thread_id)
        end
        local ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        local ok_h, herr = ch:set_thread_hidden(target, false)
        if not ok_h then
            H.error_resp(resp, 400, herr or "open failed")
            return true
        end
        H.json_resp(resp, { ok = true, thread_id = target, ui_hidden = false })
        return true
    end

    if data.delete_thread then
        local target = tid
        if type(normalize_thread_id) == "function" then
            target = normalize_thread_id(data.target_thread_id or data.thread_id)
        end
        if target == DEFAULT_THREAD_ID then
            H.error_resp(resp, 400, "cannot delete main thread")
            return true
        end
        local running_sess = type(get_chat_session) == "function" and get_chat_session(user_id, slug, target) or nil
        if running_sess then
            if data.stop == true then
                if type(stopped_sessions) == "table" and running_sess.id then
                    stopped_sessions[running_sess.id] = true
                    require("lua_exec_control").cancel_session(user_id, running_sess.id)
                end
                if type(clear_chat_session) == "function" then
                    clear_chat_session(user_id, slug, target)
                end
            else
                H.error_resp(resp, 409, "thread is running; pass stop=true to stop and delete")
                return true
            end
        end
        local ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, slug) or nil
        if not ch then
            H.error_resp(resp, 500, "chat db unavailable")
            return true
        end
        -- Archive thread messages before delete (same layout as clear).
        local archive_path = nil
        do
            local count = ch:count(target)
            if count > 0 then
                local raw = ch:build_json_array(target)
                if raw ~= "[]" then
                    local archive_dir = base .. "/conversations_history"
                    lfs.mkdir(archive_dir)
                    local filename = os.date("%Y%m%d_%H%M%S") .. "_" .. target .. ".json"
                    local af = io.open(archive_dir .. "/" .. filename, "w")
                    if af then
                        af:write(raw)
                        af:close()
                        archive_path = "conversations_history/" .. filename
                    end
                end
            end
        end
        if type(clear_slug_pending) == "function" then
            clear_slug_pending(user_id, slug, target)
        end
        local ok_d, derr = ch:delete_thread(target)
        if not ok_d then
            H.error_resp(resp, 400, derr or "delete failed")
            return true
        end
        H.clear_agent_usage(base, target, ch)
        -- Drop this thread's remembered provider/model choice (both scopes).
        if type(Config.clear_thread_provider) == "function" then
            pcall(Config.clear_thread_provider, user_id, slug, target)
        end
        H.json_resp(resp, {
            ok = true,
            thread_id = target,
            deleted = true,
            archive = archive_path,
        })
        return true
    end

    return false
end

function M.chat_stop(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    if not body or #body == 0 then return H.error_resp(resp, 400, "empty body") end
    local ok, data = pcall(json.decode, body)
    -- JSON null is truthy userdata; require a real non-empty string before table key use.
    if not ok or type(data) ~= "table" or not is_nonempty_string(data.session_id) then
        return H.error_resp(resp, 400, "session_id required")
    end

    local stopped_sessions = M._stopped_sessions
    local chat_session = M._chat_session
    local normalize_thread_id = M._normalize_thread_id
    local session_key = M._session_key
    local parse_session_key = M._parse_session_key
    local pending_snapshot = M._pending_snapshot
    local broadcast_event = M._broadcast_event
    local clear_chat_session = M._clear_chat_session

    -- Single stop set for site agents + WA (session_id key).
    if type(stopped_sessions) == "table" then
        stopped_sessions[data.session_id] = true
        require("lua_exec_control").cancel_session(user.id, data.session_id)
    end

    -- Prefer explicit thread_id; else locate the running session by session_id.
    local tid = type(normalize_thread_id) == "function"
        and normalize_thread_id(data.thread_id)
        or (data.thread_id or "main")
    local sk = type(session_key) == "function" and session_key(user.id, slug, tid) or nil
    local session = (type(chat_session) == "table" and sk) and chat_session[sk] or nil
    if not (session and session.id == data.session_id) then
        session = nil
        if type(chat_session) == "table" then
            local prefix = tostring(user.id) .. ":" .. slug .. ":"
            for key, s in pairs(chat_session) do
                if s and s.id == data.session_id and type(key) == "string" and key:sub(1, #prefix) == prefix then
                    session = s
                    sk = key
                    if type(normalize_thread_id) == "function" then
                        local raw_tid = s.thread_id
                        if not raw_tid and type(parse_session_key) == "function" then
                            raw_tid = select(3, parse_session_key(key))
                        end
                        tid = normalize_thread_id(raw_tid)
                    end
                    break
                end
            end
        end
    end

    -- Immediately notify subscribers that the session ended so the UI
    -- recovers without waiting for the in-flight HTTP request to abort.
    if session and session.id == data.session_id then
        require("process_completion").clear(user.id, slug, tid)
        -- Keep any queued blob; include it so clients do not clear their mirror.
        local pend_left = type(pending_snapshot) == "function" and pending_snapshot(sk) or nil
        local done_evt = { type = "done", stopped = true, final = true, thread_id = tid }
        if pend_left then done_evt.pending = pend_left end

        local seq = (session.last_seq or 0) + 1
        session.last_seq = seq
        done_evt.seq = seq

        local ok_enc, evt_json = pcall(json.encode, done_evt)
        if type(broadcast_event) == "function" then
            if ok_enc then
                local evt_str = "data: " .. evt_json .. "\n\n"
                if type(session.event_buffer) == "table" then
                    table.insert(session.event_buffer, evt_str)
                end
                broadcast_event(user.id, slug, evt_str)
            else
                broadcast_event(user.id, slug, "data: " .. json.encode({
                    type = "done", stopped = true, final = true, thread_id = tid,
                }) .. "\n\n")
            end
        end

        if type(clear_chat_session) == "function" then
            clear_chat_session(user.id, slug, tid)
        end
    end

    H.json_resp(resp, { ok = true, thread_id = tid })
end

function M.chat_tool_result(req, resp, slug)
    local body = req.body
    if not body or #body == 0 then
        return H.error_resp(resp, 400, "empty body")
    end
    local ok, data = pcall(json.decode, body)
    -- JSON null decodes to userdata; require real non-empty strings before concat.
    if not ok or type(data) ~= "table"
        or not is_nonempty_string(data.session_id)
        or not is_nonempty_string(data.tool_call_id) then
        return H.error_resp(resp, 400, "invalid request: need session_id and tool_call_id")
    end
    local key = data.session_id .. ":" .. data.tool_call_id
    local pending_tool_results = M._pending_tool_results
    if type(pending_tool_results) == "table" then
        pending_tool_results[key] = data.content or ""
    end
    H.json_resp(resp, { ok = true })
end

function M.agent_chat(req, resp, slug)
    -- Injected by handle/api.lua (session bus + turn helpers). Config/compact are local requires.
    local chat_session = M._chat_session
    local normalize_thread_id = M._normalize_thread_id
    local session_key = M._session_key
    local chat_key = M._chat_key
    local append_slug_pending = M._append_slug_pending
    local take_slug_pending = M._take_slug_pending
    local broadcast_pending_update = M._broadcast_pending_update
    local broadcast_todo_update = M._broadcast_todo_update
    local broadcast_event = M._broadcast_event
    local clear_chat_session = M._clear_chat_session
    local set_chat_session = M._set_chat_session
    local get_slug_chat_db = M._get_slug_chat_db
    local count_running_threads_for_slug = M._count_running_threads
    local stream_history_packets = M._stream_history_packets
    local pending_snapshot = M._pending_snapshot
    local message_event_after_persist = M._message_event_after_persist
    local is_replayable_event = M._is_replayable_event
    local prune_stream_generation_events = M._prune_stream_generation_events
    local function persist_compact_usage(ch, usage, thread_id, model, duration_ms, emit)
        local folded = fold_compact_usage(usage)
        if not folded or not ch or type(message_event_after_persist) ~= "function" then return end
        local usage_msg = {
            role = "usage",
            usage = folded,
            model = model,
            duration_ms = duration_ms,
            thread_id = thread_id,
        }
        local ev = message_event_after_persist(ch, usage_msg, thread_id)
        if ev and type(emit) == "function" then emit(ev) end
    end
    local strip_trailing_max_iterations_warn = M._strip_trailing_max_iterations_warn
    local persist_strip_trailing_recovery_errors = M._persist_strip_trailing_recovery_errors
    local strip_trailing_stream_incomplete_error = M._strip_trailing_stream_incomplete_error
    local strip_assistant_error_rows = M._strip_assistant_error_rows
    local is_stream_incomplete_error_msg = M._is_stream_incomplete_error_msg
    local emit_max_iterations_warn = M._emit_max_iterations_warn
    local build_system_prompt = M._build_system_prompt
    local system_prompt_matches_root_agents = M._system_prompt_matches_root_agents
    local build_fork_tool_closures = M._build_fork_tool_closures
    local run_slug_agent_core_turn = M._run_slug_agent_core_turn
    local run_ws_agent_core_turn = M._run_ws_agent_core_turn
    local ws_build_system_prompt = M._ws_build_system_prompt
    local finish_im_turn_sink = M._finish_im_turn_sink
    local run_ws_agent_auto_turn = M._run_ws_agent_auto_turn
    local release_slug_chat_db = M._release_slug_chat_db
    local notify_site_deleted = M._notify_site_deleted
    local fallback_client_tool = M._fallback_client_tool
    local run_slug_agent_via_chat = M._run_slug_agent_via_chat
    local send_ws_agent_message = M._send_ws_agent_message
    local clear_slug_chat_history = M._clear_slug_chat_history
    local track_token_usage = M._track_token_usage
    local accumulate_iter_usage = M._accumulate_iter_usage
    local DEFAULT_THREAD_ID = default_thread_id()
    local MAX_RUNNING_THREADS_PER_SLUG = tonumber(M._MAX_RUNNING_THREADS) or 3
    local COMPACT_PROMPT = AgentCompact.PROMPT
    local compact_token_budget_suffix = AgentCompact.token_budget_suffix
    local strip_tools_before_last_user = AgentCompact.strip_tools_before_last_user
    local repair_interrupted_tool_calls = AgentCompact.repair_interrupted_tool_calls
    local filter_and_repair_history_messages = AgentCompact.filter_and_repair_history_messages
    local active_server_tools = M._active_server_tools
    local stopped_sessions = M._stopped_sessions
    local mid_loop_compact = AgentCompact.mid_loop
    local read_config_for_user = Config.read_config_for_user
    local get_user_config = Config.get_user_config
    local is_wa = tostring(slug) == "__workspace_agent__"
    -- Main site HTTP turns use the interactive tool profile. Continuation
    -- dispatches (pending/auto-hook) must preserve this originating profile.
    local continuation_background = false


    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id
    local user_token = H.get_token_from_request(req)
    local data = H.parse_json_body(req, resp)
    if not data then return end
    -- Compact is site-agent only (WA has no compact button path).
    local is_compact = (not is_wa) and data.compact == true

    -- Thread id: omit / empty → main. Invalid chars rejected.
    local tid, tid_err = nil, nil
    if chat_history and chat_history.normalize_thread_id then
        tid, tid_err = chat_history.normalize_thread_id(data.thread_id)
    else
        tid = normalize_thread_id(data.thread_id)
    end
    if not tid then
        return H.error_resp(resp, 400, tid_err or "invalid thread_id")
    end
    local sk = session_key(user_id, slug, tid)
    -- Site channel still uses chat_key (all threads share one SSE/WS bus).
    local ck = chat_key(user_id, slug)

    local base = agent_tools.workspace_base(user_id, slug)

    local function wait_for_active_server_tools(wait_session)
        if is_wa or type(active_server_tools) ~= "table" then return true end
        local key = tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(tid)
        while true do
            if wait_session and type(stopped_sessions) == "table"
                and stopped_sessions[wait_session.id] then
                return false
            end
            if wait_session and type(chat_session) == "table"
                and chat_session[sk] ~= wait_session then
                return false
            end
            local entry = active_server_tools[key]
            if type(entry) ~= "table" or (tonumber(entry.count) or 0) <= 0 then
                return true
            end
            fan.sleep(0.2)
        end
    end


    -- Control plane (clear/history/connect/threads/…) lives in api_agent_chat.
    if M.try_control(req, resp, slug, data, tid, sk, ck, base, user_id) then
        return
    end

    -- Accept either (shared by site + reserved WA before profile-specific turn):
    --   data.resume = true — re-dispatch existing history (no new user message)
    --   data.message (string) + optional data.images — new user turn
    --   data.messages (array) — full array for rollback/compact (existing behaviour)
    local is_resume = data.resume == true
    local has_images = type(data.images) == "table" and #data.images > 0
    local has_documents = type(data.documents) == "table" and #data.documents > 0
    local has_new_user_content = not is_resume
        and ((type(data.message) == "string" and data.message ~= "")
            or has_images or has_documents)
    local user_confirmed_tool_arguments = has_new_user_content
        and data.allow_suspicious_tool_arguments == true
    local auto_interrupted_session = nil
    if is_resume then
        if data.message ~= nil or data.messages ~= nil or has_images or has_documents then
            return H.error_resp(resp, 400, "resume cannot be combined with message/messages/images/documents")
        end
    elseif data.message ~= nil or has_images or has_documents then
        -- A message sent after Stop follows the normal wait-for-tool-result path.
        if data.message ~= nil and type(data.message) ~= "string" then
            return H.error_resp(resp, 400, "message must be a string")
        end
        if (not data.message or data.message == "") and not has_images and not has_documents then
            return H.error_resp(resp, 400, "message must be a non-empty string")
        end
        if data.message == nil then data.message = "" end
    elseif data.messages ~= nil then
        if type(data.messages) ~= "table" then
            return H.error_resp(resp, 400, "messages must be an array")
        end
    elseif not is_compact then
        return H.error_resp(resp, 400, "message, messages, compact, or resume required")
    end

    -- Busy session: fold text into the single pending user blob (do not 409).
    -- Same path for site and __workspace_agent__ (chat_session is the only store).
    -- Compact/rollback (messages array) and resume still reject while busy.
    -- Images cannot be queued (pending is text-only); client should wait for idle.
    if chat_session[sk] then
        if data.messages ~= nil or is_resume or is_compact then
            return H.error_resp(resp, 409, "a chat session is already running for this thread")
        end
        if has_images or has_documents then
            return H.error_resp(resp, 409, "attachments cannot be queued while a turn is running; wait for idle or stop first")
        end
        local merged, err = append_slug_pending(user_id, slug, data.message, tid)
        if not merged then
            return H.error_resp(resp, 400, err or "cannot queue message")
        end
        return H.json_resp(resp, { ok = true, queued = true, pending = merged, thread_id = tid })
    end

    -- Stop clears chat_session immediately, while a server tool may still be
    -- finishing. Remember that stale turn, but mark it interrupted only after
    -- all new-message validation succeeds and the new session is accepted.
    local auto_interrupt_key = nil
    if not is_resume and (data.message ~= nil or has_images or has_documents)
        and not is_wa and type(active_server_tools) == "table" then
        auto_interrupt_key = tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(tid)
        local entry = active_server_tools[auto_interrupt_key]
        if type(entry) ~= "table" or (tonumber(entry.count) or 0) <= 0 then
            auto_interrupt_key = nil
        else
            auto_interrupted_session = entry.session_id
        end
    end

    -- Idle: merge leftover pending (e.g. after Stop) into this message so nothing
    -- is stranded. Client does not auto-start from Stop leftover alone; manual
    -- compact's final done may flush mid-compact queue (see admin compactChat).
    if data.message and type(data.message) == "string" then
        local leftover = take_slug_pending(user_id, slug, true, tid)
        if leftover and leftover ~= "" then
            if data.message ~= leftover then
                data.message = leftover .. "\n\n" .. data.message
            end
            broadcast_pending_update(user_id, slug, tid)
        end
    end

    -- Resolve /skill-name references after pending text is merged, so queued messages
    -- and direct messages share identical skill semantics.
    if data.message and type(data.message) == "string" then
        local skill_base = WORKSPACES .. "/" .. tostring(user_id)
        local skill_root, skill_err = ai_skills.ensure_link(skill_base, slug)
        if not skill_root then
            return H.error_resp(resp, 500, skill_err or "AI skills storage unavailable")
        end
        data.message, data.skill_refs = ai_skills.annotate_message(data.message, skill_base, slug)
    end

    -- Multimodal content after text merge (shared by site + WA).
    -- Images are persisted to the media/ filesystem first; content stores
    -- {type="image", mime, path} references (base64 never enters the DB).
    local user_content = nil
    if data.message and type(data.message) == "string" then
        local refs = nil
        if has_images then
            local saved, serr = media_store.save_images(user_id, slug, data.images)
            if not saved then
                return H.error_resp(resp, 400, serr or "invalid images")
            end
            refs = saved.items
        end
        local doc_refs = nil
        if has_documents then
            local saved, serr = media_store.save_documents(user_id, slug, data.documents)
            if not saved then
                return H.error_resp(resp, 400, serr or "invalid documents")
            end
            doc_refs = saved.items
        end
        local built, berr = multimodal.build_user_content(data.message, refs, doc_refs)
        if not built then
            return H.error_resp(resp, 400, berr or "invalid message/images/documents")
        end
        user_content = built
    end

    -- An empty manual compact has no AI work to perform. Handle it before
    -- provider validation so fresh CI databases without a configured provider
    -- still get the normal successful no-op response.
    if is_compact then
        local compact_ch = get_slug_chat_db(user_id, slug)
        local compact_messages = compact_ch and compact_ch:load_for_ai(tid) or json.array()
        if #compact_messages == 0 then
            clear_chat_session(user_id, slug, tid)
            return H.json_resp(resp, { ok = true, compact = true, final = true, thread_id = tid })
        end
    end

    local config = read_config_for_user(user)
    local providers = config.ai_providers or {}

    if not has_entries(providers) then
        return H.error_resp(resp, 400, "AI not configured: add a provider in Settings")
    end

    local uc = get_user_config(user)
    local provider_name = data.provider
    if not provider_name then
        -- Profile default: WA vs site agent Settings prefs.
        if is_wa then
            if uc.default_provider_ws_agent and uc.default_provider_ws_agent ~= "" then
                provider_name = uc.default_provider_ws_agent
            end
        elseif uc.default_provider_slug_agent and uc.default_provider_slug_agent ~= "" then
            provider_name = uc.default_provider_slug_agent
        end
    end
    local provider = providers[1]
    if provider_name then
        for _, p in ipairs(providers) do
            if p.name == provider_name then provider = p; break end
        end
    end

    if not provider then
        return H.error_resp(resp, 400, "AI provider not configured")
    end
    if provider.type == "provider_group" then
        if not provider.providers or #provider.providers == 0 then
            return H.error_resp(resp, 400, "Provider group has no members")
        end
    elseif provider.type == "sap_ai_core" then
        if not provider.client_id or provider.client_id == "" then
            return H.error_resp(resp, 400, "AI provider client_id not configured")
        end
    elseif provider.type == "github-copilot" then
        if not provider.oauth_token or provider.oauth_token == "" then
            return H.error_resp(resp, 400, "GitHub Copilot not authorized — sign in first")
        end
    end
    if provider.type ~= "provider_group" and provider.type ~= "github-copilot" then
        if not provider.base_url or provider.base_url == "" then
            return H.error_resp(resp, 400, "AI provider base_url not configured")
        end
    end

    -- Session busy already handled above (enqueue / 409 for messages mode).

    local default_model
    if is_wa then
        default_model = (uc.default_model_ws_agent and uc.default_model_ws_agent ~= "")
            and uc.default_model_ws_agent or nil
    else
        default_model = (uc.default_model_slug_agent and uc.default_model_slug_agent ~= "")
            and uc.default_model_slug_agent or nil
    end
    if provider.type ~= "provider_group" then
        -- Chat path is text modality; prefer models.text over bare model.
        local providers_mod = require "providers"
        if not is_wa and not providers_mod.supports_modality(provider, "text") then
            return H.error_resp(resp, 400, "provider does not support text/chat modality")
        end
        local model_override = (type(data.model) == "string" and data.model ~= "") and data.model
            or (not data.provider and default_model or nil)
            or nil
        local ok_apply, apply_err = providers_mod.apply_to_config(provider, config, model_override, { modality = "text" })
        if not ok_apply then
            return H.error_resp(resp, 400, apply_err or "model not configured for this provider")
        end
        if provider.type == "github-copilot" then
            config.provider = provider
            config.user_id = user_id
            local refresh_err = Providers.refresh_copilot_token_if_needed(user_id, provider)
            if refresh_err then return H.error_resp(resp, 400, refresh_err) end
            config.ai_copilot_token = provider.copilot_token
            config.ai_copilot_oauth_token = provider.oauth_token
            config.ai_copilot_expires_at = provider.copilot_expires_at
        end
    else
        config.ai_provider_name = provider.name or ""
        config.ai_provider_type = "provider_group"
        config._group_name = provider.name or ""
        config._group_members = provider.providers or {}
        -- Take min context_length, max_tokens and max_items across all group members
        local min_ctx, min_max, min_items
        for _, mname in ipairs(provider.providers or {}) do
            for _, p in ipairs(providers) do
                if p.name == mname and not p.disabled then
                    local cl = tonumber(p.context_length)
                    if cl and cl > 0 then min_ctx = min_ctx and math.min(min_ctx, cl) or cl end
                    local mt = tonumber(p.max_tokens)
                    if mt and mt > 0 then min_max = min_max and math.min(min_max, mt) or mt end
                    local mi = tonumber(p.max_items)
                    if mi and mi > 0 then min_items = min_items and math.min(min_items, mi) or mi end
                    break
                end
            end
        end
        if min_ctx then config.ai_context_length = min_ctx end
        if min_max then config.ai_max_tokens = min_max end
        if min_items then config.ai_max_items = min_items end
    end
    -- Group/fallback + WA tools need full provider list on config.
    config._all_providers = providers
    config._user_id = user_id
    config._read_config_for_user = read_config_for_user

    if is_wa then
        ChatSession.set_wa_last_provider(user_id, provider.name, config.ai_model)
        ChatSession.ensure_wa_pending_tasks(user_id)
        ChatSession.ensure_wa_message_queue(user_id)
    end

    local site_name = data.site_name or slug
    local client_tools = data.client_tools or {}
    local max_iterations = is_compact and 1 or (config.agent_max_iterations or 100)
    local session_id = H.gen_id()
    config._context = (is_wa and ("ws_agent/" .. session_id)) or (slug .. "/" .. session_id)

    -- Cap concurrent running threads per site (fork tabs).
    if not is_compact and count_running_threads_for_slug(user_id, slug) >= MAX_RUNNING_THREADS_PER_SLUG then
        return H.error_resp(resp, 409, "too many running threads for this site (max "
            .. MAX_RUNNING_THREADS_PER_SLUG .. ")")
    end

    if auto_interrupt_key and auto_interrupted_session and type(active_server_tools) == "table" then
        local entry = active_server_tools[auto_interrupt_key]
        if type(entry) == "table" and entry.session_id == auto_interrupted_session then
            if type(stopped_sessions) == "table" then
                stopped_sessions[auto_interrupted_session] = true
                require("lua_exec_control").cancel_session(user.id, auto_interrupted_session)
            end
            entry.interrupted_sessions = entry.interrupted_sessions or {}
            entry.interrupted_sessions[tostring(auto_interrupted_session)] = true
        end
    end
    H.json_resp(resp, {ok = true, session_id = session_id, thread_id = tid})

    coroutine.wrap(function()
        local session = {
            id = session_id,
            event_buffer = {},
            last_seq = 0,
            thread_id = tid,
            user_id = user_id,
            prompt_cache_ttl = tonumber(config.ai_prompt_cache_ttl or config.prompt_cache_ttl
                or (type(config.ai_request_options) == "table" and config.ai_request_options.prompt_cache_ttl)) or nil,
            finish_event = false,
        }
        if is_wa then
            -- WA tools (dispatch_site, canvas, delete_site, …) need these session hooks.
            session.pending_tasks = ChatSession.ensure_wa_pending_tasks(user_id)
            session.ai_config = config
            session.clear_slug_history = function(s)
                if type(clear_slug_chat_history) == "function" then
                    clear_slug_chat_history(user_id, s)
                end
            end
            session.stop_slug_agent = function(s)
                if type(release_slug_chat_db) == "function" then
                    release_slug_chat_db(user_id, s)
                end
            end
            session.notify_site_deleted = function(s)
                if type(notify_site_deleted) == "function" then
                    notify_site_deleted(user_id, s)
                end
            end
            session.get_providers = function()
                return config.ai_providers or {}
            end
            session.workspace_tool = function(tool_name, tool_args)
                if type(fallback_client_tool) == "function" then
                    return fallback_client_tool(user_id, tool_name, tool_args)
                end
            end
            session.run_slug_chat = function(s, prompt, task, pname)
                local cfg = config
                if pname and pname ~= "" then
                    cfg = {}
                    for k, v in pairs(config) do cfg[k] = v end
                    for _, p in ipairs(config.ai_providers or {}) do
                        if p.name == pname then
                            cfg.ai_api_key = p.api_key
                            cfg.ai_model = (type(p.model) == "string" and p.model ~= "") and p.model or cfg.ai_model
                            cfg.ai_base_url = p.base_url
                            cfg.ai_provider_type = p.type or "openai"
                            cfg.ai_gemini_header_name = p.gemini_header_name
                            cfg.ai_gemini_header_value = p.gemini_header_value
                            cfg.ai_context_length = tonumber(p.context_length) or nil
                            cfg.ai_max_items = tonumber(p.max_items) or nil
                            cfg.ai_provider_name = p.name
                            if p.type == "sap_ai_core" then
                                cfg.ai_auth_url = p.auth_url
                                cfg.ai_client_id = p.client_id
                                cfg.ai_client_secret = p.client_secret
                                cfg.ai_resource_group = p.resource_group
                                cfg.ai_deployments = p.deployments
                            end
                            break
                        end
                    end
                end
                if type(run_slug_agent_via_chat) == "function" then
                    -- Reuse one visible dispatch tab per user and target slug. The chat DB
                    -- is already user-scoped, so this remains isolated without task tabs.
                    local dispatch_tid = "dispatch_" .. tostring(s)
                    local task_ch = type(get_slug_chat_db) == "function" and get_slug_chat_db(user_id, s) or nil
                    if not task_ch then return nil, "chat db unavailable" end
                    local ok_thread, thread_err = task_ch:ensure_thread(dispatch_tid, {
                        title = "Dispatch " .. tostring(s),
                        parent_thread_id = "main",
                        ui_hidden = false,
                        ephemeral = false,
                    })
                    if not ok_thread then return nil, thread_err or "failed to create dispatch thread" end
                    if type(task_ch.make_thread_visible) == "function" then
                        local visible_ok, visible_err = task_ch:make_thread_visible(dispatch_tid)
                        if not visible_ok then return nil, visible_err or "failed to make dispatch thread visible" end
                    end
                    local result, err
                    local ok_run, run_err = pcall(function()
                        result, err = run_slug_agent_via_chat(user_id, s, prompt, cfg, task, {
                            thread_id = dispatch_tid,
                            skip_running_check = true,
                        })
                    end)
                    if not ok_run then return nil, tostring(run_err) end
                    return result, err
                end
            end
            session.on_task_complete = function(task)
                if type(send_ws_agent_message) == "function" then
                    send_ws_agent_message({
                        user_id = user_id,
                        slug = task.slug,
                        type = task.status == "error" and "task_error" or "task_complete",
                        task_id = task.id,
                        summary = (task.result or ""):gsub("\n%-%-%-\n", "\n"),
                    })
                end
            end
        end
        set_chat_session(user_id, slug, session, tid)

        if not auto_interrupted_session then
            local wait_ok = wait_for_active_server_tools(session)
            if not wait_ok then
                clear_chat_session(user_id, slug, tid)
                return
            end
        end

        local function is_orphan()
            return chat_session[sk] ~= session
        end

        local function send_event(event_data)
            if is_orphan() then return end
            -- Shared site bus: stamp thread_id on every frame so fork tabs can filter
            -- (chunk/thinking/tool_call historically omitted it → painted into other tabs).
            if type(event_data) == "table" and event_data.thread_id == nil then
                event_data.thread_id = tid
            end
            local seq = (session.last_seq or 0) + 1
            session.last_seq = seq
            if type(event_data) == "table" and event_data.seq == nil then
                event_data.seq = seq
            end
            local ok_enc, evt_json = pcall(json.encode, event_data)
            if not ok_enc then
                -- Sparse array or encode failure: strip messages field and retry
                if type(event_data) == "table" and event_data.messages then
                    event_data.messages = nil
                    ok_enc, evt_json = pcall(json.encode, event_data)
                end
                if not ok_enc then
                    print("[chat] send_event encode error: " .. tostring(evt_json))
                    return
                end
            end
            local evt_str = "data: " .. evt_json .. "\n\n"
            -- Durable rows re-read from SQLite on reconnect; only stream/control events buffer.
            if is_replayable_event(event_data) then
                table.insert(session.event_buffer, evt_str)
            elseif type(event_data) == "table" and event_data.type == "message" and event_data.role == "assistant" then
                -- Generation is durable; drop stream chunks so reconnect does not re-type reasoning.
                prune_stream_generation_events(session)
            end
            broadcast_event(user_id, slug, evt_str)
        end

        -- Build messages_for_ai and persist history.
        -- For "resume" mode: load existing history as-is (no new user row).
        -- For "message" mode: read existing history, append the new user message
        -- (unless pre-turn compact parks a large message into the session todo list).
        -- Manual compact reads authoritative DB history but keeps ch=nil for the
        -- one-shot runtime so it cannot append compact stream rows before replacement.
        local history_ch = get_slug_chat_db(user_id, slug)
        local ch = not is_compact and history_ch or nil
        local messages_for_ai
        local resume_needs_compact = false
        local resume_user_content = nil
        local pre_turn_compact = false
        -- Only park into todo when the new user message itself is large (>1% context).
        -- Small messages are persisted first, then compacted with history (no todo).
        local pre_turn_park_todo = false
        local deferred_user_message = nil
        if is_compact then
            messages_for_ai = history_ch and history_ch:load_for_ai(tid) or json.array()
            -- Preserve manual compact recovery: when the trailing row is a
            -- context/token-limit error, summarize only history before the latest
            -- user request. The browser restores that request to the composer.
            -- Errors are no longer persisted (agent_runtime emits them as live
            -- events only), so the primary signal is the client's explicit
            -- compact_drop_trailing_user flag; the legacy error-row sniff remains
            -- as a fallback for histories written by older builds.
            local last = messages_for_ai[#messages_for_ai]
            local last_content = last and last.role == "assistant" and last.content or nil
            local lower_error = type(last_content) == "string" and last_content:lower() or ""
            local is_context_error = lower_error:find("token", 1, true)
                or lower_error:find("limit", 1, true)
                or lower_error:find("too long", 1, true)
                or lower_error:match("context.*length")
                or lower_error:match("context.*window")
            local legacy_context_error = type(last_content) == "string"
                and last_content:find("[Error]", 1, true) and is_context_error
            if data.compact_drop_trailing_user == true or legacy_context_error then
                for i = #messages_for_ai - 1, 1, -1 do
                    if messages_for_ai[i].role == "user" then
                        for j = #messages_for_ai, i, -1 do table.remove(messages_for_ai, j) end
                        break
                    end
                end
            end
            if #messages_for_ai == 0 then
                clear_chat_session(user_id, slug, tid)
                send_event({type = "error", error = "nothing to compact", thread_id = tid})
                send_event({type = "done", final = true, thread_id = tid})
                return
            end
        elseif is_resume then
            -- Remove generated recovery markers before re-dispatching existing history.
            if ch then persist_strip_trailing_recovery_errors(ch, tid) end
            messages_for_ai = ch and ch:load_for_ai(tid) or json.array()
            strip_trailing_max_iterations_warn(messages_for_ai)
            strip_trailing_stream_incomplete_error(messages_for_ai)
            messages_for_ai = strip_assistant_error_rows(messages_for_ai)
            if not messages_for_ai or #messages_for_ai == 0 then
                clear_chat_session(user_id, slug, tid)
                send_event({type = "error", error = "nothing to resume", thread_id = tid})
                send_event({type = "done", final = true, thread_id = tid})
                return
            end
            -- Intentionally allow Resume for assistant/tool-only and compacted
            -- histories. Tool results can be the continuation point, and some
            -- automatic compact flows do not retain a normal user row. The old
            -- user-turn guard is kept disabled here because it rejected valid
            -- tool-result continuation requests.
            local saved_usage = H.read_agent_usage(base, tid, ch)
            local ctx_len = config.ai_context_length
            local request_output_tokens = tonumber(config.ai_max_tokens) or 128000
            local compact_threshold = AgentCompact.auto_compact_threshold(
                ctx_len, request_output_tokens)
            if compact_threshold and saved_usage and saved_usage.prompt_tokens
               and saved_usage.prompt_tokens >= compact_threshold then
                resume_needs_compact = true
                pre_turn_compact = true
                local last = messages_for_ai[#messages_for_ai]
                if last and last.role == "user" then
                    resume_user_content = last.content
                end
            end
        elseif data.message ~= nil or has_images or has_documents then
            -- A new user turn supersedes generated recovery markers as well as max-iter notes.
            if ch then persist_strip_trailing_recovery_errors(ch, tid) end
            messages_for_ai = ch and ch:load_for_ai(tid) or json.array()
            strip_trailing_max_iterations_warn(messages_for_ai)
            strip_trailing_stream_incomplete_error(messages_for_ai)
            messages_for_ai = strip_assistant_error_rows(messages_for_ai)
            -- Pre-turn compact: leave room for both the compact output and the
            -- next normal request's output budget, plus a safety margin.
            if (not is_wa) and ch then
                local ctx_len = config.ai_context_length
                local saved_usage = H.read_agent_usage(base, tid, ch)
                local request_output_tokens = tonumber(config.ai_max_tokens) or 128000
                local compact_threshold = AgentCompact.auto_compact_threshold(
                    ctx_len, request_output_tokens)
                local hit_token = compact_threshold and saved_usage
                    and saved_usage.prompt_tokens
                    and saved_usage.prompt_tokens >= compact_threshold
                -- Item cap: some providers reject > N messages ("messages exceeds
                -- N items"). Compact at 90% of the cap so this turn's new user
                -- message + the loop's tool_calls/tool pairs still fit under it.
                local max_items = tonumber(config.ai_max_items)
                local hit_items = max_items and max_items > 0
                    and #messages_for_ai >= math.floor(max_items * 0.9)
                if hit_token or hit_items then
                    pre_turn_compact = true
                    -- Size gate: same unit as memory budget (1% of context_length as chars).
                    -- Large *text* messages must not enter compact context (can blow the limit);
                    -- park text on the session todo board instead.
                    -- Multimodal (images): never park to todo — details are plain text
                    -- (MAX_DETAILS_LEN 4000) and text_preview drops image bytes. Persist the
                    -- full multimodal user message, compact prior history only, re-attach.
                    local msg_chars = 0
                    local has_image = false
                    if type(user_content) == "string" then
                        msg_chars = #user_content
                    elseif type(user_content) == "table" then
                        for _, p in ipairs(user_content) do
                            if type(p) == "table" then
                                if p.type == "text" and type(p.text) == "string" then
                                    msg_chars = msg_chars + #p.text
                                elseif p.type == "image" then
                                    has_image = true
                                end
                            end
                        end
                    elseif type(data.message) == "string" then
                        msg_chars = #data.message
                    end
                    local park_threshold = math.floor(ctx_len * 0.01)
                    if park_threshold < 1 then park_threshold = 1 end
                    if (not has_image) and msg_chars > park_threshold then
                        pre_turn_park_todo = true
                        -- Text-only park; multimodal never reaches here.
                        deferred_user_message = type(user_content) == "string" and user_content
                            or multimodal.text_preview(user_content, 4000)
                    end
                end
            end
            -- Persist user message unless parking a large request into the todo board.
            if not (pre_turn_compact and pre_turn_park_todo) then
                -- Before real user message: inject one get_widget_states pair if dirty.
                do
                    local inj_a, inj_t = ui_runtime.build_inject_messages(
                        user_id, slug, function() return H.generate_uuid() end)
                    if inj_a and inj_t then
                        table.insert(messages_for_ai, inj_a)
                        table.insert(messages_for_ai, inj_t)
                        -- Persist + broadcast as durable messages (hidden uiobs_* in UI).
                        local ev_a = message_event_after_persist(ch, inj_a, tid)
                        if ev_a then send_event(ev_a) end
                        local ev_t = message_event_after_persist(ch, inj_t, tid)
                        if ev_t then
                            ev_t.name = "get_widget_states"
                            send_event(ev_t)
                        end
                    end
                end
                local user_msg = {role = "user", content = user_content or data.message, thread_id = tid}
                table.insert(messages_for_ai, user_msg)
                local ev_u = message_event_after_persist(ch, user_msg, tid)
                if ev_u then send_event(ev_u) end
            end
        else
            -- Compact nil gaps from client-side null entries in the array
            messages_for_ai = {}
            if type(data.messages) == "table" then
                for _, m in ipairs(data.messages) do
                    if type(m) == "table" then
                        table.insert(messages_for_ai, m)
                    end
                end
            end
            if ch then ch:replace_all(messages_for_ai, tid) end
        end

        send_event({type = "connected", session_id = session_id, thread_id = tid})

        local messages = {}
        -- System prompt is a stable conversation prefix: reuse the last snapshot so
        -- todo/memory changes (which already live in this conversation's tool history)
        -- do not rebuild the prefix and invalidate provider prompt caching every turn.
        -- Only build fresh when there is no snapshot yet (first turn) or after a compact
        -- replaces the conversation (compact stores a fresh snapshot for the new prefix).
        if not is_wa then
            local sys
            if history_ch and type(history_ch.get_last_system_prompt) == "function" then
                sys = history_ch:get_last_system_prompt(tid)
                if sys and type(system_prompt_matches_root_agents) == "function"
                    and not system_prompt_matches_root_agents(sys, user_id, slug)
                then
                    sys = nil
                end
            end
            if not sys then
                sys = build_system_prompt(site_name, slug, uc.language, user_id, config.ai_context_length, tid)
            end
            table.insert(messages, { role = "system", content = sys })
        elseif not is_compact then
            local sys
            if history_ch and type(history_ch.get_last_system_prompt) == "function" then
                sys = history_ch:get_last_system_prompt(tid)
            end
            if not sys and type(ws_build_system_prompt) == "function" then
                -- WA profile prompt (canvas/L0 tools); IM capability is appended in core_turn.
                sys = ws_build_system_prompt(uc.language, user_id, config.ai_context_length)
            end
            if sys then table.insert(messages, { role = "system", content = sys }) end
        end
        local pending_tool_call_ids = {}
        local seen_tool_ids = {}
        local notification_indices = {}
        for _, msg in ipairs(messages_for_ai) do
            if is_wa and msg.role == "notification" then
                -- WA auto-queue rows: map to user for the model, remember for response rewrite.
                table.insert(messages, { role = "user", content = msg.content })
                notification_indices[#messages] = true
            elseif msg.role == "assistant" and msg.tool_calls then
                pending_tool_call_ids = {}
                for _, tc in ipairs(msg.tool_calls) do
                    if tc.id then pending_tool_call_ids[tc.id] = true end
                end
                local prev = messages[#messages]
                if prev and prev.role == "assistant" and not prev.tool_calls and prev.content then
                    prev.tool_calls = msg.tool_calls
                    if not prev.reasoning_opaque and msg.reasoning_opaque then
                        prev.reasoning_opaque = msg.reasoning_opaque
                    end
                else
                    table.insert(messages, msg)
                end
            elseif msg.role == "tool" then
                local tc_id = msg.tool_call_id
                if tc_id and pending_tool_call_ids[tc_id] and not seen_tool_ids[tc_id] then
                    seen_tool_ids[tc_id] = true
                    table.insert(messages, msg)
                end
            else
                pending_tool_call_ids = {}
                table.insert(messages, msg)
            end
        end
        -- Normalize the complete history before sending it upstream. This handles
        -- split streamed assistant rows, empty assistant rows, orphan tool results,
        -- and interrupted tool calls in one pass.
        messages = filter_and_repair_history_messages(messages) or messages
        if is_compact then
            local tmp_dir = base .. "/tmp"
            if lfs.attributes(tmp_dir, "mode") == "directory" then
                for item in lfs.dir(tmp_dir) do
                    if item ~= "." and item ~= ".." then
                        os.remove(tmp_dir .. "/" .. item)
                    end
                end
            end

            local ctx_len = data.context_length or (config and config.ai_context_length)
            table.insert(messages, {
                role = "user",
                content = COMPACT_PROMPT .. compact_token_budget_suffix(ctx_len),
            })
        end

        local total_usage = {prompt_tokens = 0, completion_tokens = 0, total_tokens = 0}
        -- Main interactive only (site): inject fork collaboration closures + per-turn cut id.
        local fork_tool_fns = nil
        if (not is_wa) and tid == DEFAULT_THREAD_ID and not is_compact and ch then
            fork_tool_fns = build_fork_tool_closures(user_id, slug, ch, config)
        end
        -- Used only by pre-turn compact rebuild path below; mid-loop uses core turn.
        local interactive_system_prompt = messages[1] and messages[1].content or nil

        -- Pre-turn compact runs after messages are built but before the agent loop.
        -- total_usage is declared here so compact can refresh the usage file immediately.
        if pre_turn_compact and ch and not is_compact then
            -- Content re-attached after compact (summary + this user turn).
            -- Large path: compact sees a short hint only; full body is re-attached after
            -- success (or replaces the hint in DB on failure). Todo details may truncate
            -- at agent_todo MAX_DETAILS_LEN (4000) — full text is NOT lost from chat.
            local pending_user_content = nil
            local park_full_body = nil
            if pre_turn_park_todo and deferred_user_message then
                park_full_body = deferred_user_message
                -- Large message: park a preview as Current Task (front + in_progress).
                -- Full body must not enter compact context (can blow the limit).
                local todo = agent_tools.agent_todo
                -- Keep in sync with agent_todo.MAX_DETAILS_LEN (not exported).
                local TODO_DETAILS_MAX = 4000
                local details_len = type(park_full_body) == "string" and #park_full_body or 0
                if details_len > TODO_DETAILS_MAX then
                    print(string.format(
                        "[chat] pre-turn todo details truncated %d -> %d chars (full body re-attached after compact)",
                        details_len, TODO_DETAILS_MAX))
                end
                if todo and todo.add then
                    local title = park_full_body:match("^[^\n]*") or park_full_body
                    title = title:match("^%s*(.-)%s*$") or ""
                    if title == "" then title = "User request" end
                    local ok_add, add_res_or_err = pcall(todo.add, {
                        user_id = user_id,
                        slug = slug,
                        ch = ch,
                        title = title,
                        details = park_full_body,
                        prioritize = true,
                        thread_id = tid,
                    })
                    if ok_add and add_res_or_err then
                        broadcast_todo_update(user_id, slug, nil, tid)
                    else
                        print("[chat] pre-turn todo_add failed: " .. tostring(add_res_or_err))
                    end
                end
                -- Short hint for compact only (and temporary UI). Full body is pending_user_content.
                local compact_hint =
                    "Compact prior history only. After compact, continue with the user's request "
                    .. "(full text follows the summary; also parked on the session todo board"
                    .. (details_len > TODO_DETAILS_MAX
                        and "; todo details truncated, prefer the user message"
                        or "")
                    .. ")."
                pending_user_content = park_full_body
                local hint_msg = {role = "user", content = compact_hint, thread_id = tid}
                table.insert(messages, hint_msg)
                local ev_hint = message_event_after_persist(ch, hint_msg, tid)
                if ev_hint then send_event(ev_hint) end
            else
                -- Small message path: full user message already persisted for UI; strip it from
                -- the compact input so the model only summarizes prior history, then re-attach.
                pending_user_content = resume_user_content or user_content or data.message
                if #messages > 0 and messages[#messages].role == "user" then
                    table.remove(messages)
                end
            end
            local sys_prompt = messages[1] and messages[1].content or nil
            if ch and type(ch.get_last_system_prompt) == "function" then
                local cached_sys = ch:get_last_system_prompt(tid)
                if cached_sys then
                    messages[1] = { role = "system", content = cached_sys }
                    sys_prompt = cached_sys
                end
            end
            local compact_tools = agent_tools.tools_for(user_id, { background = false, thread_id = tid, slug = slug })
            local im_core_for_compact = package.loaded["im_core"] or require("im_core")
            if im_core_for_compact and type(im_core_for_compact.build_turn_tools) == "function" then
                compact_tools = im_core_for_compact.build_turn_tools(
                    user_id,
                    compact_tools or json.array(),
                    { thread_id = tid }
                ) or compact_tools
            end
            local new_msgs, compact_usage, compact_duration_ms = mid_loop_compact(messages, ch, config, send_event, sys_prompt, {
                session = session,
                user_id = user_id,
                slug = slug,
                scope = "slug",
                site_name = site_name,
                language = uc.language,
                thread_id = tid,
                tools = compact_tools,
                is_stopped = function()
                    return stopped_sessions[session_id] == true
                end,
            })
            if compact_usage == "stopped" then
                clear_chat_session(user_id, slug, tid)
                return
            end
            if compact_usage and type(accumulate_iter_usage) == "function" then
                accumulate_iter_usage(total_usage, compact_usage, {
                    user_id = user_id,
                    slug = slug,
                    provider = config.ai_provider_name,
                    model = config.ai_model,
                })
                send_event({ type = "usage", usage = total_usage })
            end
            if new_msgs then
                persist_compact_usage(history_ch, compact_usage, tid, config.ai_model, compact_duration_ms, send_event)
                messages = new_msgs
                interactive_system_prompt = messages[1] and messages[1].content or interactive_system_prompt
                if pending_user_content ~= nil then
                    -- Compact wiped durable rows to the summary. Re-state the real user turn
                    -- after the summary (full request for both small and large paths).
                    local user_msg = {role = "user", content = pending_user_content, thread_id = tid}
                    messages[#messages] = user_msg
                    local ev = message_event_after_persist(ch, user_msg, tid)
                    if ev then send_event(ev) end
                end
                -- History is now a short summary; clear stale high prompt_tokens so a
                -- later stop + new message does not re-trigger pre-turn compact.
                total_usage.prompt_tokens = 0
                total_usage.completion_tokens = 0
                total_usage.total_tokens = 0
                total_usage.cached_tokens = 0
                total_usage.cache_creation_tokens = 0
                H.write_agent_usage(base, total_usage, tid, ch)
            else
                -- Compact failed (history not replaced).
                if pre_turn_park_todo and park_full_body then
                    -- Large path: DB still has the short hint as last user — rewrite it to
                    -- the full body (replace_all, not append) so we do not leave hint+full.
                    local user_msg = {role = "user", content = park_full_body, thread_id = tid}
                    if #messages > 0 and messages[#messages].role == "user" then
                        messages[#messages] = user_msg
                    else
                        table.insert(messages, user_msg)
                    end
                    local hist = ch:load_for_ai(tid)
                    if type(hist) == "table" then
                        if #hist > 0 and hist[#hist].role == "user" then
                            hist[#hist] = { role = "user", content = park_full_body }
                        else
                            table.insert(hist, { role = "user", content = park_full_body })
                        end
                        ch:replace_all(hist, tid)
                        if stream_history_packets then
                            stream_history_packets(ch, { compact = true, thread_id = tid }, function(line)
                                broadcast_event(user_id, slug, line)
                            end, tid)
                        end
                    end
                elseif pending_user_content ~= nil then
                    -- Small path: re-attach full user if we stripped it from `messages`.
                    -- DB already has the full user (never wiped on compact failure).
                    local last = messages[#messages]
                    if not (last and last.role == "user") then
                        table.insert(messages, {role = "user", content = pending_user_content})
                    end
                end
            end
        end

        -- Profile core_turn: WA tools/canvas vs site agent tools/fork.
        local turn
        if is_wa then
            if type(im_core.is_im_thread_id) == "function" and im_core.is_im_thread_id(tid) then
                im_core.set_turn_source(user_id, "im")
            else
                im_core.set_turn_source(user_id, "web")
            end
            if type(run_ws_agent_core_turn) ~= "function" then
                clear_chat_session(user_id, slug, tid)
                send_event({ type = "error", error = "WA core turn unavailable", thread_id = tid })
                send_event({ type = "done", final = true, thread_id = tid })
                return
            end
            turn = run_ws_agent_core_turn({
                user_id = user_id,
                session = session,
                session_id = session_id,
                config = config,
                send_event = send_event,
                ch = ch,
                messages = messages,
                language = uc.language,
                thread_id = tid,
                persist = true,
                emit_length_warning = true,
                allow_suspicious_tool_arguments = user_confirmed_tool_arguments,
                user_confirmed_tool_arguments = has_new_user_content,
                log_label = "WA interactive",
            })
        else
            local function run_site_turn(turn_messages, usage, recovery, can_retry)
                return run_slug_agent_core_turn({
                    user_id = user_id,
                    slug = slug,
                    thread_id = tid,
                    session_id = session_id,
                    session = session,
                    config = config,
                    send_event = send_event,
                    ch = ch,
                    messages = turn_messages,
                    site_name = site_name,
                    language = uc.language,
                    base = base,
                    background = false,
                    is_compact = is_compact,
                    compact_recovery = recovery,
                    compact_can_retry = can_retry,
                    client_tools = client_tools,
                    user_token = user_token,
                    fork_tool_fns = fork_tool_fns,
                    is_orphan = is_orphan,
                    allow_suspicious_tool_arguments = user_confirmed_tool_arguments,
                    user_confirmed_tool_arguments = has_new_user_content,
                    total_usage = usage,
                })
            end

            local recovery_messages = nil
            local compact_can_retry = false
            if is_compact and #messages > 1 then
                local compact_prompt = messages[#messages]
                local history = {}
                for i = 1, #messages - 1 do table.insert(history, messages[i]) end
                local stripped, changed = strip_tools_before_last_user(history)
                if changed then
                    table.insert(stripped, compact_prompt)
                    recovery_messages = stripped
                    compact_can_retry = true
                end
            end

            turn = run_site_turn(messages, total_usage, false, compact_can_retry)
            if is_compact and compact_can_retry and turn and turn.ai_error and not is_orphan() then
                print("[chat] manual compact failed; retry after stripping historical tool calls/results")
                turn = run_site_turn(recovery_messages, turn.total_usage or total_usage, true, false)
            end
        end
        messages = (turn and turn.messages) or messages
        total_usage = (turn and turn.total_usage) or total_usage
        local max_iterations = (turn and turn.max_iterations) or (config.agent_max_iterations or 100)

        local function restore_compact_history(handle)
            if not handle then handle = history_ch end
            if not handle then return end
            session.event_buffer = {}
            stream_history_packets(handle, {compact = true, thread_id = tid}, function(line)
                broadcast_event(user_id, slug, line)
            end, tid)
            ch = handle
        end

        -- Manual compact clears the browser list while the request runs. Restore
        -- the untouched durable conversation after an error or user stop.
        if is_compact and turn and (turn.ai_error or turn.was_stopped) then
            restore_compact_history()
        end

        -- Orphan (stop or newer session): skip history/done/usage writes.
        -- Compact paths already refreshed .agent_usage.json immediately; writing
        -- here would race a follow-up turn that may already own the slug.
        if is_orphan() then
            return
        end

        if turn and turn.hit_max_iterations then
            emit_max_iterations_warn({
                ch = ch,
                messages = messages,
                user_id = user_id,
                slug = slug,
                thread_id = tid,
                max_iterations = max_iterations,
                send_event = send_event,
            })
        end

        local compact_replaced = false
        if is_compact and turn and turn.done and not turn.ai_error and not turn.was_stopped then
            -- A successful one-iteration compact appends exactly one assistant
            -- summary. Never fall back to an older assistant from the input history.
            local candidate = messages[#messages]
            local last_assistant = candidate and candidate.role == "assistant"
                and type(candidate.content) == "string" and candidate.content:match("%S")
                and candidate or nil
            if last_assistant then
                -- Persist compacted result and re-stream durable rows (with ids).
                -- Manual compact runs with ch=nil so no live type=message was sent.
                local ch_compact = history_ch
                if ch_compact then
                    -- Same archive guard as do_compact: never replace durable history
                    -- when the archive cannot be created or written.
                    local archive_ok, archive_path, archive_err = pcall(
                        AgentCompact.archive_before_replace,
                        ch_compact,
                        tid,
                        {
                            user_id = user_id,
                            slug = slug,
                            workspace_base = base,
                        }
                    )
                    if not archive_ok then archive_err = archive_path end
                    if archive_err then
                        print("[chat] manual compact aborted: " .. tostring(archive_err))
                        send_event({type = "error", content = "compact aborted: " .. tostring(archive_err)})
                        restore_compact_history(ch_compact)
                    else
                        ch_compact:replace_all({ last_assistant }, tid)
                        persist_compact_usage(ch_compact, turn.last_usage, tid, config.ai_model, turn.last_duration_ms, nil)
                        compact_replaced = true
                        -- Drop compact AI stream chunks before durable summary packets.
                        session.event_buffer = {}
                        stream_history_packets(ch_compact, { compact = true, thread_id = tid }, function(line)
                            broadcast_event(user_id, slug, line)
                        end, tid)
                        ch = ch_compact
                    end
                end
            else
                restore_compact_history()
            end
        end

        -- Compact usage is billable, but its prompt_tokens describe the old
        -- conversation sent to the compact request, not the new summary history.
        -- Reset only the live-window fields; billed_* fields remain intact for
        -- lifetime accounting. The next real turn will establish fresh usage.
        if compact_replaced then
            total_usage.prompt_tokens = 0
            total_usage.completion_tokens = 0
            total_usage.total_tokens = 0
            total_usage.cached_tokens = 0
            total_usage.cache_creation_tokens = 0
        end
        H.write_agent_usage(base, total_usage, tid, ch)
        -- Leftover pending (e.g. Stop) stays server-side; expose for UI mirror only.
        -- No full messages payload — clients already received type=message per row.
        local event_prompt_cache_ttl = tonumber(config.ai_prompt_cache_ttl or config.prompt_cache_ttl
            or (type(config.ai_request_options) == "table" and config.ai_request_options.prompt_cache_ttl)) or nil
        local done_evt = {
            type = "done",
            compact = is_compact or nil,
            final = true,
            usage = total_usage,
            provider = config.ai_provider_display or config.ai_provider_name,
            model = config.ai_model,
            prompt_cache_ttl = event_prompt_cache_ttl,
            last_id = ch and ch.last_id and ch:last_id(tid) or nil,
            thread_id = tid,
        }
        if pend_left then done_evt.pending = pend_left end
        send_event(done_evt)
        session.finish_event = true
        -- Compact still bills Settings + site lifetime tokens; only turns skip +1.
        if not is_compact then
            total_usage.inc_turn = true
        end
        track_token_usage(user_id, config.ai_provider_name, config.ai_model, total_usage, slug)
        if type(M._schedule_expiry_compact) == "function" and not is_compact and not is_wa then
            M._schedule_expiry_compact(user_id, slug, tid, config, total_usage)
        end
        clear_chat_session(user_id, slug, tid, event_prompt_cache_ttl, true)

        -- Auto-hook OR pending drain (main thread, non-compact, non-WA).
        -- If the user queued a message (pending) while the turn ran, that takes
        -- priority over auto-hook — user intervention means no need to auto-ask.
        -- Note: the auto-hook / drain runners below dispatch via run_slug_agent_via_chat,
        -- whose own finish path does NOT re-run this block; so any pending queued while
        -- auto-hook is chaining would otherwise linger until the next manual turn.
        -- We therefore re-check pending inside the loop and hand control back to it.
        if not is_compact and not is_wa and tid == DEFAULT_THREAD_ID
            and type(run_slug_agent_via_chat) == "function" then
            -- Consume+run one pending message if present. Returns true if it ran.
            -- take_slug_pending always consumes; silent=false broadcasts UI update.
            local function drain_pending_once()
                if type(take_slug_pending) ~= "function" then return false end
                local leftover = take_slug_pending(user_id, slug, false, tid)
                if not leftover or leftover == "" then return false end
                pcall(run_slug_agent_via_chat,
                    user_id, slug, leftover, config, nil, {
                        thread_id = tid,
                        background = continuation_background,
                        client_tools = client_tools,
                        fork_tool_fns = fork_tool_fns,
                        system_prompt = interactive_system_prompt,
                        reuse_system_prompt = true,
                    })
                return true
            end

            if not drain_pending_once() then
                local ah = require "auto_hook"

                local function msg_has_ai_text(m)
                    if not m or m.role ~= "assistant" then return false end
                    local c = m.content
                    if type(c) == "string" then return c:match("%S") ~= nil end
                    if type(c) == "table" then
                        for _, p in ipairs(c) do
                            if type(p) == "string" and p:match("%S") then return true end
                            if type(p) == "table" and p.type == "text"
                                and type(p.text) == "string" and p.text:match("%S") then
                                return true
                            end
                        end
                    end
                    return false
                end

                local function is_assistant_error(m)
                    if not m or m.role ~= "assistant" then return false end
                    local c = type(m.content) == "string" and m.content:match("^%s*(.-)%s*$") or ""
                    return c:match("^%[Error%]") ~= nil or c:match("^Error:") ~= nil
                end

                local function history_needs_resume()
                    local rows = ch and ch:load_messages(tid) or messages
                    if type(rows) ~= "table" or #rows == 0 then return false end
                    for i = #rows, 1, -1 do
                        local m = rows[i]
                        if m and m.role ~= "notification" then
                            if m.role == "user" or m.role == "tool" then return true end
                            if m.role == "assistant" then
                                local tmp = { m }
                                strip_trailing_max_iterations_warn(tmp)
                                if #tmp == 0 then return true end
                                if is_assistant_error(m) then return true end
                                if type(m.tool_calls) == "table" and #m.tool_calls > 0 then return true end
                                if not msg_has_ai_text(m) then return true end
                                return false
                            end
                            return false
                        end
                    end
                    return false
                end

                local last_content = ""
                for i = #messages, 1, -1 do
                    local m = messages[i]
                    if m.role == "assistant" then
                        local text = extract_message_text(m.content)
                        if text:match("%S") then
                            last_content = text
                            break
                        end
                    end
                end
                local manual = true
                while true do
                    local fire, ah_text = ah.should_fire(user_id, slug, tid, last_content, { manual = manual })
                    manual = false
                    if not fire or not ah_text then break end
                    local rows = ch and ch:load_messages(tid) or messages
                    local last_row = type(rows) == "table" and rows[#rows] or nil
                    if is_stream_incomplete_error_msg(last_row) then
                        -- A partial provider stream is intentionally manual-only: do not
                        -- spend another request through the auto-hook path.
                        break
                    end
                    local resume_now = history_needs_resume()
                    if resume_now and ch then
                        -- Match the manual Resume path: remove generated recovery markers
                        -- before re-dispatching existing history.
                        persist_strip_trailing_recovery_errors(ch, tid)
                    end
                    local ok_vc, vc_ret, vc_err = pcall(run_slug_agent_via_chat,
                        user_id, slug, resume_now and nil or ah_text, config, nil, {
                            thread_id = tid,
                            background = continuation_background,
                            client_tools = client_tools,
                            fork_tool_fns = fork_tool_fns,
                            system_prompt = interactive_system_prompt,
                            reuse_system_prompt = true,
                        })
                    -- Lua-level throw = real bug, stop. Otherwise via_chat returns
                    -- either (last_content) on success or (nil, err) for
                    -- ai_error / cancelled / hit_max_iterations.
                    if not ok_vc then
                        ah.rollback(user_id, slug, tid)
                        break
                    end
                    if vc_ret == nil and vc_err == "cancelled" then
                        -- User pressed Stop — treat as explicit intervention.
                        ah.rollback(user_id, slug, tid)
                        break
                    end
                    -- Transfer / provider / max-iterations failures should NOT
                    -- kill the auto-hook chain: the error is reported as turn state
                    -- (turn.ai_error) and surfaced live, never as a durable assistant
                    -- row, and the per-thread counter still ticked, so max_auto_sends
                    -- caps the loop naturally. Feed the error text into last_content
                    -- so the next should_fire sees a non-completion reply.
                    last_content = vc_ret or ("[Error] " .. tostring(vc_err or "unknown"))
                    -- User queued a message during this auto-send/resume round: their
                    -- intervention wins — stop chaining and run it now.
                    if drain_pending_once() then break end
                end
            end
        end

        -- WA post-turn: IM sink + drain notification queue into auto-turn.
        if is_wa then
            local response_messages = {}
            for i = 2, #messages do
                if notification_indices[i] then
                    table.insert(response_messages, {
                        role = "notification", content = messages[i].content,
                    })
                else
                    table.insert(response_messages, messages[i])
                end
            end
            if type(finish_im_turn_sink) == "function" then
                finish_im_turn_sink(user_id, response_messages, nil, {
                    thread_id = tid,
                    target_slug = "__workspace_agent__",
                })
            end
            local queued = ChatSession.take_wa_message_queue(user_id)
            if queued and #queued > 0 and type(run_ws_agent_auto_turn) == "function" then
                local content = H.format_notifications(queued)
                local notif_msg = { role = "notification", content = content, thread_id = tid }
                if ch and type(message_event_after_persist) == "function" then
                    local ev = message_event_after_persist(ch, notif_msg, tid)
                    if ev then
                        broadcast_event(user_id, slug, "data: " .. json.encode(ev) .. "\n\n")
                    end
                end
                local dhist = ch and ch:load_for_ai(tid) or nil
                run_ws_agent_auto_turn(user_id, dhist, { thread_id = tid })
            end
        end

    end)()
end

return M
