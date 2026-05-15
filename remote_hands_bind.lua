-- remote_hands_bind.lua: pending device codes, durable bindings, site kind helpers.
-- Session/proxy call into this module; unbind/hard_delete lazy-require session to avoid cycles.

local H = require "api_helpers"
local Auth = require "api_auth"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local utils = require "fan.utils"
local wait_poll = require "wait_poll"
local md5 = require "md5"

local require_login = Auth.require_login

local M = {}

local MAX_PENDING = tonumber(os.getenv("REMOTE_HANDS_MAX_PENDING")) or 256
if MAX_PENDING < 64 then MAX_PENDING = 64 end
if MAX_PENDING > 1024 then MAX_PENDING = 1024 end

local PENDING_TTL_SEC = 600
local POLL_INTERVAL_SEC = 5

-- In-memory pending maps (module reload clears — accepted for P0)
local pending_by_code = {}       -- normalized binding_code -> entry
local pending_by_device_hash = {} -- device_code_hash -> entry
local pending_count = 0

---------------------------------------------------------------------------
-- crypto / ids
---------------------------------------------------------------------------

function M.now_sec()
    return math.floor(utils.gettime())
end

function M.random_hex(nbytes)
    local parts = {}
    for i = 1, nbytes do
        parts[i] = string.format("%02x", math.random(0, 255))
    end
    return table.concat(parts)
end

function M.hash_secret(s)
    if type(s) ~= "string" or s == "" then return "" end
    local ok, openssl = pcall(require, "openssl")
    if ok and openssl and openssl.digest then
        -- digest()/final() return lowercase hex by default
        local one = openssl.digest.digest
        if type(one) == "function" then
            local hex = one("sha256", s)
            if type(hex) == "string" and #hex > 0 then return hex end
        end
        local d = openssl.digest.new("sha256")
        d:update(s)
        local hex = d:final()
        if type(hex) == "string" and #hex > 0 then return hex end
    end
    return md5.new():update(s):digest()
end

local function now_sec()
    return M.now_sec()
end

local function random_hex(nbytes)
    return M.random_hex(nbytes)
end

local function hash_secret(s)
    return M.hash_secret(s)
end

function M.normalize_binding_code(code)
    if type(code) ~= "string" then return nil end
    local c = code:gsub("%s+", ""):upper()
    c = c:gsub("-", "")
    if #c ~= 8 then return nil end
    if not c:match("^[A-Z0-9]+$") then return nil end
    return c:sub(1, 4) .. "-" .. c:sub(5, 8)
end

