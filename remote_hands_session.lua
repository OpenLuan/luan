-- remote_hands_session.lua: WSS hands sessions, encode/decode, hello, control frames.
-- Owns in-process session maps shared with remote_hands_proxy (pending_proxy / pending_chat).

local Bind = require "remote_hands_bind"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local fan = require "fan"
local objectbuf = require "fan.objectbuf"

local M = {}

local PROTOCOL_V = 1
local WS_OPCODE_BINARY = 0x2
local WS_OPCODE_CLOSE = 0x8

-- Limits advertised in hello_ack and used by proxy (shared protocol constants).
local MAX_RESULT_BYTES = 1048576
local PROXY_CHUNK_BYTES = 262144
local MAX_TOTAL_RESULT_BYTES = 32 * 1048576
local MAX_CONCURRENT_PROXY = 8
local MAX_SESSION_QUEUE_FRAMES = 64
local CHAT_EVENT_CHUNK_BYTES = 240 * 1024
local DEFAULT_TIMEOUT_SEC = 120
local APP_PING_INTERVAL_SEC = 30

M.PROTOCOL_V = PROTOCOL_V
M.WS_OPCODE_BINARY = WS_OPCODE_BINARY
M.WS_OPCODE_CLOSE = WS_OPCODE_CLOSE
M.MAX_RESULT_BYTES = MAX_RESULT_BYTES
M.PROXY_CHUNK_BYTES = PROXY_CHUNK_BYTES
M.MAX_TOTAL_RESULT_BYTES = MAX_TOTAL_RESULT_BYTES
M.MAX_CONCURRENT_PROXY = MAX_CONCURRENT_PROXY
M.MAX_SESSION_QUEUE_FRAMES = MAX_SESSION_QUEUE_FRAMES
M.CHAT_EVENT_CHUNK_BYTES = CHAT_EVENT_CHUNK_BYTES
M.DEFAULT_TIMEOUT_SEC = DEFAULT_TIMEOUT_SEC

local now_sec = Bind.now_sec
local random_hex = Bind.random_hex
local hash_secret = Bind.hash_secret

---------------------------------------------------------------------------
-- WSS hands sessions (in-process; one live connection per binding)
-- Handshake (dev, no compatibility):
--   1) server first frame: raw objectbuf.encode(samples)  -- NO envelope, NO symbol
--   2) both sides: sym = objectbuf.symbol(samples)
--   3) all later frames: encode/decode(msg, sym) with normal envelope
--   4) client first enveloped frame: hello (auth) → server hello_ack → online
---------------------------------------------------------------------------

-- binding_id -> session
local sessions_by_binding = {}
-- correlation id -> waiter { co, result?, done }
local pending_proxy = {}
-- correlation id -> chat tunnel { session, req, parts, closed, ... }
local pending_chat = {}

-- Shared maps for remote_hands_proxy (same process tables).
M.sessions_by_binding = sessions_by_binding
M.pending_proxy = pending_proxy
M.pending_chat = pending_chat

local CONTROL_TYPES = {
    hello = true,
    hello_ack = true,
    ping = true,
    pong = true,
    error = true,
    unbind = true,
}

function M.mint_proxy_id()
    return "px_" .. tostring(now_sec()) .. "_" .. random_hex(4)
end

function M.mint_chat_id()
    return "ch_" .. tostring(now_sec()) .. "_" .. random_hex(4)
end

local function is_valid_frame(msg)
    return type(msg) == "table"
        and type(msg.v) == "number"
        and type(msg.type) == "string"
        and msg.type ~= ""
end

