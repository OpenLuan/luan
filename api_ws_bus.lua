-- api_ws_bus.lua: client-tool name sets, cron service accessor, remote proxy helpers,
-- and WA sidebar notify helpers on the site bus (split from handle/api.lua).

local H = require "api_helpers"
local json = require "fan.json"
local http = require "fan.http"
local RemoteHands = require "remote_hands"

local M = {}

-- Browser-executed tools (site agent SSE waits for client result).
M.CLIENT_TOOLS = {
    toggle_preview = true,
    toggle_cron = true,
    reload_ui = true,
    exec_js = true,
    get_console_logs = true,
}

-- Workspace-agent client/canvas tools (browser or fallback_client_tool).
M.SITE_AGENT_CLIENT_TOOLS = {
    open_page = true,
    close_page = true,
    reload_page = true,
    set_layout = true,
    place_widget = true,
    close_placement = true,
    exec_js = true,
    get_console_logs = true,
    lock_layout = true,
    unlock_layout = true,
}

-- Cron service accessor (no separate cron SSE/WS broadcast channel).
function M.make_get_cron_service()
    return function()
        local service = require "service"
        return service.get("cron")
    end
end

function M.normalize_remote_base_url(input)
    local s = tostring(input or "")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    if not s:match("^https?://") then
        s = "https://" .. s
    end
    s = s:gsub("/+$", "")
    return s
end

function M.relay_remote_bind(remote_base_url, endpoint, payload)
    local base = M.normalize_remote_base_url(remote_base_url)
    if not base then return nil, "remote_base_url required" end
    local body = json.encode(payload or json.object())
    local ok_call, res = pcall(http.post, {
        url = base .. endpoint,
        headers = {
            ["Content-Type"] = "application/json; charset=utf-8",
            ["Accept"] = "application/json",
        },
        body = body,
        timeout = 30,
        conntimeout = 10,
        cookiejar = "/dev/null",
    })
    if not ok_call then
        return nil, "remote request failed: " .. tostring(res)
    end
    if not res then
        return nil, "remote request empty response"
    end
    local status = tonumber(res.responseCode) or 502
    local text = res.body
    if type(text) ~= "string" then text = text and tostring(text) or "" end
    local ok_json, obj = pcall(json.decode, text)
    if not ok_json or type(obj) ~= "table" then
        if status >= 200 and status < 300 then
            return nil, "invalid remote response"
        end
        return nil, (text ~= "" and text) or ("remote error status " .. tostring(status)), status
    end
    if status >= 200 and status < 300 then
        return obj, nil, status
    end
    return nil, obj.error or text or ("remote error status " .. tostring(status)), status
end

-- Proxy gate: /_api/sites/{proxy_slug}/<sub…> → hands slug_proxy.
-- get_current_user(req) injected so Auth stays out of this module's require graph if needed.
function M.try_proxy_site_api(req, resp, get_current_user)
    local user = get_current_user(req)
    if not user then return false end
    return RemoteHands.maybe_handle_site_api_proxy(req, resp, user)
end

function M.make_notify_slug_chat_status(deps)
    local broadcast = deps.broadcast_ws_agent_event
    local normalize_thread_id = deps.normalize_thread_id
    local count_running = deps.count_running_threads_for_slug
    -- optional 7th arg: ephemeral (tool-created fork) — clients skip finish notify/yellow
    -- optional 8th/9th args: prompt cache TTL and real completion marker
    return function(user_id, slug, state, session_id, thread_id, thread_state, ephemeral,
                    prompt_cache_ttl, finish_event)
        if not user_id or not slug or slug == "" then return end
        local tid = normalize_thread_id(thread_id)
        local evt = {
            type = "slug_chat_status",
            slug = slug,
            state = state,
            thread_state = thread_state or state,
            session_id = session_id,
            thread_id = tid,
            running_count = count_running(user_id, slug),
        }
        if ephemeral then evt.ephemeral = true end
        if prompt_cache_ttl ~= nil then evt.prompt_cache_ttl = tonumber(prompt_cache_ttl) end
        if finish_event then evt.finish_event = true end
        broadcast(user_id, "data: " .. json.encode(evt) .. "\n\n")
    end
end

function M.make_notify_site_deleted(broadcast_ws_agent_event)
    return function(user_id, slug)
        broadcast_ws_agent_event(user_id, "data: " .. json.encode({type = "site_deleted", slug = slug}) .. "\n\n")
    end
end

function M.make_notify_site_renamed(broadcast_ws_agent_event)
    return function(user_id, old_slug, new_slug)
        broadcast_ws_agent_event(user_id, "data: " .. json.encode({
            type = "site_renamed", old_slug = old_slug, new_slug = new_slug,
        }) .. "\n\n")
    end
end

function M.make_notify_ws_history_restored(deps)
    local WORKSPACES = deps.WORKSPACES
    local get_slug_chat_db = deps.get_slug_chat_db
    local stream_history_packets = deps.stream_history_packets
    local broadcast_ws_agent_event = deps.broadcast_ws_agent_event
    return function(user_id)
        local ubase = WORKSPACES .. "/" .. tostring(user_id) .. "/__workspace_agent__"
        local ch = type(get_slug_chat_db) == "function"
            and get_slug_chat_db(user_id, "__workspace_agent__") or nil
        if not ch then return end
        local saved_usage = H.read_agent_usage(ubase, "main", ch)
        stream_history_packets(ch, { usage = saved_usage }, function(line)
            broadcast_ws_agent_event(user_id, line)
        end)
    end
end

-- pending_map optional; default ChatSession.wa_pending_tasks (WA dispatch_agent_task).
function M.make_get_tasks_status(pending_map)
    local ChatSession = require "chat_session"
    local map = pending_map or ChatSession.wa_pending_tasks
    return function(user_id)
        local pending = map[user_id]
        if not pending then return json.array() end
        local tasks = {}
        for _, task in pairs(pending) do
            table.insert(tasks, {
                id = task.id,
                slug = task.slug,
                status = task.status,
                started_at = task.started_at,
                finished_at = task.finished_at,
            })
        end
        return json.array(tasks)
    end
end

function M.make_broadcast_tasks_status(broadcast_ws_agent_event, get_tasks_status)
    return function(user_id)
        broadcast_ws_agent_event(user_id, "data: " .. json.encode({
            type = "tasks_status",
            tasks = get_tasks_status(user_id),
        }) .. "\n\n")
    end
end

-- Legacy user-keyed WA bus (new_ws_channel / broadcast_ws_agent_event(channel,…)) removed:
-- chat clients only subscribe via sites/__workspace_agent__/chat (site bus).

return M
