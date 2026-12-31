-- remote_hands_client.lua: host-side outbound Hands worker (client → remote WSS)
-- Connects with device_token after bind/poll; hello + symbol + ping; reconnect with backoff.
-- Keepalive: app-level ping every 30s; idle timeout 90s; soft-wake tick every 15s so
-- ping/idle still run on half-open peers (tcpd read_timeout would hard-close).
-- Connect/upgrade: WS upgrade is presend on tcpd.connect (arms write_timeout; tcpd only
-- applies timeouts inside send). Lua connect/upgrade deadlines (15s) still cover DNS hang
-- and silent upgrade so worker_loop cannot freeze on status=reconnecting forever.
-- slug_proxy: default-allow site sub-APIs via local HTTP + user JWT (not path whitelist).
-- Transport: fan.tcpd only (no fan.connector).
-- Worker specs persist under DOCROOT workspaces/ so silent clients restore after process restart
-- (no Admin / browser localStorage required).

local fan = require "fan"
local tcpd = require "fan.tcpd"
local http = require "fan.http"
local objectbuf = require "fan.objectbuf"
local base64 = require "base64"
local utils = require "fan.utils"
local md5 = require "md5"
local json = require "fan.json"
local lfs = require "lfs"
local RemoteHands = require "remote_hands"
local zlib_ok, zlib = pcall(require, "zlib")
if not zlib_ok then zlib = nil end

local M = {}

local PROTOCOL_V = 1
local WS_OPCODE_BINARY = 0x2
local WS_OPCODE_CLOSE = 0x8
local APP_PING_INTERVAL_SEC = 30
local RECV_IDLE_TIMEOUT_SEC = 90
local MAX_BACKOFF_SEC = 60
-- TCP/TLS handshake + WS HTTP upgrade must finish within these budgets or the
-- attempt fails and worker_loop continues exponential reconnect.
local CONNECT_TIMEOUT_SEC = 15
local UPGRADE_TIMEOUT_SEC = 15
-- Wake the blocked read loop periodically so ping/idle-timeout run even when the
-- peer goes fully silent without dropping TCP (half-open detection). Must be well
-- below both APP_PING_INTERVAL_SEC and RECV_IDLE_TIMEOUT_SEC.
local WAKE_TICK_SEC = 15
local MAX_RESULT_BYTES = 1048576
local PROXY_CHUNK_BYTES = 262144
local MAX_TOTAL_RESULT_BYTES = 32 * 1048576
local PERSIST_VERSION = 1
local WS_PMD_TRAILER = "\0\0\xff\xff"

-- local_slug -> worker state
local workers = {}

local function now_sec()
    return math.floor(utils.gettime())
end

local function hash_secret(s)
    if type(s) ~= "string" or s == "" then return "" end
    local ok, openssl = pcall(require, "openssl")
    if ok and openssl and openssl.digest then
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

---------------------------------------------------------------------------
-- Durable worker specs (DOCROOT) — silent client restart auto-restore
---------------------------------------------------------------------------

local function persist_path()
    return (documentRoot or "") .. "workspaces/.remote_hands_workers.json"
end

local function ensure_workspaces_dir()
    local dir = (documentRoot or "") .. "workspaces"
    if dir == "workspaces" or dir == "" then return end
    local attr = lfs.attributes(dir)
    if not attr then
        pcall(lfs.mkdir, dir)
    end
end

local function load_persist()
    local path = persist_path()
    local f = io.open(path, "r")
    if not f then
        return { version = PERSIST_VERSION, workers = json.object() }
    end
    local content = f:read("*a")
    f:close()
    if type(content) ~= "string" or content == "" then
        return { version = PERSIST_VERSION, workers = json.object() }
    end
    local ok, data = pcall(json.decode, content)
    if not ok or type(data) ~= "table" then
        return { version = PERSIST_VERSION, workers = json.object() }
    end
    if type(data.workers) ~= "table" then
        data.workers = json.object()
    end
    data.version = data.version or PERSIST_VERSION
    return data
end

local function save_persist(data)
    if type(data) ~= "table" then return false end
    ensure_workspaces_dir()
    local workers_map = json.object()
    if type(data.workers) == "table" then
        for slug, spec in pairs(data.workers) do
            if type(slug) == "string" and slug ~= "" and type(spec) == "table" then
                workers_map[slug] = {
                    local_slug = spec.local_slug or slug,
                    remote_base_url = spec.remote_base_url,
                    remote_slug = spec.remote_slug,
                    device_token = spec.device_token,
                    binding_id = spec.binding_id,
                    user_id = spec.user_id,
                    desired = spec.desired ~= false,
                    updated_at = spec.updated_at or now_sec(),
                }
            end
        end
    end
    local out = {
        version = PERSIST_VERSION,
        workers = workers_map,
    }
    local path = persist_path()
    local f = io.open(path, "w")
    if not f then
        print("[remote_hands_client] persist write failed: " .. tostring(path))
        return false
    end
    local ok, encoded = pcall(json.encode, out)
    if not ok or type(encoded) ~= "string" then
        f:close()
        print("[remote_hands_client] persist encode failed")
        return false
    end
    local written = f:write(encoded)
    local closed = f:close()
    return written ~= nil and closed ~= nil
end

local function persist_upsert(spec)
    if type(spec) ~= "table" then return false end
    local slug = spec.local_slug
    if type(slug) ~= "string" or slug == "" then return false end
    if type(spec.device_token) ~= "string" or spec.device_token == "" then return false end
    if type(spec.remote_base_url) ~= "string" or spec.remote_base_url == "" then return false end
    if type(spec.remote_slug) ~= "string" or spec.remote_slug == "" then return false end
    local data = load_persist()
    data.workers[slug] = {
        local_slug = slug,
        remote_base_url = spec.remote_base_url,
        remote_slug = spec.remote_slug,
        device_token = spec.device_token,
        binding_id = spec.binding_id,
        user_id = spec.user_id,
        desired = spec.desired ~= false,
        updated_at = now_sec(),
    }
    return save_persist(data)
end

local function persist_set_desired(local_slug, desired)
    if type(local_slug) ~= "string" or local_slug == "" then return false end
    local data = load_persist()
    local spec = data.workers[local_slug]
    if type(spec) ~= "table" then return false end
    spec.desired = desired and true or false
    spec.updated_at = now_sec()
    data.workers[local_slug] = spec
    return save_persist(data)
end

local function persist_remove(local_slug)
    if type(local_slug) ~= "string" or local_slug == "" then return false end
    local data = load_persist()
    if data.workers[local_slug] == nil then return true end
    data.workers[local_slug] = nil
    return save_persist(data)
end

local function persist_update_token(local_slug, device_token)
    if type(local_slug) ~= "string" or local_slug == "" then return false end
    if type(device_token) ~= "string" or device_token == "" then return false end
    local data = load_persist()
    local spec = data.workers[local_slug]
    if type(spec) ~= "table" then return false end
    spec.device_token = device_token
    spec.updated_at = now_sec()
    data.workers[local_slug] = spec
    return save_persist(data)
end

-- Mint a host-local user JWT so slug_proxy can call APIs after restart (cookie may be gone).
local function mint_user_token(user_id)
    if user_id == nil then return nil end
    local jwt = require "jwt"
    local auth_cache = require "auth_cache"
    local ctxpool = require "ctxpool"
    local user_row
    local ok = pcall(function()
        ctxpool:safe(function(ctx)
            user_row = ctx.user("one", "where id=?", user_id)
        end)
    end)
    if not ok or not user_row then return nil end
    local identity_uuid = user_row.identity_uuid
    if type(identity_uuid) ~= "string" or identity_uuid == "" then return nil end
    pcall(auth_cache.set, "auth:" .. tostring(user_row.id) .. ":" .. identity_uuid, {
        id = user_row.id,
        username = user_row.username,
        role = user_row.role,
    })
    return jwt.sign({ sub = user_row.id, jti = identity_uuid }, auth_cache.jwt_secret)
end

---------------------------------------------------------------------------
-- Minimal WebSocket client over fan.tcpd (+ optional permessage-deflate)
---------------------------------------------------------------------------

local function ws_encode_frame(data, opcode, rsv1)
    opcode = opcode or 0x1
    local first_byte = 0x80 + (rsv1 and 0x40 or 0) + (opcode % 0x10)
    local len = #data
    local header
    local mask_bit = 0x80
    if len < 126 then
        header = string.char(first_byte, mask_bit + len)
    elseif len < 65536 then
        header = string.char(first_byte, mask_bit + 126,
            math.floor(len / 256) % 256, len % 256)
    else
        header = string.char(first_byte, mask_bit + 127,
            0, 0, 0, 0,
            math.floor(len / 16777216) % 256,
            math.floor(len / 65536) % 256,
            math.floor(len / 256) % 256,
            len % 256)
    end
    local mask = string.char(
        math.random(0, 255), math.random(0, 255),
        math.random(0, 255), math.random(0, 255))
    local masked = {}
    for i = 1, #data do
        local j = ((i - 1) % 4) + 1
        masked[i] = string.char(string.byte(data, i) ~ string.byte(mask, j))
    end
    return header .. mask .. table.concat(masked)
end

