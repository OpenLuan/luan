-- chat_session.lua: session keys, running sessions, pending, todo broadcast,
-- slug chat DB cache + WA dispatch/queue state (split from handle/api.lua).
-- Persist/stream/UI helpers remain in handle/api.lua for a later slice.
--
-- Module-owned state:
--   M.sessions, M.slug_pending, M.slug_chat_dbs
--   M.wa_pending_tasks, M.wa_message_queue, M.wa_last_provider (user_id keyed)
-- Wire deps from handle/api.lua:
--   M._stopped_sessions, M._site_channel, M._sanitize_utf8, M._WORKSPACES
--   M._notify_slug_chat_status (after bus helpers exist)
--   M._broadcast_event (optional; defaults to site_channel publish)

local chat_history = require "chat_history"
local agent_tools = require "agent_tools"
local json = require "fan.json"
local fork_completion = require "fork_completion"

local M = {}

M.sessions = {}
M.slug_pending = {}
M.slug_chat_dbs = {}
-- WA coordinator: dispatch_agent_task rows + notification queue + last provider tip.
-- Survives across turns (not per-session); keyed by user_id.
M.wa_pending_tasks = {}
M.wa_message_queue = {}
M.wa_last_provider = {}
M.MAX_RUNNING_THREADS_PER_SLUG = 3
M.DEFAULT_THREAD_ID = (chat_history and chat_history.DEFAULT_THREAD_ID) or "main"
M.PENDING_MAX_LEN = 100000

local chat_session = M.sessions
local slug_pending = M.slug_pending
local slug_chat_dbs = M.slug_chat_dbs
local DEFAULT_THREAD_ID = M.DEFAULT_THREAD_ID
local PENDING_MAX_LEN = M.PENDING_MAX_LEN

local function notify_slug_chat_status(...)
    local fn = M._notify_slug_chat_status
    if fn then return fn(...) end
end

function M.chat_key(user_id, slug)
    return tostring(user_id) .. ":" .. slug
end

function M.normalize_thread_id(tid)
    if chat_history and chat_history.normalize_thread_id then
        local n = chat_history.normalize_thread_id(tid)
        if n then return n end
    end
    if tid == nil or tid == "" then return DEFAULT_THREAD_ID end
    if type(tid) == "string" then return tid end
    return DEFAULT_THREAD_ID
end

function M.session_key(user_id, slug, thread_id)
    return tostring(user_id) .. ":" .. slug .. ":" .. M.normalize_thread_id(thread_id)
end

function M.parse_session_key(sk)
    if type(sk) ~= "string" then return nil end
    local uid, slug, thread_id = sk:match("^([^:]+):([^:]+):(.+)$")
    if not uid then
        uid, slug = sk:match("^([^:]+):(.+)$")
        thread_id = DEFAULT_THREAD_ID
    end
    if not uid or not slug then return nil end
    return uid, slug, thread_id or DEFAULT_THREAD_ID
end