-- Sample corpus for objectbuf.symbol(): include keys + fixed values used on the wire.
-- Keep this in sync with frames emitted by remote_hands_session / remote_hands_client.
function M.protocol_symbol_samples()
    local sample_headers = {
        ["content-type"] = "application/json",
        ["accept"] = "application/json",
        ["range"] = "bytes=0-1",
        ["content-disposition"] = "attachment",
    }
    return {
        -- hello (client → server)
        {
            v = 1, type = "hello", id = "h_1", device_token = "tok",
            local_slug = "local", remote_slug = "remote",
            protocol_min = 1, protocol_max = 1,
            client = { product = "luan-hands", version = "1" },
        },
        -- product atom used in older/admin bind client label
        { product = "luan" },
        -- hello_ack (server → client)
        {
            v = 1, type = "hello_ack", id = "h_1", ok = true,
            remote_slug = "remote", local_slug = "local", server_time = 1,
            limits = {
                max_result_bytes = MAX_RESULT_BYTES,
                proxy_chunk_bytes = PROXY_CHUNK_BYTES,
                max_total_result_bytes = MAX_TOTAL_RESULT_BYTES,
                max_concurrent_proxy = MAX_CONCURRENT_PROXY,
                max_session_queue_frames = MAX_SESSION_QUEUE_FRAMES,
                chat_event_chunk_bytes = CHAT_EVENT_CHUNK_BYTES,
                default_timeout_sec = DEFAULT_TIMEOUT_SEC,
            },
        },
        { v = 1, type = "hello_ack", id = "h_0", ok = false },
        -- keepalive
        { v = 1, type = "ping", id = "p_1", ts = 1 },
        { v = 1, type = "pong", id = "p_1", ts = 1 },
        -- slug_proxy request (server → client)
        {
            v = 1, type = "slug_proxy", id = "px_1", method = "GET", scope = "api",
            path = "/files", headers = sample_headers,
            body = "", timeout_sec = 120,
        },
        -- slug_proxy_result success / stream / error shapes (client → server)
        {
            v = 1, type = "slug_proxy_result", id = "px_1", ok = true, status = 200,
            headers = {
                ["content-type"] = "application/json; charset=utf-8",
                ["content-disposition"] = "attachment",
            },
            body = "[]", chunk = false, done = true, error = nil,
        },
        {
            v = 1, type = "slug_proxy_result", id = "px_2", ok = true, status = 200,
            headers = { ["content-type"] = "text/event-stream" },
            body = "data: {}\n\n", chunk = true, done = false,
        },
        {
            v = 1, type = "slug_proxy_result", id = "px_3", ok = false, status = 429,
            chunk = true, done = true,
            error = { code = "BUSY", message = "session result queue full" },
        },
        {
            v = 1, type = "slug_proxy_result", id = "px_4", ok = false, status = 503,
            chunk = true, done = true,
            error = { code = "OFFLINE", message = "hands disconnected" },
        },
        -- token rotate
        {
            v = 1, type = "token_rotate", id = "tr_1",
            device_token = "newtok", binding_id = 1,
        },
        { v = 1, type = "token_rotate_ack", id = "tr_1", ok = true },
        { v = 1, type = "token_rotate_ack", id = "tr_0", ok = false },
        -- chat event tunnel (browser WS ↔ local chat WS via hands)
        { v = 1, type = "slug_chat_open", id = "ch_1", path = "/chat" },
        { v = 1, type = "slug_chat_ready", id = "ch_1", ok = true },
        {
            v = 1, type = "slug_chat_ready", id = "ch_0", ok = false,
            error = { code = "OFFLINE", message = "x" },
        },
        {
            v = 1, type = "slug_chat_event", id = "ch_1",
            data = "data: {}\n\n", chunk = false, done = true,
        },
        {
            v = 1, type = "slug_chat_event", id = "ch_1",
            data = "data: ", chunk = true, done = false,
        },
        {
            v = 1, type = "slug_chat_event", id = "ch_1",
            data = "{}\n\n", chunk = true, done = true,
        },
        { v = 1, type = "slug_chat_up", id = "ch_1", data = "{}" },
        { v = 1, type = "slug_chat_close", id = "ch_1", reason = "browser_closed" },
        { reason = "local_closed" },
        { reason = "hands_offline" },
        -- error envelope
        {
            v = 1, type = "error", id = "e_1",
            error = { code = "AUTH", message = "x" },
        },
        -- unbind
        { v = 1, type = "unbind", id = "u_1", reason = "user_request" },
        { reason = "unbound" },
        -- methods / scopes used on the wire
        { method = "GET" }, { method = "POST" }, { method = "PUT" },
        { method = "DELETE" }, { method = "HEAD" }, { method = "PATCH" },
        { scope = "api" }, { scope = "static" },
        -- header keys/values actually forwarded by proxy paths
        {
            headers = {
                ["content-type"] = "application/json",
                ["accept"] = "*/*",
                ["range"] = "bytes=0-1",
                ["content-disposition"] = "attachment",
            },
        },
        { ["content-type"] = "text/event-stream" },
        { ["content-type"] = "application/json; charset=utf-8" },
        { ["accept"] = "application/json" },
        { ["accept"] = "text/event-stream" },
        -- common HTTP status codes returned via slug_proxy_result
        { status = 200 }, { status = 201 }, { status = 204 },
        { status = 400 }, { status = 401 }, { status = 413 },
        { status = 429 }, { status = 500 }, { status = 502 },
        { status = 503 }, { status = 504 },
        -- fixed error codes as sample atoms
        { code = "AUTH" }, { code = "PROTOCOL" }, { code = "DECODE" },
        { code = "UNKNOWN_TYPE" }, { code = "SUPERSEDED" }, { code = "BUSY" },
        { code = "TIMEOUT" }, { code = "OFFLINE" }, { code = "RESULT_TOO_LARGE" },
        { code = "PROXY_PATH" }, { code = "PROXY_FORBIDDEN" }, { code = "UNBOUND" },
        { code = "INTERNAL" }, { code = "SYMBOL_REQUIRED" }, { code = "CHAT_TUNNEL" },
        -- bool atoms for nested/mixed reuse
        { ok = true }, { ok = false },
        { chunk = true }, { chunk = false },
        { done = true }, { done = false },
    }
