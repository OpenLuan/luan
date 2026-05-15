-- remote_hands_proxy.lua: slug_proxy HTTP/WS tunnel over hands sessions.
-- Uses shared session maps from remote_hands_session (pending_proxy / pending_chat).

local H = require "api_helpers"
local Bind = require "remote_hands_bind"
local Sess = require "remote_hands_session"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local fan = require "fan"
local wait_poll = require "wait_poll"

local M = {}

local PROTOCOL_V = Sess.PROTOCOL_V
local WS_OPCODE_CLOSE = Sess.WS_OPCODE_CLOSE
local MAX_TOTAL_RESULT_BYTES = Sess.MAX_TOTAL_RESULT_BYTES
local MAX_CONCURRENT_PROXY = Sess.MAX_CONCURRENT_PROXY
local MAX_SESSION_QUEUE_FRAMES = Sess.MAX_SESSION_QUEUE_FRAMES
local DEFAULT_TIMEOUT_SEC = Sess.DEFAULT_TIMEOUT_SEC

local pending_proxy = Sess.pending_proxy
local pending_chat = Sess.pending_chat
local now_sec = Bind.now_sec

---------------------------------------------------------------------------
-- Remote → client slug_proxy (default-allow site sub-APIs)
---------------------------------------------------------------------------