function M.count_running_threads_for_slug(user_id, slug)
    local n = 0
    local prefix = tostring(user_id) .. ":" .. slug .. ":"
    for sk, session in pairs(chat_session) do
        if session and type(sk) == "string" and sk:sub(1, #prefix) == prefix then
            n = n + 1
        end
    end
    return n
end

function M.list_running_threads_for_user(user_id)
    local out = json.array()
    local prefix = tostring(user_id) .. ":"
    for sk, session in pairs(chat_session) do
        if session and type(sk) == "string" and sk:sub(1, #prefix) == prefix then
            local _, slug, thread_id = M.parse_session_key(sk)
            if slug and slug ~= "" then
                table.insert(out, {
                    slug = slug,
                    thread_id = thread_id or DEFAULT_THREAD_ID,
                    session_id = session.id,
                })
            end
        end
    end
    return out
end

function M.list_running_slugs_for_user(user_id)
    local seen = {}
    local out = json.array()
    for _, t in ipairs(M.list_running_threads_for_user(user_id)) do
        if t.slug and not seen[t.slug] then
            seen[t.slug] = true
            table.insert(out, t.slug)
        end
    end
    return out
end

function M.slug_has_running_thread(user_id, slug)
    return M.count_running_threads_for_slug(user_id, slug) > 0
end

-- Tool-created forks (chat_thread.ephemeral=1): still drive green/running, but
-- clients should not yellow-dot or browser-notify on finish (main polls fork_result).
function M.thread_is_ephemeral(user_id, slug, thread_id)
    local tid = M.normalize_thread_id(thread_id)
    if tid == DEFAULT_THREAD_ID then return false end
    local sk = M.session_key(user_id, slug, tid)
    local sess = chat_session[sk]
    if sess and sess.ephemeral == true then return true end
    local ok, ch = pcall(M.get_slug_chat_db, user_id, slug)
    if not ok or not ch or type(ch.get_thread) ~= "function" then return false end
    local meta = ch:get_thread(tid)
    return meta and meta.ephemeral == true
end

function M.set_chat_session(user_id, slug, session, thread_id)
    local tid = M.normalize_thread_id(thread_id or (session and session.thread_id))
    local sk = M.session_key(user_id, slug, tid)
    if session then
        session.thread_id = tid
        -- Cache flag on session so clear path does not re-open DB if already known.
        if session.ephemeral == nil then
            local ok, ch = pcall(M.get_slug_chat_db, user_id, slug)
            if ok and ch and type(ch.get_thread) == "function" then
                local meta = ch:get_thread(tid)
                if meta and meta.ephemeral then session.ephemeral = true end
            end
        end
        chat_session[sk] = session
        notify_slug_chat_status(user_id, slug, "running", session.id, tid, "running", session.ephemeral == true)
    else
        local was_ephem = M.thread_is_ephemeral(user_id, slug, tid)
        chat_session[sk] = nil
        if not M.slug_has_running_thread(user_id, slug) then
            notify_slug_chat_status(user_id, slug, "idle", nil, tid, "idle", was_ephem)
        else
            notify_slug_chat_status(user_id, slug, "running", nil, tid, "idle", was_ephem)
        end
    end
    return sk
end

function M.clear_chat_session(user_id, slug, thread_id, prompt_cache_ttl, finish_event)
    local tid = M.normalize_thread_id(thread_id)
    local sk = M.session_key(user_id, slug, tid)
    if chat_session[sk] then
        local session = chat_session[sk]
        local was_ephem = M.thread_is_ephemeral(user_id, slug, tid)
        local status_ttl = prompt_cache_ttl ~= nil and prompt_cache_ttl or session.prompt_cache_ttl
        local status_finish = finish_event == true or session.finish_event == true
        chat_session[sk] = nil
        if not M.slug_has_running_thread(user_id, slug) then
            notify_slug_chat_status(user_id, slug, "idle", nil, tid, "idle", was_ephem,
                status_ttl, status_finish)
        else
            notify_slug_chat_status(user_id, slug, "running", nil, tid, "idle", was_ephem)
        end
    end
end

function M.get_chat_session(user_id, slug, thread_id)
    return chat_session[M.session_key(user_id, slug, thread_id)]
end

function M.get_slug_chat_db(user_id, slug)
    -- WA reserved slug uses workspace_base → workspaces/{uid}/.chat.db
    -- (open_slug migrates legacy .ws_agent_chat.db once).
    local ck = M.chat_key(user_id, slug)
    if not slug_chat_dbs[ck] then
        local base = agent_tools.workspace_base(user_id, slug)
        slug_chat_dbs[ck] = chat_history.open_slug(base)
    end
    return slug_chat_dbs[ck]
end

function M.release_slug_chat_db(user_id, slug)
    require("process_completion").clear(user_id, slug)
    local prefix = tostring(user_id) .. ":" .. slug .. ":"
    local ck = M.chat_key(user_id, slug)
    local any = false
    local stopped = M._stopped_sessions
    for sk, session in pairs(chat_session) do
        if session and type(sk) == "string" and (sk:sub(1, #prefix) == prefix or sk == ck) then
            if type(stopped) == "table" then
                stopped[session.id] = true
            end
            chat_session[sk] = nil
            any = true
        end
    end
    if any then
        notify_slug_chat_status(user_id, slug, "idle", nil, DEFAULT_THREAD_ID)
    end
    for sk, _ in pairs(slug_pending) do
        if type(sk) == "string" and (sk:sub(1, #prefix) == prefix or sk == ck) then
            slug_pending[sk] = nil
        end
    end
    local ch = slug_chat_dbs[ck]
    local base = agent_tools.workspace_base(user_id, slug)
    if ch then
        pcall(function() ch:release() end)
        slug_chat_dbs[ck] = nil
    end
    if base then
        chat_history.evict(base .. "/.chat.db")
        chat_history.evict(base .. "/.ws_agent_chat.db")
    end
    local mem = agent_tools.agent_memory
    if mem and mem.evict then
        pcall(mem.evict, user_id, slug, "slug")
    end
end

local function broadcast_event(user_id, slug, evt_str)
    if type(M._broadcast_event) == "function" then
        return M._broadcast_event(user_id, slug, evt_str)
    end
    if M._site_channel and M._sanitize_utf8 then
        M._site_channel:publish_raw(M.chat_key(user_id, slug), M._sanitize_utf8(evt_str))
    end
end

function M.pending_snapshot(sk)
    local t = slug_pending[sk]
    if type(t) == "string" and t ~= "" then return t end
    return nil
end

function M.broadcast_pending_update(user_id, slug, thread_id)
    local tid = M.normalize_thread_id(thread_id)
    local text = M.pending_snapshot(M.session_key(user_id, slug, tid))
    if text == nil then
        broadcast_event(user_id, slug,
            'data: {"type":"pending_update","pending":null,"thread_id":'
            .. json.encode(tid) .. "}\n\n")
    else
        broadcast_event(user_id, slug, "data: " .. json.encode({
            type = "pending_update",
            pending = text,
            thread_id = tid,
        }) .. "\n\n")
    end
end

function M.todo_snapshot(user_id, slug, thread_id)
    local todo = agent_tools.agent_todo
    if not todo or not todo.snapshot then return json.array() end
    local ok, res = pcall(todo.snapshot, {
        user_id = user_id,
        slug = slug,
        thread_id = M.normalize_thread_id(thread_id),
    })
    if ok and res and type(res.items) == "table" then
        return res.items
    end
    return json.array()
end

function M.broadcast_todo_update(user_id, slug, items, thread_id)
    local tid = M.normalize_thread_id(thread_id)
    if items == nil then items = M.todo_snapshot(user_id, slug, tid) end
    local ok_enc, payload = pcall(json.encode, {
        type = "todo_update",
        items = items,
        thread_id = tid,
    })
    if not ok_enc then
        print("[todo] encode todo_update failed: " .. tostring(payload))
        return
    end
    broadcast_event(user_id, slug, "data: " .. payload .. "\n\n")
end

-- Process updates are slug-wide, deliberately not attached to a chat thread.
function M.broadcast_process_update(user_id, slug, processes)
    broadcast_event(user_id, slug, "data: " .. json.encode({
        type = "process_update", slug = slug, processes = processes or json.array(),
    }) .. "\n\n")
end

function M.maybe_broadcast_todo_from_tool(user_id, slug, tool_name, send_event, thread_id)
    if tool_name ~= "todo" then
        return
    end
    local tid = M.normalize_thread_id(thread_id)
    local evt = {
        type = "todo_update",
        items = M.todo_snapshot(user_id, slug, tid),
        thread_id = tid,
    }
    if send_event then
        local ok_send, serr = pcall(send_event, evt)
        if not ok_send then
            print("[todo] send_event todo_update failed: " .. tostring(serr))
        end
    else
        M.broadcast_todo_update(user_id, slug, evt.items, tid)
    end
end

function M.append_slug_pending(user_id, slug, chunk, thread_id)
    if type(chunk) ~= "string" then return nil, "invalid" end
    chunk = chunk:match("^%s*(.-)%s*$") or ""
    if chunk == "" then return nil, "empty" end
    local tid = M.normalize_thread_id(thread_id)
    local sk = M.session_key(user_id, slug, tid)
    local cur = slug_pending[sk]
    local next_text
    if type(cur) == "string" and cur ~= "" then
        next_text = cur .. "\n\n" .. chunk
    else
        next_text = chunk
    end
    if #next_text > PENDING_MAX_LEN then
        next_text = next_text:sub(1, PENDING_MAX_LEN)
    end
    slug_pending[sk] = next_text
    M.broadcast_pending_update(user_id, slug, tid)
    return next_text
end

function M.take_slug_pending(user_id, slug, silent, thread_id)
    local tid = M.normalize_thread_id(thread_id)
    local sk = M.session_key(user_id, slug, tid)
    local t = slug_pending[sk]
    slug_pending[sk] = nil
    if type(t) == "string" and t ~= "" then
        if not silent then M.broadcast_pending_update(user_id, slug, tid) end
        return t
    end
    return nil
end

function M.clear_slug_pending(user_id, slug, thread_id)
    local tid = M.normalize_thread_id(thread_id)
    require("process_completion").clear(user_id, slug, tid)
    local sk = M.session_key(user_id, slug, tid)
    if slug_pending[sk] then
        slug_pending[sk] = nil
        M.broadcast_pending_update(user_id, slug, tid)
    end
end

-- drain needs persist helpers from api; expose core take + leave drain in api
-- or accept inject:
--   M._message_event_after_persist, M._persist_message
function M.drain_slug_pending_into(user_id, slug, messages, ch, send_event, thread_id)
    local tid = M.normalize_thread_id(thread_id)
    local injected = require("process_completion").drain(user_id, slug, tid, messages,
        function(assistant, tool)
            assert(ch and ch.db, "chat db unavailable for process completion")
            assert(ch.db:exec("SAVEPOINT process_completion") == 0, ch.db:errmsg())
            local ok, err = pcall(function()
                for _, msg in ipairs({assistant, tool}) do
                    msg.thread_id = tid
                    msg.id = assert(ch:append(msg, tid), "process completion history append failed")
                    local stmt = assert(ch.db:prepare("SELECT role, tool_call_id, tool_calls FROM chat_message WHERE id=? AND thread_id=?"))
                    stmt:bind_values(msg.id, tid)
                    local stored
                    for row in stmt:nrows() do stored = row end
                    stmt:finalize()
                    assert(stored and stored.role == msg.role
                        and (msg.role == "assistant" and stored.tool_calls == json.encode(msg.tool_calls)
                            or msg.role == "tool" and stored.tool_call_id == msg.tool_call_id),
                        "process completion history insert failed")
                end
                assert(ch.db:exec("RELEASE process_completion") == 0, ch.db:errmsg())
            end)
            if not ok then
                ch.db:exec("ROLLBACK TO process_completion")
                ch.db:exec("RELEASE process_completion")
                error(err, 0)
            end
            if send_event then
                for _, msg in ipairs({assistant, tool}) do
                    local ev = chat_history.message_event(msg)
                    if ev then pcall(send_event, ev) end
                end
            end
        end, send_event, function(args, tool_opts)
            local opts = {user_id=user_id,thread_id=tid}
            if type(tool_opts) == "table" then
                for k, v in pairs(tool_opts) do opts[k] = v end
            end
            return agent_tools.execute_tool(slug, "process", args, opts)
        end)
    local fork_injected = fork_completion.drain(user_id, slug, tid, messages, ch,
        function(assistant, tool)
            assert(ch and ch.db, "chat db unavailable for fork completion")
            assert(ch.db:exec("SAVEPOINT fork_completion") == 0, ch.db:errmsg())
            local ok, err = pcall(function()
                for _, msg in ipairs({assistant, tool}) do
                    msg.thread_id = tid
                    msg.id = assert(ch:append(msg, tid), "fork completion history append failed")
                end
                assert(ch.db:exec("RELEASE fork_completion") == 0, ch.db:errmsg())
            end)
            if not ok then
                ch.db:exec("ROLLBACK TO fork_completion")
                ch.db:exec("RELEASE fork_completion")
                error(err, 0)
            end
        end,
        send_event)
    injected = injected or fork_injected
    local text = M.take_slug_pending(user_id, slug, true, tid)
    if not text then return injected end
    local user_msg = { role = "user", content = text, thread_id = tid }
    table.insert(messages, user_msg)
    if send_event then
        local persist_ev = M._message_event_after_persist
        if type(persist_ev) == "function" then
            local ev = persist_ev(ch, user_msg, tid)
            if ev then send_event(ev) end
        end
    elseif ch then
        local persist_msg = M._persist_message
        if type(persist_msg) == "function" then
            persist_msg(ch, user_msg, tid)
        end
    end
    M.broadcast_pending_update(user_id, slug, tid)
    return true
end

--- Ensure WA dispatch task map for user (shared across concurrent WA sessions).
function M.ensure_wa_pending_tasks(user_id)
    user_id = tonumber(user_id) or user_id
    if not user_id then return nil end
    local t = M.wa_pending_tasks[user_id]
    if type(t) ~= "table" then
        t = {}
        M.wa_pending_tasks[user_id] = t
    end
    return t
end

--- Ensure WA notification queue for user (task_complete / external notify).
function M.ensure_wa_message_queue(user_id)
    user_id = tonumber(user_id) or user_id
    if not user_id then return nil end
    local t = M.wa_message_queue[user_id]
    if type(t) ~= "table" then
        t = {}
        M.wa_message_queue[user_id] = t
    end
    return t
end

function M.get_wa_last_provider(user_id)
    user_id = tonumber(user_id) or user_id
    if not user_id then return nil end
    return M.wa_last_provider[user_id]
end

function M.set_wa_last_provider(user_id, name, model)
    user_id = tonumber(user_id) or user_id
    if not user_id then return end
    M.wa_last_provider[user_id] = { name = name, model = model }
end

--- Take and clear the WA notification queue (returns array copy).
function M.take_wa_message_queue(user_id)
    user_id = tonumber(user_id) or user_id
    if not user_id then return nil end
    local q = M.wa_message_queue[user_id]
    if type(q) ~= "table" or #q == 0 then return nil end
    local out = {}
    for i = 1, #q do out[i] = q[i] end
    M.wa_message_queue[user_id] = {}
    return out
end

function M.push_wa_message(user_id, msg)
    local q = M.ensure_wa_message_queue(user_id)
    if not q or type(msg) ~= "table" then return false end
    table.insert(q, msg)
    return true
end

return M