end

function M.build_symbol_from_samples(samples)
    if type(samples) ~= "table" then return nil, "samples required" end
    local symbol_fn = objectbuf.symbol
    if type(symbol_fn) ~= "function" then
        return nil, "symbol unavailable"
    end
    local ok, sym = pcall(symbol_fn, samples)
    if not ok or not sym then
        return nil, "symbol() failed: " .. tostring(sym)
    end
    return sym
end

function M.symbol_hash_for_samples(samples)
    local ok, bin = pcall(objectbuf.encode, samples)
    if not ok or type(bin) ~= "string" then
        return nil, "encode samples failed"
    end
    return "sha256:" .. hash_secret(bin)
end

local function encode_msg(msg, sym)
    if sym then
        return objectbuf.encode(msg, sym)
    end
    return objectbuf.encode(msg)
end

local function decode_msg(bin, sym)
    local ok, msg
    if sym then
        ok, msg = pcall(objectbuf.decode, bin, sym)
    else
        ok, msg = pcall(objectbuf.decode, bin)
    end
    if not ok then return nil, tostring(msg) end
    return msg
end

function M.session_open(session)
    if not session or session.dead then return false end
    local req = session.req
    if not req then return false end
    local st = req:websocket_state()
    return st == "open"
end

-- After the raw samples frame, every enveloped message uses session.sym.
function M.ws_send(session, msg)
    if not session or session.dead or not session.req then return false end
    local ok_enc, enc_or_err = pcall(encode_msg, msg, session.sym)
    if not ok_enc then
        return false, tostring(enc_or_err)
    end
    local ok_send, send_result, send_err = pcall(session.req.websocket_send, session.req, enc_or_err, WS_OPCODE_BINARY)
    if not ok_send then
        print("[remote_hands_session] ws_send exception: " .. tostring(send_result))
        return false, tostring(send_result)
    end
    if send_result == nil and send_err ~= nil then
        print("[remote_hands_session] ws_send failed: " .. tostring(send_err))
        return false, tostring(send_err)
    end
    session.last_activity = now_sec()
    return true