local function mint_binding_code()
    local alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789" -- no I/O/0/1
    local function chunk()
        local t = {}
        for i = 1, 4 do
            local idx = math.random(1, #alphabet)
            t[i] = alphabet:sub(idx, idx)
        end
        return table.concat(t)
    end
    for _ = 1, 32 do
        local code = chunk() .. "-" .. chunk()
        local key = code
        if not pending_by_code[key] then
            return code
        end
    end
    return chunk() .. "-" .. chunk()
end

local function site_kind(site)
    if not site then return "local" end
    local k = site.kind
    if type(k) == "string" and k ~= "" then return k end
    return "local"
end

function M.is_proxy_kind(kind)
    return kind == "proxy" or kind == "remote_hands"
end

---------------------------------------------------------------------------
-- pending LRU
---------------------------------------------------------------------------

local function touch(entry)
    entry.last_access_at = now_sec()
end

local function remove_pending(entry)
    if not entry or entry._removed then return end
    entry._removed = true
    if entry.binding_code and pending_by_code[entry.binding_code] == entry then
        pending_by_code[entry.binding_code] = nil
    end
    if entry.device_code_hash and pending_by_device_hash[entry.device_code_hash] == entry then
        pending_by_device_hash[entry.device_code_hash] = nil
    end
    pending_count = math.max(0, pending_count - 1)
end

local function sweep_expired()
    local t = now_sec()
    local drop = {}
    for _, e in pairs(pending_by_code) do
        if e.expires_at and e.expires_at <= t then
            table.insert(drop, e)
        end
    end
    for _, e in ipairs(drop) do
        remove_pending(e)
    end
end

local function evict_lru_if_needed()
    sweep_expired()
    while pending_count >= MAX_PENDING do
        local victim, victim_ts = nil, nil
        -- Prefer status still pending
        for _, e in pairs(pending_by_code) do
            if e.status == "pending" then
                local ts = e.last_access_at or e.created_at or 0
                if not victim_ts or ts < victim_ts then
                    victim, victim_ts = e, ts
                end
            end
        end
        if not victim then
            for _, e in pairs(pending_by_code) do
                local ts = e.last_access_at or e.created_at or 0
                if not victim_ts or ts < victim_ts then
                    victim, victim_ts = e, ts
                end
            end
        end
        if not victim then break end
        remove_pending(victim)
    end
end

local function get_pending_by_code(code)
    sweep_expired()
    local key = M.normalize_binding_code(code)
    if not key then return nil end
    local e = pending_by_code[key]
    if not e then return nil end
    if e.expires_at and e.expires_at <= now_sec() then
        remove_pending(e)
        return nil
    end
    touch(e)
    return e
end

local function get_pending_by_device_code(device_code)
    sweep_expired()
    if type(device_code) ~= "string" or device_code == "" then return nil end
    local h = hash_secret(device_code)
    local e = pending_by_device_hash[h]
    if not e then return nil end
    if e.expires_at and e.expires_at <= now_sec() then
        remove_pending(e)
        return nil
    end
    touch(e)
    return e
end

---------------------------------------------------------------------------
-- DB helpers
---------------------------------------------------------------------------

function M.find_site(user_id, slug)
    return ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
end

local function next_sort_order(ctx, user_id)
    local max_so = 0
    local rows = ctx.site("list", "where user_id=?", user_id) or {}
    for _, s in ipairs(rows) do
        local so = tonumber(s.sort_order) or 0
        if so > max_so then max_so = so end
    end
    return max_so + 1
end

local function pick_remote_slug(ctx, user_id, preferred, local_slug)
    local base = preferred
    if type(base) ~= "string" or base == "" or not H.valid_slug(base) then
        base = "proxy-" .. tostring(local_slug or "site")
        if not H.valid_slug(base) then
            base = "proxy-" .. random_hex(4)
        end
    end
    if #base > 100 then base = base:sub(1, 100) end
    local candidate = base
    local n = 0
    while true do
        local exists_site = ctx.site("one", "where user_id=? and slug=?", user_id, candidate)
        local exists_bind = ctx.remote_binding("one", "where remote_slug=?", candidate)
        if not exists_site and not exists_bind then
            return candidate
        end
        n = n + 1
        candidate = base .. "-" .. tostring(n)
        if n > 50 then
            candidate = base .. "-" .. random_hex(3)
            return candidate
        end
    end
end

-- Create proxy site row only (no DOCROOT / handle / static / module).
function M.create_proxy_site_row(user_id, remote_slug, display_name)
    local now = now_sec()
    return ctxpool:safe(function(ctx)
        local existing = ctx.site("one", "where user_id=? and slug=?", user_id, remote_slug)
        if existing then
            existing.kind = "proxy"
            existing.name = display_name or existing.name
            existing.updated_at = now
            existing:update()
            return existing
        end
        return ctx.site("new", {
            name = display_name or remote_slug,
            slug = remote_slug,
            user_id = user_id,
            sort_order = next_sort_order(ctx, user_id),
            kind = "proxy",
            created_at = now,
            updated_at = now,
        })
    end)
end

function M.insert_binding(row)
    return ctxpool:safe(function(ctx)
        return ctx.remote_binding("new", row)
    end)
end

function M.find_binding_by_token(token)
    if type(token) ~= "string" or token == "" then return nil end
    local th = hash_secret(token)
    return ctxpool:safe(function(ctx)
        return ctx.remote_binding("one", "where token_hash=? and status=?", th, "active")
    end)
end

function M.find_binding_for_user_slug(user_id, remote_slug)
    return ctxpool:safe(function(ctx)
        return ctx.remote_binding("one", "where user_id=? and remote_slug=?", user_id, remote_slug)
    end)
end

---------------------------------------------------------------------------
-- Public: site kind helpers (for later proxy dispatch)
---------------------------------------------------------------------------

function M.get_site_kind(user_id, slug)
    local site = M.find_site(user_id, slug)
    return site_kind(site), site
end

function M.get_active_binding_for_remote(user_id, remote_slug)
    local b = M.find_binding_for_user_slug(user_id, remote_slug)
    if not b or b.status ~= "active" then return nil end
    return b
end

-- Latest binding row for a remote_slug (any status), for list/UI.
function M.get_binding_for_remote(user_id, remote_slug)
    return M.find_binding_for_user_slug(user_id, remote_slug)
end

-- Lazy require avoids bind ↔ session load cycle (unbind / hard_delete need sessions).
local function session_mod()
    return require "remote_hands_session"
end

-- Hard-remove proxy site entry: revoke binding + delete site row (no DOCROOT).
function M.hard_delete_proxy_site(user_id, remote_slug)
    if type(user_id) ~= "number" and type(user_id) ~= "string" then
        return nil, "user_id required"
    end
    if type(remote_slug) ~= "string" or remote_slug == "" then
        return nil, "remote_slug required"
    end
    local site = M.find_site(user_id, remote_slug)
    if not site then return nil, "site not found" end
    if not M.is_proxy_kind(site_kind(site)) then
        return nil, "not a proxy site"
    end
    local binding = M.find_binding_for_user_slug(user_id, remote_slug)
    if binding then
        session_mod().close_session_for_binding(binding.id, "UNBOUND", "proxy site deleted")
        local now = now_sec()
        ctxpool:safe(function(ctx)
            local b = ctx.remote_binding("one", "where id=?", binding.id)
            if b then
                b.status = "deactivated"
                b.online = 0
                b.unbound_at = now
                b.token_hash = hash_secret("revoked:" .. tostring(b.id) .. ":" .. tostring(now) .. ":" .. random_hex(8))
                b:update()
            end
        end)
    end
    ctxpool:safe(function(ctx)
        ctx:delete("delete from site where id=?", site.id)
    end)
    return true
end

---------------------------------------------------------------------------
-- HTTP handlers (device-code bind flow)
---------------------------------------------------------------------------

local function request_base_url(req)
    local headers = req.headers or {}
    local host = headers["X-Forwarded-Host"] or headers["x-forwarded-host"]
        or headers["Host"] or headers["host"] or "localhost"
    local proto = headers["X-Forwarded-Proto"] or headers["x-forwarded-proto"]
    if not proto or proto == "" then
        -- best-effort: default http for local
        proto = "http"
    end
    return proto .. "://" .. host
end

-- Cross-origin Admin bind (client host → remote). No cookies; * is enough.
function M.apply_bind_cors(resp)
    if not resp then return end
    pcall(resp.addheader, resp, "Access-Control-Allow-Origin", "*")
    pcall(resp.addheader, resp, "Access-Control-Allow-Methods", "GET, POST, OPTIONS")
    pcall(resp.addheader, resp, "Access-Control-Allow-Headers", "Content-Type")
    pcall(resp.addheader, resp, "Access-Control-Max-Age", "86400")
end

function M.bind_cors_preflight(req, resp)
    M.apply_bind_cors(resp)
    resp:reply(204, "No Content", "")
end

function M.bind_request(req, resp)
    M.apply_bind_cors(resp)
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local local_slug = data.local_slug
    if type(local_slug) ~= "string" or local_slug == "" then
        return H.error_resp(resp, 400, "local_slug is required")
    end
    if not H.valid_slug(local_slug) then
        return H.error_resp(resp, 400, "invalid local_slug")
    end

    -- Client SHOULD refuse proxy local; remote only stores declared id.
    -- Soft check: if caller is logged in and owns a proxy site with that slug, reject.
    local user = Auth.get_current_user(req, resp)
    if user and user.id then
        local site = M.find_site(user.id, local_slug)
        if site and M.is_proxy_kind(site_kind(site)) then
            return H.error_resp(resp, 400, "local_slug must be an ordinary site (not proxy)")
        end
    end

    evict_lru_if_needed()

    local binding_code = mint_binding_code()
    local device_code = random_hex(32)
    local device_code_hash = hash_secret(device_code)
    local t = now_sec()
    local display = data.local_display_name
    if type(display) ~= "string" or display == "" then
        display = local_slug
    end
    local client_info = ""
    if type(data.client) == "table" then
        local ok, enc = pcall(json.encode, data.client)
        if ok then client_info = enc end
    end

    local entry = {
        binding_code = binding_code,
        device_code_hash = device_code_hash,
        local_slug = local_slug,
        local_display_name = display,
        client_info = client_info,
        status = "pending",
        remote_user_id = nil,
        remote_slug = nil,
        pending_token = nil,
        binding_id = nil,
        expires_at = t + PENDING_TTL_SEC,
        created_at = t,
        last_access_at = t,
        last_poll_at = nil,
        poll_count = 0,
        approved_at = nil,
    }

    pending_by_code[binding_code] = entry
    pending_by_device_hash[device_code_hash] = entry
    pending_count = pending_count + 1

    local base = request_base_url(req)
    local verification_uri = base .. "/_/remote-hands/bind"
    local verification_uri_complete = verification_uri .. "?code=" .. binding_code

    return H.json_resp(resp, {
        binding_code = binding_code,
        device_code = device_code,
        verification_uri = verification_uri,
        verification_uri_complete = verification_uri_complete,
        expires_in = PENDING_TTL_SEC,
        interval = POLL_INTERVAL_SEC,
    })
end

local function query_param(req, name)
    if req.params and req.params[name] and req.params[name] ~= "" then
        return req.params[name]
    end
    local q = req.query
    if type(q) == "string" and q ~= "" then
        local pat = name:gsub("(%W)", "%%%1") .. "=([^&]*)"
        local v = q:match(pat)
        if v then
            return (v:gsub("%%(%x%x)", function(h)
                return string.char(tonumber(h, 16))
            end))
        end
    end
    return nil
end

-- Public summary for confirm page (no device_code)
function M.bind_peek(req, resp)
    M.apply_bind_cors(resp)
    local code = query_param(req, "code") or query_param(req, "binding_code")
    local entry = get_pending_by_code(code)
    if not entry then
        return H.error_resp(resp, 404, "invalid or expired binding code")
    end
    if entry.status ~= "pending" and entry.status ~= "authorized" then
        return H.error_resp(resp, 410, "binding code no longer available")
    end
    local remaining = math.max(0, (entry.expires_at or 0) - now_sec())
    return H.json_resp(resp, {
        binding_code = entry.binding_code,
        local_slug = entry.local_slug,
        local_display_name = entry.local_display_name,
        status = entry.status,
        expires_in = remaining,
        client_info = entry.client_info,
    })
end

function M.bind_approve(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local entry = get_pending_by_code(data.binding_code)
    if not entry then
        return H.error_resp(resp, 404, "invalid or expired binding code")
    end
    if entry.status ~= "pending" then
        return H.error_resp(resp, 409, "binding code already " .. tostring(entry.status))
    end

    local action = data.action or "approve"
    if action == "deny" then
        entry.status = "denied"
        touch(entry)
        return H.json_resp(resp, {ok = true, status = "denied"})
    end
    if action ~= "approve" then
        return H.error_resp(resp, 400, "action must be approve or deny")
    end

    local display_name = data.remote_display_name
    if type(display_name) ~= "string" or display_name == "" then
        display_name = entry.local_display_name or entry.local_slug
    end

    local remote_slug
    local ok_pick, pick_err = pcall(function()
        remote_slug = ctxpool:safe(function(ctx)
            return pick_remote_slug(ctx, user.id, data.remote_slug, entry.local_slug)
        end)
    end)
    if not ok_pick or not remote_slug then
        return H.error_resp(resp, 500, "failed to allocate remote_slug: " .. tostring(pick_err))
    end

    local site = M.create_proxy_site_row(user.id, remote_slug, display_name)
    if not site then
        return H.error_resp(resp, 500, "failed to create proxy site row")
    end

    local device_token = random_hex(32)
    entry.status = "authorized"
    entry.remote_user_id = user.id
    entry.remote_slug = remote_slug
    entry.pending_token = device_token
    entry.approved_at = now_sec()
    entry.remote_display_name = display_name
    touch(entry)

    return H.json_resp(resp, {
        ok = true,
        status = "authorized",
        remote_slug = remote_slug,
        remote_display_name = display_name,
    })
end

function M.bind_poll(req, resp)
    M.apply_bind_cors(resp)
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local device_code = data.device_code
    if type(device_code) ~= "string" or device_code == "" then
        return H.error_resp(resp, 400, "device_code is required")
    end

    local entry = get_pending_by_device_code(device_code)
    if not entry then
        return H.json_resp(resp, {error = "expired_token", error_description = "code expired, restart, or evicted"})
    end

    entry.poll_count = (entry.poll_count or 0) + 1
    local t = now_sec()
    if entry.last_poll_at and (t - entry.last_poll_at) < POLL_INTERVAL_SEC then
        return H.json_resp(resp, {error = "slow_down", interval = POLL_INTERVAL_SEC})
    end
    entry.last_poll_at = t
    touch(entry)

    if entry.status == "pending" then
        return H.json_resp(resp, {error = "authorization_pending"})
    end
    if entry.status == "denied" then
        remove_pending(entry)
        return H.json_resp(resp, {error = "access_denied"})
    end
    if entry.status == "consumed" then
        return H.json_resp(resp, {error = "expired_token", error_description = "token already issued"})
    end
    if entry.status ~= "authorized" or not entry.pending_token then
        return H.json_resp(resp, {error = "expired_token"})
    end

    local token = entry.pending_token
    local token_hash = hash_secret(token)
    local remote_slug = entry.remote_slug
    local remote_user_id = entry.remote_user_id
    local now = now_sec()

    local binding = M.insert_binding({
        user_id = remote_user_id,
        remote_slug = remote_slug,
        local_slug = entry.local_slug,
        token_hash = token_hash,
        status = "active",
        online = 0,
        last_seen_at = 0,
        proxy_request_count = 0,
        client_info = entry.client_info or "",
        created_at = now,
        unbound_at = 0,
    })
    if not binding then
        return H.error_resp(resp, 500, "failed to persist binding")
    end

    entry.status = "consumed"
    entry.pending_token = nil
    entry.binding_id = binding.id
    remove_pending(entry)

    local base = request_base_url(req)
    return H.json_resp(resp, {
        device_token = token,
        remote_slug = remote_slug,
        remote_base_url = base,
        binding_id = binding.id,
        local_slug = entry.local_slug,
    })
end

function M.unbind_device(req, resp)
    local headers = req.headers or {}
    local auth = headers["Authorization"] or headers["authorization"]
    local token = type(auth) == "string" and auth:match("^[Dd]evice%s+(%S+)$") or nil
    if not token then
        return H.error_resp(resp, 401, "device authorization required")
    end
    local binding = M.find_binding_by_token(token)
    if not binding then
        return H.error_resp(resp, 404, "active binding not found")
    end

    local now = now_sec()
    ctxpool:safe(function(ctx)
        local b = ctx.remote_binding("one", "where id=?", binding.id)
        if b then
            b.status = "deactivated"
            b.online = 0
            b.unbound_at = now
            b.token_hash = hash_secret("revoked:" .. tostring(b.id) .. ":" .. tostring(now) .. ":" .. random_hex(8))
            b:update()
        end
    end)
    session_mod().close_session_for_binding(binding.id, "UNBOUND", "unbound by client")
    return H.json_resp(resp, {ok = true, remote_slug = binding.remote_slug})
end

function M.unbind(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local remote_slug = data.remote_slug
    local binding_id = data.binding_id
    local binding
    if binding_id then
        binding = ctxpool:safe(function(ctx)
            return ctx.remote_binding("one", "where id=? and user_id=?", binding_id, user.id)
        end)
    elseif remote_slug then
        binding = M.find_binding_for_user_slug(user.id, remote_slug)
    else
        return H.error_resp(resp, 400, "remote_slug or binding_id required")
    end
    if not binding then
        return H.error_resp(resp, 404, "binding not found")
    end

    session_mod().close_session_for_binding(binding.id, "UNBOUND", "unbound by remote user")

    local now = now_sec()
    ctxpool:safe(function(ctx)
        local b = ctx.remote_binding("one", "where id=?", binding.id)
        if b then
            b.status = "deactivated"
            b.online = 0
            b.unbound_at = now
            b.token_hash = hash_secret("revoked:" .. tostring(b.id) .. ":" .. tostring(now) .. ":" .. random_hex(8))
            b:update()
        end
    end)

    -- Keep proxy site row for history; mark kind stays proxy (UI deactivated = P2)
    return H.json_resp(resp, {ok = true, remote_slug = binding.remote_slug})
end

-- Optional token rotate: issue new device_token, push to online client, update hash.
function M.rotate_token(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local remote_slug = data.remote_slug
    if type(remote_slug) ~= "string" or remote_slug == "" then
        return H.error_resp(resp, 400, "remote_slug required")
    end
    local binding = M.get_active_binding_for_remote(user.id, remote_slug)
    if not binding then
        return H.error_resp(resp, 404, "active binding not found")
    end
    local Sess = session_mod()
    local session = Sess.get_session_for_binding(binding.id)
    if not session then
        return H.error_resp(resp, 503, "hands offline; start worker before rotate")
    end

    local new_token = random_hex(32)
    local new_hash = hash_secret(new_token)
    local rotate_id = "tr_" .. tostring(now_sec()) .. "_" .. random_hex(3)
    local waiter = { done = false, ok = false }
    session.rotate_waiter = waiter

    local ok_send = Sess.ws_send(session, {
        v = Sess.PROTOCOL_V,
        type = "token_rotate",
        id = rotate_id,
        device_token = new_token,
        binding_id = binding.id,
    })
    if not ok_send then
        session.rotate_waiter = nil
        return H.error_resp(resp, 503, "failed to send token_rotate")
    end

    local deadline = now_sec() + 15
    while not waiter.done and now_sec() < deadline do
        if not Sess.session_open(session) then break end
        wait_poll.pause(deadline, now_sec)
    end
    session.rotate_waiter = nil
    if not waiter.done or not waiter.ok then
        return H.error_resp(resp, 504, "token_rotate not acknowledged by client")
    end

    ctxpool:safe(function(ctx)
        local b = ctx.remote_binding("one", "where id=?", binding.id)
        if b then
            b.token_hash = new_hash
            b.last_seen_at = now_sec()
            b:update()
        end
    end)

    return H.json_resp(resp, {
        ok = true,
        remote_slug = remote_slug,
        binding_id = binding.id,
        rotated = true,
        -- Plaintext only for admin to re-store on client if needed; online worker already has it.
        device_token = new_token,
    })
end

function M.status(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local slug = query_param(req, "slug")
    if not slug or slug == "" then
        return H.error_resp(resp, 400, "slug query required")
    end
    local binding = M.find_binding_for_user_slug(user.id, slug)
    if not binding then
        return H.json_resp(resp, {
            bound = false,
            slug = slug,
            kind = select(1, M.get_site_kind(user.id, slug)),
        })
    end
    local live = session_mod().get_session_for_binding(binding.id) ~= nil
    return H.json_resp(resp, {
        bound = true,
        binding_id = binding.id,
        remote_slug = binding.remote_slug,
        local_slug = binding.local_slug,
        status = binding.status,
        online = live,
        last_seen_at = binding.last_seen_at,
        proxy_request_count = binding.proxy_request_count,
        created_at = binding.created_at,
        unbound_at = binding.unbound_at,
        kind = "proxy",
    })
end

-- Test / internal helpers
function M._pending_count()
    sweep_expired()
    return pending_count
end

function M._max_pending()
    return MAX_PENDING
end

function M.compute_token_hash(token)
    return hash_secret(token)
end

function M.find_binding_by_device_token(token)
    return M.find_binding_by_token(token)
end

return M