local function ws_decode_frame(raw)
    if #raw < 2 then return nil end
    local b1 = string.byte(raw, 1)
    local b2 = string.byte(raw, 2)
    local opcode = b1 & 0x0F
    local rsv1 = (b1 & 0x40) ~= 0
    local masked = (b2 & 0x80) ~= 0
    local payload_len = b2 & 0x7F
    local offset = 2
    if payload_len == 126 then
        if #raw < 4 then return nil end
        payload_len = string.byte(raw, 3) * 256 + string.byte(raw, 4)
        offset = 4
    elseif payload_len == 127 then
        if #raw < 10 then return nil end
        payload_len = 0
        for i = 3, 10 do
            payload_len = payload_len * 256 + string.byte(raw, i)
        end
        offset = 10
    end
    if masked then
        if #raw < offset + 4 then return nil end
        offset = offset + 4
    end
    if #raw < offset + payload_len then return nil end
    local payload = raw:sub(offset + 1, offset + payload_len)
    if masked then
        local mask_key = raw:sub(offset - 3, offset)
        local unmasked = {}
        for i = 1, #payload do
            local j = ((i - 1) % 4) + 1
            unmasked[i] = string.char(string.byte(payload, i) ~ string.byte(mask_key, j))
        end
        payload = table.concat(unmasked)
    end
    return {
        opcode = opcode,
        rsv1 = rsv1,
        payload = payload,
        total_len = offset + payload_len,
    }
end

local function generate_ws_key()
    local bytes = {}
    for i = 1, 16 do
        bytes[i] = string.char(math.random(0, 255))
    end
    return base64.encode(table.concat(bytes))
end

-- RFC 7692 helpers (client). windowBits negative = raw DEFLATE.
-- One-shot streams per message (reliable with lzlib; nct flags optional).
local function pmd_clamp_bits(n)
    n = tonumber(n) or 15
    if n < 8 then return 8 end
    if n > 15 then return 15 end
    return math.floor(n)
end