end

local function send_error(session, id, code, message, close_after)
    local msg = {
        v = PROTOCOL_V,
        type = "error",
        id = id,
        error = { code = code or "INTERNAL", message = message or "error" },
    }
    pcall(M.ws_send, session, msg)
    if close_after then
        session.dead = true
        pcall(function()
            session.req:websocket_close(1000, tostring(code or "error"))
        end)
    end
end

local function set_binding_online(binding_id, online)
    if not binding_id then return end
    local t = now_sec()
    pcall(function()
        ctxpool:safe(function(ctx)
            local b = ctx.remote_binding("one", "where id=?", binding_id)
            if b then
                b.online = online and 1 or 0
                b.last_seen_at = t
                b:update()
            end
        end)
    end)
end

local function touch_binding_seen(binding_id)
    if not binding_id then return end
    local t = now_sec()
    pcall(function()
        ctxpool:safe(function(ctx)
            local b = ctx.remote_binding("one", "where id=?", binding_id)
            if b then
                b.last_seen_at = t
                b:update()
            end
        end)
    end)
end

function M.close_chat_tunnel(tunnel, reason, notify_worker)
    if not tunnel or tunnel.closed then return end
    tunnel.closed = true
    pending_chat[tunnel.id] = nil
    if notify_worker and tunnel.session and M.session_open(tunnel.session) then
        pcall(M.ws_send, tunnel.session, {
            v = PROTOCOL_V,
            type = "slug_chat_close",
            id = tunnel.id,
            reason = reason or "browser_closed",
        })
    end
    if tunnel.req then
        pcall(function()
            if tunnel.req:websocket_state() == "open" then
                tunnel.req:websocket_close(1000, tostring(reason or "closed"))
            end
        end)
    end
end

function M.detach_session(session, mark_offline)
    if not session or session._detached then return end
    session._detached = true
    session.dead = true
    local bid = session.binding_id
    if bid and sessions_by_binding[bid] == session then
        sessions_by_binding[bid] = nil
        if mark_offline then
            set_binding_online(bid, false)
        end
    end
    -- Drop browser chat tunnels bound to this hands session.
    for id, tunnel in pairs(pending_chat) do
        if tunnel.session == session then
            M.close_chat_tunnel(tunnel, "hands_offline", false)
        end
    end
end

local function device_token_from_headers(req)
    local headers = req.headers or {}
    local auth = headers["Authorization"] or headers["authorization"]
    if type(auth) ~= "string" then return nil end
    local tok = auth:match("^[Dd]evice%s+(%S+)$")
    if tok and tok ~= "" then return tok end
    return nil
end

function M.close_session_for_binding(binding_id, code, message)
    local sess = sessions_by_binding[binding_id]
    if not sess then return end
    -- Prefer protocol unbind so client worker can stop cleanly; then close socket.
    if sess.ready and M.session_open(sess) and sess.sym then
        pcall(M.ws_send, sess, {
            v = PROTOCOL_V,
            type = "unbind",
            id = "u_" .. tostring(now_sec()),
            reason = message or "unbound",
        })
    end
    sess.dead = true
    pcall(function()
        if sess.req then
            sess.req:websocket_close(1000, tostring(code or "UNBOUND"))
        end
    end)
    M.detach_session(sess, true)
end

function M.get_session_for_binding(binding_id)
    local s = sessions_by_binding[binding_id]
    if s and M.session_open(s) and s.ready then return s end
    return nil
end

function M.get_ready_session_for_remote(user_id, remote_slug)
    local b = Bind.get_active_binding_for_remote(user_id, remote_slug)
    if not b then return nil, nil end
    local s = M.get_session_for_binding(b.id)
    return s, b