-- Build path relative to /_api/sites/{local_slug} from full /_api/sites/{remote_slug}/... request.
function M.site_api_rel_path(req, remote_slug)
    if not req or not remote_slug then return nil end
    local full = req.path or ""
    local prefix = "/_api/sites/" .. remote_slug
    if full:sub(1, #prefix) ~= prefix then return nil end
    local rest = full:sub(#prefix + 1)
    if rest == "" then rest = "/" end
    if rest:sub(1, 1) ~= "/" then rest = "/" .. rest end
    local q = req.query
    if type(q) == "string" and q ~= "" then
        rest = rest .. "?" .. q
    elseif req.params and next(req.params) then
        local parts = {}
        for k, v in pairs(req.params) do
            if type(k) == "string" and type(v) == "string" then
                table.insert(parts, k .. "=" .. v)
            end
        end
        if #parts > 0 then
            rest = rest .. "?" .. table.concat(parts, "&")
        end
    end
    return rest
end

-- Path-only (no query): true for any site sub-API under /_api/sites/{slug}/...
-- Bare "/" (site resource itself) is NOT a sub-API — stays on host (list/update/delete site row).
function M.is_site_sub_api_path(rel_path)
    if type(rel_path) ~= "string" then return false end
    local path_only = rel_path:match("^([^?]*)") or rel_path
    if path_only == "" or path_only == "/" then return false end
    if path_only:sub(1, 1) ~= "/" then return false end
    if path_only:find("%.%.") then return false end
    return true
end

-- Chat paths get a longer proxy timeout (SSE / agent turns).
function M.is_chat_proxy_path(rel_path)
    if type(rel_path) ~= "string" then return false end
    local path_only = rel_path:match("^([^?]*)") or rel_path
    return path_only == "/chat"
        or path_only == "/chat/stop"
        or path_only == "/chat/tool_result"
end

function M.is_static_proxy_path(rel_path)
    if type(rel_path) ~= "string" or rel_path == "" then return false end
    local path_only = rel_path:match("^([^?]*)") or rel_path
    if path_only:find("%.%.") then return false end
    if path_only:sub(1, 1) ~= "/" then return false end
    return true
end

-- Early gate for handle/api.lua: if path is /_api/sites/{proxy_slug}/<sub…>, proxy it.
-- Returns true if this request was fully handled (including error responses).
function M.maybe_handle_site_api_proxy(req, resp, user)
    if not req or not resp or not user then return false end
    local full = req.path or ""
    local slug, rest = full:match("^/_api/sites/([^/]+)(/.*)$")
    if not slug then
        if full == "/_api/skills" then
            slug = req.params and req.params.slug
            rest = "/skills"
        elseif full == "/_api/widgets" or full == "/_api/widgets/live" then
            slug = req.params and req.params.slug
            rest = full == "/_api/widgets" and "/widgets" or "/widgets/live"
        else
            slug, rest = full:match("^/_api/widgets/([^/]+)(/.*)$")
            if rest then rest = "/widgets" .. rest end
        end
    end
    if not slug or not rest or rest == "/" then return false end
    if not Bind.is_proxy_kind(select(1, Bind.get_site_kind(user.id, slug))) then return false end
    local forwarded = req
    if full:sub(1, 12) ~= "/_api/sites/" then
        forwarded = setmetatable({path = "/_api/sites/" .. slug .. rest}, {__index = req})
    end
    -- Widget identity belongs to the browser's proxy namespace, not client slug.
    if rest == "/widgets" or rest:sub(1, 9) == "/widgets/" then
        local rel = M.site_api_rel_path(forwarded, slug)
        local headers = { ["content-type"] = H.get_content_type(req) }
        local result, code, message = M.proxy_api_request(user.id, slug, req.method, rel, headers, req.body)
        if not result then M.reply_proxy_error(resp, code, message); return true end
        local ok, value = pcall(json.decode, result.body or "")
        if ok and type(value) == "table" then
            local binding = Bind.get_active_binding_for_remote(user.id, slug)
            local local_slug = binding and binding.local_slug
            if local_slug then
                if value.slug == local_slug then value.slug = slug end
                if value.source_slug == local_slug then value.source_slug = slug end
                if type(value.ui) == "table" and value.ui.source_slug == local_slug then value.ui.source_slug = slug end
                for _, item in ipairs(value.widgets or {}) do
                    if item.source_slug == local_slug then item.source_slug = slug end
                end
                result.body = json.encode(value)
            end
        end
        M.reply_proxy_result(resp, result)
    else
        M.handle_proxy_api(forwarded, resp, user, slug)
    end
    return true
end

-- Stream proxy frames over hands. on_frame(msg) for each slug_proxy_result.
-- scope: "api" (default) or "static".
-- Returns true on success, or nil, err_code, err_msg.
function M.proxy_api_stream(user_id, remote_slug, method, rel_path, headers, body, timeout_sec, on_frame, scope)
    local session, binding = Sess.get_ready_session_for_remote(user_id, remote_slug)
    if not binding then
        return nil, "UNBOUND", "binding not found"
    end
    if not session then
        return nil, "OFFLINE", "hands offline"
    end
    scope = (type(scope) == "string" and scope ~= "") and scope or "api"
    if scope == "static" then
        if not M.is_static_proxy_path(rel_path) then
            return nil, "PROXY_PATH", "invalid static path"
        end
    elseif not M.is_site_sub_api_path(rel_path) then
        return nil, "PROXY_PATH", "path must be a site sub-API (not bare site)"
    end

    timeout_sec = tonumber(timeout_sec) or DEFAULT_TIMEOUT_SEC
    if timeout_sec < 1 then timeout_sec = 1 end
    if timeout_sec > 300 then timeout_sec = 300 end

    if session.in_flight and session.in_flight >= MAX_CONCURRENT_PROXY then
        return nil, "BUSY", "max concurrent proxy"
    end
    if (session.queue_depth or 0) >= MAX_SESSION_QUEUE_FRAMES then
        return nil, "BUSY", "session result queue full"
    end

    local id = Sess.mint_proxy_id()
    local msg = {
        v = PROTOCOL_V,
        type = "slug_proxy",
        id = id,
        method = method or "GET",
        scope = scope,
        path = rel_path,
        headers = headers,
        body = body,
        timeout_sec = timeout_sec,
    }

    local waiter = { session = session, done = false, queue = {} }
    pending_proxy[id] = waiter
    session.in_flight = (session.in_flight or 0) + 1

    if not Sess.ws_send(session, msg) then
        pending_proxy[id] = nil
        session.in_flight = math.max(0, (session.in_flight or 1) - 1)
        -- Send failed after we selected a ready session: mark it offline now.
        Sess.detach_session(session, true)
        return nil, "OFFLINE", "send failed"
    end

    pcall(function()
        ctxpool:safe(function(ctx)
            local b = ctx.remote_binding("one", "where id=?", binding.id)
            if b then
                b.proxy_request_count = (tonumber(b.proxy_request_count) or 0) + 1
                b.last_seen_at = now_sec()
                b:update()
            end
        end)
    end)

    local function finish_waiter(err_code, err_msg)
        pending_proxy[id] = nil
        session.in_flight = math.max(0, (session.in_flight or 1) - 1)
        if err_code then return nil, err_code, err_msg end
        return true
    end

    local deadline = now_sec() + timeout_sec
    local saw_frame = false
    local total_body = 0
    while true do
        while waiter.queue and #waiter.queue > 0 do
            local frame = table.remove(waiter.queue, 1)
            session.queue_depth = math.max(0, (session.queue_depth or 1) - 1)
            saw_frame = true
            if type(frame.body) == "string" then
                total_body = total_body + #frame.body
                if total_body > MAX_TOTAL_RESULT_BYTES then
                    return finish_waiter("RESULT_TOO_LARGE", "stream exceeds max_total_result_bytes")
                end
            end
            if on_frame then
                local ok_cb, err_cb = pcall(on_frame, frame)
                if not ok_cb then
                    return finish_waiter("INTERNAL", "on_frame failed: " .. tostring(err_cb))
                end
            end
            if frame.done == true then
                return finish_waiter()
            end
        end
        if waiter.done and (not waiter.queue or #waiter.queue == 0) then
            if not saw_frame then
                return finish_waiter("INTERNAL", "empty proxy result")
            end
            return finish_waiter()
        end
        if now_sec() >= deadline then
            return finish_waiter("TIMEOUT", "proxy timeout")
        end
        if not Sess.session_open(session) then
            return finish_waiter("OFFLINE", "hands disconnected")
        end
        wait_poll.pause(deadline, now_sec)
    end
end

-- Collect single-frame proxy result (files / non-SSE).
function M.proxy_api_request(user_id, remote_slug, method, rel_path, headers, body, timeout_sec)
    local last
    local ok, err_code, err_msg = M.proxy_api_stream(
        user_id, remote_slug, method, rel_path, headers, body, timeout_sec,
        function(frame) last = frame end
    )
    if not ok then return nil, err_code, err_msg end
    if type(last) ~= "table" then return nil, "INTERNAL", "empty proxy result" end
    return last
end

function M.reply_proxy_error(resp, err_code, err_msg)
    local status = 503
    if err_code == "PROXY_PATH" or err_code == "PROXY_FORBIDDEN" then
        status = 400
    elseif err_code == "BUSY" then
        status = 429
    elseif err_code == "TIMEOUT" then
        status = 504
    elseif err_code == "UNBOUND" then
        status = 404
    end
    return H.error_resp(resp, status, tostring(err_code or "OFFLINE") .. ": " .. tostring(err_msg or "offline"))
end

-- Reply HTTP from a slug_proxy_result (or protocol error) — single frame.
function M.reply_proxy_result(resp, result, err_code, err_msg)
    if not result then
        return M.reply_proxy_error(resp, err_code, err_msg)
    end

    if result.ok == false and result.error then
        local code = result.error.code or "INTERNAL"
        local status = tonumber(result.status) or 502
        if code == "PROXY_PATH" or code == "PROXY_FORBIDDEN" then status = 400 end
        if code == "OFFLINE" then status = 503 end
        return H.error_resp(resp, status, tostring(code) .. ": " .. tostring(result.error.message or ""))
    end

    local status = tonumber(result.status) or 200
    local body = result.body
    if body == nil then body = "" end
    if type(body) ~= "string" then
        local ok, enc = pcall(json.encode, body)
        body = ok and enc or tostring(body)
    end

    local headers = result.headers
    local ct = nil
    if type(headers) == "table" then
        ct = headers["content-type"] or headers["Content-Type"]
        for k, v in pairs(headers) do
            if type(k) == "string" and type(v) == "string" then
                local lk = k:lower()
                if lk ~= "content-length" and lk ~= "transfer-encoding" then
                    pcall(resp.addheader, resp, k, v)
                end
            end
        end
    end
    if not ct then
        if body:sub(1, 1) == "{" or body:sub(1, 1) == "[" then
            ct = "application/json; charset=utf-8"
        else
            ct = "text/plain; charset=utf-8"
        end
        pcall(resp.addheader, resp, "Content-Type", ct)
    end

    local reason = "OK"
    if status == 201 then reason = "Created"
    elseif status == 204 then reason = "No Content"
    elseif status >= 400 then reason = "Error"
    end
    return resp:reply(status, reason, body)
end

local function apply_result_headers(resp, headers)
    local ct = nil
    if type(headers) == "table" then
        ct = headers["content-type"] or headers["Content-Type"]
        for k, v in pairs(headers) do
            if type(k) == "string" and type(v) == "string" then
                local lk = k:lower()
                if lk ~= "content-length" and lk ~= "transfer-encoding" then
                    pcall(resp.addheader, resp, k, v)
                end
            end
        end
    end
    return ct
end

-- Stream multi-chunk results to HTTP client (chat SSE).
function M.reply_proxy_stream(resp, user_id, remote_slug, method, rel_path, headers, body, timeout_sec, scope)
    local started = false
    local stream_ct = false
    local ok, err_code, err_msg = M.proxy_api_stream(
        user_id, remote_slug, method, rel_path, headers, body, timeout_sec,
        function(frame)
            if frame.ok == false and frame.error and not started then
                local code = frame.error.code or "INTERNAL"
                local status = tonumber(frame.status) or 502
                if code == "PROXY_PATH" or code == "PROXY_FORBIDDEN" then status = 400 end
                if code == "OFFLINE" then status = 503 end
                H.error_resp(resp, status, tostring(code) .. ": " .. tostring(frame.error.message or ""))
                started = true
                return
            end

            local status = tonumber(frame.status) or 200
            local chunk_body = frame.body
            if chunk_body == nil then chunk_body = "" end
            if type(chunk_body) ~= "string" then chunk_body = tostring(chunk_body) end

            if not started then
                local ct = apply_result_headers(resp, frame.headers)
                if not ct then
                    if chunk_body:find("text/event-stream", 1, true)
                        or chunk_body:sub(1, 6) == "data: " then
                        ct = "text/event-stream"
                    elseif chunk_body:sub(1, 1) == "{" or chunk_body:sub(1, 1) == "[" then
                        ct = "application/json; charset=utf-8"
                    else
                        ct = "text/plain; charset=utf-8"
                    end
                    pcall(resp.addheader, resp, "Content-Type", ct)
                end
                stream_ct = (ct and ct:find("text/event-stream", 1, true)) and true or false
                if stream_ct then
                    pcall(resp.addheader, resp, "Cache-Control", "no-cache")
                    pcall(resp.addheader, resp, "Connection", "keep-alive")
                end
                if frame.chunk == true or stream_ct then
                    pcall(resp.reply_start, resp, status, status >= 400 and "Error" or "OK")
                    if chunk_body ~= "" then
                        pcall(resp.reply_chunk, resp, chunk_body)
                    end
                else
                    -- Single-frame non-stream
                    local reason = "OK"
                    if status == 201 then reason = "Created"
                    elseif status >= 400 then reason = "Error"
                    end
                    pcall(resp.reply, resp, status, reason, chunk_body)
                end
                started = true
            else
                if chunk_body ~= "" then
                    pcall(resp.reply_chunk, resp, chunk_body)
                end
            end

            if frame.done == true and (frame.chunk == true or stream_ct) then
                pcall(resp.reply_end, resp)
            end
        end,
        scope
    )
    if not ok then
        if not started then
            return M.reply_proxy_error(resp, err_code, err_msg)
        end
        pcall(resp.reply_end, resp)
        return
    end
    if not started then
        return M.reply_proxy_error(resp, "INTERNAL", "empty proxy result")
    end
end

-- Unified entry for proxy site sub-API handlers (default-allow).
function M.handle_proxy_files(req, resp, user, remote_slug)
    return M.handle_proxy_api(req, resp, user, remote_slug)
end

function M.handle_proxy_api(req, resp, user, remote_slug)
    if not user or not remote_slug then
        return H.error_resp(resp, 401, "login required")
    end
    local rel = M.site_api_rel_path(req, remote_slug)
    if not rel or not M.is_site_sub_api_path(rel) then
        return H.error_resp(resp, 400, "PROXY_PATH: not a site sub-API path")
    end

    local headers = json.object()
    local ct = H.get_content_type(req)
    if ct and ct ~= "" then
        headers["content-type"] = ct
    end
    local accept = req.headers and (req.headers["Accept"] or req.headers["accept"])
    if type(accept) == "string" and accept ~= "" then
        headers["accept"] = accept
    end

    local body = req.body
    if body ~= nil and type(body) ~= "string" then
        body = tostring(body)
    end

    local timeout = DEFAULT_TIMEOUT_SEC
    -- Long-lived chat SSE / agent turns need a higher budget.
    if M.is_chat_proxy_path(rel) then
        timeout = 300
    end

    -- Stream reply: multi-chunk for SSE; single-frame for ordinary JSON.
    return M.reply_proxy_stream(
        resp, user.id, remote_slug, req.method or "GET", rel, headers, body, timeout, "api"
    )
end

-- Browser WebSocket for proxy chat: tunnel local /chat WS over hands.
-- Frame format on the browser socket matches local chat: text "data: {...}\n\n".
-- No HTTP SSE degrade: client is expected to reconnect WS while hands is offline.
function M.handle_proxy_chat_ws(req, resp, user, remote_slug)
    if not user or not remote_slug then return false end
    if not Bind.is_proxy_kind(select(1, Bind.get_site_kind(user.id, remote_slug))) then
        return false
    end
    local session, binding = Sess.get_ready_session_for_remote(user.id, remote_slug)
    if not binding then
        -- No accept; browser wsOnly reconnects until binding/hands is ready.
        return true
    end
    if not session then
        return true
    end

    -- Accept browser first so early history events are not dropped (worker may
    -- reply ready+events before a later accept would complete).
    local ok_acc = pcall(req.websocket_accept, req)
    if not ok_acc then
        return true
    end

    local id = Sess.mint_chat_id()
    local tunnel = {
        id = id,
        session = session,
        req = req,
        ready = false,
        closed = false,
        parts = nil,
    }
    pending_chat[id] = tunnel

    -- Optional fork tab: browser WS may carry ?thread_id= (default main on local).
    local open_tid = nil
    if req.params and type(req.params.thread_id) == "string" and req.params.thread_id ~= "" then
        open_tid = req.params.thread_id
    end
    local open_msg = {
        v = PROTOCOL_V,
        type = "slug_chat_open",
        id = id,
        path = "/chat",
    }
    if open_tid then open_msg.thread_id = open_tid end
    if not Sess.ws_send(session, open_msg) then
        pending_chat[id] = nil
        pcall(function()
            if req:websocket_state() == "open" then
                req:websocket_close(1011, "hands_send_failed")
            end
        end)
        return true
    end

    -- Wait until worker acks ready (or fails / hands drop). Avoid forwarding
    -- browser→local traffic before the local chat socket exists.
    local deadline = now_sec() + 30
    while not tunnel.closed and not tunnel.ready do
        if now_sec() >= deadline then
            pcall(function()
                if req:websocket_state() == "open" then
                    req:websocket_send(
                        'data: {"type":"error","content":"CHAT_TUNNEL: open timeout"}\n\n',
                        0x1
                    )
                end
            end)
            Sess.close_chat_tunnel(tunnel, "open_timeout", true)
            return true
        end
        if not Sess.session_open(session) then
            Sess.close_chat_tunnel(tunnel, "hands_offline", false)
            return true
        end
        if req:websocket_state() ~= "open" then
            Sess.close_chat_tunnel(tunnel, "browser_closed", true)
            return true
        end
        wait_poll.pause(deadline, now_sec)
    end
    if tunnel.closed then
        return true
    end

    while req:websocket_state() == "open" and not tunnel.closed do
        local data, opcode = req:websocket_receive()
        if not data then break end
        if opcode == WS_OPCODE_CLOSE or opcode == "close" then break end
        if opcode == 0x1 or opcode == "text" or opcode == nil then
            if type(data) == "string" and data ~= "" and not tunnel.closed then
                if not Sess.ws_send(session, {
                    v = PROTOCOL_V,
                    type = "slug_chat_up",
                    id = id,
                    data = data,
                }) then
                    break
                end
            end
        end
    end

    Sess.close_chat_tunnel(tunnel, "browser_closed", true)
    return true
end

-- Public site path /{proxy_slug}/... → scope=static slug_proxy (no remote DOCROOT).
function M.handle_proxy_static(req, resp, user, remote_slug, filepath)
    if not user or not remote_slug then
        return H.error_resp(resp, 401, "login required")
    end
    if req.is_websocket_upgrade and req:is_websocket_upgrade() then
        return H.error_resp(resp, 501, "Generic site WebSocket proxy is not supported")
    end
    local path = filepath
    if type(path) ~= "string" then path = "" end
    if path:find("%.%./") or path:find("/%.%.") or path == ".." then
        return H.error_resp(resp, 400, "PROXY_PATH: invalid static path")
    end
    if path == "" then
        path = "/"
    elseif path:sub(1, 1) ~= "/" then
        path = "/" .. path
    end
    local q = req.query
    if type(q) == "string" and q ~= "" then
        path = path .. "?" .. q
    elseif req.params and next(req.params) then
        local parts = {}
        for k, v in pairs(req.params) do
            if type(k) == "string" and type(v) == "string" then
                table.insert(parts, k .. "=" .. v)
            end
        end
        if #parts > 0 then
            path = path .. "?" .. table.concat(parts, "&")
        end
    end

    local headers = json.object()
    for name, value in pairs(req.headers or {}) do
        if type(name) == "string" and type(value) == "string" then
            local key = name:lower()
            if key == "content-type" or key == "accept" or key == "range"
                or key == "if-none-match" or key == "if-modified-since" or key == "if-range" then
                headers[key] = value
            end
        end
    end
    local body = req.body

    return M.reply_proxy_stream(
        resp, user.id, remote_slug, req.method or "GET", path, headers, body, DEFAULT_TIMEOUT_SEC, "static"
    )
end

return M