-- One-shot per message: MUST negotiate both no_context_takeover flags.
-- (Sliding context would need long-lived inflate/deflate streams.)
local function pmd_deflate_payload(ctx, data)
    if not ctx or not zlib then return nil end
    local chunks = {}
    local ok, stream = pcall(zlib.deflate, function(chunk)
        if type(chunk) == "string" and chunk ~= "" then
            chunks[#chunks + 1] = chunk
        end
    end, nil, nil, -pmd_clamp_bits(ctx.client_bits))
    if not ok or not stream then return nil end
    -- SYNC_FLUSH only — do not :close()/:finish(); that appends non-PMD bytes.
    local ok_w = pcall(function()
        stream:write(data or "")
        stream:flush("sync")
    end)
    if not ok_w then
        pcall(function() stream:close() end)
        return nil
    end
    local out = table.concat(chunks)
    if #out >= 4 and out:sub(-4) == WS_PMD_TRAILER then
        out = out:sub(1, -5)
    end
    -- Drop stream via GC (deflateEnd); avoid finish-on-close.
    return out
end

local function pmd_inflate_payload(ctx, data)
    if not ctx or not zlib then return nil end
    -- Streaming inflate only: zlib.decompress(Z_FINISH) rejects SYNC_FLUSH PMD blocks.
    local bits = -pmd_clamp_bits(ctx.server_bits)
    local wired = (data or "") .. WS_PMD_TRAILER
    local pos = 1
    local ok_s, stream = pcall(zlib.inflate, function()
        if pos > #wired then return nil end
        local s = wired:sub(pos)
        pos = #wired + 1
        return s
    end, bits)
    if not ok_s or not stream then return nil end
    local ok_r, plain = pcall(function()
        local r = stream:read("*a")
        stream:close()
        return r
    end)
    if not ok_r or type(plain) ~= "string" then
        pcall(function() stream:close() end)
        return nil
    end
    return plain
end

-- Parse Sec-WebSocket-Extensions response for permessage-deflate.
-- Require both no_context_takeover — we only implement independent messages.
local function pmd_parse_accept(header)
    if type(header) ~= "string" or header == "" or not zlib then return nil end
    local lower = header:lower()
    local start = lower:find("permessage%-deflate", 1, false)
    if not start then return nil end
    local rest = header:sub(start)
    local comma = rest:find(",", 1, true)
    local token = comma and rest:sub(1, comma - 1) or rest
    local token_l = token:lower()

    -- Without nct, server/client sliding window breaks our one-shot codec.
    if not token_l:find("client_no_context_takeover", 1, true)
        or not token_l:find("server_no_context_takeover", 1, true) then
        return nil
    end

    local client_bits, server_bits = 15, 15

    for param in token:gmatch(";([^;]+)") do
        local p = param:match("^%s*(.-)%s*$") or ""
        local name, val = p:match("^([^=]+)=(.*)$")
        if not name then
            name = p
            val = nil
        end
        name = (name or ""):lower():gsub("%s+", "")
        if val then
            val = val:match("^%s*\"?(.-)\"?%s*$") or val
        end
        if name == "client_max_window_bits" then
            if val and val ~= "" then
                local n = tonumber(val)
                if n and n >= 8 and n <= 15 then client_bits = n end
            end
        elseif name == "server_max_window_bits" then
            if val and val ~= "" then
                local n = tonumber(val)
                if n and n >= 8 and n <= 15 then server_bits = n end
            end
        end
    end

    return {
        enabled = true,
        client_bits = pmd_clamp_bits(client_bits),
        server_bits = pmd_clamp_bits(server_bits),
    }
end

local function pmd_from_http_response(response)
    if type(response) ~= "string" then return nil end
    for line in response:gmatch("[^\r\n]+") do
        local name, value = line:match("^([^:]+):%s*(.*)$")
        if name and name:lower() == "sec-websocket-extensions" then
            return pmd_parse_accept(value)
        end
    end
    return nil
end

local function pmd_maybe_decompress(pmd, frame)
    if not frame then return frame end
    if not frame.rsv1 then return frame end
    if not pmd or not pmd.enabled then
        return nil, "unexpected rsv1 without permessage-deflate"
    end
    local plain = pmd_inflate_payload(pmd, frame.payload)
    if plain == nil then
        return nil, "permessage-deflate inflate failed"
    end
    frame.payload = plain
    frame.rsv1 = false
    return frame
end

local function pmd_encode_data_frame(pmd, data, opcode)
    opcode = opcode or 0x1
    if pmd and pmd.enabled then
        local compressed = pmd_deflate_payload(pmd, data)
        if compressed then
            return ws_encode_frame(compressed, opcode, true)
        end
    end
    return ws_encode_frame(data, opcode, false)
end

local function parse_remote_url(base_url)
    if type(base_url) ~= "string" or base_url == "" then return nil end
    local scheme, hostport, path = base_url:match("^(https?)://([^/]+)(.*)$")
    if not scheme then return nil end
    local host, port = hostport:match("^([^:]+):(%d+)$")
    if not host then
        host = hostport
        port = (scheme == "https") and 443 or 80
    else
        port = tonumber(port)
    end
    if path == "" or not path then path = "" end
    path = path:gsub("/$", "")
    return {
        scheme = scheme,
        host = host,
        port = port,
        path_prefix = path,
        ssl = (scheme == "https"),
        ws_scheme = (scheme == "https") and "wss" or "ws",
    }
end

-- Format tcpd disconnect/connect errors for logs and last_error (reason may be table).
local function format_conn_err(reason)
    if reason == nil then return "nil" end
    local t = type(reason)
    if t == "string" then
        return reason ~= "" and reason or "(empty string)"
    end
    if t == "number" or t == "boolean" then
        return tostring(reason)
    end
    if t == "table" then
        local ok, enc = pcall(json.encode, reason)
        if ok and type(enc) == "string" and enc ~= "" then
            return enc
        end
        local parts = {}
        for k, v in pairs(reason) do
            table.insert(parts, tostring(k) .. "=" .. tostring(v))
        end
        if #parts > 0 then
            return "{" .. table.concat(parts, ",") .. "}"
        end
        return "{}"
    end
    return t .. ":" .. tostring(reason)
end

-- Drain OpenSSL error queue (tcpd often reports bare "unknown error" on SSL).
local function openssl_error_queue_dump()
    local ok, openssl = pcall(require, "openssl")
    if not ok or type(openssl) ~= "table" then
        return nil
    end
    local errors = openssl.errors
    if type(errors) == "function" then
        local ok2, list = pcall(errors)
        if ok2 and type(list) == "table" and #list > 0 then
            local parts = {}
            for i = 1, math.min(#list, 8) do
                parts[i] = tostring(list[i])
            end
            return table.concat(parts, " | ")
        end
        if ok2 and type(list) == "string" and list ~= "" then
            return list
        end
    end
    -- Some builds expose error() as a pop-one API.
    local errf = openssl.error
    if type(errf) == "function" then
        local parts = {}
        for _ = 1, 8 do
            local ok2, e = pcall(errf)
            if not ok2 or e == nil or e == false or e == "" then break end
            table.insert(parts, tostring(e))
        end
        if #parts > 0 then return table.concat(parts, " | ") end
    end
    return nil
end

local function ssl_verify_peer_from_env()
    -- Align with fan.http SSL_SKIP_VERIFY: 1/true skips peer verify for hands TLS.
    local v = os.getenv("SSL_SKIP_VERIFY") or os.getenv("REMOTE_HANDS_SSL_SKIP_VERIFY")
    if v == "1" or v == "true" or v == "TRUE" or v == "yes" then
        return 0
    end
    return 1
end

-- Coroutine-friendly TCP client wrapper around fan.tcpd callbacks.
local function resolve_cainfo(configured)
    local candidates = json.array()
    if type(configured) == "string" and configured ~= "" then
        table.insert(candidates, configured)
    end
    local ok_ca, ssl_ca = pcall(require, "ssl_ca")
    if ok_ca and type(ssl_ca) == "table" and type(ssl_ca.get_effective_cainfo) == "function" then
        local effective = ssl_ca.get_effective_cainfo()
        if type(effective) == "string" and effective ~= "" then
            table.insert(candidates, effective)
        end
    end
    table.insert(candidates, "/etc/ssl/certs/ca-certificates.crt")
    table.insert(candidates, "/etc/ssl/cert.pem")
    table.insert(candidates, "/etc/pki/tls/certs/ca-bundle.crt")
    table.insert(candidates, (WORKDIR or "") .. "cacert.pem")
    for _, path in ipairs(candidates) do
        if lfs.attributes(path, "mode") == "file" then
            return path
        end
    end
    return nil
end

local function tcp_connect(host, port, opts)
    opts = opts or {}
    local connect_co = coroutine.running()
    if not connect_co then
        return nil, "tcp_connect must run inside a coroutine"
    end

    local state = {
        conn = nil,
        buf = "",
        closed = false,
        close_reason = nil,
        wait_co = nil,
        connected = false,
        connect_err = nil,
        connect_done = false,
        connect_timed_out = false,
    }
    local tag = opts.log_tag or "tcp"
    local use_ssl = opts.ssl and true or false
    local ssl_host = opts.ssl_host or host
    local connect_timeout = tonumber(opts.connect_timeout) or CONNECT_TIMEOUT_SEC
    if connect_timeout < 1 then connect_timeout = 1 end
    print(string.format(
        "[remote_hands_client] %s connect begin host=%s port=%s ssl=%s ssl_host=%s timeout=%ss",
        tag, tostring(host), tostring(port), tostring(use_ssl), tostring(ssl_host),
        tostring(connect_timeout)
    ))

    local function wake_reader()
        local w = state.wait_co
        if w then
            state.wait_co = nil
            local ok, err = coroutine.resume(w)
            if not ok then
                print("[remote_hands_client] resume error: " .. tostring(err))
            end
        end
    end

    local function finish_connect(ok)
        if state.connect_done then return end
        state.connect_done = true
        state.connect_ok = ok and true or false
        local co = connect_co
        if not co then return end
        -- If callback runs synchronously inside tcpd.connect, do not resume self.
        if coroutine.running() == co then
            return
        end
        connect_co = nil
        local rok, err = coroutine.resume(co, state.connect_ok)
        if not rok then
            print("[remote_hands_client] connect resume error: " .. tostring(err))
        end
    end

    local params = {
        host = host,
        port = port,
        onconnected = function(self)
            if state.connect_timed_out or state.connect_done then
                -- Late success after timeout: drop the socket so we do not leak a
                -- half-used connection while worker_loop already moved on.
                pcall(function() self:close() end)
                return
            end
            state.connected = true
            state.conn = self
            print(string.format(
                "[remote_hands_client] %s onconnected host=%s port=%s ssl=%s",
                tag, tostring(host), tostring(port), tostring(use_ssl)
            ))
            finish_connect(true)
        end,
        onread = function(self, data)
            if type(data) == "string" and #data > 0 then
                state.buf = state.buf .. data
            end
            wake_reader()
        end,
        ondisconnected = function(self, reason)
            state.closed = true
            local detail = format_conn_err(reason)
            state.close_reason = detail
            print(string.format(
                "[remote_hands_client] %s ondisconnected host=%s port=%s ssl=%s connected=%s reason_type=%s reason=%s",
                tag, tostring(host), tostring(port), tostring(use_ssl),
                tostring(state.connected), type(reason), detail
            ))
            if not state.connected then
                if not state.connect_err then
                    state.connect_err = detail
                end
                finish_connect(false)
            else
                wake_reader()
            end
        end,
    }
    -- tcpd only applies read/write timeouts inside conn:send (not at connect time).
    -- With presend we arm write_timeout so a black-holed SYN/TLS can BEV_EVENT_TIMEOUT.
    -- Do NOT set a short read_timeout here: it would stick for the whole session and
    -- fight app-level idle (90s) / soft-wake. Upgrade read uses Lua deadline instead.
    local write_timeout = tonumber(opts.write_timeout)
    if (not write_timeout or write_timeout <= 0)
        and type(opts.presend) == "string" and opts.presend ~= "" then
        write_timeout = connect_timeout
    end
    if opts.read_timeout and opts.read_timeout > 0 then
        params.read_timeout = opts.read_timeout
    end
    if write_timeout and write_timeout > 0 then
        params.write_timeout = write_timeout
    end
    if use_ssl then
        params.ssl = true
        params.ssl_host = ssl_host
        -- Host uses bare fan.tcpd (not site-sandbox wrap). Match fan.http / connector:
        -- without cainfo, tcpd may fail peer verify with bare "unknown error".
        local okc, cfg = pcall(require, "config")
        if not okc or type(cfg) ~= "table" then cfg = nil end
        if not opts.cainfo then
            params.cainfo = resolve_cainfo(cfg and cfg.cainfo)
        else
            params.cainfo = resolve_cainfo(opts.cainfo)
        end
        if not params.cainfo then
            print(string.format(
                "[remote_hands_client] %s no CA bundle found; keeping TLS verification enabled",
                tag
            ))
        end
        params.capath = opts.capath or (cfg and cfg.capath) or nil
        -- tcpd defaults verify_peer=1; SSL_SKIP_VERIFY=1 skips peer verify.
        local vpeer = opts.ssl_verifypeer
        if vpeer == nil then
            vpeer = ssl_verify_peer_from_env()
        end
        params.ssl_verifypeer = tonumber(vpeer) or 1
        params.ssl_verifyhost = opts.ssl_verifyhost
        if params.ssl_verifyhost == nil then
            params.ssl_verifyhost = params.ssl_verifypeer
        end
        print(string.format(
            "[remote_hands_client] %s ssl opts verifypeer=%s verifyhost=%s cainfo=%s",
            tag, tostring(params.ssl_verifypeer), tostring(params.ssl_verifyhost),
            tostring(params.cainfo or "-")
        ))
        -- Clear stale OpenSSL errors before connect so a dump after fail is meaningful.
        pcall(openssl_error_queue_dump)
    end

    local conn = tcpd.connect(params)
    if not conn then
        local sslq = use_ssl and openssl_error_queue_dump() or nil
        print(string.format(
            "[remote_hands_client] %s tcpd.connect returned nil host=%s port=%s ssl=%s openssl=%s",
            tag, tostring(host), tostring(port), tostring(use_ssl), tostring(sslq or "-")
        ))
        return nil, "tcpd.connect returned nil" .. (sslq and ("; openssl=" .. sslq) or "")
    end
    state.conn = conn

    -- Like fan.connector tcp presend: queue bytes while CONNECTING so send() applies
    -- bufferevent timeouts. Non-empty required (tcpd_conn_send rejects len==0).
    local presend = opts.presend
    if type(presend) == "string" and #presend > 0 then
        print(string.format(
            "[remote_hands_client] %s presend bytes=%s write_timeout=%s",
            tag, tostring(#presend), tostring(params.write_timeout or "-")
        ))
        local ok_ps, ps_err = pcall(function() conn:send(presend) end)
        if not ok_ps then
            print(string.format(
                "[remote_hands_client] %s presend failed: %s", tag, tostring(ps_err)
            ))
        end
    end

    -- Hard deadline (Lua): covers DNS hang / cases where write_timeout never arms.
    -- Complements tcpd write_timeout from presend; first to fire wins.
    coroutine.wrap(function()
        fan.sleep(connect_timeout)
        if state.connect_done then return end
        state.connect_timed_out = true
        state.connect_err = string.format("connect timeout after %ss", tostring(connect_timeout))
        print(string.format(
            "[remote_hands_client] %s connect timeout host=%s port=%s ssl=%s after=%ss",
            tag, tostring(host), tostring(port), tostring(use_ssl), tostring(connect_timeout)
        ))
        pcall(function()
            if state.conn then state.conn:close() end
        end)
        finish_connect(false)
    end)()

    -- Wait for onconnected / ondisconnected / connect timeout
    local ok_conn
    if state.connect_done then
        ok_conn = state.connect_ok
    else
        ok_conn = coroutine.yield()
    end
    connect_co = nil
    if not ok_conn or (state.closed and not state.connected) or state.connect_timed_out then
        local err = state.connect_err or state.close_reason or "connect failed"
        if state.connect_timed_out and not tostring(err):find("timeout", 1, true) then
            err = string.format("connect timeout after %ss", tostring(connect_timeout))
        end
        if use_ssl then
            local sslq = openssl_error_queue_dump()
            if sslq then
                err = tostring(err) .. "; openssl=" .. sslq
            end
        end
        print(string.format(
            "[remote_hands_client] %s connect failed host=%s port=%s ssl=%s err=%s",
            tag, tostring(host), tostring(port), tostring(use_ssl), tostring(err)
        ))
        pcall(function() if state.conn then state.conn:close() end end)
        return nil, err
    end
    print(string.format(
        "[remote_hands_client] %s connect ok host=%s port=%s ssl=%s",
        tag, tostring(host), tostring(port), tostring(use_ssl)
    ))

    local client = {}

    function client:send(buf)
        if state.closed or not state.conn then return nil, "closed" end
        if type(buf) ~= "string" or buf == "" then return 0 end
        local sent, err = state.conn:send(buf)
        if sent == nil and err ~= nil then return nil, err end
        return #buf
    end

    function client:close()
        if state.closed then return end
        state.closed = true
        pcall(function()
            if state.conn then state.conn:close() end
        end)
        wake_reader()
    end

    function client:is_closed()
        return state.closed
    end

    -- Soft wake: nudge a blocked read_some() to return "" (no data, still open),
    -- so the caller can run periodic ping / idle-timeout checks.
    function client:wake()
        if state.closed then return end
        wake_reader()
    end

    -- Block until data is available. Returns:
    --   non-empty string        -> data
    --   "" (empty string), nil  -> soft wake (still connected, no data yet)
    --   nil, reason             -> connection closed
    function client:read_some()
        if #state.buf > 0 then
            local out = state.buf
            state.buf = ""
            return out
        end
        if state.closed then return nil, state.close_reason or "closed" end
        state.wait_co = coroutine.running()
        coroutine.yield()
        if #state.buf > 0 then
            local out = state.buf
            state.buf = ""
            return out
        end
        if state.closed then return nil, state.close_reason or "closed" end
        -- Woken without data and not closed: soft tick.
        return ""
    end

    -- Push leftover bytes back to the front of the buffer.
    function client:unread(chunk)
        if type(chunk) == "string" and chunk ~= "" then
            state.buf = chunk .. state.buf
        end
    end

    return client
end

-- Read HTTP response headers. Soft-wake empty reads are ignored (still open).
-- opts.timeout (sec): hard deadline; caller should also close() on timeout so a
-- blocked read_some() unblocks. Returns nil, err on close/timeout/overflow.
local function read_http_response(client, opts)
    opts = opts or {}
    local timeout = tonumber(opts.timeout)
    local deadline = nil
    if timeout and timeout > 0 then
        deadline = utils.gettime() + timeout
    end
    local buf = ""
    while true do
        if deadline and utils.gettime() >= deadline then
            return nil, string.format("http response timeout after %ss", tostring(timeout))
        end
        local chunk, err = client:read_some()
        if not chunk then return nil, err end
        -- Soft wake (empty string): no data yet; re-check deadline and wait again.
        if chunk == "" then
            goto continue
        end
        buf = buf .. chunk
        local endpos = buf:find("\r\n\r\n", 1, true)
        if endpos then
            return buf:sub(1, endpos + 3), buf:sub(endpos + 4)
        end
        if #buf > 65536 then return nil, "http header too large" end
        ::continue::
    end
end

local function read_ws_frame(client, initial_buf)
    local buf = initial_buf or ""
    while true do
        local frame = ws_decode_frame(buf)
        if frame then
            return frame, buf:sub(frame.total_len + 1)
        end
        local chunk, err = client:read_some()
        if not chunk then return nil, err end
        if chunk == "" then
            -- Soft wake (no data, still connected): bubble a tick so the caller can
            -- run ping / idle-timeout, preserving any partial frame accumulated.
            return nil, buf, true
        end
        buf = buf .. chunk
        if #buf > 8 * 1024 * 1024 then return nil, "frame too large" end
    end
end

local function is_valid_frame(msg)
    return type(msg) == "table"
        and type(msg.v) == "number"
        and type(msg.type) == "string"
        and msg.type ~= ""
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

local function worker_set_status(w, status, err)
    w.status = status
    w.last_error = err
    w.updated_at = now_sec()
end

local function run_session(w)
    local base = w.remote_base_url
    local info = parse_remote_url(base)
    if not info then
        local msg = "invalid remote_base_url: " .. tostring(base)
        print("[remote_hands_client] " .. msg .. " local_slug=" .. tostring(w.local_slug))
        worker_set_status(w, "error", msg)
        return false
    end

    print(string.format(
        "[remote_hands_client] session connect local_slug=%s remote_slug=%s base=%s host=%s port=%s ssl=%s path_prefix=%s",
        tostring(w.local_slug), tostring(w.remote_slug), tostring(base),
        tostring(info.host), tostring(info.port), tostring(info.ssl), tostring(info.path_prefix)
    ))

    -- Build WS upgrade first and presend on connect (fan.connector style): tcpd only
    -- applies write_timeout inside send(); queueing upgrade while CONNECTING arms it.
    local key = generate_ws_key()
    local ws_path = info.path_prefix .. "/_api/remote-hands/ws"
    -- Host header: omit default ports (match common reverse-proxy expectations).
    local host_hdr = info.host
    if not ((info.ssl and info.port == 443) or ((not info.ssl) and info.port == 80)) then
        host_hdr = info.host .. ":" .. tostring(info.port)
    end
    local ext_hdr = ""
    -- Keep compression enabled for the outer hands connection by default.
    -- Set REMOTE_HANDS_WS_PMD=0 to disable it for compatibility diagnostics.
    local pmd_offer = zlib and os.getenv("REMOTE_HANDS_WS_PMD") ~= "0"
    if pmd_offer then
        -- Require independent messages (matches one-shot zlib codec).
        ext_hdr = "Sec-WebSocket-Extensions: permessage-deflate"
            .. "; client_no_context_takeover; server_no_context_takeover"
            .. "; client_max_window_bits\r\n"
    end
    local upgrade = string.format(
        "GET %s HTTP/1.1\r\n" ..
        "Host: %s\r\n" ..
        "Upgrade: websocket\r\n" ..
        "Connection: Upgrade\r\n" ..
        "Sec-WebSocket-Key: %s\r\n" ..
        "Sec-WebSocket-Version: 13\r\n" ..
        "%s" ..
        "Authorization: Device %s\r\n" ..
        "\r\n",
        ws_path, host_hdr, key, ext_hdr, w.device_token
    )
    print(string.format(
        "[remote_hands_client] hands upgrade presend local_slug=%s path=%s Host=%s pmd_offer=%s connect_timeout=%ss upgrade_timeout=%ss",
        tostring(w.local_slug), ws_path, host_hdr, pmd_offer and "1" or "0",
        tostring(CONNECT_TIMEOUT_SEC), tostring(UPGRADE_TIMEOUT_SEC)
    ))

    local client, cerr = tcp_connect(info.host, info.port, {
        ssl = info.ssl,
        ssl_host = info.host,
        log_tag = "hands/" .. tostring(w.local_slug or "?"),
        connect_timeout = CONNECT_TIMEOUT_SEC,
        write_timeout = CONNECT_TIMEOUT_SEC,
        presend = upgrade,
    })
    if not client then
        local msg = string.format(
            "tcp connect failed host=%s port=%s ssl=%s base=%s err=%s",
            tostring(info.host), tostring(info.port), tostring(info.ssl),
            tostring(base), tostring(cerr)
        )
        print("[remote_hands_client] " .. msg .. " local_slug=" .. tostring(w.local_slug))
        worker_set_status(w, "error", msg)
        return false
    end
    w.client = client

    -- Soft-wake for upgrade read + handshake + online (half-open / silent peers).
    coroutine.wrap(function()
        while not w.stop and not client:is_closed() do
            fan.sleep(WAKE_TICK_SEC)
            if w.stop or client:is_closed() then break end
            pcall(function() client:wake() end)
        end
    end)()

    -- Upgrade already presend. Soft-wake + deadline in read_http_response; on
    -- timeout/close path we close so a blocked read_some always unblocks.
    local response, remaining = read_http_response(client, { timeout = UPGRADE_TIMEOUT_SEC })
    if not response or not response:find("101") then
        local status_line = type(response) == "string" and response:match("^[^\r\n]+") or nil
        local head = type(response) == "string" and response:sub(1, 300) or tostring(remaining or "")
        local msg = string.format(
            "websocket upgrade failed local_slug=%s path=%s status=%s head=%s",
            tostring(w.local_slug), ws_path, tostring(status_line or remaining), head
        )
        print("[remote_hands_client] " .. msg)
        pcall(client.close, client)
        w.client = nil
        worker_set_status(w, "error", msg)
        return false
    end
    if type(remaining) ~= "string" then remaining = "" end

    local pmd = pmd_from_http_response(response)
    print(string.format(
        "[remote_hands_client] hands upgrade 101 local_slug=%s path=%s pmd=%s",
        tostring(w.local_slug), ws_path, pmd and "1" or "0"
    ))
    worker_set_status(w, "handshaking", nil)

    -- Frame 1 from server: raw objectbuf.encode(samples), no envelope, no symbol.
    -- Soft ticks bubble up; deadline aborts a stuck handshake.
    local frame1, rem1
    do
        local deadline = now_sec() + 30
        while true do
            local is_tick
            frame1, rem1, is_tick = read_ws_frame(client, remaining)
            if is_tick then
                remaining = rem1 or ""
                if now_sec() > deadline then
                    frame1, rem1 = nil, "samples wait timeout"
                    break
                end
            else
                break
            end
        end
    end
    if frame1 then
        local f, ferr = pmd_maybe_decompress(pmd, frame1)
        if not f then
            local msg = "samples frame decompress: " .. tostring(ferr)
            print("[remote_hands_client] " .. msg)
            pcall(client.close, client)
            w.client = nil
            worker_set_status(w, "error", msg)
            return false
        end
        frame1 = f
    end
    if not frame1 or frame1.opcode ~= WS_OPCODE_BINARY then
        local msg = string.format(
            "missing samples frame local_slug=%s opcode=%s rem_err=%s",
            tostring(w.local_slug),
            frame1 and tostring(frame1.opcode) or "nil",
            tostring(rem1)
        )
        print("[remote_hands_client] " .. msg)
        pcall(client.close, client)
        w.client = nil
        worker_set_status(w, "error", msg)
        return false
    end
    remaining = rem1 or ""

    local samples, serr = decode_msg(frame1.payload, nil)
    if type(samples) ~= "table" then
        pcall(client.close, client)
        w.client = nil
        worker_set_status(w, "error", "samples decode failed: " .. tostring(serr))
        return false
    end
    local sym, sym_err = RemoteHands.build_symbol_from_samples(samples)
    if not sym and sym_err ~= "symbol unavailable" then
        pcall(client.close, client)
        w.client = nil
        worker_set_status(w, "error", "symbol build failed: " .. tostring(sym_err))
        return false
    end

    -- Older native objectbuf builds may not expose symbol(). In that case
    -- continue with plain objectbuf frames; the samples frame still keeps the
    -- handshake shape compatible and newer builds retain symbol compression.

    -- All subsequent frames use the server-provided samples symbol.
    -- Serialize sends: slug_proxy runs in side coroutines and may emit concurrently.
    local send_q = {}
    local send_draining = false
    local function send_table(msg)
        if type(msg) ~= "table" then return end
        table.insert(send_q, msg)
        if send_draining then return end
        send_draining = true
        while #send_q > 0 do
            local m = table.remove(send_q, 1)
            local bin = encode_msg(m, sym)
            local ok_send, send_result, send_err = pcall(client.send, client, pmd_encode_data_frame(pmd, bin, WS_OPCODE_BINARY))
            if not ok_send or send_result == nil then
                print("[remote_hands_client] hands send failed type=" .. tostring(m.type) .. " err=" .. tostring(send_err or send_result))
                send_q = {}
                break
            end
        end
        send_draining = false
    end

    local hello = {
        v = PROTOCOL_V,
        type = "hello",
        id = "h_" .. tostring(now_sec()) .. "_" .. tostring(math.random(1000, 9999)),
        device_token = w.device_token,
        local_slug = w.local_slug,
        remote_slug = w.remote_slug,
        protocol_min = PROTOCOL_V,
        protocol_max = PROTOCOL_V,
        client = { product = "luan-hands", version = "1" },
    }
    send_table(hello)

    local ready = false
    local last_rx = now_sec()
    local last_ping = now_sec()

    while not w.stop and not client:is_closed() do
        local tnow = now_sec()
        if ready and (tnow - last_ping) >= APP_PING_INTERVAL_SEC then
            send_table({
                v = PROTOCOL_V,
                type = "ping",
                id = "cp_" .. tostring(tnow),
                ts = tnow,
            })
            last_ping = tnow
        end
        if (tnow - last_rx) > RECV_IDLE_TIMEOUT_SEC then
            worker_set_status(w, "error", "idle timeout")
            break
        end

        local frame, rem_or_err, is_tick = read_ws_frame(client, remaining)
        if is_tick then
            -- Soft wake: no data, still connected. Keep partial buffer; do NOT
            -- refresh last_rx or a silent peer would never trip idle timeout.
            remaining = rem_or_err or ""
            goto continue
        end
        if not frame then
            worker_set_status(w, "error", rem_or_err or "connection closed")
            break
        end
        remaining = rem_or_err or ""
        last_rx = now_sec()

        if frame.opcode == WS_OPCODE_CLOSE then
            worker_set_status(w, "disconnected", "remote closed")
            break
        end
        if frame.opcode ~= WS_OPCODE_BINARY then
            goto continue
        end

        do
            local f, ferr = pmd_maybe_decompress(pmd, frame)
            if not f then
                worker_set_status(w, "error", ferr or "pmd decompress")
                break
            end
            frame = f
        end

        local msg, derr = decode_msg(frame.payload, sym)
        if not msg or not is_valid_frame(msg) then
            worker_set_status(w, "error", derr or "invalid frame")
            break
        end

        local typ = msg.type
        if typ == "hello_ack" then
            if msg.ok == true then
                ready = true
                w.ready = true
                if type(msg.limits) == "table" then
                    w.limits = msg.limits
                    local mr = tonumber(msg.limits.max_result_bytes)
                    if mr and mr > 0 then w.max_result_bytes = mr end
                    local pc = tonumber(msg.limits.proxy_chunk_bytes)
                    if pc and pc > 0 then w.proxy_chunk_bytes = pc end
                    local mt = tonumber(msg.limits.max_total_result_bytes)
                    if mt and mt > 0 then w.max_total_result_bytes = mt end
                    local cc = tonumber(msg.limits.chat_event_chunk_bytes)
                    if cc and cc > 0 then w.chat_event_chunk_bytes = cc end
                end
                worker_set_status(w, "online", nil)
                w.connected_at = now_sec()
            else
                worker_set_status(w, "error", "hello_ack not ok")
                w.stop = true
                break
            end
        elseif typ == "error" then
            local code = msg.error and msg.error.code
            local message = msg.error and msg.error.message
            worker_set_status(w, "error", tostring(code or "error") .. ": " .. tostring(message or ""))
            if code == "AUTH" or code == "UNBOUND" then
                -- Binding revoked or token invalid; drop durable credentials.
                pcall(persist_remove, w.local_slug)
                w.stop = true
            elseif code == "SUPERSEDED" then
                -- Another worker took over; keep durable spec (desired still true) but stop this loop.
                w.stop = true
            end
            break
        elseif typ == "ping" then
            send_table({
                v = PROTOCOL_V,
                type = "pong",
                id = msg.id,
                ts = now_sec(),
            })
        elseif typ == "pong" then
            -- ok
        elseif typ == "unbind" then
            worker_set_status(w, "unbound", msg.reason or "unbind")
            -- Remote revoked binding; drop durable credentials so restore will not reconnect.
            pcall(persist_remove, w.local_slug)
            w.stop = true
            break
        elseif typ == "token_rotate" then
            -- Remote issued a new device_token; adopt, persist, and ack.
            local new_tok = msg.device_token
            if type(new_tok) == "string" and new_tok ~= "" then
                w.device_token = new_tok
                w.token_hash = hash_secret(new_tok)
                pcall(persist_update_token, w.local_slug, new_tok)
                send_table({
                    v = PROTOCOL_V,
                    type = "token_rotate_ack",
                    id = msg.id,
                    ok = true,
                })
            else
                send_table({
                    v = PROTOCOL_V,
                    type = "token_rotate_ack",
                    id = msg.id,
                    ok = false,
                })
            end
        elseif typ == "slug_proxy" then
            -- Run off the WSS read loop so long-lived chat SSE (connect) does not
            -- block ping/pong or concurrent proxy requests.
            local proxy_msg = msg
            coroutine.wrap(function()
                local frames = M.execute_slug_proxy(w, proxy_msg, send_table)
                if type(frames) == "table" then
                    for _, fr in ipairs(frames) do
                        send_table(fr)
                    end
                end
            end)()
        elseif typ == "slug_chat_open" then
            local open_msg = msg
            coroutine.wrap(function()
                M.execute_slug_chat_open(w, open_msg, send_table)
            end)()
        elseif typ == "slug_chat_up" then
            M.execute_slug_chat_up(w, msg)
        elseif typ == "slug_chat_close" then
            M.execute_slug_chat_close(w, msg)
        end

        ::continue::
    end

    -- Tear down any local chat tunnels bound to this hands session.
    do
        local tunnels = w.chat_tunnels
        if type(tunnels) == "table" then
            for id, t in pairs(tunnels) do
                if type(t) == "table" then
                    t.stop = true
                    if t.client then
                        pcall(t.client.close, t.client)
                        t.client = nil
                    end
                end
                tunnels[id] = nil
            end
        end
    end

    w.ready = false
    pcall(client.close, client)
    w.client = nil
    return ready
end

local function worker_loop(w)
    local backoff = 1
    worker_set_status(w, "starting", nil)
    while not w.stop do
        local ok, err = pcall(run_session, w)
        if w.stop then break end
        if not ok then
            worker_set_status(w, "error", tostring(err))
        end
        if w.stop then break end
        if w.status == "unbound" then break end
        if w.last_error and tostring(w.last_error):find("^AUTH") then break end
        if w.last_error and tostring(w.last_error):find("UNBOUND") then break end
        if w.connected_at and (now_sec() - (w.connected_at or 0)) > 30 then
            backoff = 1
        end
        print(string.format(
            "[remote_hands_client] worker reconnect local_slug=%s next_in=%ss last_error=%s",
            tostring(w.local_slug), tostring(backoff), tostring(w.last_error or "")
        ))
        worker_set_status(w, "reconnecting", w.last_error)
        fan.sleep(backoff)
        backoff = math.min(MAX_BACKOFF_SEC, backoff * 2)
        if backoff < 1 then backoff = 1 end
    end
    if w.status ~= "unbound" and w.status ~= "stopped" then
        worker_set_status(w, "stopped", w.last_error)
    end
    w.running = false
end

---------------------------------------------------------------------------
-- slug_proxy local execution (any site sub-API under /_api/sites/{local}/…)
---------------------------------------------------------------------------

local function proxy_result(id, ok, status, headers, body, err_code, err_msg, chunk, done)
    local r = {
        v = PROTOCOL_V,
        type = "slug_proxy_result",
        id = id,
        ok = ok and true or false,
        status = status or (ok and 200 or 500),
        headers = headers,
        body = body,
        chunk = chunk and true or false,
        done = (done == nil) and true or (done and true or false),
    }
    if not ok and err_code then
        r.error = { code = err_code, message = err_msg or "" }
    end
    return r
end

-- Default-allow any site sub-API path (must start with /, no "..", not bare "/").
local function is_api_path(path)
    if type(path) ~= "string" or path == "" then return false end
    local path_only = path:match("^([^?]*)") or path
    if path_only == "" or path_only == "/" then return false end
    if path_only:sub(1, 1) ~= "/" then return false end
    if path_only:find("%.%.") then return false end
    return true
end

local function is_chat_path(path)
    if type(path) ~= "string" then return false end
    local path_only = path:match("^([^?]*)") or path
    return path_only == "/chat"
        or path_only == "/chat/stop"
        or path_only == "/chat/tool_result"
end

local function is_static_path(path)
    if type(path) ~= "string" or path == "" then return false end
    local path_only = path:match("^([^?]*)") or path
    if path_only:find("%.%.") then return false end
    if path_only:sub(1, 1) ~= "/" then return false end
    return true
end

-- Returns list of result frames (multi-chunk for SSE).
-- send_fn(frame) optional: when set, stream frames immediately (preferred for SSE).
function M.execute_slug_proxy(w, msg, send_fn)
    local id = msg and msg.id
    if type(id) ~= "string" or id == "" then
        return { proxy_result("px_bad", false, 400, nil, nil, "PROTOCOL", "missing id") }
    end
    if type(msg.path) ~= "string" or msg.path == "" or msg.path:sub(1, 1) ~= "/" then
        return { proxy_result(id, false, 400, nil, nil, "PROXY_PATH", "path must start with /") }
    end
    local scope = msg.scope or "api"
    if scope ~= "api" and scope ~= "static" then
        return { proxy_result(id, false, 501, nil, nil, "PROXY_PATH", "scope must be api or static") }
    end
    if scope == "api" and not is_api_path(msg.path) then
        return { proxy_result(id, false, 400, nil, nil, "PROXY_PATH", "path must be a site sub-API (not bare /)") }
    end
    if scope == "static" and not is_static_path(msg.path) then
        return { proxy_result(id, false, 400, nil, nil, "PROXY_PATH", "invalid static path") }
    end
    if type(w.local_slug) ~= "string" or w.local_slug == "" then
        return { proxy_result(id, false, 500, nil, nil, "INTERNAL", "local_slug missing") }
    end
    if w.user_id then
        local kind = RemoteHands.get_site_kind(w.user_id, w.local_slug)
        if RemoteHands.is_proxy_kind(kind) then
            return { proxy_result(id, false, 400, nil, nil, "PROXY_PATH", "local_slug is proxy") }
        end
    end
    if type(w.user_token) ~= "string" or w.user_token == "" then
        return { proxy_result(id, false, 401, nil, nil, "AUTH", "client user_token missing") }
    end

    local method = (type(msg.method) == "string" and msg.method:upper()) or "GET"
    local port = os.getenv("SERVICE_PORT") or "8080"
    local url
    if scope == "static" then
        -- Public site path on local host: /{local_slug}/...
        local path_part = msg.path
        if path_part == "/" then path_part = "/" end
        url = "http://127.0.0.1:" .. port .. "/" .. w.local_slug .. path_part
    else
        url = "http://127.0.0.1:" .. port .. "/_api/sites/" .. w.local_slug .. msg.path
    end
    local headers = {
        ["Authorization"] = "Bearer " .. w.user_token,
        ["Accept"] = scope == "static" and "*/*" or "application/json",
    }
    if type(msg.headers) == "table" then
        for k, v in pairs(msg.headers) do
            if type(k) == "string" and type(v) == "string" then
                local lk = k:lower()
                if lk == "content-type" or lk == "accept" or lk == "range"
                    or lk == "if-none-match" or lk == "if-modified-since" or lk == "if-range" then
                    headers[k] = v
                end
            end
        end
    end

    local timeout = tonumber(msg.timeout_sec) or 120
    if timeout < 1 then timeout = 1 end
    if timeout > 300 then timeout = 300 end

    -- Stream only long-lived chat SSE, not history/tool_result/stop snapshots.
    -- history uses POST {"history":true} and must stay a single JSON frame.
    local path_only = msg.path:match("^([^?]*)") or msg.path
    local want_stream = false
    if scope == "api" and path_only == "/chat" then
        local accept = headers["Accept"] or headers["accept"] or ""
        local body_s = ""
        if type(msg.body) == "string" then body_s = msg.body end
        if type(accept) == "string" and accept:find("text/event-stream", 1, true) then
            want_stream = true
        elseif body_s:find('"connect"%s*:%s*true') then
            want_stream = true
        end
    end

    local arg = {
        url = url,
        headers = headers,
        timeout = timeout,
        conntimeout = math.min(30, timeout),
        cookiejar = "/dev/null",
        follow_redirects = false,
    }
    if method ~= "GET" and method ~= "HEAD" then
        arg.body = msg.body
        if type(arg.body) ~= "string" then arg.body = arg.body and tostring(arg.body) or "" end
    end

    local frames = {}
    local status_code = 200
    local out_headers = {}

    local function emit(frame)
        if type(send_fn) == "function" then
            pcall(send_fn, frame)
            return true
        end
        table.insert(frames, frame)
        return false
    end

    if want_stream then
        -- Stream SSE via onreceive; emit multi-chunk slug_proxy_result mid-flight.
        -- Slice large onreceive buffers so objectbuf/hands frames stay under max_result_bytes
        -- (a final "done" with full messages can be hundreds of KB).
        local stream_chunk_sz = tonumber(w.proxy_chunk_bytes) or PROXY_CHUNK_BYTES
        local stream_max = tonumber(w.max_result_bytes) or MAX_RESULT_BYTES
        if stream_chunk_sz > stream_max then stream_chunk_sz = stream_max end
        if stream_chunk_sz < 1024 then stream_chunk_sz = 1024 end
        arg.onheader = function(h)
            if type(h) == "table" then
                status_code = tonumber(h.responseCode) or tonumber(h.status) or status_code
                local ct = h["Content-Type"] or h["content-type"]
                if type(ct) == "string" then out_headers["content-type"] = ct end
            end
        end
        arg.onreceive = function(data)
            if type(data) ~= "string" or data == "" then return end
            local hdrs = next(out_headers) and out_headers or { ["content-type"] = "text/event-stream" }
            local off = 1
            local n = #data
            while off <= n do
                local slice = data:sub(off, off + stream_chunk_sz - 1)
                off = off + stream_chunk_sz
                emit(proxy_result(id, true, status_code, hdrs, slice, nil, nil, true, false))
            end
        end
    end

    local fn = http.get
    if method == "POST" then fn = http.post
    elseif method == "PUT" then fn = http.put
    elseif method == "PATCH" then fn = http.patch
    elseif method == "DELETE" then fn = http.delete
    elseif method == "HEAD" then fn = http.head or http.get
    elseif method ~= "GET" then
        return { proxy_result(id, false, 400, nil, nil, "PROXY_PATH", "unsupported method") }
    end

    local ok_call, r = pcall(fn, arg)
    if not ok_call then
        return { proxy_result(id, false, 500, nil, nil, "INTERNAL", "http call failed: " .. tostring(r)) }
    end
    if not r or r.error then
        return { proxy_result(id, false, 502, nil, nil, "INTERNAL", "http error: " .. tostring(r and r.error)) }
    end

    if want_stream then
        -- Final done frame (empty body); status from response if available.
        local st = tonumber(r.responseCode) or status_code or 200
        local hdrs = { ["content-type"] = out_headers["content-type"] or "text/event-stream" }
        local done_frame = proxy_result(id, true, st, hdrs, "", nil, nil, true, true)
        if emit(done_frame) then
            return {} -- already sent via send_fn
        end
        return frames
    end

    local body = r.body
    if body == nil then body = "" end
    if type(body) ~= "string" then body = tostring(body) end

    local max_frame = tonumber(w.max_result_bytes) or MAX_RESULT_BYTES
    local chunk_sz = tonumber(w.proxy_chunk_bytes) or PROXY_CHUNK_BYTES
    local max_total = tonumber(w.max_total_result_bytes) or MAX_TOTAL_RESULT_BYTES
    if chunk_sz > max_frame then chunk_sz = max_frame end
    if chunk_sz < 1024 then chunk_sz = 1024 end

    if #body > max_total then
        return { proxy_result(id, false, 413, nil, nil, "RESULT_TOO_LARGE", "response exceeds max_total_result_bytes") }
    end

    if type(r.headers) == "table" then
        for _, key in ipairs({"content-type", "content-disposition", "location", "cache-control", "etag", "last-modified", "content-range", "accept-ranges", "expires", "vary"}) do
            local value = r.headers[key]
            if value == nil then
                for name, candidate in pairs(r.headers) do
                    if type(name) == "string" and name:lower() == key then value = candidate; break end
                end
            end
            if type(value) == "string" then
                if key == "location" and scope == "static" then
                    local prefix = "/" .. w.local_slug
                    if value == prefix or value:sub(1, #prefix + 1) == prefix .. "/" then
                        value = "/" .. w.remote_slug .. value:sub(#prefix + 1)
                    end
                end
                out_headers[key] = value
            end
        end
    end
    if not out_headers["content-type"] then
        out_headers["content-type"] = "application/json; charset=utf-8"
    end

    local status = tonumber(r.responseCode) or 200
    -- Small enough for one frame.
    if #body <= max_frame then
        return { proxy_result(id, true, status, out_headers, body, nil, nil, false, true) }
    end

    -- P3: split large body into multi-frame slug_proxy_result (chunk=true).
    local out = {}
    local offset = 1
    local first = true
    while offset <= #body do
        local slice = body:sub(offset, offset + chunk_sz - 1)
        offset = offset + #slice
        local is_last = offset > #body
        local frame = proxy_result(
            id, true, status,
            first and out_headers or nil,
            slice, nil, nil, true, is_last
        )
        first = false
        if emit(frame) then
            -- already sent via send_fn
        else
            table.insert(out, frame)
        end
    end
    if type(send_fn) == "function" then
        return {}
    end
    return out
end

---------------------------------------------------------------------------
-- Chat event tunnel: local site chat WebSocket ↔ hands slug_chat_* frames
---------------------------------------------------------------------------

local function chat_tunnels(w)
    if not w.chat_tunnels then w.chat_tunnels = {} end
    return w.chat_tunnels
end

local function chat_send_ready(send_fn, id, ok, err_code, err_msg)
    local frame = {
        v = PROTOCOL_V,
        type = "slug_chat_ready",
        id = id,
        ok = ok and true or false,
    }
    if not ok then
        frame.error = { code = err_code or "CHAT_TUNNEL", message = err_msg or "" }
    end
    if type(send_fn) == "function" then
        pcall(send_fn, frame)
    end
end

local function chat_send_event(send_fn, id, data, chunk_sz)
    if type(data) ~= "string" or data == "" then return end
    chunk_sz = tonumber(chunk_sz) or (240 * 1024)
    if chunk_sz < 1024 then chunk_sz = 1024 end
    if #data <= chunk_sz then
        pcall(send_fn, {
            v = PROTOCOL_V,
            type = "slug_chat_event",
            id = id,
            data = data,
            chunk = false,
            done = true,
        })
        return
    end
    local off = 1
    local n = #data
    while off <= n do
        local slice = data:sub(off, off + chunk_sz - 1)
        off = off + #slice
        local is_last = off > n
        pcall(send_fn, {
            v = PROTOCOL_V,
            type = "slug_chat_event",
            id = id,
            data = slice,
            chunk = true,
            done = is_last,
        })
    end
end

local function chat_send_close(send_fn, id, reason)
    pcall(send_fn, {
        v = PROTOCOL_V,
        type = "slug_chat_close",
        id = id,
        reason = reason or "local_closed",
    })
end

function M.execute_slug_chat_close(w, msg)
    local id = msg and msg.id
    if type(id) ~= "string" or id == "" then return end
    local tunnels = chat_tunnels(w)
    local t = tunnels[id]
    if not t then return end
    t.stop = true
    tunnels[id] = nil
    if t.client then
        pcall(function()
            t.client:send(ws_encode_frame("", WS_OPCODE_CLOSE))
        end)
        pcall(t.client.close, t.client)
        t.client = nil
    end
end

function M.execute_slug_chat_up(w, msg)
    local id = msg and msg.id
    if type(id) ~= "string" or id == "" then return end
    local t = chat_tunnels(w)[id]
    if not t or t.stop or not t.client then return end
    local data = msg.data
    if type(data) ~= "string" or data == "" then return end
    pcall(function()
        t.client:send(pmd_encode_data_frame(t.pmd, data, 0x1))
    end)
end

-- Open local /_api/sites/{local_slug}/chat WebSocket and relay text frames.
function M.execute_slug_chat_open(w, msg, send_fn)
    local id = msg and msg.id
    if type(id) ~= "string" or id == "" then return end
    if type(send_fn) ~= "function" then return end

    local function fail(code, message)
        chat_send_ready(send_fn, id, false, code, message)
    end

    if type(w.local_slug) ~= "string" or w.local_slug == "" then
        return fail("INTERNAL", "local_slug missing")
    end
    if type(w.user_token) ~= "string" or w.user_token == "" then
        return fail("AUTH", "client user_token missing")
    end
    if w.user_id then
        local kind = RemoteHands.get_site_kind(w.user_id, w.local_slug)
        if RemoteHands.is_proxy_kind(kind) then
            return fail("PROXY_PATH", "local_slug is proxy")
        end
    end

    local tunnels = chat_tunnels(w)
    if tunnels[id] then
        return fail("PROTOCOL", "duplicate chat tunnel id")
    end

    local port = os.getenv("SERVICE_PORT") or "8080"
    local path = "/_api/sites/" .. w.local_slug .. "/chat"
    -- Propagate fork tab so local chat opens the same thread.
    if type(msg.thread_id) == "string" and msg.thread_id ~= "" then
        path = path .. "?thread_id=" .. tostring(msg.thread_id):gsub("[^%w_%-]", "")
    elseif type(msg.path) == "string" and msg.path:find("thread_id=", 1, true) then
        -- Allow path override with query from server open frame.
        local q = msg.path:match("%?(.*)$")
        if q and q ~= "" then path = path .. "?" .. q end
    end
    local client, cerr = tcp_connect("127.0.0.1", tonumber(port) or 8080, {})
    if not client then
        return fail("INTERNAL", "tcp connect failed: " .. tostring(cerr))
    end

    local key = generate_ws_key()
    -- The local chat endpoint is an in-process compatibility hop. Do not negotiate
    -- permessage-deflate here: older native WS responders may accept the offer but
    -- emit RSV1 frames that this short-lived tunnel cannot safely inflate across
    -- fragmented/flush boundaries. The outer Hands connection keeps its own PMD
    -- negotiation unchanged.
    local ext_hdr = ""
    local upgrade = string.format(
        "GET %s HTTP/1.1\r\n" ..
        "Host: 127.0.0.1:%s\r\n" ..
        "Upgrade: websocket\r\n" ..
        "Connection: Upgrade\r\n" ..
        "Sec-WebSocket-Key: %s\r\n" ..
        "Sec-WebSocket-Version: 13\r\n" ..
        "%s" ..
        "Authorization: Bearer %s\r\n" ..
        "\r\n",
        path, tostring(port), key, ext_hdr, w.user_token
    )
    local ok_send = pcall(client.send, client, upgrade)
    if not ok_send then
        pcall(client.close, client)
        return fail("INTERNAL", "upgrade send failed")
    end

    local response, remaining = read_http_response(client)
    if not response or not response:find("101") then
        pcall(client.close, client)
        return fail("INTERNAL", "websocket upgrade failed")
    end
    if type(remaining) ~= "string" then remaining = "" end
    local pmd = pmd_from_http_response(response)

    local tunnel = {
        id = id,
        client = client,
        stop = false,
        remaining = remaining,
        pmd = pmd,
    }
    tunnels[id] = tunnel
    chat_send_ready(send_fn, id, true)

    local chunk_sz = tonumber(w.chat_event_chunk_bytes) or (240 * 1024)
    while not tunnel.stop and not w.stop and not client:is_closed() do
        local frame, rem_or_err, is_tick = read_ws_frame(client, tunnel.remaining)
        if is_tick then
            -- Soft wake (e.g. empty onread); keep partial buffer and wait again.
            tunnel.remaining = rem_or_err or ""
        elseif not frame then
            break
        else
            tunnel.remaining = rem_or_err or ""
            if frame.opcode == WS_OPCODE_CLOSE then
                break
            end
            do
                local f, ferr = pmd_maybe_decompress(tunnel.pmd, frame)
                if not f then
                    print("[remote_hands_client] local chat frame decode failed id="
                        .. tostring(id) .. " err=" .. tostring(ferr or "unknown"))
                    break
                end
                frame = f
            end
            if frame.opcode == 0x1 then
                local payload = frame.payload
                if type(payload) == "string" and payload ~= "" then
                    chat_send_event(send_fn, id, payload, chunk_sz)
                end
            end
            -- ignore binary/ping/pong from local chat
        end
    end

    tunnels[id] = nil
    tunnel.stop = true
    pcall(client.close, client)
    tunnel.client = nil
    if not w.stop then
        chat_send_close(send_fn, id, "local_closed")
    end
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

-- Public HTTP callers must supply their authenticated user id. Internal cleanup
-- may omit it; it must never be exposed as an unauthenticated management action.
function M.check_owner(local_slug, user_id)
    if type(local_slug) ~= "string" or local_slug == "" then return nil, "local_slug required" end
    local spec = workers[local_slug] or load_persist().workers[local_slug]
    if spec and tostring(spec.user_id) ~= tostring(user_id) then return nil, "worker access denied" end
    return true
end

function M.start(opts)
    if type(opts) ~= "table" then return nil, "opts required" end
    local local_slug = opts.local_slug
    local remote_base_url = opts.remote_base_url
    local remote_slug = opts.remote_slug
    local device_token = opts.device_token
    if type(local_slug) ~= "string" or local_slug == "" then return nil, "local_slug required" end
    if type(remote_base_url) ~= "string" or remote_base_url == "" then return nil, "remote_base_url required" end
    if type(remote_slug) ~= "string" or remote_slug == "" then return nil, "remote_slug required" end
    if type(device_token) ~= "string" or device_token == "" then return nil, "device_token required" end

    if opts.user_id ~= nil then
        local allowed, owner_err = M.check_owner(local_slug, opts.user_id)
        if not allowed then return nil, owner_err end
        local kind, site = RemoteHands.get_site_kind(opts.user_id, local_slug)
        if not site or RemoteHands.is_proxy_kind(kind) then return nil, "local site access denied" end
    end
    local existing = workers[local_slug]
    if existing and existing.running then
        if existing.device_token == device_token
            and existing.remote_base_url == remote_base_url
            and existing.remote_slug == remote_slug then
            if opts.user_token then existing.user_token = opts.user_token end
            if opts.user_id then existing.user_id = opts.user_id end
            -- Refresh durable desired=true (e.g. after temporary stop).
            if not opts.skip_persist then
                pcall(persist_upsert, {
                    local_slug = local_slug,
                    remote_base_url = remote_base_url,
                    remote_slug = remote_slug,
                    device_token = device_token,
                    binding_id = existing.binding_id or opts.binding_id,
                    user_id = existing.user_id or opts.user_id,
                    desired = true,
                })
            end
            return {
                ok = true,
                local_slug = local_slug,
                status = existing.status,
                already = true,
            }
        end
        existing.stop = true
        if existing.client then pcall(existing.client.close, existing.client) end
    end

    local w = {
        local_slug = local_slug,
        remote_base_url = remote_base_url,
        remote_slug = remote_slug,
        device_token = device_token,
        binding_id = opts.binding_id,
        user_token = opts.user_token,
        user_id = opts.user_id,
        stop = false,
        running = true,
        ready = false,
        status = "starting",
        started_at = now_sec(),
        updated_at = now_sec(),
        token_hash = hash_secret(device_token),
    }
    workers[local_slug] = w

    if not opts.skip_persist then
        pcall(persist_upsert, {
            local_slug = local_slug,
            remote_base_url = remote_base_url,
            remote_slug = remote_slug,
            device_token = device_token,
            binding_id = opts.binding_id,
            user_id = opts.user_id,
            desired = true,
        })
    end

    coroutine.wrap(function()
        worker_loop(w)
    end)()

    return {
        ok = true,
        local_slug = local_slug,
        remote_slug = remote_slug,
        status = w.status,
    }
end

function M.unbind(local_slug)
    if type(local_slug) ~= "string" or local_slug == "" then
        return nil, "local_slug required"
    end
    local data = load_persist()
    local spec = data.workers and data.workers[local_slug]
    local w = workers[local_slug]
    if not spec and w then
        spec = {
            remote_base_url = w.remote_base_url,
            device_token = w.device_token,
            remote_slug = w.remote_slug,
        }
    end
    if type(spec) ~= "table" or type(spec.remote_base_url) ~= "string"
        or spec.remote_base_url == "" or type(spec.device_token) ~= "string"
        or spec.device_token == "" then
        return nil, "binding not found"
    end
    local original_token, original_base, original_slug = spec.device_token, spec.remote_base_url, spec.remote_slug
    local base = original_base:gsub("/$", "")
    local ok_call, response = pcall(http.post, {
        url = base .. "/_api/remote-hands/unbind-device",
        headers = {
            ["Authorization"] = "Device " .. spec.device_token,
            ["Content-Type"] = "application/json; charset=utf-8",
        },
        body = "{}",
        timeout = 15,
        conntimeout = 5,
        follow_redirects = false,
    })
    if not ok_call or type(response) ~= "table" then
        return nil, "remote unbind request failed"
    end
    local status = tonumber(response.responseCode or response.status) or 0
    if response.error or status < 200 or status >= 300 then
        return nil, "remote unbind request failed"
    end
    local decoded_ok, decoded = pcall(json.decode, response.body or "")
    if not decoded_ok or type(decoded) ~= "table" or decoded.ok ~= true then
        return nil, "remote unbind was not confirmed"
    end
    local durable = load_persist().workers[local_slug]
    for _, current in pairs({worker = workers[local_slug], durable = durable}) do
        if current.device_token ~= original_token or current.remote_base_url ~= original_base
            or current.remote_slug ~= original_slug then
            return nil, "Binding changed during disconnect; local credentials were retained"
        end
    end
    local result = { ok = true, local_slug = local_slug, remote_slug = decoded.remote_slug or original_slug }
    local cleared, clear_err = M.clear_binding_local(local_slug)
    if not cleared then return nil, clear_err end
    return result
end

-- Stop running worker but keep durable credentials (desired=false).
-- Use clear_binding_local to forget the binding entirely.
function M.stop(local_slug)
    if type(local_slug) == "string" and local_slug ~= "" then
        pcall(persist_set_desired, local_slug, false)
    end
    local w = workers[local_slug]
    if not w then
        return { ok = true, stopped = false, reason = "not_running" }
    end
    w.stop = true
    if w.client then pcall(w.client.close, w.client) end
    worker_set_status(w, "stopped", nil)
    w.running = false
    return { ok = true, stopped = true, local_slug = local_slug }
end

function M.status(local_slug, user_id)
    if local_slug and local_slug ~= "" then
        local w = workers[local_slug]
        if not w then
            return { ok = true, local_slug = local_slug, running = false }
        end
        return {
            ok = true,
            local_slug = w.local_slug,
            remote_slug = w.remote_slug,
            remote_base_url = w.remote_base_url,
            running = w.running and true or false,
            ready = w.ready and true or false,
            status = w.status,
            last_error = w.last_error,
            started_at = w.started_at,
            connected_at = w.connected_at,
            updated_at = w.updated_at,
            binding_id = w.binding_id,
        }
    end
    local list = json.array()
    for slug, w in pairs(workers) do
        if user_id == nil or tostring(w.user_id) == tostring(user_id) then
        table.insert(list, {
            local_slug = slug,
            remote_slug = w.remote_slug,
            running = w.running and true or false,
            ready = w.ready and true or false,
            status = w.status,
            last_error = w.last_error,
        })
        end
    end
    return { ok = true, workers = list }
end

-- Forget local credentials and stop worker (unbind / revoke on client side).
function M.clear_binding_local(local_slug)
    if type(local_slug) ~= "string" or local_slug == "" then
        return { ok = true }
    end
    -- Remove durable entry first so M.stop's desired=false is a no-op.
    local persist_ok, removed = pcall(persist_remove, local_slug)
    local w = workers[local_slug]
    if w then
        w.stop = true
        if w.client then pcall(w.client.close, w.client) end
        worker_set_status(w, "stopped", nil)
        w.running = false
    end
    workers[local_slug] = nil
    if not persist_ok or removed ~= true then
        return nil, "Remote binding revoked, but local credentials could not be removed"
    end
    return { ok = true }
end

-- Restart workers marked desired=true. Safe to call multiple times (idempotent).
function M.restore_all()
    local data = load_persist()
    local started = 0
    local skipped = 0
    local failed = 0
    local errors = json.array()
    for slug, spec in pairs(data.workers or {}) do
        if type(spec) ~= "table" then
            skipped = skipped + 1
        elseif spec.desired == false then
            skipped = skipped + 1
        else
            local user_token = nil
            if spec.user_id ~= nil then
                user_token = mint_user_token(spec.user_id)
            end
            local result, err = M.start({
                local_slug = spec.local_slug or slug,
                remote_base_url = spec.remote_base_url,
                remote_slug = spec.remote_slug,
                device_token = spec.device_token,
                binding_id = spec.binding_id,
                user_id = spec.user_id,
                user_token = user_token,
                skip_persist = true,
            })
            if result then
                started = started + 1
            else
                failed = failed + 1
                table.insert(errors, {
                    local_slug = tostring(slug),
                    error = tostring(err or "start failed"),
                })
                print("[remote_hands_client] restore failed for " .. tostring(slug) .. ": " .. tostring(err))
            end
        end
    end
    return {
        ok = true,
        started = started,
        skipped = skipped,
        failed = failed,
        errors = errors,
    }
end

-- Auto-restore moved to service/remote_hands_workers.lua (onStart).
-- Do not start workers at require() time — that raced the entry coroutine.

return M