end

-- Live online (session ready), not only last DB flag.
function M.is_online_for_remote(user_id, remote_slug)
    local s = M.get_ready_session_for_remote(user_id, remote_slug)
    return s ~= nil
end

function M.send_to_session(session, msg)
    return M.ws_send(session, msg)
end

local function start_ping_loop(session)
    local sess = session
    coroutine.wrap(function()
        while M.session_open(sess) and sess.ready and not sess.dead do
            fan.sleep(APP_PING_INTERVAL_SEC)
            if not M.session_open(sess) or sess.dead then break end
            local ping = {
                v = PROTOCOL_V,
                type = "ping",
                id = "rp_" .. tostring(now_sec()),
                ts = now_sec(),
            }
            if not M.ws_send(sess, ping) then
                -- Avoid ghost-online: write failure means this session is stale.
                M.detach_session(sess, true)
                break
            end
        end
    end)()
end

local function handle_hello(session, msg)
    if session.ready then
        send_error(session, msg.id, "PROTOCOL", "hello already accepted", false)
        return
    end

    local token = msg.device_token
    if type(token) ~= "string" or token == "" then
        token = session.header_token
    end
    if type(token) ~= "string" or token == "" then
        send_error(session, msg.id, "AUTH", "device_token required", true)
        return
    end

    local pmin = tonumber(msg.protocol_min) or PROTOCOL_V
    local pmax = tonumber(msg.protocol_max) or PROTOCOL_V
    if pmax < PROTOCOL_V or pmin > PROTOCOL_V then
        send_error(session, msg.id, "PROTOCOL", "protocol version mismatch", true)
        return
    end

    local binding = Bind.find_binding_by_token(token)
    if not binding or binding.status ~= "active" then
        send_error(session, msg.id, "AUTH", "invalid device token", true)
        return
    end

    local local_slug = msg.local_slug
    local remote_slug = msg.remote_slug
    if type(local_slug) ~= "string" or local_slug == ""
        or type(remote_slug) ~= "string" or remote_slug == "" then
        send_error(session, msg.id, "PROTOCOL", "local_slug and remote_slug required", true)
        return
    end
    if local_slug ~= binding.local_slug or remote_slug ~= binding.remote_slug then
        send_error(session, msg.id, "PROTOCOL", "slug mismatch with binding", true)
        return
    end

    -- Single connection per binding: kick previous.
    local old = sessions_by_binding[binding.id]
    if old and old ~= session then
        send_error(old, nil, "SUPERSEDED", "replaced by new connection", true)
        M.detach_session(old, false)
    end

    session.binding = binding
    session.binding_id = binding.id
    session.local_slug = binding.local_slug
    session.remote_slug = binding.remote_slug
    session.user_id = binding.user_id
    session.hello_id = msg.id
    sessions_by_binding[binding.id] = session
    touch_binding_seen(binding.id)

    local ack = {
        v = PROTOCOL_V,
        type = "hello_ack",
        id = msg.id,
        ok = true,
        remote_slug = binding.remote_slug,
        local_slug = binding.local_slug,
        server_time = now_sec(),
        limits = {
            max_result_bytes = MAX_RESULT_BYTES,
            proxy_chunk_bytes = PROXY_CHUNK_BYTES,
            max_total_result_bytes = MAX_TOTAL_RESULT_BYTES,
            max_concurrent_proxy = MAX_CONCURRENT_PROXY,
            max_session_queue_frames = MAX_SESSION_QUEUE_FRAMES,
            chat_event_chunk_bytes = CHAT_EVENT_CHUNK_BYTES,
            default_timeout_sec = DEFAULT_TIMEOUT_SEC,
        },
    }
    if not M.ws_send(session, ack) then
        M.detach_session(session, true)
        return
    end

    session.phase = "ready"
    session.ready = true
    set_binding_online(binding.id, true)
    start_ping_loop(session)
end

