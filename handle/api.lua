local H = require "api_helpers"
local wait_poll = require "wait_poll"
local Auth = require "api_auth"
local Config = require "api_config"
local SlugAccess = require "slug_access"
local ServiceConnections = require "api_service_connections"
local Sites = require "api_sites"
local Providers = require "api_providers"
local MemoryApi = require "api_memory"
local ImApi = require "api_im"
local CronH = require "api_cron"
local Maint = require "api_maint"
local SlugSystemPrompt = require "slug_system_prompt"
local AgentCompact = require "agent_compact"
local AgentExpiryCompact = require "agent_expiry_compact"
local AgentForkTools = require "agent_fork_tools"
local AgentSlugTurn = require "agent_slug_turn"
local AgentChatApi = require "api_agent_chat"
local WsAgentApi = require "api_ws_agent"
local WsBus = require "api_ws_bus"
local AgentWsTurn = require "agent_ws_turn"
local im_core = require "im_core"
local ai_skills = require "ai_skills"
local RemoteHands = require "remote_hands"
local RemoteHandsClient = require "remote_hands_client"
local LlmTrace = require "llm_trace"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local utils = require "fan.utils"
local lfs = require "lfs"
local http = require "fan.http"

local fan = require "fan"
local auth_cache = require "auth_cache"
local agent_tools = require "agent_tools"
local agent_runtime = require "agent_runtime"
local usage_flush = require "usage_flush"
local ai_stream = require "ai_streaming"
local Channel = require "channel"
local execute_tool = agent_tools.execute_tool

local sanitize_utf8 = require("utf8_util").sanitize_utf8
local chat_history = require "chat_history"
local multimodal = require "multimodal"
local media_store = require "media_store"
local ui_runtime = require "ui_runtime"
local ui_runtime_util = require "ui_runtime_util"

-- Register built-in IM adapters only (no resume/poll here).
-- Inbound loops are started by service/im_runtime.lua via service.start().
do
    local ok_fake, fake_ad = pcall(require, "im_adapters_fake")
    if ok_fake and fake_ad then
        im_core.register_adapter(fake_ad)
    end
    local ok_tg, tg_ad = pcall(require, "im_adapters_telegram")
    if ok_tg and tg_ad then
        im_core.register_adapter(tg_ad)
    end
    local ok_wx, wx_ad = pcall(require, "im_adapters_weixin")
    if ok_wx and wx_ad then
        im_core.register_adapter(wx_ad)
    end
end

-- Documents that can be sent to the LLM as-is (multimodal.is_doc_mime is the
-- single source of truth for the allowed doc MIME set).

-- Open (or reuse) a slug chat DB and return the handle.
-- The handle is NOT cached — callers open, use, close.
local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local TMP_DIR = (documentRoot or "/root/") .. "tmp"
local read_config = Config.read_config
local write_config = Config.write_config
local read_config_for_user = Config.read_config_for_user


local pending_tool_results = {}
local stopped_sessions = {}
-- Server-side tool calls that continue after a user Stop. Keyed by user/site/thread.
local active_server_tools = {}

-- forward declarations (defined later, used in earlier functions)
local get_user_config = Config.get_user_config
local site_channel = Channel.new({keepalive_interval = 15})
-- WA shared loop helpers (assigned after fallback_client_tool).
local make_ws_execute_tool
local run_ws_agent_core_turn

-- Session/pending/DB cache (split to chat_session.lua).
local ChatSession = require "chat_session"
ChatSession._stopped_sessions = stopped_sessions
ChatSession._site_channel = site_channel
ChatSession._sanitize_utf8 = sanitize_utf8
ChatSession._WORKSPACES = WORKSPACES
-- _notify_slug_chat_status / _broadcast_event / persist hooks wired below.

-- Ephemeral provider snapshot broadcast (chat SSE push; not persisted).
local ProvidersSnapshot = require "providers_snapshot"
ProvidersSnapshot._site_channel = site_channel
ProvidersSnapshot._sanitize_utf8 = sanitize_utf8

local chat_session = ChatSession.sessions
local slug_pending = ChatSession.slug_pending
local slug_chat_dbs = ChatSession.slug_chat_dbs
local MAX_RUNNING_THREADS_PER_SLUG = ChatSession.MAX_RUNNING_THREADS_PER_SLUG
local DEFAULT_THREAD_ID = ChatSession.DEFAULT_THREAD_ID

-- Token usage buffers + track/flush (usage_flush.lua; extract in usage.lua).
Config._get_token_usage_buf = usage_flush.get_token_usage_buf
Config._set_token_usage_buf = usage_flush.set_token_usage_buf
Config._get_agent_token_usage_buf = usage_flush.get_agent_token_usage_buf
Sites._get_agent_token_usage_buf = usage_flush.get_agent_token_usage_buf

local track_token_usage = usage_flush.track_token_usage
local add_function_calls = usage_flush.add_function_calls
local accumulate_iter_usage = usage_flush.accumulate_iter_usage

-- Session keys / running sessions / slug DB (chat_session.lua).
local chat_key = ChatSession.chat_key
local normalize_thread_id = ChatSession.normalize_thread_id
local session_key = ChatSession.session_key
local parse_session_key = ChatSession.parse_session_key
local count_running_threads_for_slug = ChatSession.count_running_threads_for_slug
local list_running_threads_for_user = ChatSession.list_running_threads_for_user
local list_running_slugs_for_user = ChatSession.list_running_slugs_for_user
local slug_has_running_thread = ChatSession.slug_has_running_thread
local set_chat_session = ChatSession.set_chat_session
local clear_chat_session = ChatSession.clear_chat_session
local get_chat_session = ChatSession.get_chat_session
local get_slug_chat_db = ChatSession.get_slug_chat_db
local release_slug_chat_db = ChatSession.release_slug_chat_db

-- Forward-declared: set after bus helpers exist; also inject into ChatSession.
local notify_slug_chat_status

-- Events that may be replayed after reconnect (not yet durable messages).
-- Persisted chat rows are always re-read from SQLite as type=message.
local REPLAYABLE_EVENT_TYPES = {
    chunk = true,
    thinking = true,
    thinking_content = true,
    assistant_end = true,
    usage = true,
    retrying = true,
    provider_failover = true,
    error = true,
    connected = true,
}

local function is_replayable_event(event_data)
    return type(event_data) == "table" and REPLAYABLE_EVENT_TYPES[event_data.type] == true
end

-- Stream events for a generation that has already been persisted as type=message.
-- Drop them from event_buffer so reconnect does not re-animate reasoning/content.
local STREAM_GENERATION_EVENT_TYPES = {
    chunk = true,
    thinking = true,
    thinking_content = true,
    assistant_end = true,
}

local function prune_stream_generation_events(session)
    if not session or type(session.event_buffer) ~= "table" then return end
    local buf = session.event_buffer
    if #buf == 0 then return end
    local out = {}
    for i = 1, #buf do
        local evt_str = buf[i]
        local t = type(evt_str) == "string" and evt_str:match('"type"%s*:%s*"([^"]+)"') or nil
        if not t or not STREAM_GENERATION_EVENT_TYPES[t] then
            out[#out + 1] = evt_str
        end
    end
    session.event_buffer = out
end

-- Append a stable chat row and return id; mutates msg.id when successful.
-- thread_id scopes the row (default main via chat_history).
local function persist_message(ch, msg, thread_id)
    if not ch or type(msg) ~= "table" then return nil end
    local tid = thread_id or msg.thread_id
    if tid then msg.thread_id = normalize_thread_id(tid) end
    local id = ch:append(msg, tid)
    if id ~= nil then msg.id = id end
    return id
end

-- Persist + build type=message event (for live broadcast). Does not touch event_buffer.
-- Without a DB handle there is no durable row — return nil so callers do not
-- broadcast a no-id message that duplicates streamed content (manual compact).
local function message_event_after_persist(ch, msg, thread_id)
    if not ch then return nil end
    persist_message(ch, msg, thread_id)
    return chat_history.message_event(msg)
end

local STREAM_INCOMPLETE_ERROR_CONTENT = "[Error] Response stream ended early. Resume to continue."
local STREAM_INCOMPLETE_MARKER = "__stream_incomplete__"

-- Legacy assistant error rows live in agent_compact (pure, unit-tested). They are
-- no longer persisted by agent_runtime.lua, but histories from older builds may
-- still carry them; strip them before a request so strict providers (Anthropic)
-- never see history ending on an assistant turn.
local is_assistant_error_row = AgentCompact.is_assistant_error_row
local strip_assistant_error_rows = AgentCompact.strip_assistant_error_rows

local function is_stream_incomplete_marker(m)
    return type(m) == "table" and m.role == "notification" and m.content == STREAM_INCOMPLETE_MARKER
end

local function is_stream_incomplete_error_msg(m)
    if type(m) ~= "table" or m.role ~= "assistant" then return false end
    return type(m.content) == "string"
        and m.content:match("^%s*(.-)%s*$") == STREAM_INCOMPLETE_ERROR_CONTENT
end

local function strip_trailing_stream_incomplete_error(msgs)
    if type(msgs) ~= "table" then return msgs end
    while #msgs > 0 and (is_stream_incomplete_error_msg(msgs[#msgs]) or is_stream_incomplete_marker(msgs[#msgs])) do
        table.remove(msgs)
    end
    return msgs
end

-- Max-iterations stop: plain assistant note. UI shows Resume bar (not "say continue").
-- On resume the trailing warn is stripped so it does not pollute the next AI turn.
local function max_iterations_warn_content(max_iterations)
    local n = tonumber(max_iterations) or 0
    return string.format(
        "[Warning] Reached max iterations (%d). Click Resume to continue.",
        n
    )
end

local function is_max_iterations_warn_msg(m)
    if type(m) ~= "table" or m.role ~= "assistant" then return false end
    local c = m.content
    if type(c) ~= "string" or c == "" then return false end
    -- Only the exact server-generated stop note; normal replies may discuss this phrase.
    return c:match("^%s*%[Warning%]%s+Reached max iterations %(%d+%)%.%s+Click Resume to continue%.?%s*$") ~= nil
end

local function strip_trailing_max_iterations_warn(msgs)
    if type(msgs) ~= "table" then return msgs end
    while #msgs > 0 and is_max_iterations_warn_msg(msgs[#msgs]) do
        table.remove(msgs)
    end
    return msgs
end

-- Drop generated recovery markers + legacy assistant error rows from durable
-- history before a resume/new turn re-dispatches it.
local function persist_strip_trailing_recovery_errors(ch, thread_id)
    if not ch or type(ch.load_messages) ~= "function" then return false end
    local rows = ch:load_messages(thread_id)
    if type(rows) ~= "table" or #rows == 0 then return false end
    local n0 = #rows
    strip_trailing_max_iterations_warn(rows)
    strip_trailing_stream_incomplete_error(rows)
    local changed = #rows < n0
    local stripped, err_changed = strip_assistant_error_rows(rows)
    if err_changed then
        rows = stripped
        changed = true
    end
    if not changed then return false end
    if type(ch.replace_all) == "function" then
        ch:replace_all(rows, thread_id)
        return true
    end
    return false
end

local persist_strip_trailing_max_iterations_warn = persist_strip_trailing_recovery_errors

-- Persist + broadcast a max-iterations warning (site chat or workspace agent).
local function emit_max_iterations_warn(opts)
    opts = opts or {}
    local ch = opts.ch
    local messages = opts.messages
    local tid = opts.thread_id
    local max_iterations = opts.max_iterations
    local send_event = opts.send_event
    if type(messages) ~= "table" or type(send_event) ~= "function" then return end
    local warn_h = {
        role = "assistant",
        content = max_iterations_warn_content(max_iterations),
    }
    table.insert(messages, warn_h)
    local ev = message_event_after_persist(ch, warn_h, tid)
    if ev then send_event(ev) end
end

-- Wall-clock ms for chat WS connect staging (align with browser [chat-perf] openMs/streamMs).
local function chat_ws_now()
    return utils.gettime()
end

local function chat_ws_ms(t0)
    if not t0 then return 0 end
    return math.floor((chat_ws_now() - t0) * 1000 + 0.5)
end

local function chat_ws_perf(user_id, slug, parts)
    local bits = {
        "[chat-ws-perf]",
        "user_id=" .. tostring(user_id or "?"),
        "slug=" .. tostring(slug or "?"),
    }
    if type(parts) == "table" then
        for i = 1, #parts do
            bits[#bits + 1] = parts[i]
        end
    end
    print(table.concat(bits, " "))
end

-- Write history as multiple SSE/WS packets:
--   history_begin, history_messages* (batched), history_end.
-- Live updates still use type=message. write_fn gets full "data: ...\n\n" frames.
-- Prefer chat_history splice+batch (no per-row tool_calls decode).
-- thread_id filters messages (default main). Envelope gets thread_id for clients.
local HISTORY_MSG_BATCH = 40

local function stream_history_packets(ch, envelope, write_fn, thread_id)
    if type(write_fn) ~= "function" then return 0 end
    local tid = normalize_thread_id(thread_id or (envelope and envelope.thread_id))
    if type(envelope) == "table" then
        envelope.thread_id = tid
    end
    local last_id = (ch and ch.last_id and ch:last_id(tid)) or 0
    local begin_line = chat_history.sse_history_begin(envelope, last_id)
    if begin_line then write_fn(begin_line) end
    local msg_n = 0

    if ch and type(ch.each_history_messages_batch_sse) == "function" then
        msg_n = ch:each_history_messages_batch_sse(HISTORY_MSG_BATCH, function(line)
            if type(line) == "string" and line ~= "" then write_fn(line) end
        end, tid) or 0
    elseif ch and type(ch.each_message_event_json) == "function" then
        -- Older chat_history without batch helper: still emit history_messages frames.
        local objs = {}
        local function flush()
            if #objs == 0 then return end
            write_fn('data: {"type":"history_messages","thread_id":'
                .. json.encode(tid) .. ',"messages":['
                .. table.concat(objs, ",") .. "]}\n\n")
            msg_n = msg_n + #objs
            objs = {}
        end
        ch:each_message_event_json(function(obj_json)
            if type(obj_json) == "string" and obj_json ~= "" then
                objs[#objs + 1] = obj_json
                if #objs >= HISTORY_MSG_BATCH then flush() end
            end
        end, tid)
        flush()
    end

    local end_line = chat_history.sse_history_end(last_id, envelope)
    if end_line then write_fn(end_line) end
    return msg_n
end

-- Site bus publish (single channel for all slugs including __workspace_agent__).
local function broadcast_event(user_id, slug, evt_str)
    site_channel:publish_raw(chat_key(user_id, slug), sanitize_utf8(evt_str))
end
ChatSession._broadcast_event = broadcast_event
-- WA sidebar/events: same site bus under reserved slug (no legacy user-keyed bus).
local function broadcast_ws_agent_event(user_id, evt_str)
    broadcast_event(user_id, "__workspace_agent__", evt_str)
end

--- History walker for ensure_mounted (reload recovery).
local function chat_each_message_fn(user_id, slug)
    return function(cb)
        local ch = get_slug_chat_db(user_id, slug)
        if not ch or type(ch.each_message) ~= "function" then return end
        ch:each_message(cb)
    end
end

--- Handle client ui_event / ui_event_batch; publish ui_patch on site channel.
-- Returns patch table or nil, err
local function handle_ui_client_message(user_id, slug, data)
    if type(data) ~= "table" then return nil, "invalid" end
    local dtype = data.type
    local card_id = data.card_id
    local events = nil
    if dtype == "ui_event_batch" then
        events = data.events
    elseif dtype == "ui_event" then
        events = {
            { node_id = data.node_id, event = data.event, value = data.value },
        }
    else
        return nil, "not_ui_event"
    end
    local patch, err = ui_runtime.handle_event_batch(
        user_id, slug, card_id, events, chat_each_message_fn(user_id, slug))
    if not patch then
        local err_s = tostring(err or "handle_failed")
        -- Notify clients to freeze the card when runtime marks broken.
        if err_s:find("^broken", 1, true) or err_s:find("broken:", 1, true) then
            local ok_b, broken_payload = pcall(json.encode, {
                type = "ui_broken",
                card_id = card_id,
                error = err_s:gsub("^broken:%s*", ""),
            })
            if ok_b then
                broadcast_event(user_id, slug, "data: " .. broken_payload .. "\n\n")
            end
        elseif err_s == "not_mounted" then
            local ok_e, err_payload = pcall(json.encode, {
                type = "ui_event_error",
                card_id = card_id,
                error = "card not mounted",
            })
            if ok_e then
                broadcast_event(user_id, slug, "data: " .. err_payload .. "\n\n")
            end
        end
        return nil, err or "handle_failed"
    end
    local to_enc = ui_runtime_util.json_ready(patch)
    local ok_enc, payload = pcall(json.encode, to_enc)
    if ok_enc and type(payload) == "string" then
        local frame = "data: " .. payload .. "\n\n"
        broadcast_event(user_id, slug, frame)
        -- Mirror final event patches to WA canvas subscribers (same as mid flush).
        if slug ~= "__workspace_agent__" then
            broadcast_event(user_id, "__workspace_agent__", frame)
        end
    else
        print("[ui_runtime] encode ui_patch failed: " .. tostring(payload))
    end
    return patch
end

--- After history render, remount UI runtimes from durable messages, then push live model.
-- send_fn(evt_str) receives a full SSE line including trailing newlines.
-- ch optional: chat history handle with each_message / each_message_for_ui_remount.
-- Returns n_events, remount_ms, encode_ms (for [chat-ws-perf]).
local function send_ui_connect_sync(user_id, slug, send_fn, ch)
    if type(send_fn) ~= "function" then return 0, 0, 0 end
    local t_remount0 = chat_ws_now()
    -- 1) Persistent widgets table first (admin Open path): live model + runtime, O(widgets).
    -- 2) History seeds only fill missing / ephemeral cards; already-mounted ids are skipped.
    pcall(ui_runtime.remount_saved_widgets, user_id, slug, ch)
    if ch then
        local walker
        if type(ch.each_message_for_ui_remount) == "function" then
            walker = function(cb)
                ch:each_message_for_ui_remount(cb)
            end
        elseif type(ch.each_message) == "function" then
            walker = function(cb)
                ch:each_message(cb)
            end
        end
        if walker then
            pcall(ui_runtime.remount_from_history, user_id, slug, walker)
        end
    end
    local remount_ms = chat_ws_ms(t_remount0)

    local t_enc0 = chat_ws_now()
    local ok, events = pcall(ui_runtime.build_connect_sync_events, user_id, slug)
    if not ok or type(events) ~= "table" then
        return 0, remount_ms, chat_ws_ms(t_enc0)
    end
    local n = 0
    for _, ev in ipairs(events) do
        -- Patch payloads may nest bare {}; sanitize like api_widgets open.
        local to_enc = ui_runtime_util.json_ready(ev)
        local ok_enc, payload = pcall(json.encode, to_enc)
        if ok_enc and type(payload) == "string" then
            pcall(send_fn, "data: " .. payload .. "\n\n")
            n = n + 1
        else
            print("[ui_runtime] encode connect ui_patch failed: " .. tostring(payload))
        end
    end
    return n, remount_ms, chat_ws_ms(t_enc0)
end

-- Pending / todo broadcast (chat_session.lua). drain needs persist hooks.
ChatSession._message_event_after_persist = message_event_after_persist
ChatSession._persist_message = persist_message
local pending_snapshot = ChatSession.pending_snapshot
local broadcast_pending_update = ChatSession.broadcast_pending_update
local todo_snapshot = ChatSession.todo_snapshot
local broadcast_todo_update = ChatSession.broadcast_todo_update
local maybe_broadcast_todo_from_tool = ChatSession.maybe_broadcast_todo_from_tool
local append_slug_pending = ChatSession.append_slug_pending
local take_slug_pending = ChatSession.take_slug_pending
local clear_slug_pending = ChatSession.clear_slug_pending
local drain_slug_pending_into = ChatSession.drain_slug_pending_into

usage_flush.start_loop()

-- Client-tool sets / cron / proxy (api_ws_bus.lua).
local CLIENT_TOOLS = WsBus.CLIENT_TOOLS
local SITE_AGENT_CLIENT_TOOLS = WsBus.SITE_AGENT_CLIENT_TOOLS
local get_cron_service = WsBus.make_get_cron_service()
CronH._get_cron_service = get_cron_service

local get_current_user = Auth.get_current_user
local require_login = Auth.require_login
local require_admin = Auth.require_admin
local require_root = Auth.require_root

local function api_scope_for(resource, method)
    local read = {
        sites = "sites:read", site = "sites:read", sites_clone_status = "sites:read", execution_access = "sites:read",
        users = "users:read", user = "users:read",
        files = "files:read", file = "files:read", file_realpath = "files:read", file_reveal = "files:read",
        skills = "files:read", shared_files = "files:read", trash = "files:read",
        trash_item = "files:read", api_tokens = "tokens:read", api_token_item = "tokens:read",
        token_usage = "usage:read", my_usage = "usage:read", slug_usage = "usage:read",
        instruction_usage = "usage:read", model_prices = "pricing:read", model_prices_export = "pricing:read",
        site_agent_stats = "usage:read", site_agent_stats_model = "usage:read",
        config_providers = "providers:read", config_mcp_servers = "providers:read", config_ssl_ca = "providers:read",
        copilot_quota = "providers:read",
        service_connections = "providers:read", service_connection = "providers:read",
        global_process_list = "process:read", global_process_get = "process:read", global_process_log = "process:read",
        llm_traces = "llm_traces:read", llm_trace = "llm_traces:read",
        cron_jobs = "cron:read", cron_logs = "logs:read", site_logs = "logs:read", cron_job = "cron:read",
        chat = "chat:read", chat_stop = "chat:write", chat_tool_result = "chat:write",
        execute_tool = "tools:execute", exec_module = "tools:execute",
        site_memory = "memory:read", site_memory_item = "memory:read", ws_memory = "memory:read", ws_memory_item = "memory:read",
        widgets = "widgets:read", widgets_live = "widgets:read", widget_item = "widgets:read",
    }
    local write = {
        users = "users:write", user = "users:write",
        sites = "sites:write", site = "sites:write", sites_reorder = "sites:write", sites_clone = "sites:write",
        sites_clone_cancel = "sites:write", site_upload = "sites:write", files = "files:write", file = "files:write",
        database_compact = "files:write",
        file_history_clear = "files:write",
        file_extract = "files:write", file_extract_preview = "files:write", file_rename = "files:write", trash_clear = "files:write", shared_files = "files:write",
        trash_restore = "files:write", trash_item = "files:write", api_tokens = "tokens:write", api_token_item = "tokens:write",
        my_usage = "usage:delete", token_usage = "usage:delete", instruction_usage = "usage:delete", site_agent_stats = "usage:delete", site_agent_stats_model = "usage:delete", model_prices = "pricing:write",
        model_prices_import = "pricing:write", model_prices_reset = "pricing:write", model_price = "pricing:write",
        config = "providers:write", config_test_global_http_proxy = "providers:write", config_providers = "providers:write", config_mcp_servers = "providers:write",
        service_connections = "providers:write", service_connection = "providers:write", service_connection_test = "providers:write",
        cron_jobs = "cron:write", cron_job = "cron:write", cron_run = "cron:execute",
        global_process_kill = "process:kill", tool_process_kill = "process:kill", execution_access = "sites:write",
        llm_traces = "llm_traces:delete", lua_console = "tools:execute",
        chat = "chat:write", widget_open = "widgets:write", widget_event = "widgets:write",
        site_memory = "memory:write", site_memory_item = "memory:write", ws_memory = "memory:write", ws_memory_item = "memory:write",
    }
    if method == "GET" then return read[resource] end
    return write[resource] or read[resource]
end

local function require_api_scope(req, resp, resource, slug)
    if (resource == "execution_access" or resource == "config_ssl_ca") and req.method ~= "GET" then
        local user = Auth.get_current_user(req, resp)
        if user and user._api_token then
            local msg = resource == "config_ssl_ca"
                and "SSL CA settings require a browser login"
                or "Execution permissions require a browser login"
            H.error_resp(resp, 403, msg)
            return false
        end
    end
    local scope = api_scope_for(resource, req.method)
    if not scope then
        local user = Auth.get_current_user(req, resp)
        if user and user._api_token and type((user._api_permissions or {}).scopes) == "table" then
            if resource == "auth_me" or resource == "auth_status" or resource == "auth_logout" then return true end
            return H.error_resp(resp, 403, "API token scope is not defined for this endpoint")
        end
        return true
    end
    -- permissions.sites belongs to Site Web Service access. It is not a
    -- Management API or Root MCP ACL; Root MCP has allowed_slugs separately.
    -- Token management remains protected by tokens:* plus role checks.
    return Auth.require_scope(req, resp, scope, nil) ~= nil
end

local function try_proxy_site_api(req, resp)
    return WsBus.try_proxy_site_api(req, resp, get_current_user)
end
local normalize_remote_base_url = WsBus.normalize_remote_base_url
local relay_remote_bind = WsBus.relay_remote_bind




local ws_agent =require "workspace_agent"
local WS_AGENT_TOOLS = ws_agent.TOOLS

-- Running WA turns live in chat_session (uid:__workspace_agent__:thread).
-- Stop flags share stopped_sessions with site agents (session_id key).
-- Dispatch tasks / notify queue / last provider: ChatSession.wa_* (no parallel maps).

-- WA sidebar notify helpers (api_ws_bus.lua). Events go to site bus only
-- (sites/__workspace_agent__/chat); legacy user-keyed ws_channel removed.
-- Keepalive task snapshots: WS connect hist_env already sends tasks/running_*.
local get_tasks_status = WsBus.make_get_tasks_status()
local broadcast_tasks_status = WsBus.make_broadcast_tasks_status(broadcast_ws_agent_event, get_tasks_status)

ui_runtime.set_patch_publisher(function(user_id, slug, payload)
    if type(payload) ~= "table" then return end
    local ok_enc, body = pcall(json.encode, payload)
    if not ok_enc or type(body) ~= "string" then return end
    local frame = "data: " .. body .. "\n\n"
    -- Always publish on the mount slug channel (site agent / admin chat SSE).
    pcall(broadcast_event, user_id, slug, frame)
    -- Workspace canvas only subscribes to __workspace_agent__ chat SSE. Mid-handler
    -- flush() (e.g. button.loading=true before a slow exec_module) must reach WA too,
    -- otherwise canvas shows sticky loading / never gets intermediate status text.
    local WA = "__workspace_agent__"
    if slug ~= WA then
        pcall(broadcast_event, user_id, WA, frame)
    end
end)

notify_slug_chat_status = WsBus.make_notify_slug_chat_status({
    broadcast_ws_agent_event = broadcast_ws_agent_event,
    normalize_thread_id = normalize_thread_id,
    count_running_threads_for_slug = count_running_threads_for_slug,
})
ChatSession._notify_slug_chat_status = notify_slug_chat_status

notify_site_deleted = WsBus.make_notify_site_deleted(broadcast_ws_agent_event)
notify_site_renamed = WsBus.make_notify_site_renamed(broadcast_ws_agent_event)
notify_ws_history_restored = WsBus.make_notify_ws_history_restored({
    WORKSPACES = WORKSPACES,
    get_slug_chat_db = get_slug_chat_db,
    stream_history_packets = stream_history_packets,
    broadcast_ws_agent_event = broadcast_ws_agent_event,
})

Sites._get_cron_service = get_cron_service
Sites._notify_site_deleted = notify_site_deleted
Sites._notify_site_renamed = notify_site_renamed
Sites._notify_ws_history_restored = notify_ws_history_restored
Sites._read_config = read_config
Sites._stop_chat_session = function(user_id, slug)
    release_slug_chat_db(user_id, slug)
end

local send_ws_agent_message -- forward declaration
local repair_interrupted_tool_calls
local finish_im_turn_sink
local im_turn_sinks = {}

ws_agent.set_message_fn(function(msg)
    send_ws_agent_message(msg)
end)

local call_ai_api_streaming = ai_stream.call



_G._copilot_refresh_hook = Providers.refresh_copilot_token_if_needed

-- Site-agent system prompt templates (split to slug_system_prompt.lua).
local SYSTEM_PROMPT_TEMPLATE = SlugSystemPrompt.TEMPLATE
local FORK_TOOLS_PROMPT_BLOCK = SlugSystemPrompt.FORK_TOOLS_BLOCK
local MAX_AGENTS_MD_BYTES = 65536


-- Only the repository root AGENTS.md is automatic context. Nested files are
-- intentionally ignored; the root file can link to any additional guidance.
local function read_root_agents_md(user_id, slug)
    local base = agent_tools.workspace_base(user_id, slug)
    local path = base .. "/AGENTS.md"
    local f = io.open(path, "r")
    if not f then
        f = io.open(path, "a")
        if f then f:close() end
        return nil
    end
    local content = f:read(MAX_AGENTS_MD_BYTES + 1)
    f:close()
    if type(content) ~= "string" or content == "" then return nil end
    content = sanitize_utf8(content)
    if content:match("^%s*$") then return nil end
    if #content > MAX_AGENTS_MD_BYTES then
        content = content:sub(1, MAX_AGENTS_MD_BYTES)
            .. "\n[AGENTS.md truncated at 65536 bytes]"
    end
    return content
end

local AGENTS_MD_PROMPT_MARKER = "## Repository instructions (root AGENTS.md)"

local function system_prompt_matches_root_agents(prompt, user_id, slug)
    if type(prompt) ~= "string" then return false end
    local agents_md = read_root_agents_md(user_id, slug)
    local marker_pos = prompt:find(AGENTS_MD_PROMPT_MARKER, 1, true)
    if not agents_md then return marker_pos == nil end
    if not marker_pos then return false end
    local expected = AGENTS_MD_PROMPT_MARKER .. "\n"
        .. "The following instructions come from the site's repository root AGENTS.md. "
        .. "Nested AGENTS.md files are not loaded automatically. If this file references, links to, or directs you to any other AGENTS.md or repository instruction file, you MUST use read_file to read that file before proceeding; never claim to have read or follow content that you have not actually read.\n\n"
        .. agents_md
    return prompt:find(expected, marker_pos, true) == marker_pos
end

-- thread_id scopes todo board; IM forks get append_im_capability.
local function build_system_prompt(site_name, slug, language, user_id, context_length, thread_id)
    local tid = normalize_thread_id(thread_id)
    local prompt = string.format(SYSTEM_PROMPT_TEMPLATE,
        site_name, slug, slug, slug, slug, slug, slug)
    local agents_md = read_root_agents_md(user_id, slug)
    if agents_md then
        prompt = prompt .. "\n\n## Repository instructions (root AGENTS.md)\n"
            .. "The following instructions come from the site's repository root AGENTS.md. "
            .. "Nested AGENTS.md files are not loaded automatically. If this file references, links to, or directs you to any other AGENTS.md or repository instruction file, you MUST use read_file to read that file before proceeding; never claim to have read or follow content that you have not actually read.\n\n"
            .. agents_md
    end
    prompt = prompt .. SlugAccess.skill_prompt_block(user_id, slug)
    prompt = prompt .. SlugAccess.mcp_access_prompt_block(slug)
    prompt = prompt .. agent_tools.mcp_servers_prompt_block(user_id, slug)
    -- Static/tool capability blocks come before per-site dynamic context.
    if tid == DEFAULT_THREAD_ID then
        prompt = prompt .. FORK_TOOLS_PROMPT_BLOCK
    end
    if im_core and type(im_core.append_im_capability) == "function" then
        prompt = select(1, im_core.append_im_capability(prompt, user_id, tid))
    end
    local mem = agent_tools.agent_memory
    if mem and mem.slug_prompt_block then
        local ok_m, block = pcall(mem.slug_prompt_block, user_id, slug, context_length)
        if ok_m and type(block) == "string" and block ~= "" then
            prompt = prompt .. block
        end
    end
    -- Session todo board (active items). Rebuilt on mid-loop compact so ids stay fresh.
    -- Keep it after durable memory because the current task is the most immediate dynamic context.
    local todo = agent_tools.agent_todo
    if todo and todo.slug_prompt_block then
        local ok_t, tblock = pcall(todo.slug_prompt_block, user_id, slug, nil, tid)
        if ok_t and type(tblock) == "string" and tblock ~= "" then
            prompt = prompt .. tblock
        end
    end
    if language and language ~= "" then
        prompt = prompt .. "\n\nIMPORTANT: Respond in " .. language .. "."
    end
    return prompt
end

-- Conversation compact + tool repair (split to agent_compact.lua).
AgentCompact._call_ai_api_streaming = call_ai_api_streaming
AgentCompact._normalize_thread_id = normalize_thread_id
AgentCompact._stream_history_packets = stream_history_packets
AgentCompact._broadcast_event = broadcast_event
AgentCompact._broadcast_ws_agent_event = broadcast_ws_agent_event
AgentCompact._build_system_prompt = build_system_prompt
AgentCompact._ws_build_system_prompt = function(language, user_id, ctx_len)
    return ws_agent.build_system_prompt(language, user_id, ctx_len)
end

local COMPACT_PROMPT = AgentCompact.PROMPT
local compact_token_budget_suffix = AgentCompact.token_budget_suffix
local strip_tools_before_last_user = AgentCompact.strip_tools_before_last_user
local call_compact_once = AgentCompact.call_once
local do_compact = AgentCompact.do_compact
local mid_loop_compact = AgentCompact.mid_loop
local auto_compact_history = AgentCompact.auto_history
repair_interrupted_tool_calls = AgentCompact.repair_interrupted_tool_calls

-- Clear only the given thread (default main). Other forks stay intact.
local function clear_slug_chat_history(user_id, slug, thread_id)
    local tid = normalize_thread_id(thread_id)
    local base = agent_tools.workspace_base(user_id, slug)
    local sk = session_key(user_id, slug, tid)
    local session = chat_session[sk]
    if session then
        stopped_sessions[session.id] = true
        require("lua_exec_control").cancel_session(user_id, session.id)
        -- Drop session entry + notify sidebar (was missing → stuck green dot).
        clear_chat_session(user_id, slug, tid)
    end
    -- Drop any unsent pending blob with this thread.
    clear_slug_pending(user_id, slug, tid)
    -- Dispose ephemeral card runtimes (persistent widgets store is P2; not deleted here).
    -- Widgets are site-scoped; only wipe conversation-local mounts.
    pcall(ui_runtime.dispose_conversation, user_id, slug)
    -- Archive current thread history as JSON before clearing
    local ch = get_slug_chat_db(user_id, slug)
    do
        local count = ch:count(tid)
        if count > 0 then
            local raw = ch:build_json_array(tid)
            if raw ~= "[]" then
                local archive_dir = base .. "/conversations_history"
                lfs.mkdir(archive_dir)
                local suffix = (tid ~= DEFAULT_THREAD_ID) and ("_" .. tid) or ""
                local filename = os.date("%Y%m%d_%H%M%S") .. suffix .. ".json"
                local af, open_err = io.open(archive_dir .. "/" .. filename, "w")
                if not af then
                    print("[clear] archive write failed: " .. tostring(open_err))
                    return nil, "archive failed: " .. tostring(open_err)
                end
                local ok_w, write_err = pcall(function()
                    af:write(raw)
                    af:close()
                end)
                if not ok_w then
                    pcall(function() af:close() end)
                    print("[clear] archive write failed: " .. tostring(write_err))
                    return nil, "archive failed: " .. tostring(write_err)
                end
            end
        end
        ch:clear(tid)
        if type(ch.clear_last_system_prompt) == "function" then
            local ok_prompt, prompt_err = ch:clear_last_system_prompt(tid)
            if not ok_prompt then
                print("[clear] system prompt snapshot clear failed: " .. tostring(prompt_err))
            end
        end
    end
    -- Session todos are per-thread; wipe only this thread's board.
    do
        local todo = agent_tools.agent_todo
        if todo and todo.clear then
            pcall(todo.clear, { user_id = user_id, slug = slug, ch = ch, thread_id = tid })
        end
    end
    -- Live usage is stored in this workspace's chat database and follows the thread.
    H.clear_agent_usage(base, tid, ch)
    -- Packetized empty history (same shape as connect/save; not legacy type=history).
    stream_history_packets(ch, { thread_id = tid }, function(line)
        broadcast_event(user_id, slug, line)
    end, tid)
    broadcast_todo_update(user_id, slug, json.array(), tid)
    return true
end

-- Site-agent turn loop (split to agent_slug_turn.lua).
-- Wire after compact/session helpers exist; fork tools re-wire via_chat below.
AgentSlugTurn._DEFAULT_THREAD_ID = DEFAULT_THREAD_ID
AgentSlugTurn._MAX_RUNNING_THREADS = MAX_RUNNING_THREADS_PER_SLUG
AgentExpiryCompact.configure({
    should_run = function(user_id, slug, thread_id)
        local sk = tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(thread_id)
        return not (type(chat_session) == "table" and chat_session[sk])
    end,
    compact = function(user_id, slug, thread_id, config)
        local ch = get_slug_chat_db(user_id, slug)
        if not ch then return end
        local history = ch:load_for_ai(thread_id)
        if type(history) ~= "table" or #history == 0 then return end
        local system_prompt = type(ch.get_last_system_prompt) == "function"
            and ch:get_last_system_prompt(thread_id) or nil
        local messages = {}
        if system_prompt and system_prompt ~= "" then
            table.insert(messages, { role = "system", content = system_prompt })
        end
        for _, msg in ipairs(history) do table.insert(messages, msg) end
        local compacted, compact_usage = AgentCompact.do_compact(messages, ch, config, nil, {
            user_id = user_id,
            slug = slug,
            thread_id = thread_id,
            workspace_base = agent_tools.workspace_base(user_id, slug),
        })
        if compacted then
            H.write_agent_usage(agent_tools.workspace_base(user_id, slug), {
                prompt_tokens = 0, completion_tokens = 0, total_tokens = 0,
                cached_tokens = 0, cache_creation_tokens = 0,
                expiry_compact = true,
                compact_usage = compact_usage,
            }, thread_id, ch)
        end
    end,
})
AgentSlugTurn._stopped_sessions = stopped_sessions
AgentSlugTurn._pending_tool_results = pending_tool_results
AgentSlugTurn._active_server_tools = active_server_tools
AgentSlugTurn._CLIENT_TOOLS = CLIENT_TOOLS
AgentSlugTurn._chat_session = chat_session
AgentSlugTurn._normalize_thread_id = normalize_thread_id
AgentSlugTurn._session_key = session_key
AgentSlugTurn._set_chat_session = set_chat_session
AgentSlugTurn._clear_chat_session = clear_chat_session
AgentSlugTurn._count_running_threads_for_slug = count_running_threads_for_slug
AgentSlugTurn._get_slug_chat_db = get_slug_chat_db
AgentSlugTurn._persist_message = persist_message
AgentSlugTurn._message_event_after_persist = message_event_after_persist
AgentSlugTurn._broadcast_event = broadcast_event
AgentSlugTurn._is_replayable_event = is_replayable_event
AgentSlugTurn._prune_stream_generation_events = prune_stream_generation_events
AgentSlugTurn._drain_slug_pending_into = drain_slug_pending_into
AgentSlugTurn._pending_snapshot = pending_snapshot
AgentSlugTurn._maybe_broadcast_todo_from_tool = maybe_broadcast_todo_from_tool
AgentSlugTurn._call_ai_api_streaming = call_ai_api_streaming
AgentSlugTurn._execute_tool = execute_tool
AgentSlugTurn._add_function_calls = add_function_calls
AgentSlugTurn._accumulate_iter_usage = accumulate_iter_usage
AgentSlugTurn._mid_loop_compact = mid_loop_compact
AgentSlugTurn._track_token_usage = track_token_usage
AgentSlugTurn._schedule_expiry_compact = AgentExpiryCompact.schedule
AgentSlugTurn._build_system_prompt = build_system_prompt
AgentSlugTurn._system_prompt_matches_root_agents = system_prompt_matches_root_agents
AgentSlugTurn._get_user_config = get_user_config
AgentSlugTurn._write_json_file = function(path, data) return H.write_json_file(path, data) end
AgentSlugTurn._gen_id = function() return H.gen_id() end
AgentSlugTurn._prepare_history_message = function(user_id, slug, h)
    return ui_runtime.prepare_history_message(user_id, slug, h)
end

local run_slug_agent_core_turn = AgentSlugTurn.core_turn
local run_slug_agent_via_chat = AgentSlugTurn.via_chat
local completion_waking = {}
require("process_completion").set_wake(function(owner)
    local completion = require("process_completion")
    local tid = owner.thread_id or DEFAULT_THREAD_ID
    local sk = ChatSession.session_key(owner.user_id, owner.slug, tid)
    if completion_waking[sk] then return end
    completion_waking[sk] = true
    coroutine.wrap(function()
        local ok, err = pcall(function()
            while completion.has(owner.user_id, owner.slug, tid) do
                local current = ChatSession.get_chat_session(owner.user_id, owner.slug, tid)
                if not current and not active_server_tools[sk]
                    and ChatSession.count_running_threads_for_slug(owner.user_id, owner.slug) < MAX_RUNNING_THREADS_PER_SLUG then
                    -- Do not recreate deleted sites or fork threads on a late completion.
                    local site = ctxpool:safe(function(ctx)
                        return ctx.site("one", "where user_id=? and slug=?", owner.user_id, owner.slug)
                    end)
                    local ch = site and get_slug_chat_db(owner.user_id, owner.slug)
                    local thread = ch and ch:get_thread(tid)
                    if not thread or thread.archived then
                        completion.clear(owner.user_id, owner.slug, tid)
                        return
                    end
                    local resume_config, config_err = completion.resume_config(owner.user_id, owner.slug, tid)
                    if not resume_config then error(config_err, 0) end
                    local result, resume_err = run_slug_agent_via_chat(owner.user_id, owner.slug, nil,
                        resume_config, nil,
                        {thread_id=tid,background=false,reuse_system_prompt=true})
                    if not result then error(resume_err or "resume failed", 0) end
                else
                    wait_poll.pause()
                end
            end
        end)
        completion_waking[sk] = nil
        if not ok then print("[process-completion] resume failed: " .. tostring(err)) end
    end)()
end)
local fork_completion = require "fork_completion"
fork_completion.set_wake(function(owner)
    local tid = owner.thread_id or DEFAULT_THREAD_ID
    local sk = ChatSession.session_key(owner.user_id, owner.slug, tid)
    if completion_waking["fork:" .. sk] then return end
    completion_waking["fork:" .. sk] = true
    coroutine.wrap(function()
        local ok, err = pcall(function()
            while fork_completion.has(owner.user_id, owner.slug, tid) do
                local current = ChatSession.get_chat_session(owner.user_id, owner.slug, tid)
                if not current and not active_server_tools[sk]
                    and ChatSession.count_running_threads_for_slug(owner.user_id, owner.slug) < MAX_RUNNING_THREADS_PER_SLUG then
                    local site = ctxpool:safe(function(ctx)
                        return ctx.site("one", "where user_id=? and slug=?", owner.user_id, owner.slug)
                    end)
                    local ch = site and get_slug_chat_db(owner.user_id, owner.slug)
                    local thread = ch and ch:get_thread(tid)
                    if not thread or thread.archived then
                        fork_completion.clear(owner.user_id, owner.slug, tid)
                        return
                    end
                    local cfg, cfg_err = fork_completion.resume_config(owner.user_id, owner.slug, tid)
                    if not cfg then error(cfg_err or "fork completion config unavailable", 0) end
                    local fork_tool_fns = nil
                    if ch and type(AgentForkTools.build_closures) == "function" then
                        fork_tool_fns = AgentForkTools.build_closures(
                            owner.user_id, owner.slug, ch, cfg)
                    end
                    local result, resume_err = run_slug_agent_via_chat(owner.user_id, owner.slug, nil, cfg, nil,
                        {thread_id=tid, background=false, reuse_system_prompt=true,
                         fork_tool_fns=fork_tool_fns})
                    if not result then error(resume_err or "fork completion resume failed", 0) end
                else
                    wait_poll.pause()
                end
            end
        end)
        completion_waking["fork:" .. sk] = nil
        if not ok then print("[fork-completion] resume failed: " .. tostring(err)) end
    end)()
end)

-- Main-thread fork collaboration (split to agent_fork_tools.lua).
-- Wire session/runner deps once via_chat and session helpers exist above.
AgentForkTools._DEFAULT_THREAD_ID = DEFAULT_THREAD_ID
AgentForkTools._MAX_RUNNING_THREADS = MAX_RUNNING_THREADS_PER_SLUG
AgentForkTools._normalize_thread_id = normalize_thread_id
AgentForkTools._get_chat_session = get_chat_session
AgentForkTools._clear_chat_session = clear_chat_session
AgentForkTools._count_running_threads_for_slug = count_running_threads_for_slug
AgentForkTools._persist_message = persist_message
AgentForkTools._broadcast_event = broadcast_event
AgentForkTools._clear_slug_pending = clear_slug_pending
AgentForkTools._stopped_sessions = stopped_sessions
AgentForkTools._run_slug_agent_via_chat = run_slug_agent_via_chat

local build_fork_tool_closures = AgentForkTools.build_closures

-- Site chat HTTP (split to api_agent_chat.lua): stop / tool_result / control / AI turn.
-- Wire before first request so try_control + agent_chat have session/UI/turn deps.
AgentChatApi._stopped_sessions = stopped_sessions
AgentChatApi._chat_session = chat_session
AgentChatApi._pending_tool_results = pending_tool_results
AgentChatApi._active_server_tools = active_server_tools
AgentChatApi._normalize_thread_id = normalize_thread_id
AgentChatApi._session_key = session_key
AgentChatApi._parse_session_key = parse_session_key
AgentChatApi._chat_key = chat_key
AgentChatApi._pending_snapshot = pending_snapshot
AgentChatApi._broadcast_event = broadcast_event
AgentChatApi._clear_chat_session = clear_chat_session
AgentChatApi._set_chat_session = set_chat_session
AgentChatApi._get_chat_session = get_chat_session
AgentChatApi._get_slug_chat_db = get_slug_chat_db
AgentChatApi._clear_slug_chat_history = clear_slug_chat_history
AgentChatApi._clear_slug_pending = clear_slug_pending
AgentChatApi._take_slug_pending = take_slug_pending
AgentChatApi._append_slug_pending = append_slug_pending
AgentChatApi._count_running_threads = count_running_threads_for_slug
AgentChatApi._DEFAULT_THREAD_ID = DEFAULT_THREAD_ID
AgentChatApi._MAX_RUNNING_THREADS = MAX_RUNNING_THREADS_PER_SLUG
AgentChatApi._stream_history_packets = stream_history_packets
AgentChatApi._todo_snapshot = todo_snapshot
AgentChatApi._send_ui_connect_sync = send_ui_connect_sync
AgentChatApi._handle_ui_client_message = handle_ui_client_message
AgentChatApi._site_channel = site_channel
AgentChatApi._providers_snapshot = ProvidersSnapshot
AgentChatApi._broadcast_event = broadcast_event
AgentChatApi._broadcast_pending_update = broadcast_pending_update
AgentChatApi._broadcast_todo_update = broadcast_todo_update
AgentChatApi._message_event_after_persist = message_event_after_persist
AgentChatApi._is_replayable_event = is_replayable_event
AgentChatApi._prune_stream_generation_events = prune_stream_generation_events
AgentChatApi._persist_strip_trailing_max_iterations_warn = persist_strip_trailing_max_iterations_warn
AgentChatApi._strip_trailing_max_iterations_warn = strip_trailing_max_iterations_warn
AgentChatApi._persist_strip_trailing_recovery_errors = persist_strip_trailing_recovery_errors
AgentChatApi._strip_trailing_stream_incomplete_error = strip_trailing_stream_incomplete_error
AgentChatApi._strip_assistant_error_rows = strip_assistant_error_rows
AgentChatApi._is_assistant_error_row = is_assistant_error_row
AgentChatApi._is_stream_incomplete_error_msg = is_stream_incomplete_error_msg
AgentChatApi._emit_max_iterations_warn = emit_max_iterations_warn
AgentChatApi._build_system_prompt = build_system_prompt
AgentChatApi._system_prompt_matches_root_agents = system_prompt_matches_root_agents
AgentChatApi._build_fork_tool_closures = build_fork_tool_closures
AgentChatApi._run_slug_agent_core_turn = run_slug_agent_core_turn
AgentChatApi._track_token_usage = track_token_usage
AgentChatApi._schedule_expiry_compact = AgentExpiryCompact.schedule
-- WA history/connect extras (tasks + running sites) via shared try_control.
AgentChatApi._get_tasks_status = get_tasks_status
AgentChatApi._list_running_slugs_for_user = list_running_slugs_for_user
AgentChatApi._list_running_threads_for_user = list_running_threads_for_user

local chat_stop = AgentChatApi.chat_stop
local chat_tool_result = AgentChatApi.chat_tool_result
local agent_chat = AgentChatApi.agent_chat

local function run_ws_agent_auto_turn(user_id, input_messages, turn_opts)
    turn_opts = type(turn_opts) == "table" and turn_opts or {}
    local thread_id = turn_opts.thread_id or "main"
    -- Primary session store is chat_session (per slug+thread); no single-slot map.
    local existing_session = get_chat_session(user_id, "__workspace_agent__", thread_id)
    local config
    if existing_session and existing_session.ai_config then
        config = existing_session.ai_config
    else
        config = read_config_for_user(user_id)
        local providers = config.ai_providers or {}
        if #providers == 0 then return end
        local last = ChatSession.get_wa_last_provider(user_id)
        local uc = get_user_config(user_id)
        local default_name = (last and last.name) or (uc.default_provider_ws_agent ~= "" and uc.default_provider_ws_agent or nil)
        local provider = providers[1]
        if default_name then
            for _, p in ipairs(providers) do
                if p.name == default_name then provider = p; break end
            end
        end
        if not provider then return end
        if provider.type == "provider_group" then
            if not provider.providers or #provider.providers == 0 then return end
        elseif provider.type == "sap_ai_core" then
            if not provider.client_id or provider.client_id == "" then return end
        elseif provider.type == "github-copilot" then
            if not provider.oauth_token or provider.oauth_token == "" then return end
        end
        if provider.type ~= "provider_group" and provider.type ~= "github-copilot" and (not provider.base_url or provider.base_url == "") then return end

        if provider.type ~= "provider_group" then
            local ws_default_model = (uc.default_model_ws_agent and uc.default_model_ws_agent ~= "") and uc.default_model_ws_agent or nil
            local providers_mod = require "providers"
            local model_override = (last and last.model and last.model ~= "" and last.name == provider.name) and last.model
                or ws_default_model
                or nil
            local ok_apply, apply_err = providers_mod.apply_to_config(provider, config, model_override, { modality = "text" })
            if not ok_apply then return nil, apply_err or "model not configured" end
            if provider.type == "github-copilot" then
                local refresh_err = Providers.refresh_copilot_token_if_needed(user_id, provider)
                if refresh_err then return end
                config.ai_copilot_token = provider.copilot_token
                config.ai_copilot_oauth_token = provider.oauth_token
                config.ai_copilot_expires_at = provider.copilot_expires_at
            end
        else
            config.ai_provider_name = provider.name or ""
            config.ai_provider_type = "provider_group"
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
        config._group_name = provider.name or ""
        config._group_members = provider.providers or {}
        config._all_providers = providers
        config._user_id = user_id
        config._read_config_for_user = read_config_for_user
    end

    local session_id = "auto_" .. H.gen_id()
    config._context = "ws_agent/" .. session_id
    local session = {
        id = session_id,
        user_id = user_id,
        thread_id = thread_id,
        event_buffer = {},
        pending_tasks = ChatSession.ensure_wa_pending_tasks(user_id),
        ai_config = config,
        clear_slug_history = function(slug)
            clear_slug_chat_history(user_id, slug)
        end,
        notify_site_deleted = function(slug)
            notify_site_deleted(user_id, slug)
        end,
        stop_slug_agent = function(slug)
            -- Also drop cached chat DB handle/L1 so same-slug recreate is clean.
            release_slug_chat_db(user_id, slug)
        end,
        get_providers = function()
            return config.ai_providers or {}
        end,
        run_slug_chat = function(slug, prompt, task, provider_name)
            local cfg = config
            if provider_name and provider_name ~= "" then
                cfg = {}
                for k, v in pairs(config) do cfg[k] = v end
                for _, p in ipairs(config.ai_providers or {}) do
                    if p.name == provider_name then
                        cfg.ai_api_key = p.api_key
                        cfg.ai_model = (type(p.model) == "string" and p.model ~= "") and p.model or nil
                        cfg.ai_base_url = p.base_url
                        cfg.ai_provider_type = p.type or "openai"
                        cfg.ai_gemini_header_name = p.gemini_header_name
                        cfg.ai_gemini_header_value = p.gemini_header_value
                        cfg.ai_context_length = tonumber(p.context_length) or nil
                        cfg.ai_provider_name = p.name
                        cfg.ai_headers = p.headers or nil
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
            -- Reuse one visible dispatch tab per user and target slug. The chat DB is
            -- already user-scoped, so this remains isolated without task-specific tabs.
            local dispatch_tid = "dispatch_" .. tostring(slug)
            local task_ch = get_slug_chat_db(user_id, slug)
            if not task_ch then return nil, "chat db unavailable" end
            local ok_thread, thread_err = task_ch:ensure_thread(dispatch_tid, {
                title = "Dispatch " .. tostring(slug),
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
                result, err = run_slug_agent_via_chat(user_id, slug, prompt, cfg, task, {
                    thread_id = dispatch_tid,
                    skip_running_check = true,
                })
            end)
            if not ok_run then return nil, tostring(run_err) end
            return result, err
        end,
        on_task_complete = function(task)
            send_ws_agent_message({
                user_id = user_id,
                slug = task.slug,
                type = task.status == "error" and "task_error" or "task_complete",
                task_id = task.id,
                summary = (task.result or ""):gsub("\n%-%-%-\n", "\n"),
            })
            broadcast_tasks_status(user_id)
        end,
    }
    set_chat_session(user_id, "__workspace_agent__", session, thread_id)

    local function send_event(event_data)
        if type(event_data) == "table" and event_data.thread_id == nil then
            event_data.thread_id = thread_id
        end
        local evt_str = "data: " .. json.encode(event_data) .. "\n\n"
        if is_replayable_event(event_data) then
            table.insert(session.event_buffer, evt_str)
        elseif type(event_data) == "table" and event_data.type == "message" and event_data.role == "assistant" then
            prune_stream_generation_events(session)
        end
        broadcast_ws_agent_event(user_id, evt_str)
    end

    send_event({type = "connected", session_id = session_id, thread_id = thread_id})

    local ch_auto = get_slug_chat_db(user_id, "__workspace_agent__")
    local messages = {}
    local notification_indices = {}  -- indices that were role=notification
    local uc_lang = get_user_config(user_id)
    -- IM capability block is appended inside run_ws_agent_core_turn (append_im_capability).
    local sys_prompt = ws_agent.build_system_prompt(uc_lang.language, user_id, config.ai_context_length)
    table.insert(messages, {role = "system", content = sys_prompt})
    for _, msg in ipairs(input_messages) do
        if msg.role == "notification" then
            table.insert(messages, {role = "user", content = msg.content})
            notification_indices[#messages] = true
        else
            table.insert(messages, msg)
        end
    end
    messages = repair_interrupted_tool_calls(messages)

    -- Shared agent loop. Auto-turn: no per-row persist (replace_all at end for this thread).
    local turn = run_ws_agent_core_turn({
        user_id = user_id,
        session = session,
        session_id = session_id,
        config = config,
        send_event = send_event,
        ch = ch_auto,
        messages = messages,
        language = uc_lang.language,
        thread_id = thread_id,
        persist = false,
        emit_length_warning = false,
        log_label = "WA",
        tool_log_extra = function(tool_src)
            local im_ctx = im_core.get_active_context(user_id)
            return string.format(
                "sticky=%s peer=%s ",
                tostring(im_ctx and not not im_ctx.sticky),
                tostring(im_ctx and im_ctx.peer_id))
        end,
    })
    messages = turn.messages or messages
    local total_usage = turn.total_usage or {
        prompt_tokens = 0, completion_tokens = 0, total_tokens = 0,
    }

    local response_messages = {}
    for i = 2, #messages do
        if notification_indices[i] then
            table.insert(response_messages, {role = "notification", content = messages[i].content})
        else
            table.insert(response_messages, messages[i])
        end
    end
    -- Auto-turn rebuilds this thread once (notifications rewrite roles).
    ch_auto:replace_all(response_messages, thread_id)
    stream_history_packets(ch_auto, { thread_id = thread_id }, function(line)
        broadcast_ws_agent_event(user_id, line)
    end)
    local ubase = WORKSPACES .. "/" .. tostring(user_id) .. "/__workspace_agent__"
    H.write_agent_usage(ubase, total_usage, thread_id, ch_auto)
    send_event({
        type = "done",
        final = true,
        usage = total_usage,
        provider = config.ai_provider_display or config.ai_provider_name,
        model = config.ai_model,
        last_id = ch_auto:last_id(thread_id),
        thread_id = thread_id,
    })
    total_usage.inc_turn = true
    track_token_usage(user_id, config.ai_provider_name, config.ai_model, total_usage, "__workspace_agent__")

    clear_chat_session(user_id, "__workspace_agent__", thread_id)
    finish_im_turn_sink(user_id, response_messages, nil, {
        thread_id = thread_id,
        target_slug = turn_opts.target_slug or "__workspace_agent__",
    })

    local queued = ChatSession.take_wa_message_queue(user_id)
    if queued and #queued > 0 then
        local content = H.format_notifications(queued)
        local notif_msg = {role = "notification", content = content}
        local ev = message_event_after_persist(ch_auto, notif_msg, thread_id)
        if ev then
            broadcast_ws_agent_event(user_id, "data: " .. json.encode(ev) .. "\n\n")
        end
        table.insert(response_messages, notif_msg)
        run_ws_agent_auto_turn(user_id, response_messages, {
            thread_id = thread_id,
            target_slug = turn_opts.target_slug,
        })
    end
end

-- im_turn_sinks declared near finish_im_turn_sink forward decl (above run_ws_agent_auto_turn).

local function last_assistant_text(messages)
    if type(messages) ~= "table" then return "" end
    for i = #messages, 1, -1 do
        local m = messages[i]
        if type(m) == "table" and m.role == "assistant" then
            local c = m.content
            if type(c) == "string" and c ~= "" then return c end
        end
    end
    return ""
end

finish_im_turn_sink = function(user_id, response_messages, err, fin_opts)
    fin_opts = type(fin_opts) == "table" and fin_opts or {}
    local thread_id = fin_opts.thread_id
    local target_slug = fin_opts.target_slug or "__workspace_agent__"
    local sink = im_turn_sinks[user_id]
    im_turn_sinks[user_id] = nil
    if type(sink) ~= "table" then
        pcall(function()
            im_core.on_wa_turn_finished(user_id, target_slug, thread_id)
        end)
        return
    end
    if err then
        if type(sink.on_error) == "function" then
            pcall(sink.on_error, err)
        end
    else
        local text = last_assistant_text(response_messages)
        if text == "" then
            pcall(function()
                local ch = get_slug_chat_db(user_id, target_slug or "__workspace_agent__")
                local rows = ch and ch:load_messages(thread_id) or nil
                text = last_assistant_text(rows)
            end)
        end
        if type(sink.on_final) == "function" then
            pcall(sink.on_final, text or "")
        end
    end
    pcall(function()
        im_core.on_wa_turn_finished(user_id, target_slug, thread_id)
    end)
end

-- IM bridge entry: append user message to IM fork thread and run a turn.
-- opts: { user_id, message, sink, source, thread_id, target_slug, title, media, im, ... }
im_core._is_session_busy = function(user_id, slug, thread_id)
    user_id = tonumber(user_id)
    if not user_id then return false end
    slug = slug or "__workspace_agent__"
    thread_id = thread_id or "main"
    if type(get_chat_session) == "function" then
        return get_chat_session(user_id, slug, thread_id) ~= nil
    end
    return false
end
-- Any running __workspace_agent__ thread (sidebar / deliver fallback).
im_core._is_wa_busy = function(user_id)
    user_id = tonumber(user_id)
    if not user_id then return false end
    if type(count_running_threads_for_slug) == "function" then
        return (count_running_threads_for_slug(user_id, "__workspace_agent__") or 0) > 0
    end
    return false
end

im_core._start_user_turn = function(opts)
    if type(opts) ~= "table" then return nil, "opts required" end
    local user_id = tonumber(opts.user_id)
    if not user_id then return nil, "user_id required" end
    local text = opts.message
    if type(text) ~= "string" or text == "" then return nil, "message required" end

    local target_slug = opts.target_slug or "__workspace_agent__"
    local thread_id = opts.thread_id
    if type(thread_id) ~= "string" or thread_id == "" then
        if opts.im and opts.im.thread_id then
            thread_id = opts.im.thread_id
        elseif opts.channel and opts.im then
            thread_id = im_core.im_thread_id(opts.channel, opts.im.account_id, opts.im.peer_id)
        else
            thread_id = "main"
        end
    end
    local title = opts.title
    if (type(title) ~= "string" or title == "") and opts.channel then
        title = im_core.im_thread_title(
            opts.channel,
            opts.im and opts.im.peer_id,
            nil)
    end

    if im_core._is_session_busy(user_id, target_slug, thread_id) then
        return nil, "busy"
    end

    -- Chat DB: same open_slug path for WA reserved slug and business sites.
    local ch = get_slug_chat_db(user_id, target_slug)
    if not ch then return nil, "chat db unavailable" end

    -- Ensure IM fork thread exists (visible tab, stable id).
    if type(ch.ensure_thread) == "function" and thread_id and thread_id ~= "main" then
        pcall(function()
            ch:ensure_thread(thread_id, {
                title = title or thread_id,
                ui_hidden = false,
                ephemeral = false,
            })
        end)
        -- Unhide if previously closed.
        if type(ch.set_thread_hidden) == "function" then
            pcall(ch.set_thread_hidden, ch, thread_id, false)
        elseif type(ch.set_ui_hidden) == "function" then
            pcall(ch.set_ui_hidden, ch, thread_id, false)
        end
        -- Refresh title when peer display name available.
        if type(title) == "string" and title ~= "" and type(ch.set_thread_title) == "function" then
            pcall(ch.set_thread_title, ch, thread_id, title)
        end
    end

    -- Build user content: optional IM media → multimodal parts (images + documents inline).
    -- Images/documents are persisted to the media/ filesystem first; content stores
    -- {type="image"|"document", mime, path} references (base64 never enters the DB).
    -- On media-store failure we fall back to inline base64 (never drop media).
    local content = text
    local media = opts.media
    if type(media) == "table" and #media > 0 then
        local images = json.array()
        local documents = json.array()
        local extra = {}
        for _, m in ipairs(media) do
            if type(m) == "table" then
                local inlined = (m.kind == "image"
                    and type(m.data_base64) == "string" and m.data_base64 ~= "")
                local inlined_doc = (type(m.data_base64) == "string" and m.data_base64 ~= "")
                    and (m.kind == "document"
                        or (m.kind == "file" and multimodal.is_doc_mime(m.mime)))
                if inlined then
                    table.insert(images, { mime = m.mime or "image/jpeg", data = m.data_base64 })
                elseif inlined_doc then
                    table.insert(documents, { mime = m.mime or "application/pdf", data = m.data_base64 })
                end
                local line = string.format("[IM %s", tostring(m.kind or "file"))
                if m.file_name then line = line .. " name=" .. tostring(m.file_name) end
                if m.path then line = line .. " path=" .. tostring(m.path) end
                if m.mime then line = line .. " mime=" .. tostring(m.mime) end
                if m.size then line = line .. " size=" .. tostring(m.size) end
                if inlined then line = line .. " vision=inline" end
                if inlined_doc then line = line .. " doc=inline" end
                if m.archive_only then line = line .. " archive_only=1" end
                if m.asr_text then line = line .. " asr=" .. tostring(m.asr_text) end
                if m.note then line = line .. " note=" .. tostring(m.note) end
                line = line .. "]"
                table.insert(extra, line)
                if m.kind == "voice" and type(m.asr_text) == "string" and m.asr_text ~= "" then
                    table.insert(extra, "[IM voice ASR] " .. m.asr_text)
                end
            end
        end
        local msg_text = text
        if #extra > 0 then
            msg_text = (msg_text ~= "" and (msg_text .. "\n") or "") .. table.concat(extra, "\n")
        end
        if #images > 0 or #documents > 0 then
            local img_specs = images
            if #images > 0 then
                local saved, serr = media_store.save_images(user_id, target_slug, images)
                if saved and saved.items and #saved.items > 0 then
                    img_specs = saved.items
                elseif serr then
                    print("[im] media save failed: " .. tostring(serr) .. " (fallback inline)")
                end
            end
            local doc_specs = documents
            if #documents > 0 then
                local dsaved, dserr = media_store.save_documents(user_id, target_slug, documents)
                if dsaved and dsaved.items and #dsaved.items > 0 then
                    doc_specs = dsaved.items
                elseif dserr then
                    print("[im] doc media save failed: " .. tostring(dserr) .. " (fallback inline)")
                end
            end
            local built, berr = multimodal.build_user_content(msg_text, img_specs, doc_specs)
            if built then
                content = built
            else
                content = msg_text
                if berr then print("[im] multimodal build: " .. tostring(berr)) end
            end
        else
            content = msg_text
        end
    end

    local user_msg = { role = "user", content = content, thread_id = thread_id }
    local ev = message_event_after_persist(ch, user_msg, thread_id)
    if ev then
        broadcast_event(user_id, target_slug, "data: " .. json.encode(ev) .. "\n\n")
    end

    if type(opts.sink) == "table" then
        im_turn_sinks[user_id] = opts.sink
    end
    if opts.source == "im" or opts.channel then
        im_core.set_turn_source(user_id, "im")
        im_core.set_active_context(user_id, {
            channel = opts.channel,
            account_id = opts.im and opts.im.account_id,
            peer_id = opts.im and opts.im.peer_id,
            raw_ref = opts.im and opts.im.raw_ref,
            message_id = opts.im and opts.im.message_id,
            capabilities = opts.im and opts.im.capabilities,
            thread_id = thread_id,
            target_slug = target_slug,
            title = title,
        })
    elseif opts.source == "web" then
        im_core.set_turn_source(user_id, "web")
    end

    local hist = ch:load_for_ai(thread_id) or json.array()
    coroutine.wrap(function()
        -- Business target_slug: site agent on that slug's IM fork (user msg already persisted).
        -- WA reserved slug: workspace-agent auto-turn (tools + canvas profile).
        if target_slug ~= "__workspace_agent__" then
            local config = read_config_for_user(user_id)
            local providers = config.ai_providers or {}
            if #providers == 0 then
                finish_im_turn_sink(user_id, nil, "no AI provider configured", {
                    thread_id = thread_id,
                    target_slug = target_slug,
                })
                return
            end
            -- Same provider apply as agent_chat site profile (read_config alone has no ai_base_url).
            local uc = get_user_config(user_id)
            local default_name = (uc.default_provider_slug_agent and uc.default_provider_slug_agent ~= "")
                and uc.default_provider_slug_agent or nil
            local provider = providers[1]
            if default_name then
                for _, p in ipairs(providers) do
                    if p.name == default_name then provider = p; break end
                end
            end
            if not provider then
                finish_im_turn_sink(user_id, nil, "AI provider not configured", {
                    thread_id = thread_id,
                    target_slug = target_slug,
                })
                return
            end
            if provider.type == "provider_group" then
                if not provider.providers or #provider.providers == 0 then
                    finish_im_turn_sink(user_id, nil, "Provider group has no members", {
                        thread_id = thread_id, target_slug = target_slug,
                    })
                    return
                end
                config.ai_provider_name = provider.name or ""
                config.ai_provider_type = "provider_group"
                config._group_name = provider.name or ""
                config._group_members = provider.providers or {}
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
            else
                local providers_mod = require "providers"
                local model_override = (uc.default_model_slug_agent and uc.default_model_slug_agent ~= "")
                    and uc.default_model_slug_agent or nil
                local ok_apply, apply_err = providers_mod.apply_to_config(
                    provider, config, model_override, { modality = "text" })
                if not ok_apply then
                    finish_im_turn_sink(user_id, nil, apply_err or "model not configured", {
                        thread_id = thread_id, target_slug = target_slug,
                    })
                    return
                end
                if provider.type == "github-copilot" then
                    local refresh_err = Providers.refresh_copilot_token_if_needed(user_id, provider)
                    if refresh_err then
                        finish_im_turn_sink(user_id, nil, refresh_err, {
                            thread_id = thread_id, target_slug = target_slug,
                        })
                        return
                    end
                    config.ai_copilot_token = provider.copilot_token
                    config.ai_copilot_oauth_token = provider.oauth_token
                    config.ai_copilot_expires_at = provider.copilot_expires_at
                end
            end
            config._all_providers = providers
            config._user_id = user_id
            config._read_config_for_user = read_config_for_user
            -- Site agent already has the user turn in DB; pass prompt=nil to avoid double-append.
            -- Capture both via_chat returns (last_content | nil, err).
            local last_content, via_err
            local ok_call, call_err = pcall(function()
                last_content, via_err = run_slug_agent_via_chat(
                    user_id, target_slug, nil, config, nil, { thread_id = thread_id })
            end)
            if not ok_call then
                finish_im_turn_sink(user_id, nil, tostring(call_err), {
                    thread_id = thread_id,
                    target_slug = target_slug,
                })
                pcall(clear_chat_session, user_id, target_slug, thread_id)
                return
            end
            if via_err then
                finish_im_turn_sink(user_id, nil, tostring(via_err), {
                    thread_id = thread_id,
                    target_slug = target_slug,
                })
                return
            end
            local last = type(last_content) == "string" and last_content or nil
            finish_im_turn_sink(
                user_id,
                last and { { role = "assistant", content = last } } or nil,
                nil,
                { thread_id = thread_id, target_slug = target_slug })
            return
        end

        local ok, err = pcall(run_ws_agent_auto_turn, user_id, hist, {
            thread_id = thread_id,
            target_slug = target_slug,
        })
        if not ok then
            finish_im_turn_sink(user_id, nil, tostring(err), {
                thread_id = thread_id,
                target_slug = target_slug,
            })
            pcall(clear_chat_session, user_id, target_slug, thread_id)
        end
        if im_turn_sinks[user_id] and not get_chat_session(user_id, target_slug, thread_id) then
            finish_im_turn_sink(user_id, nil, "turn did not start (check AI provider)", {
                thread_id = thread_id,
                target_slug = target_slug,
            })
        end
    end)()
    return true
end

send_ws_agent_message = function(msg)
    local user_id = msg.user_id
    if not user_id then return end
    ChatSession.push_wa_message(user_id, msg)
    local wa_busy = (count_running_threads_for_slug(user_id, "__workspace_agent__") or 0) > 0
    if wa_busy then
        local sticky = im_core.get_active_context and im_core.get_active_context(user_id)
        local q_tid = (type(sticky) == "table" and type(sticky.thread_id) == "string" and sticky.thread_id ~= "")
            and sticky.thread_id
            or (type(msg.thread_id) == "string" and msg.thread_id ~= "" and msg.thread_id)
            or "main"
        local s = get_chat_session(user_id, "__workspace_agent__", q_tid)
        broadcast_ws_agent_event(user_id, "data: " .. json.encode({
            type = "queued_message",
            slug = msg.slug,
            summary = msg.summary or "",
            thread_id = (s and s.thread_id) or q_tid,
        }) .. "\n\n")
    else
        local queued = ChatSession.take_wa_message_queue(user_id)
        if not queued or #queued == 0 then return end
        local content = H.format_notifications(queued)
        -- Prefer sticky IM fork so task_notification continues on the same peer thread.
        local notif_tid = "main"
        do
            local ctx = im_core.get_active_context and im_core.get_active_context(user_id)
            if type(ctx) == "table" and type(ctx.thread_id) == "string" and ctx.thread_id ~= "" then
                notif_tid = ctx.thread_id
            elseif type(msg.thread_id) == "string" and msg.thread_id ~= "" then
                notif_tid = msg.thread_id
            end
        end
        local ch_msg = get_slug_chat_db(user_id, "__workspace_agent__")
        local notif_msg = {role = "notification", content = content, thread_id = notif_tid}
        local ev = message_event_after_persist(ch_msg, notif_msg, notif_tid)
        if ev then
            broadcast_ws_agent_event(user_id, "data: " .. json.encode(ev) .. "\n\n")
        else
            broadcast_ws_agent_event(user_id, "data: " .. json.encode({
                type = "notification", content = content, thread_id = notif_tid,
            }) .. "\n\n")
        end
        local hist = ch_msg:load_for_ai(notif_tid)
        coroutine.wrap(function()
            run_ws_agent_auto_turn(user_id, hist, {
                thread_id = notif_tid,
                target_slug = "__workspace_agent__",
            })
        end)()
    end
end

local function require_admin_only(req, resp)
    local user = Auth.get_current_user(req, resp)
    if not user or user.role ~= "admin" then
        H.error_resp(resp, 403, "admin required (root not allowed)")
        return nil
    end
    return user
end

-- Workspace state / canvas / widgets (api_ws_agent.lua). Interactive chat is agent_chat.
WsAgentApi._WORKSPACES = WORKSPACES
WsAgentApi._workspace_base = function(user_id, slug)
    return agent_tools.workspace_base(user_id, slug)
end
-- Widgets chat DB: same open_slug path as site agents (WA reserved slug).
WsAgentApi._get_slug_chat_db = get_slug_chat_db

-- Aggregate widget browser (api_widgets.lua): durable + live across all sites.
local WidgetsApi = require "api_widgets"
WidgetsApi._WORKSPACES = WORKSPACES
WidgetsApi._get_slug_chat_db = get_slug_chat_db
-- HTTP widget events share the WebSocket event path so ui_patch is broadcast
-- to the source-site channel and the workspace-agent channel consistently.
WidgetsApi._handle_ui_client_message = handle_ui_client_message

-- Root-only active process observe/terminate (api_process_manager.lua).
local ProcessManagerApi = require "api_process_manager"
local GlobalProcessApi = require "api_global_process"
require("background_process").set_notifier(ChatSession.broadcast_process_update)

local load_ws_state = WsAgentApi.load_ws_state
local save_ws_state = WsAgentApi.save_ws_state
local fallback_client_tool = WsAgentApi.fallback_client_tool
local ws_agent_workspace_get = WsAgentApi.workspace_get
local ws_agent_workspace_post = WsAgentApi.workspace_post
local ws_agent_background = WsAgentApi.background
local ws_agent_assets_get = WsAgentApi.assets_get
local ws_agent_widgets_list = WsAgentApi.widgets_list
local ws_agent_widget_get = WsAgentApi.widget_get
local ws_agent_widget_catalog = WsAgentApi.widget_catalog

-- WA tool dispatch + core_turn (agent_ws_turn.lua). Wire after fallback + bus exist.
-- im_turn_sinks is mutated later; pass table ref so core_turn sees live sinks.
AgentWsTurn._SITE_AGENT_CLIENT_TOOLS = SITE_AGENT_CLIENT_TOOLS
AgentWsTurn._pending_tool_results = pending_tool_results
AgentWsTurn._stopped_sessions = stopped_sessions
AgentWsTurn._fallback_client_tool = fallback_client_tool
AgentWsTurn._WS_AGENT_TOOLS = WS_AGENT_TOOLS
AgentWsTurn._ws_agent = ws_agent
AgentWsTurn._im_turn_sinks = im_turn_sinks
AgentWsTurn._call_ai_api_streaming = call_ai_api_streaming
AgentWsTurn._accumulate_iter_usage = accumulate_iter_usage
AgentWsTurn._add_function_calls = add_function_calls
AgentWsTurn._mid_loop_compact = mid_loop_compact
AgentWsTurn._message_event_after_persist = message_event_after_persist
AgentWsTurn._broadcast_tasks_status = broadcast_tasks_status
AgentWsTurn._drain_slug_pending_into = drain_slug_pending_into
AgentWsTurn._WORKSPACES = WORKSPACES
AgentWsTurn._write_json_file = function(path, data) return H.write_json_file(path, data) end

make_ws_execute_tool = AgentWsTurn.make_execute_tool
run_ws_agent_core_turn = AgentWsTurn.core_turn
-- fallback_client_tool already on AgentWsTurn; re-assert for workspace HTTP helpers.
WsAgentApi._fallback_client_tool = fallback_client_tool

-- agent_chat WA profile hooks (same skeleton as site; only core_turn/prompt/session differ).
-- Queue/tasks/last_provider live on ChatSession.wa_* (no table DI).
AgentChatApi._run_ws_agent_core_turn = run_ws_agent_core_turn
AgentChatApi._ws_build_system_prompt = function(language, user_id, ctx_len)
    return ws_agent.build_system_prompt(language, user_id, ctx_len)
end
AgentChatApi._finish_im_turn_sink = finish_im_turn_sink
AgentChatApi._run_ws_agent_auto_turn = run_ws_agent_auto_turn
AgentChatApi._release_slug_chat_db = release_slug_chat_db
AgentChatApi._notify_site_deleted = notify_site_deleted
AgentChatApi._fallback_client_tool = fallback_client_tool
AgentChatApi._run_slug_agent_via_chat = run_slug_agent_via_chat
AgentChatApi._send_ws_agent_message = send_ws_agent_message


local function create_shared_file(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    if slug then
        local _, site = RemoteHands.get_site_kind(user.id, slug)
        if not site then return H.error_resp(resp, 404, "site not found") end
    end
    local body = req.body
    if not body or #body == 0 then
        return H.error_resp(resp, 400, "empty body")
    end

    local path, file_content, no_overwrite
    local ct = H.get_content_type(req)
    if ct:find("multipart/form%-data") then
        local mp = H.parse_multipart(req)
        if not mp or not mp.file_data then return H.error_resp(resp, 400, "no file in upload") end
        path = mp.fields.path or mp.filename
        file_content = mp.file_data
        no_overwrite = mp.fields.no_overwrite == "1"
    else
        local ok, data = pcall(json.decode, body)
        if not ok or not H.is_json_object(data) then
            return H.error_resp(resp, 400, "invalid json")
        end
        path = data.path
        file_content = data.content or ""
        no_overwrite = data.no_overwrite
    end

    if not path or not H.safe_path(path) then
        return H.error_resp(resp, 400, "invalid path")
    end
    local ubase = WORKSPACES .. "/" .. tostring(user.id)
    local shared_dir = ubase .. "/.shared"
    H.ensure_dir(shared_dir)
    local full_path = shared_dir .. "/" .. path
    if no_overwrite then
        if lfs.attributes(full_path, "mode") then
            local dir = path:match("^(.*/)") or ""
            local name = path:match("([^/]+)$")
            local base, ext = name:match("^(.+)(%.[^.]+)$")
            if not base then base, ext = name, "" end
            local i = 1
            while lfs.attributes(full_path, "mode") do
                path = dir .. base .. "_" .. i .. ext
                full_path = shared_dir .. "/" .. path
                i = i + 1
            end
        end
    end
    H.ensure_parent_dirs(full_path)
    local f = io.open(full_path, "wb")
    if not f then return H.error_resp(resp, 500, "cannot create file") end
    f:write(file_content)
    f:close()
    H.json_resp(resp, {ok = true, path = path}, 201)
end


local function onGet(req, resp)
    local resource, slug, file_path = H.parse_api_path(req.path)
    if not require_api_scope(req, resp, resource, slug) then return end

    if resource == "maint_status" then
        return Maint.status(req, resp)
    elseif resource == "ui_config" then
        return H.json_resp(resp, {ui_language = os.getenv("LUAN_UI_LANGUAGE") or "system"})
    end

    if H.is_maintenance_active() and not (resource and resource:match("^maint_")) then
        return H.error_resp(resp, 503, "maintenance mode active")
    end

    -- kind=proxy site sub-APIs (files/chat/memory/agent-stats/…) → client via hands.
    if try_proxy_site_api(req, resp) then return end

    if resource == "caches" then
        return require("api_caches").get(req, resp)
    elseif resource == "auth_me" then
        return Auth.auth_me(req, resp)
    elseif resource == "auth_status" then
        return Auth.auth_status(req, resp)
    elseif resource == "auth_root_info" then
        return Auth.auth_root_info(req, resp)
    elseif resource == "users" then
        return Auth.list_users(req, resp)
    elseif resource == "sites" then
        return Sites.list_sites(req, resp)
    elseif resource == "sites_clone_status" then
        return Sites.clone_status(req, resp, slug)
    elseif resource == "site" then
        return Sites.get_site(req, resp, slug)
    elseif resource == "site_download" then
        return Sites.download_site(req, resp, slug)
    elseif resource == "files" or resource == "file" then
        if resource == "files" then
            return Sites.list_files(req, resp, slug)
        end
        return Sites.read_file(req, resp, slug, file_path)
    elseif resource == "skills" then
        local user = Auth.require_login(req, resp)
        if not user then return end
        local requested_slug = req.path:match("^/_api/sites/([^/]+)/skills$") or (req.params and req.params.slug)
        slug = requested_slug or slug or "__workspace_agent__"
        if slug ~= "__workspace_agent__" and not H.valid_slug(slug) then
            return H.error_resp(resp, 400, "invalid slug")
        end
        if slug ~= "__workspace_agent__" then
            local _, site = RemoteHands.get_site_kind(user.id, slug)
            if not site then return H.error_resp(resp, 404, "site not found") end
        end
        local entries, skill_err = ai_skills.list(WORKSPACES .. "/" .. tostring(user.id), slug)
        if not entries then
            return H.error_resp(resp, 500, skill_err or "AI skills unavailable")
        end
        return H.json_resp(resp, json.array(entries))
    elseif resource == "file_realpath" then
        return Sites.get_file_realpath(req, resp, slug, file_path)
    elseif resource == "config" then
        return Config.get_config(req, resp)
    elseif resource == "execution_access" then
        return SlugAccess.get(req, resp, slug, true)
    elseif resource == "slug_access" then
        return SlugAccess.get(req, resp, slug)
    elseif resource == "service_connections" then
        return ServiceConnections.list(req, resp)
    elseif resource == "service_connection" then
        return ServiceConnections.get(req, resp, slug)
    elseif resource == "model_prices_export" then
        return Config.export_model_prices(req, resp)
    elseif resource == "config_providers" then
        return Config.get_config_providers(req, resp)
    elseif resource == "config_mcp_servers" then
        return Config.get_mcp_servers(req, resp)
    elseif resource == "config_ssl_ca" then
        return Config.get_ssl_ca(req, resp)
    elseif resource == "model_prices" then
        return Config.get_model_prices(req, resp)
    elseif resource == "llm_traces" then
        local user = require_root(req, resp)
        if not user then return end
        return H.json_resp(resp, LlmTrace.list(user.id, req.params and req.params.limit, req.params and req.params.offset))
    elseif resource == "llm_trace" then
        local user = require_root(req, resp)
        if not user then return end
        return H.json_resp(resp, LlmTrace.get(user.id, slug) or json.object())
    elseif resource == "token_usage" then
        return Config.get_token_usage(req, resp)
    elseif resource == "slug_usage" then
        return Config.get_slug_usage(req, resp, slug)
    elseif resource == "my_usage" then
        return Config.get_my_token_usage(req, resp)
    elseif resource == "func_tracker" then
        return Config.get_func_tracker(req, resp)
    elseif resource == "process_memory" then
        return require("api_process_memory").get(req, resp)
    elseif resource == "lua_memory" then
        return Config.get_lua_memory(req, resp)
    elseif resource == "user_prefs" then
        return Config.get_user_prefs(req, resp)
    elseif resource == "user_quick_replies" then
        return Config.get_quick_replies(req, resp)
    elseif resource == "api_tokens" then
        return Config.get_api_tokens(req, resp)
    elseif resource == "cron_jobs" or resource == "cron_logs" or resource == "site_logs"
        or resource == "cron_job" then
        if resource == "cron_jobs" then
            return CronH.list_jobs(req, resp, slug)
        elseif resource == "cron_logs" then
            return CronH.get_logs(req, resp, slug)
        elseif resource == "site_logs" then
            return CronH.get_site_logs(req, resp, slug)
        end
        -- cron_job GET not used; fall through
    elseif resource == "site_agent_stats" then
        return Sites.get_agent_stats(req, resp, slug)
    elseif resource == "ws_agent_workspace" then
        return ws_agent_workspace_get(req, resp)
    elseif resource == "ws_agent_assets" then
        return ws_agent_assets_get(req, resp)
    elseif resource == "ws_agent_widgets" then
        return ws_agent_widgets_list(req, resp)
    elseif resource == "ws_agent_widget" then
        -- slug carries decoded widget id from parse_api_path
        return ws_agent_widget_get(req, resp, slug)
    elseif resource == "ws_agent_widget_catalog" then
        return ws_agent_widget_catalog(req, resp)
    elseif resource == "widgets" then
        return WidgetsApi.list(req, resp)
    elseif resource == "widgets_live" then
        return WidgetsApi.live(req, resp)
    elseif resource == "widget_item" then
        return WidgetsApi.get(req, resp, slug, file_path)
    elseif resource == "trash" then
        return Sites.list_trash(req, resp)
    elseif resource == "global_process_list" then
        return GlobalProcessApi.list(req, resp)
    elseif resource == "global_process_get" then
        return GlobalProcessApi.get(req, resp, slug)
    elseif resource == "global_process_log" then
        return GlobalProcessApi.log(req, resp, slug)
    elseif resource == "process_manager_list" then
        return ProcessManagerApi.list(req, resp, slug)
    elseif resource == "process_log_download" then
        return ProcessManagerApi.download_log(req, resp, slug, file_path)
    elseif resource == "copilot_status" then
        return Providers.copilot_status(req, resp)
    elseif resource == "copilot_quota" then
        return Providers.copilot_quota(req, resp)
    elseif resource == "site_memory" then
        return MemoryApi.list_site_memory(req, resp, slug)
    elseif resource == "site_memory_item" then
        return MemoryApi.get_site_memory(req, resp, slug, file_path)
    elseif resource == "ws_memory" then
        return MemoryApi.list_ws_memory(req, resp)
    elseif resource == "ws_memory_item" then
        return MemoryApi.get_ws_memory(req, resp, slug)
    elseif resource == "rh_bind_peek" then
        return RemoteHands.bind_peek(req, resp)
    elseif resource == "rh_status" then
        return RemoteHands.status(req, resp)
    elseif resource == "rh_worker_status" then
        local user = require_login(req, resp)
        if not user then return end
        local qslug = (req.params and req.params.slug) or nil
        if (not qslug or qslug == "") and type(req.query) == "string" then
            qslug = req.query:match("slug=([^&]*)")
            if qslug then
                qslug = qslug:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
            end
        end
        if qslug and qslug ~= "" then
            local allowed, owner_err = RemoteHandsClient.check_owner(qslug, user.id)
            if not allowed then return H.error_resp(resp, 403, owner_err) end
            local _, local_site = RemoteHands.get_site_kind(user.id, qslug)
            if not local_site then return H.error_resp(resp, 404, "site not found") end
        end
        return H.json_resp(resp, RemoteHandsClient.status(qslug, user.id))
    elseif resource == "im_bindings" then
        return ImApi.list_bindings(req, resp)
    elseif resource == "im_accounts" then
        return ImApi.list_accounts(req, resp)
    elseif resource == "im_status" then
        return ImApi.get_status(req, resp)
    elseif resource == "im_weixin_login_status" then
        return ImApi.weixin_login_status(req, resp)
    elseif resource == "im_telegram_webhook_info" then
        return ImApi.telegram_webhook_info(req, resp)
    end

    H.error_resp(resp, 404, "API endpoint not found: GET " .. req.path)
end

local function run_lua_console(req, resp)
    local user = Auth.require_web_root(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    if type(data.script) ~= "string" then
        return H.error_resp(resp, 400, "script must be a string")
    end
    if #data.script > 65536 then
        return H.error_resp(resp, 413, "script exceeds 64 KiB limit")
    end
    local svc = H.get_site_routes_service()
    if not svc or type(svc.run_console) ~= "function" then
        return H.error_resp(resp, 503, "Lua console service unavailable")
    end
    local result, err = svc.run_console(data.script, 30)
    if not result then
        return H.error_resp(resp, 400, err or "Lua console execution failed")
    end
    return H.json_resp(resp, result)
end

local function onPost(req, resp)
    local resource, slug, file_path = H.parse_api_path(req.path)
    if not require_api_scope(req, resp, resource, slug) then return end

    if resource == "maint_enter" then
        return Maint.enter(req, resp)
    elseif resource == "maint_leave" then
        return Maint.leave(req, resp)
    elseif resource == "maint_backup" then
        return Maint.backup(req, resp)
    elseif resource == "maint_db_switch" then
        return Maint.db_switch(req, resp)
    elseif resource == "maint_restore" then
        return Maint.restore(req, resp)
    end

    if H.is_maintenance_active() then
        return H.error_resp(resp, 503, "maintenance mode active")
    end

    if resource == "lua_console" then
        return run_lua_console(req, resp)
    end

    if try_proxy_site_api(req, resp) then return end

    if resource == "caches_clear" then
        return require("api_caches").clear(req, resp)
    elseif resource == "model_prices" then
        return Config.create_model_price(req, resp)
    elseif resource == "model_prices_import" then
        return Config.import_model_prices(req, resp)
    elseif resource == "model_prices_reset" then
        return Config.reset_model_prices(req, resp)
    elseif resource == "auth_register" then
        return Auth.auth_register(req, resp)
    elseif resource == "auth_login" then
        return Auth.auth_login(req, resp)
    elseif resource == "auth_logout" then
        return Auth.auth_logout(req, resp)
    elseif resource == "auth_change_password" then
        return Auth.auth_change_password(req, resp)
    elseif resource == "users" then
        return Auth.create_user(req, resp)
    elseif resource == "api_tokens" then
        return Config.create_api_token(req, resp)
    elseif resource == "backup" then
        return Sites.backup_workspace(req, resp)
    elseif resource == "restore" then
        return Sites.restore_workspace(req, resp)
    elseif resource == "global_process_kill" then
        return GlobalProcessApi.kill(req, resp, slug)
    elseif resource == "tool_process_kill" then
        return ProcessManagerApi.kill_tool(req, resp, slug)
    elseif resource == "process_manager_kill" then
        return ProcessManagerApi.kill(req, resp, slug)
    elseif resource == "sites_reorder" then
        return Sites.reorder_sites(req, resp)
    elseif resource == "sites_clone" then
        return Sites.clone_site(req, resp)
    elseif resource == "sites_clone_cancel" then
        return Sites.clone_cancel(req, resp, slug)
    elseif resource == "sites" then
        return Sites.create_site(req, resp)
    elseif resource == "site_upload" then
        return Sites.upload_site(req, resp)
    elseif resource == "database_compact" then
        return Sites.compact_database(req, resp, slug)
    elseif resource == "file_history_clear" then
        return Sites.clear_file_history(req, resp, slug)
    elseif resource == "trash_clear" then
        return Sites.clear_trash(req, resp, slug)
    elseif resource == "file_reveal" then
        return Sites.reveal_file(req, resp, slug, file_path)
    elseif resource == "files" or resource == "file_extract" or resource == "file_extract_preview" or resource == "file_rename" then
        if resource == "files" then
            return Sites.create_file(req, resp, slug)
        elseif resource == "file_extract" then
            return Sites.extract_file(req, resp, slug, file_path)
        elseif resource == "file_extract_preview" then
            return Sites.preview_extract_file(req, resp, slug, file_path)
        end
        return Sites.rename_file(req, resp, slug, file_path)
    elseif resource == "exec_module" then
        return Providers.exec_module_handler(req, resp, slug)
    elseif resource == "execute_tool" then
        return Providers.execute_tool_handler(req, resp, slug)
    elseif resource == "chat" or resource == "chat_stop" or resource == "chat_tool_result" then
        if resource == "chat" then
            return agent_chat(req, resp, slug)
        elseif resource == "chat_stop" then
            return chat_stop(req, resp, slug)
        end
        return chat_tool_result(req, resp, slug)
    elseif resource == "widget_open" then
        return WidgetsApi.open(req, resp, slug, file_path)
    elseif resource == "widget_event" then
        return WidgetsApi.event(req, resp, slug, file_path)
    elseif resource == "cron_jobs" or resource == "cron_run" then
        if resource == "cron_jobs" then
            return CronH.create_job(req, resp, slug)
        elseif resource == "cron_run" then
            local job_id = select(3, H.parse_api_path(req.path))
            return CronH.run_job(req, resp, slug, job_id)
        end
    elseif resource == "config_test_global_http_proxy" then
        return Config.test_global_http_proxy(req, resp)
    elseif resource == "test_provider" then
        return Providers.test_provider_connection(req, resp)
    elseif resource == "test_mcp_server" then
        return Providers.test_mcp_server(req, resp)
    elseif resource == "service_connections" then
        return ServiceConnections.create(req, resp)
    elseif resource == "service_connection_test" then
        return ServiceConnections.test(req, resp, slug)
    elseif resource == "restart_mcp_server" then
        return Providers.restart_mcp_server(req, resp)
    elseif resource == "fetch_models" then
        return Providers.fetch_models(req, resp)
    elseif resource == "copilot_device_code" then
        return Providers.copilot_device_code(req, resp)
    elseif resource == "copilot_poll" then
        return Providers.copilot_poll(req, resp)
    elseif resource == "copilot_logout" then
        return Providers.copilot_logout(req, resp)
    elseif resource == "copilot_discard" then
        return Providers.copilot_discard(req, resp)
    -- workspace-agent/chat|stop|tool-result removed (use sites/__workspace_agent__/chat).
    elseif resource == "ws_agent_workspace" then
        return ws_agent_workspace_post(req, resp)
    elseif resource == "ws_agent_background" then
        return ws_agent_background(req, resp)
    elseif resource == "shared_files" then
        return create_shared_file(req, resp, slug)
    elseif resource == "benchmark" then
        return Config.run_benchmark(req, resp)
    elseif resource == "trash_restore" then
        return Sites.restore_from_trash(req, resp, slug)
    elseif resource == "func_tracker_gc" then
        return Config.func_tracker_gc(req, resp)
    elseif resource == "site_memory" then
        return MemoryApi.create_site_memory(req, resp, slug)
    elseif resource == "site_memory_budget" then
        return MemoryApi.budget_site_memory(req, resp, slug)
    elseif resource == "ws_memory" then
        return MemoryApi.create_ws_memory(req, resp)
    elseif resource == "ws_memory_budget" then
        return MemoryApi.budget_ws_memory(req, resp)
    elseif resource == "rh_bind_request" then
        return RemoteHands.bind_request(req, resp)
    elseif resource == "rh_bind_approve" then
        return RemoteHands.bind_approve(req, resp)
    elseif resource == "rh_bind_poll" then
        return RemoteHands.bind_poll(req, resp)
    elseif resource == "rh_unbind" then
        return RemoteHands.unbind(req, resp)
    elseif resource == "rh_unbind_device" then
        return RemoteHands.unbind_device(req, resp)
    elseif resource == "rh_client_unbind" then
        local user = require_login(req, resp)
        if not user then return end
        local data = H.parse_json_body(req, resp)
        if not data then return end
        local allowed, owner_err = RemoteHandsClient.check_owner(data.local_slug, user.id)
        if not allowed then return H.error_resp(resp, 403, owner_err) end
        local _, local_site = RemoteHands.get_site_kind(user.id, data.local_slug)
        if not local_site then return H.error_resp(resp, 404, "site not found") end
        local result, err = RemoteHandsClient.unbind(data.local_slug)
        if not result then
            return H.error_resp(resp, 400, err or "remote unbind failed")
        end
        return H.json_resp(resp, result)
    elseif resource == "rh_token_rotate" then
        return RemoteHands.rotate_token(req, resp)
    elseif resource == "rh_worker_start" then
        local user = require_login(req, resp)
        if not user then return end
        local data = H.parse_json_body(req, resp)
        if not data then return end
        local allowed, owner_err = RemoteHandsClient.check_owner(data.local_slug, user.id)
        if not allowed then return H.error_resp(resp, 403, owner_err) end
        local kind, local_site = RemoteHands.get_site_kind(user.id, data.local_slug)
        if not local_site then return H.error_resp(resp, 404, "site not found") end
        if RemoteHands.is_proxy_kind(kind) then
            return H.error_resp(resp, 400, "local_slug must be an ordinary site (not proxy)")
        end
        -- Credentials always belong to the authenticated client user.
        data.user_id = user.id
        data.user_token = H.get_token_from_request(req)
        local result, err = RemoteHandsClient.start(data)
        if not result then
            return H.error_resp(resp, 400, err or "worker start failed")
        end
        return H.json_resp(resp, result)
    elseif resource == "rh_worker_stop" then
        local user = require_login(req, resp)
        if not user then return end
        local data = H.parse_json_body(req, resp)
        if not data then return end
        if type(data.local_slug) ~= "string" or data.local_slug == "" then
            return H.error_resp(resp, 400, "local_slug required")
        end
        local allowed, owner_err = RemoteHandsClient.check_owner(data.local_slug, user.id)
        if not allowed then return H.error_resp(resp, 403, owner_err) end
        local _, local_site = RemoteHands.get_site_kind(user.id, data.local_slug)
        if not local_site then return H.error_resp(resp, 404, "site not found") end
        return H.json_resp(resp, RemoteHandsClient.stop(data.local_slug))
    elseif resource == "rh_client_bind_request" then
        local user = require_login(req, resp)
        if not user then return end
        local data = H.parse_json_body(req, resp)
        if not data then return end
        local remote_base_url = data.remote_base_url
        if type(remote_base_url) ~= "string" or remote_base_url == "" then
            return H.error_resp(resp, 400, "remote_base_url required")
        end
        local payload = {
            local_slug = data.local_slug,
            local_display_name = data.local_display_name,
            client = data.client,
        }
        local obj, err, status = relay_remote_bind(remote_base_url, "/_api/remote-hands/bind/request", payload)
        if not obj then
            return H.error_resp(resp, tonumber(status) or 502, err or "remote bind/request failed")
        end
        return H.json_resp(resp, obj, tonumber(status) or 200)
    elseif resource == "rh_client_bind_poll" then
        local user = require_login(req, resp)
        if not user then return end
        local data = H.parse_json_body(req, resp)
        if not data then return end
        local remote_base_url = data.remote_base_url
        local device_code = data.device_code
        if type(remote_base_url) ~= "string" or remote_base_url == "" then
            return H.error_resp(resp, 400, "remote_base_url required")
        end
        if type(device_code) ~= "string" or device_code == "" then
            return H.error_resp(resp, 400, "device_code required")
        end
        local obj, err, status = relay_remote_bind(remote_base_url, "/_api/remote-hands/bind/poll", {
            device_code = device_code,
        })
        if not obj then
            return H.error_resp(resp, tonumber(status) or 502, err or "remote bind/poll failed")
        end
        -- The client-supplied remote URL is authoritative. The remote endpoint
        -- may infer a different public scheme from its forwarded headers.
        obj.remote_base_url = normalize_remote_base_url(remote_base_url) or remote_base_url
        return H.json_resp(resp, obj, tonumber(status) or 200)
    elseif resource == "im_bind_code" then
        return ImApi.create_bind_code(req, resp)
    elseif resource == "im_bind_complete" then
        return ImApi.complete_bind(req, resp)
    elseif resource == "im_bind_link" then
        return ImApi.link_peer(req, resp)
    elseif resource == "im_bind_revoke" then
        return ImApi.revoke_binding(req, resp)
    elseif resource == "im_bind_target" then
        return ImApi.set_binding_target(req, resp)
    elseif resource == "im_accounts" then
        return ImApi.upsert_account(req, resp)
    elseif resource == "im_weixin_login_start" then
        return ImApi.weixin_login_start(req, resp)
    elseif resource == "im_telegram_set_webhook" then
        return ImApi.telegram_set_webhook(req, resp)
    elseif resource == "im_telegram_start_poll" then
        return ImApi.telegram_start_poll(req, resp)
    elseif resource == "im_telegram_webhook" then
        return ImApi.telegram_webhook(req, resp, slug)
    end

    H.error_resp(resp, 404, "API endpoint not found: POST " .. req.path)
end

local function onPut(req, resp)
    if H.is_maintenance_active() then
        return H.error_resp(resp, 503, "maintenance mode active")
    end
    local resource, slug, file_path = H.parse_api_path(req.path)
    if not require_api_scope(req, resp, resource, slug) then return end

    if try_proxy_site_api(req, resp) then return end

    if resource == "caches" then
        return require("api_caches").put(req, resp)
    elseif resource == "user" then
        return Auth.update_user(req, resp, slug)
    elseif resource == "site" then
        return Sites.update_site(req, resp, slug)
    elseif resource == "file" then
        return Sites.update_file(req, resp, slug, file_path)
    elseif resource == "cron_job" then
        return CronH.update_job(req, resp, slug, file_path)
    elseif resource == "config" then
        return Config.put_config(req, resp)
    elseif resource == "config_ssl_ca" then
        return Config.put_ssl_ca(req, resp)
    elseif resource == "model_price" then
        return Config.update_model_price(req, resp, slug)
    elseif resource == "execution_access" then
        return SlugAccess.put(req, resp, slug, true)
    elseif resource == "slug_access" then
        return SlugAccess.put(req, resp, slug)
    elseif resource == "service_connection" then
        return ServiceConnections.update(req, resp, slug)
    elseif resource == "user_prefs" then
        return Config.put_user_prefs(req, resp)
    elseif resource == "user_chat_provider" then
        return Config.put_chat_provider(req, resp)
    elseif resource == "user_quick_replies" then
        return Config.put_quick_replies(req, resp)
    elseif resource == "api_token_item" then
        return Config.update_api_token(req, resp, slug)
    elseif resource == "site_memory_item" then
        return MemoryApi.update_site_memory(req, resp, slug, file_path)
    elseif resource == "ws_memory_item" then
        return MemoryApi.update_ws_memory(req, resp, slug)
    elseif resource == "auth_root_info" then
        return Auth.auth_root_info(req, resp)
    end

    H.error_resp(resp, 404, "API endpoint not found: PUT " .. req.path)
end

local function onDelete(req, resp)
    if H.is_maintenance_active() then
        return H.error_resp(resp, 503, "maintenance mode active")
    end
    local resource, slug, file_path = H.parse_api_path(req.path)
    if not require_api_scope(req, resp, resource, slug) then return end

    if try_proxy_site_api(req, resp) then return end

    if resource == "service_connection" then
        return ServiceConnections.delete(req, resp, slug)
    elseif resource == "sites_clone_cancel" then
        return Sites.clone_cancel(req, resp, slug)
    elseif resource == "user" then
        return Auth.delete_user(req, resp, slug)
    elseif resource == "site" then
        return Sites.delete_site(req, resp, slug)
    elseif resource == "file" then
        return Sites.delete_file(req, resp, slug, file_path)
    elseif resource == "cron_job" then
        return CronH.delete_job(req, resp, slug, file_path)
    elseif resource == "trash_item" then
        return Sites.purge_trash(req, resp, slug)
    elseif resource == "api_token_item" then
        return Config.delete_api_token(req, resp, slug)
    elseif resource == "model_price" then
        return Config.delete_model_price(req, resp, slug)
    elseif resource == "my_usage" then
        return Config.delete_my_token_usage(req, resp)
    elseif resource == "token_usage" then
        return Config.delete_all_token_usage(req, resp)
    elseif resource == "llm_traces" then
        local user = require_root(req, resp)
        if not user then return end
        return H.json_resp(resp, {ok = true, cleared = LlmTrace.clear(user.id)})
    elseif resource == "instruction_usage" then
        return Config.clear_instruction_usage(req, resp)
    elseif resource == "config_ssl_ca" then
        return Config.delete_ssl_ca(req, resp)
    elseif resource == "site_agent_stats_model" then
        return Sites.delete_agent_model_stats(req, resp, slug, file_path)
    elseif resource == "site_agent_stats" then
        return Sites.reset_agent_stats(req, resp, slug)
    elseif resource == "site_memory_item" then
        return MemoryApi.delete_site_memory(req, resp, slug, file_path)
    elseif resource == "ws_memory_item" then
        return MemoryApi.delete_ws_memory(req, resp, slug)
    elseif resource == "im_account_item" then
        return ImApi.delete_account(req, resp, slug)
    elseif resource == "im_bind_revoke" then
        return ImApi.revoke_binding(req, resp)
    elseif resource == "widget_item" then
        return WidgetsApi.delete(req, resp, slug, file_path)
    end

    H.error_resp(resp, 404, "API endpoint not found: DELETE " .. req.path)
end

coroutine.wrap(function()
    ctxpool:safe(function(ctx)
        local users = ctx.user("select", "where identity_uuid != '' and identity_uuid is not null and (disabled is null or disabled = 0)")
        if users then
            auth_cache.preload(users)
            print("[auth] preloaded " .. #users .. " user(s) into cache")
        end
    end)
end)()

---------------------------------------------------------------------------
-- Shared chat connect sequence: push history + snapshots to a write_fn.
-- Used by both WS onWebSocket and SSE data.connect paths.
-- write_fn(line): sends one SSE frame string (caller handles sanitize/transport).
-- Returns { msg_n, active } for perf logging.
---------------------------------------------------------------------------
local function chat_connect_sequence(user_id, slug, tid, write_fn, ch_db)
    local is_wa = tostring(slug) == "__workspace_agent__"
    local sk = session_key(user_id, slug, tid)
    local base = agent_tools.workspace_base(user_id, slug)

    local saved_usage = H.read_agent_usage(base, tid, ch_db)
    local session = chat_session[sk]
    local pend = pending_snapshot(sk)
    local hist_env = {
        active = session and true or nil,
        session_id = session and session.id or nil,
        usage = saved_usage,
        last_seq = (session and session.last_seq) or 0,
        thread_id = tid,
    }
    if pend then hist_env.pending = pend end
    if session and type(active_server_tools) == "table" then
        local active = active_server_tools[sk]
        if type(active) == "table" and type(active.active_tool) == "table" then
            hist_env.active_tool = active.active_tool
        end
    end
    if is_wa then
        hist_env.tasks = get_tasks_status(user_id)
        hist_env.running_slugs = list_running_slugs_for_user(user_id)
        hist_env.running_threads = list_running_threads_for_user(user_id)
    end

    -- 1. Stream history
    local msg_n = 0
    if ch_db then
        msg_n = stream_history_packets(ch_db, hist_env, write_fn, tid) or 0
    end

    -- 2. Pending update (explicit null clears stale optimistic UI)
    if not pend then
        pcall(write_fn, 'data: {"type":"pending_update","pending":null,"thread_id":'
            .. json.encode(tid) .. "}\n\n")
    end

    -- 3. Replay event_buffer
    if session then
        for _, evt_str in ipairs(session.event_buffer or {}) do
            pcall(write_fn, evt_str)
        end
        pcall(write_fn, "data: " .. json.encode({type = "replay_end", thread_id = tid}) .. "\n\n")
    end

    -- 4. Todo snapshot (after replay so buffered events cannot regress UI)
    do
        local ok_enc, payload = pcall(json.encode, {
            type = "todo_update",
            items = todo_snapshot(user_id, slug, tid),
            thread_id = tid,
        })
        if ok_enc then
            pcall(write_fn, "data: " .. payload .. "\n\n")
        end
    end

    -- Slug-wide live background jobs, after replay to clear stale task UI.
    pcall(write_fn, "data: " .. json.encode({
        type = "process_update", slug = slug,
        processes = require("background_process").list(user_id, slug),
    }) .. "\n\n")

    -- 5. WA: sidebar snapshot (running sites)
    if is_wa then
        local snap = {
            type = "slug_chat_status_snapshot",
            running = list_running_slugs_for_user(user_id),
        }
        snap.running_threads = list_running_threads_for_user(user_id)
        local ok_enc, payload = pcall(json.encode, snap)
        if ok_enc then
            pcall(write_fn, "data: " .. payload .. "\n\n")
        end
    end

    -- 6. Providers snapshot
    ProvidersSnapshot.push_to_writer(user_id, slug, tid, write_fn)

    -- 7. UI connect sync (live card model)
    send_ui_connect_sync(user_id, slug, write_fn, ch_db)

    return { msg_n = msg_n, active = session and true or false }
end
AgentChatApi._chat_connect_sequence = chat_connect_sequence


local function onWebSocket(req, resp)
    local t_ws_enter = chat_ws_now()
    local rest = req.path:match("^/_api/(.+)$")
    if not rest then return end

    -- Hands WSS: device-token auth inside hello (no JWT required for upgrade).
    if rest == "remote-hands/ws" then
        return RemoteHands.handle_ws(req, resp)
    end

    local t_auth0 = chat_ws_now()
    local user = Auth.get_current_user(req, resp)
    local auth_ms = chat_ws_ms(t_auth0)
    if not user then return end

    local slug = rest:match("^sites/([^/]+)/chat$")
    if slug then
        if user._api_token then
            if not Auth.require_scope(req, resp, "chat:read", slug) then return end
        end
        local t_kind0 = chat_ws_now()
        -- Proxy sites: chat event tunnel over hands only (slug_chat_*). No empty local DB.
        if RemoteHands.is_proxy_kind(select(1, RemoteHands.get_site_kind(user.id, slug))) then
            RemoteHands.handle_proxy_chat_ws(req, resp, user, slug)
            return
        end
        local kind_ms = chat_ws_ms(t_kind0)

        local user_id = user.id
        local ck = chat_key(user_id, slug)
        -- WS query may carry ?thread_id=; default main. Shared bus still uses chat_key.
        -- req.params is query+form table; req.query is the raw query string (not a table).
        local q_tid = nil
        if req.params and type(req.params.thread_id) == "string" and req.params.thread_id ~= "" then
            q_tid = req.params.thread_id
        elseif type(req.query) == "string" and req.query ~= "" then
            local raw = req.query:match("thread_id=([^&]*)")
            if raw and raw ~= "" then
                q_tid = raw:gsub("%%(%x%x)", function(h)
                    return string.char(tonumber(h, 16) or 0)
                end)
            end
        end
        local tid = normalize_thread_id(q_tid)
        local sk = session_key(user_id, slug, tid)
        local base = agent_tools.workspace_base(user_id, slug)

        local function auth_check()
            local current = Auth.get_current_user(req)
            local allowed = current and current.id == user.id and current.role == user.role
                and Auth.has_scope(current, "chat:read") and Auth.site_allowed(current, slug)
            if not allowed then pcall(req.websocket_close, req, 1008, "") end
            return allowed
        end
        -- Accept + flush a tiny frame BEFORE opening SQLite. Some stacks only push
        -- the 101 response when the first WS frame is written; without this, openMs
        -- on the client includes cold DB open / first history packet prep.
        local t_acc0 = chat_ws_now()
        req:websocket_accept()
        pcall(req.websocket_send, req, 'data: {"type":"ws_open"}\n\n', 0x1)
        local accept_ms = chat_ws_ms(t_acc0)

        local t_db0 = chat_ws_now()
        local ch_ws = get_slug_chat_db(user_id, slug)
        local open_db_ms = chat_ws_ms(t_db0)

        local t_seq0 = chat_ws_now()
        local ws_write = function(line)
            if not auth_check() then return end
            pcall(req.websocket_send, req, sanitize_utf8(line), 0x1)
        end
        local seq_result = chat_connect_sequence(user_id, slug, tid, ws_write, ch_ws)
        local msg_n = seq_result.msg_n
        local seq_ms = chat_ws_ms(t_seq0)

        -- Log BEFORE subscribe_ws: that call blocks in websocket_receive until the
        -- client disconnects, so its duration is connection lifetime, not setup cost.
        local pre_accept_ms = math.floor((t_acc0 - t_ws_enter) * 1000 + 0.5) + accept_ms
        local ready_ms = chat_ws_ms(t_ws_enter)
        chat_ws_perf(user_id, slug, {
            "auth_ms=" .. tostring(auth_ms),
            "kind_ms=" .. tostring(kind_ms),
            "accept_ms=" .. tostring(accept_ms),
            "pre_accept_ms=" .. tostring(pre_accept_ms),
            "open_db_ms=" .. tostring(open_db_ms),
            "seq_ms=" .. tostring(seq_ms),
            "msgs=" .. tostring(msg_n or 0),
            "ready_ms=" .. tostring(ready_ms),
        })

        local process_logs = require("background_process_stream").connection(user, slug, function(event)
            if req:websocket_state() ~= "open" or not auth_check() then return false end
            local ok = pcall(req.websocket_send, req, sanitize_utf8("data: " .. json.encode(event) .. "\n\n"), 0x1)
            return ok
        end)
        local t_hold0 = chat_ws_now()
        site_channel:subscribe_ws(ck, req, function(msg)
            if type(msg) ~= "string" or msg == "" then return end
            local ok_j, body = pcall(json.decode, msg)
            if not ok_j or type(body) ~= "table" then return end
            if process_logs.handle(body) then return end
            if body.type == "ui_event_batch" or body.type == "ui_event" then
                local patch, err = handle_ui_client_message(user_id, slug, body)
                if not patch then
                    local ok_e, err_payload = pcall(json.encode, {
                        type = "ui_event_error",
                        card_id = body.card_id,
                        error = err or "failed",
                    })
                    if ok_e then
                        pcall(req.websocket_send, req, sanitize_utf8("data: " .. err_payload .. "\n\n"), 0x1)
                    end
                end
            end
        end, auth_check)
        process_logs.close()
        -- Emitted when the socket closes (site switch / tab close).
        chat_ws_perf(user_id, slug, {
            "hold_ms=" .. tostring(chat_ws_ms(t_hold0)),
            "handler_ms=" .. tostring(chat_ws_ms(t_ws_enter)),
            "closed=1",
        })
        return
    end
    -- workspace-agent/chat WebSocket removed; clients use sites/__workspace_agent__/chat.
end

-- Shutdown hook: close all SQLite connections so the DB files are unlocked
-- before lua_close runs (which may be delayed if refcount > 0).
if not _SHUTDOWN_HOOKS then _SHUTDOWN_HOOKS = {} end
table.insert(_SHUTDOWN_HOOKS, function()
    ctxpool:close()
    for _, ch in pairs(slug_chat_dbs) do
        if ch and ch.close then pcall(ch.close, ch) end
    end
end)

-- OPTIONS preflight for public cross-origin bind (client Admin → remote).
local function onOptions(req, resp)
    local rest = req.path and req.path:match("^/_api/(.+)$")
    if rest == "remote-hands/bind/request"
        or rest == "remote-hands/bind/poll"
        or rest == "remote-hands/bind/peek" then
        return RemoteHands.bind_cors_preflight(req, resp)
    end
    resp:reply(405, "Method Not Allowed", "")
end

return {
    pattern = "^/_api/",
    onGet = onGet,
    onPost = onPost,
    onPut = onPut,
    onDelete = onDelete,
    onOptions = onOptions,
    onWebSocket = onWebSocket,
    get_current_user = get_current_user,
}