local function handle_control_or_business(session, msg)
    local t = msg.type
    if t == "ping" then
        M.ws_send(session, {
            v = PROTOCOL_V,
            type = "pong",
            id = msg.id,
            ts = now_sec(),
        })
        if session.binding_id then touch_binding_seen(session.binding_id) end
        return
    end
    if t == "pong" then
        if session.binding_id then touch_binding_seen(session.binding_id) end
        return
    end
    if t == "unbind" then
        if session.binding_id then
            local bid = session.binding_id
            pcall(function()
                ctxpool:safe(function(ctx)
                    local b = ctx.remote_binding("one", "where id=?", bid)
                    if b then
                        local tnow = now_sec()
                        b.status = "deactivated"
                        b.online = 0
                        b.unbound_at = tnow
                        b.token_hash = hash_secret("revoked:" .. tostring(b.id) .. ":" .. tostring(tnow) .. ":" .. random_hex(8))
                        b:update()
                    end
                end)
            end)
        end
        send_error(session, msg.id, "UNBOUND", "unbound", true)
        M.detach_session(session, true)
        return
    end
    if t == "error" then
        return
    end
    if t == "slug_proxy" then
        -- Remote initiates slug_proxy; client should not send this type.
        send_error(session, msg.id, "PROTOCOL", "unexpected slug_proxy from client", false)
        return
    end
    if t == "slug_chat_open" or t == "slug_chat_up" then
        -- Server initiates open; up is browser→local only (server → client).
        send_error(session, msg.id, "PROTOCOL", "unexpected " .. tostring(t) .. " from client", false)
        return
    end
    if t == "slug_proxy_result" then
        if not session.ready then
            send_error(session, msg.id, "PROTOCOL", "hello required before business frames", true)
            M.detach_session(session, true)
            return
        end
        local id = msg.id
        if type(id) ~= "string" or id == "" then return end
        local waiter = pending_proxy[id]
        if not waiter then return end
        -- Multi-chunk SSE / large body: queue frames; done=true ends the stream.
        if not waiter.queue then waiter.queue = {} end
        session.queue_depth = session.queue_depth or 0
        if session.queue_depth >= MAX_SESSION_QUEUE_FRAMES then
            -- Backpressure: stop accepting more chunks; fail this waiter.
            if not waiter.done then
                table.insert(waiter.queue, {
                    v = PROTOCOL_V,
                    type = "slug_proxy_result",
                    id = id,
                    ok = false,
                    status = 429,
                    chunk = true,
                    done = true,
                    error = { code = "BUSY", message = "session result queue full" },
                })
                session.queue_depth = session.queue_depth + 1
                waiter.done = true
            end
            return
        end
        table.insert(waiter.queue, msg)
        session.queue_depth = session.queue_depth + 1
        if msg.done == true or (msg.chunk ~= true and msg.done ~= false) then
            -- Non-chunk single-frame responses also set done (default true from client).
            if msg.done ~= false then
                waiter.done = true
            end
        end
        if session.binding_id then touch_binding_seen(session.binding_id) end
        return
    end
    if t == "slug_chat_ready" then
        if not session.ready then
            send_error(session, msg.id, "PROTOCOL", "hello required before business frames", true)
            M.detach_session(session, true)
            return
        end
        local id = msg.id
        if type(id) ~= "string" or id == "" then return end
        local tunnel = pending_chat[id]
        if not tunnel or tunnel.session ~= session or tunnel.closed then return end
        if msg.ok == true then
            tunnel.ready = true
        else
            local err = msg.error
            local code = type(err) == "table" and err.code or "CHAT_TUNNEL"
            local message = type(err) == "table" and err.message or "chat open failed"
            pcall(function()
                if tunnel.req and tunnel.req:websocket_state() == "open" then
                    local line = "data: " .. json.encode({
                        type = "error",
                        content = tostring(code) .. ": " .. tostring(message),
                    }) .. "\n\n"
                    tunnel.req:websocket_send(line, 0x1)
                end
            end)
            M.close_chat_tunnel(tunnel, "open_failed", false)
        end
        if session.binding_id then touch_binding_seen(session.binding_id) end
        return
    end
    if t == "slug_chat_event" then
        if not session.ready then
            send_error(session, msg.id, "PROTOCOL", "hello required before business frames", true)
            M.detach_session(session, true)
            return
        end
        local id = msg.id
        if type(id) ~= "string" or id == "" then return end
        local tunnel = pending_chat[id]
        if not tunnel or tunnel.session ~= session or tunnel.closed then return end
        local piece = msg.data
        if piece == nil then piece = "" end
        if type(piece) ~= "string" then piece = tostring(piece) end
        if msg.chunk == true then
            if not tunnel.parts then tunnel.parts = {} end
            table.insert(tunnel.parts, piece)
            if msg.done == true then
                piece = table.concat(tunnel.parts)
                tunnel.parts = nil
            else
                if session.binding_id then touch_binding_seen(session.binding_id) end
                return
            end
        elseif tunnel.parts then
            -- Non-chunk frame after partial chunks: drop stale buffer.
            tunnel.parts = nil
        end
        if piece ~= "" and tunnel.req then
            pcall(function()
                if tunnel.req:websocket_state() == "open" then
                    tunnel.req:websocket_send(piece, 0x1)
                end
            end)
        end
        if session.binding_id then touch_binding_seen(session.binding_id) end
        return
    end
    if t == "slug_chat_close" then
        if not session.ready then return end
        local id = msg.id
        if type(id) ~= "string" or id == "" then return end
        local tunnel = pending_chat[id]
        if not tunnel or tunnel.session ~= session then return end
        M.close_chat_tunnel(tunnel, msg.reason or "local_closed", false)
        if session.binding_id then touch_binding_seen(session.binding_id) end
        return
    end
    if t == "token_rotate_ack" then
        -- Client confirmed new device_token; clear pending rotate waiter if any.
        if session.rotate_waiter then
            session.rotate_waiter.ok = (msg.ok == true)
            session.rotate_waiter.done = true
            session.rotate_waiter = nil
        end
        if session.binding_id then touch_binding_seen(session.binding_id) end
        return
    end
    if t == "hello" then
        handle_hello(session, msg)
        return
    end
    if t == "hello_ack" then
        send_error(session, msg.id, "PROTOCOL", "unexpected hello_ack from client", false)
        return
    end
    if not CONTROL_TYPES[t] then
        if not session.ready then
            send_error(session, msg.id, "PROTOCOL", "unknown type before hello", true)
            M.detach_session(session, true)
        else
            send_error(session, msg.id, "UNKNOWN_TYPE", "unknown type: " .. tostring(t), false)
        end
        return
    end
    send_error(session, msg.id, "PROTOCOL", "unexpected control type: " .. tostring(t), not session.ready)
end

function M.handle_ws(req, resp)
    local session = {
        req = req,
        phase = "await_hello",
        ready = false,
        dead = false,
        header_token = device_token_from_headers(req),
        created_at = now_sec(),
        last_activity = now_sec(),
        decode_errors = 0,
    }

    req:websocket_accept()

    -- Frame 1 (server → client): raw samples, no envelope, no symbol.
    local samples = M.protocol_symbol_samples()
    local symbol_fn = objectbuf.symbol
    local ok_sym, sym_or_err = true, nil
    if type(symbol_fn) == "function" then
        ok_sym, sym_or_err = pcall(symbol_fn, samples)
    end
    if not ok_sym then
        sym_or_err = nil
    end
    session.sym = sym_or_err
    session.samples = samples
    local ok_raw, raw_or_err = pcall(objectbuf.encode, samples)
    if not ok_raw or type(raw_or_err) ~= "string" then
        pcall(function() req:websocket_close(1011, "samples encode failed") end)
        return
    end
    local ok_send, send_result, send_err = pcall(req.websocket_send, req, raw_or_err, WS_OPCODE_BINARY)
    if not ok_send then
        print("[remote_hands_session] samples send exception: " .. tostring(send_result))
        pcall(function() req:websocket_close(1011, "samples send failed") end)
        return
    end
    if send_result == nil and send_err ~= nil then
        print("[remote_hands_session] samples send failed: " .. tostring(send_err))
        pcall(function() req:websocket_close(1011, "samples send failed") end)
        return
    end
    while req:websocket_state() == "open" and not session.dead do
        local data, opcode = req:websocket_receive()
        if data == nil then break end
        local is_close = opcode == "close" or opcode == WS_OPCODE_CLOSE
        local is_binary = opcode == "binary" or opcode == WS_OPCODE_BINARY
        if is_close then break end
        if not is_binary then
            if not session.ready then
                send_error(session, nil, "PROTOCOL", "binary frames only", true)
                break
            end
            send_error(session, nil, "PROTOCOL", "binary frames only", false)
            session.decode_errors = session.decode_errors + 1
            if session.decode_errors >= 3 then break end
            goto continue
        end

        local msg, derr = decode_msg(data, nil)
        if msg and is_valid_frame(msg) then
            -- Peer may not expose objectbuf.symbol(); keep the session on plain codec.
            session.sym = nil
        elseif session.sym then
            msg, derr = decode_msg(data, session.sym)
        end
        if not msg or not is_valid_frame(msg) then
            local code = msg == nil and "DECODE" or "PROTOCOL"
            if not session.ready then
                send_error(session, nil, code, derr or "invalid frame", true)
                break
            end
            send_error(session, nil, code, derr or "invalid frame", false)
            session.decode_errors = session.decode_errors + 1
            if session.decode_errors >= 3 then break end
            goto continue
        end
        session.decode_errors = 0
        session.last_activity = now_sec()

        if msg.v ~= PROTOCOL_V then
            send_error(session, msg.id, "PROTOCOL", "unsupported v", not session.ready)
            if not session.ready then break end
            goto continue
        end

        local t = msg.type
        if not session.ready then
            if t == "ping" then
                M.ws_send(session, { v = PROTOCOL_V, type = "pong", id = msg.id, ts = now_sec() })
            elseif t == "hello" then
                handle_hello(session, msg)
                if session.dead then break end
            else
                send_error(session, msg.id, "PROTOCOL", "hello required first", true)
                break
            end
        else
            if t == "hello" then
                send_error(session, msg.id, "PROTOCOL", "hello already accepted", false)
            else
                handle_control_or_business(session, msg)
                if session.dead then break end
            end
        end

        ::continue::
    end

    -- Fail any in-flight proxy waits for this session.
    -- Consumer (proxy_api_stream) polls waiter.queue — must enqueue a done frame,
    -- not only set waiter.result (unused) or done alone (mid-stream would look OK).
    for id, waiter in pairs(pending_proxy) do
        if waiter.session == session then
            if not waiter.queue then waiter.queue = {} end
            table.insert(waiter.queue, {
                v = PROTOCOL_V,
                type = "slug_proxy_result",
                id = id,
                ok = false,
                status = 503,
                chunk = true,
                done = true,
                error = { code = "OFFLINE", message = "hands disconnected" },
            })
            waiter.done = true
            -- Keep map entry until consumer drains; local waiter ref is enough either way.
            pending_proxy[id] = nil
        end
    end

    M.detach_session(session, true)
    pcall(function()
        if req:websocket_state() == "open" then
            req:websocket_close(1000, "bye")
        end
    end)
end

function M._session_count()
    local n = 0
    for _ in pairs(sessions_by_binding) do n = n + 1 end
    return n
end

function M._is_online(binding_id)
    local s = sessions_by_binding[binding_id]
    return s and s.ready and M.session_open(s) or false
end

return M
