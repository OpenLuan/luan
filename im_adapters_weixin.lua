-- Weixin iLink bot adapter (M4). Protocol aligned with openclaw-weixin (route B: protocol only).
-- Module: require("im_adapters_weixin"); id must be "weixin".
--
-- Endpoints (HTTPS JSON):
--   POST  {base}/ilink/bot/get_bot_qrcode?bot_type=3
--   GET   {base}/ilink/bot/get_qrcode_status?qrcode=...
--   POST  {base}/ilink/bot/getupdates
--   POST  {base}/ilink/bot/sendmessage
--   POST  {base}/ilink/bot/getuploadurl   -- CDN pre-sign (IMAGE/VIDEO/FILE/VOICE)
--   POST  {base}/ilink/bot/sendtyping
--   POST  {base}/ilink/bot/getconfig      -- typing_ticket etc.
-- MessageItem.type: 1 TEXT, 2 IMAGE, 3 VOICE, 4 FILE, 5 VIDEO (CDN + AES-128-ECB).
-- Auth headers: AuthorizationType=ilink_bot_token, Authorization=Bearer <bot_token>,
--   iLink-App-Id, iLink-App-ClientVersion, X-WECHAT-UIN (base64 of decimal uint32).

local json = require "fan.json"
local http = require "fan.http"
local base64 = require "base64"
local ctxpool = require "ctxpool"
local fan = require "fan"
local lfs = require "lfs"
local multimodal = require "multimodal"
local cache_manager = require "cache_manager"
local md5 = require "md5"

local typing_ticket_cache = cache_manager.new("im.typing_tickets", {
    label = "WeChat typing tickets", default = 512, ttl = 300,
    description = "Short-lived per-account/credential/base URL/peer/context tickets for sendtyping.",
})

local M = {
    id = "weixin",
    label = "WeChat (iLink)",
}

local DEFAULT_BASE_URL = "https://ilinkai.weixin.qq.com"
local DEFAULT_BOT_TYPE = "3"
local ILINK_APP_ID = "bot"
-- Client version 2.4.6 → 0x00020406 (major<<16|minor<<8|patch), match openclaw-weixin style.
local ILINK_APP_CLIENT_VERSION = tostring(((2 % 256) * 65536) + ((4 % 256) * 256) + (6 % 256))
local CHANNEL_VERSION = "luan-im-weixin/0.1.0"
local DEFAULT_BOT_AGENT = "LUAN/0.1"
local LONG_POLL_TIMEOUT_S = 35
local API_TIMEOUT_S = 15
local STALE_TOKEN_ERRCODE = -14
local LOGIN_TTL_S = 5 * 60

-- account_id → runtime state
local runtimes = {}
-- session_id → QR login state (in-memory)
local logins = {}

local function now()
    return os.time()
end

local function decode_cfg(s)
    if type(s) == "table" then return s end
    if type(s) ~= "string" or s == "" then return json.object() end
    local ok, t = pcall(json.decode, s)
    if ok and type(t) == "table" then return t end
    return json.object()
end

local function encode_cfg(t)
    if type(t) ~= "table" then return "{}" end
    -- C json rejects bare {}; ensure object tag for empty maps.
    if next(t) == nil then return "{}" end
    local ok, s = pcall(json.encode, t)
    return (ok and s) or "{}"
end

local function random_uin_header()
    local n = math.random(0, 0x7fffffff)
    return base64.encode(tostring(n))
end

local function ensure_slash(url)
    if type(url) ~= "string" or url == "" then return DEFAULT_BASE_URL .. "/" end
    if url:sub(-1) ~= "/" then return url .. "/" end
    return url
end

-- bot_agent: optional cfg.bot_agent (UA-style, ≤256 bytes); else DEFAULT_BOT_AGENT.
local function build_base_info(cfg)
    local agent = DEFAULT_BOT_AGENT
    if type(cfg) == "table" and type(cfg.bot_agent) == "string" then
        local s = cfg.bot_agent:match("^%s*(.-)%s*$") or ""
        if s ~= "" then
            if #s > 256 then s = s:sub(1, 256) end
            agent = s
        end
    end
    return {
        channel_version = CHANNEL_VERSION,
        bot_agent = agent,
    }
end

-- Stale-token pause (openclaw session-guard ~1h). account_id → unix until.
local session_pause_until = {}
local SESSION_PAUSE_SEC = 3600

local function is_session_paused(account_id)
    if type(account_id) ~= "string" or account_id == "" then return false end
    local until_t = session_pause_until[account_id]
    if not until_t then return false end
    if now() >= until_t then
        session_pause_until[account_id] = nil
        return false
    end
    return true
end

local function pause_session(account_id)
    if type(account_id) ~= "string" or account_id == "" then return end
    session_pause_until[account_id] = now() + SESSION_PAUSE_SEC
    print(string.format(
        "[im_weixin] session paused account=%s for %ds (stale token)",
        account_id, SESSION_PAUSE_SEC))
end

--- Lightweight markdown strip for WeChat bubbles (not full StreamingMarkdownFilter).
local function strip_md_for_weixin(text)
    if type(text) ~= "string" or text == "" then return text or "" end
    local s = text
    -- Images ![alt](url) → drop
    s = s:gsub("!%[[^%]]*%](%b())", "")
    -- Links [label](url) → label
    s = s:gsub("%[([^%]]+)%](%b())", "%1")
    -- Headings ##### / ###### at line start → plain
    s = s:gsub("(\n?)######+%s*", "%1")
    s = s:gsub("(\n?)#####%s*", "%1")
    s = s:gsub("(\n?)####%s*", "%1")
    s = s:gsub("(\n?)###%s*", "%1")
    s = s:gsub("(\n?)##%s*", "%1")
    s = s:gsub("(\n?)#%s*", "%1")
    -- Bold/italic markers (keep content)
    s = s:gsub("%*%*%*([^*]+)%*%*%*", "%1")
    s = s:gsub("%*%*([^*]+)%*%*", "%1")
    s = s:gsub("%*([^*]+)%*", "%1")
    s = s:gsub("__([^_]+)__", "%1")
    s = s:gsub("_([^_]+)_", "%1")
    s = s:gsub("~~([^~]+)~~", "%1")
    return s
end

local function common_headers(token)
    local h = {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["iLink-App-Id"] = ILINK_APP_ID,
        ["iLink-App-ClientVersion"] = ILINK_APP_CLIENT_VERSION,
        ["X-WECHAT-UIN"] = random_uin_header(),
        ["AuthorizationType"] = "ilink_bot_token",
    }
    if type(token) == "string" and token ~= "" then
        h["Authorization"] = "Bearer " .. token
    end
    return h
end

-- fan.http timeout = low-speed idle (no bytes) seconds; long-poll needs a high value.
local function http_get(url, headers, timeout_s)
    local r = http.get({
        url = url,
        headers = headers or {},
        timeout = timeout_s or API_TIMEOUT_S,
        conntimeout = 15,
    })
    if not r then return nil, "http get failed" end
    if r.error then return nil, r.error end
    return r
end

local function http_post(url, headers, body, timeout_s)
    local r = http.post({
        url = url,
        headers = headers or {},
        body = body or "{}",
        timeout = timeout_s or API_TIMEOUT_S,
        conntimeout = 15,
    })
    if not r then return nil, "http post failed" end
    if r.error then return nil, r.error end
    return r
end

--- iLink lifecycle: notifystart / notifystop (after http_post is defined).
local function notify_lifecycle(token, base_url, which, cfg)
    if type(token) ~= "string" or token == "" then return end
    if which ~= "notifystart" and which ~= "notifystop" then return end
    local url = ensure_slash(base_url or DEFAULT_BASE_URL) .. "ilink/bot/msg/" .. which
    local body = json.encode({ base_info = build_base_info(cfg) })
    local r, err = http_post(url, common_headers(token), body, API_TIMEOUT_S)
    if not r then
        print(string.format("[im_weixin] %s FAIL http_err=%s", which, tostring(err)))
        return
    end
    if r.responseCode and r.responseCode >= 400 then
        print(string.format("[im_weixin] %s FAIL http %s", which, tostring(r.responseCode)))
        return
    end
    print(string.format("[im_weixin] %s ok", which))
end

local function parse_json_body(r)
    if type(r.body) ~= "string" or r.body == "" then return json.object() end
    local ok, j = pcall(json.decode, r.body)
    if ok and type(j) == "table" then return j end
    return nil, "invalid json"
end

--- True when curl/lib error is an idle/long-poll timeout (normal for getUpdates).
local function is_idle_timeout_err(err)
    if err == nil then return false end
    local s = string.lower(tostring(err))
    -- "Operation timed out after N milliseconds with 0 bytes received"
    if s:find("timed out", 1, true) then return true end
    if s:find("timeout", 1, true) then return true end
    if s:find("0 bytes received", 1, true) then return true end
    return false
end

-- ── Typing ticket (getconfig → sendtyping) ────────────────────────────────
-- iLink requires a per-peer typing_ticket from getconfig before sendtyping.
-- Without it, send_typing returns skipped (was the reason typing never showed).

local function fetch_typing_ticket(token, base_url, peer_id, context_token)
    if type(token) ~= "string" or token == "" then
        return nil, "token required"
    end
    if peer_id == nil or tostring(peer_id) == "" then
        return nil, "peer_id required"
    end
    local url = ensure_slash(base_url or DEFAULT_BASE_URL) .. "ilink/bot/getconfig"
    local req = {
        ilink_user_id = tostring(peer_id),
        base_info = build_base_info(),
    }
    if type(context_token) == "string" and context_token ~= "" then
        req.context_token = context_token
    end
    local body = json.encode(req)
    local r, err = http_post(url, common_headers(token), body, API_TIMEOUT_S)
    if not r then
        return nil, err or "getconfig failed"
    end
    if r.responseCode and r.responseCode >= 400 then
        return nil, "getconfig http " .. tostring(r.responseCode)
    end
    local data = parse_json_body(r) or {}
    if data.ret and tonumber(data.ret) ~= 0 then
        return nil, tostring(data.errmsg or ("ret=" .. tostring(data.ret)))
    end
    local ticket = data.typing_ticket
    if type(ticket) ~= "string" or ticket == "" then
        return nil, "empty typing_ticket"
    end
    return ticket
end

local TYPING_TICKET_TTL_SEC = 300

local function typing_ticket_key(opts)
    local credential = type(opts.token) == "string" and opts.token or ""
    local base_url = ensure_slash(opts.base_url or DEFAULT_BASE_URL)
    local account_id = tostring(opts.account_id or (opts.rt and opts.rt.account_id) or "")
    local peer_id = tostring(opts.peer_id or "")
    -- getconfig receives this context; never reuse a ticket across contexts.
    local context = type(opts.context_token) == "string" and opts.context_token or ""
    return md5.new():update(table.concat({account_id, credential, base_url, peer_id, context}, "\0")):digest()
end

--- Resolve ticket: explicit → registered bounded cache → getconfig (then cache).
-- opts: { token, base_url, account_id?, peer_id, context_token, typing_ticket? }
local function resolve_typing_ticket(opts)
    if type(opts) ~= "table" then return nil, "opts required" end
    local peer_key = tostring(opts.peer_id or "")
    local ticket = opts.typing_ticket
    if type(ticket) == "string" and ticket ~= "" then
        return ticket
    end
    local cache_key = typing_ticket_key(opts)
    local cached = typing_ticket_cache:get(cache_key)
    if type(cached) == "string" and cached ~= "" then
        return cached
    end
    local fetched, ferr = fetch_typing_ticket(
        opts.token, opts.base_url, opts.peer_id, opts.context_token)
    if not fetched then
        print(string.format(
            "[im_weixin] getconfig typing_ticket FAIL peer=%s err=%s",
            peer_key, tostring(ferr)))
        return nil, ferr
    end
    typing_ticket_cache:set(cache_key, fetched, nil, TYPING_TICKET_TTL_SEC)
    print(string.format(
        "[im_weixin] getconfig typing_ticket ok peer=%s len=%d",
        peer_key, #fetched))
    return fetched
end
-- Narrow offline-test hook: no transport or runtime is started by loading the module.
M._test = {resolve_typing_ticket = resolve_typing_ticket}
--- Load account credential + config from DB.
local function load_account_row(user_id, account_id)
    local found
    pcall(function()
        ctxpool:safe(function(ctx)
            if user_id then
                found = ctx.im_account("one",
                    "where user_id=? and channel=? and account_id=?",
                    tonumber(user_id), "weixin", account_id)
            else
                found = ctx.im_account("one",
                    "where channel=? and account_id=? and status=?",
                    "weixin", account_id, "active")
            end
        end)
    end)
    return found
end

local function save_account_config(user_id, account_id, mutator)
    pcall(function()
        ctxpool:safe(function(ctx)
            local row = ctx.im_account("one",
                "where user_id=? and channel=? and account_id=?",
                tonumber(user_id), "weixin", account_id)
            if not row then return end
            local cfg = decode_cfg(row.config_json)
            mutator(cfg, row)
            row.config_json = encode_cfg(cfg)
            row.updated_at = now()
            row:update()
        end)
    end)
end

local function load_sync_buf(user_id, account_id)
    local buf = ""
    local row = load_account_row(user_id, account_id)
    if row then
        local cfg = decode_cfg(row.config_json)
        if type(cfg.get_updates_buf) == "string" then
            buf = cfg.get_updates_buf
        end
    end
    return buf
end

local function save_sync_buf(user_id, account_id, buf)
    if not user_id or not account_id then return end
    save_account_config(user_id, account_id, function(cfg)
        cfg.get_updates_buf = tostring(buf or "")
    end)
end

local function mark_need_reauth(user_id, account_id)
    pcall(function()
        ctxpool:safe(function(ctx)
            local row = ctx.im_account("one",
                "where user_id=? and channel=? and account_id=?",
                tonumber(user_id), "weixin", account_id)
            if row then
                row.status = "need_reauth"
                row.updated_at = now()
                row:update()
            end
        end)
    end)
    pause_session(account_id)
    local rt = runtimes[account_id]
    if rt then rt.stop = true end
end

-- ── QR login ─────────────────────────────────────────────────────────────

local function purge_logins()
    local t = now()
    for id, L in pairs(logins) do
        if type(L) == "table" and tonumber(L.started_at) and (t - L.started_at) > LOGIN_TTL_S then
            logins[id] = nil
        end
    end
end

local function local_token_list_for_user(user_id)
    -- Must be json.array(): empty bare {} breaks json.encode as local_token_list.
    local tokens = json.array()
    pcall(function()
        ctxpool:safe(function(ctx)
            local rows = ctx.im_account("select",
                "where user_id=? and channel=? order by updated_at desc",
                tonumber(user_id), "weixin")
            if not rows then return end
            for i, row in ipairs(rows) do
                if i > 10 then break end
                if type(row.credential) == "string" and row.credential ~= "" then
                    table.insert(tokens, row.credential)
                end
            end
        end)
    end)
    return tokens
end

function M.login_start(user_id, opts)
    opts = opts or {}
    user_id = tonumber(user_id)
    if not user_id then return nil, "user_id required" end
    purge_logins()
    local base = ensure_slash(opts.base_url or DEFAULT_BASE_URL)
    local bot_type = opts.bot_type or DEFAULT_BOT_TYPE
    local url = base .. "ilink/bot/get_bot_qrcode?bot_type=" .. tostring(bot_type)
    local body = json.encode({
        local_token_list = local_token_list_for_user(user_id),
    })
    -- QR fetch uses common headers WITHOUT bot token (pre-auth).
    local headers = {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["iLink-App-Id"] = ILINK_APP_ID,
        ["iLink-App-ClientVersion"] = ILINK_APP_CLIENT_VERSION,
        ["X-WECHAT-UIN"] = random_uin_header(),
    }
    local r, err = http_post(url, headers, body, API_TIMEOUT_S)
    if not r then return nil, err or "get_bot_qrcode failed" end
    if r.responseCode and r.responseCode >= 400 then
        return nil, "get_bot_qrcode http " .. tostring(r.responseCode)
    end
    local data, jerr = parse_json_body(r)
    if not data then return nil, jerr end
    local qrcode = data.qrcode
    local qrcode_url = data.qrcode_img_content
    if type(qrcode) ~= "string" or qrcode == "" then
        return nil, "no qrcode in response"
    end
    local session_id = string.format("wxlogin-%d-%d", user_id, math.random(100000, 999999))
    logins[session_id] = {
        user_id = user_id,
        qrcode = qrcode,
        qrcode_url = qrcode_url,
        started_at = now(),
        base_url = base,
        current_base_url = base,
        bot_type = bot_type,
        status = "wait",
    }
    return {
        ok = true,
        session_id = session_id,
        qrcode_url = qrcode_url,
        status = "wait",
    }
end

function M.login_status(user_id, session_id, opts)
    opts = opts or {}
    user_id = tonumber(user_id)
    if not user_id then return nil, "user_id required" end
    if type(session_id) ~= "string" or session_id == "" then
        return nil, "session_id required"
    end
    purge_logins()
    local L = logins[session_id]
    if not L or tonumber(L.user_id) ~= user_id then
        return { ok = false, status = "expired", error = "no active login session" }
    end
    if (now() - (L.started_at or 0)) > LOGIN_TTL_S then
        logins[session_id] = nil
        return { ok = false, status = "expired", error = "QR expired" }
    end

    local base = ensure_slash(L.current_base_url or L.base_url or DEFAULT_BASE_URL)
    local endpoint = "ilink/bot/get_qrcode_status?qrcode=" .. (http.escape and http.escape(L.qrcode) or L.qrcode)
    if type(opts.verify_code) == "string" and opts.verify_code ~= "" then
        endpoint = endpoint .. "&verify_code=" .. (http.escape and http.escape(opts.verify_code) or opts.verify_code)
    end
    local headers = {
        ["iLink-App-Id"] = ILINK_APP_ID,
        ["iLink-App-ClientVersion"] = ILINK_APP_CLIENT_VERSION,
        ["X-WECHAT-UIN"] = random_uin_header(),
    }
    local r, err = http_get(base .. endpoint, headers, 35)
    if not r then
        -- Transient: keep waiting
        return { ok = true, status = L.status or "wait", session_id = session_id, qrcode_url = L.qrcode_url }
    end
    if r.responseCode and r.responseCode >= 500 then
        return { ok = true, status = L.status or "wait", session_id = session_id, qrcode_url = L.qrcode_url }
    end
    local data = parse_json_body(r) or {}
    local status = data.status or "wait"
    L.status = status

    if status == "scaned_but_redirect" and type(data.redirect_host) == "string" and data.redirect_host ~= "" then
        L.current_base_url = "https://" .. data.redirect_host .. "/"
        return {
            ok = true,
            status = "scaned",
            session_id = session_id,
            qrcode_url = L.qrcode_url,
            message = "redirecting",
        }
    end

    if status == "confirmed" then
        local bot_token = data.bot_token
        local account_id = data.ilink_bot_id
        local baseurl = data.baseurl
        local scanner_user = data.ilink_user_id
        if type(account_id) ~= "string" or account_id == "" then
            logins[session_id] = nil
            return { ok = false, status = "error", error = "missing ilink_bot_id" }
        end
        -- Normalize scanner peer id (ilink_user_id may be string or number).
        local scanner_peer = nil
        if scanner_user ~= nil and tostring(scanner_user) ~= "" then
            scanner_peer = tostring(scanner_user)
        end
        local cfg = {
            base_url = (type(baseurl) == "string" and baseurl ~= "" and baseurl) or DEFAULT_BASE_URL,
            scanner_user_id = scanner_peer,
            get_updates_buf = "",
        }
        -- Persist account for this LUAN user.
        local im_core = require "im_core"
        local row, uerr = im_core.upsert_account(user_id, {
            channel = "weixin",
            account_id = account_id,
            credential = bot_token or "",
            display_name = "WeChat bot",
            status = "active",
            config_json = cfg,
        })
        if not row then
            return { ok = false, status = "error", error = tostring(uerr or "save account failed") }
        end
        -- Auto-bind QR scanner as owner peer (no bind code).
        local binding = nil
        local bind_err = nil
        if scanner_peer then
            binding, bind_err = im_core.bind_peer(
                user_id, "weixin", account_id, scanner_peer,
                { display_name = "WeChat (QR scanner)" }
            )
            if not binding then
                print("[im_weixin] auto-bind scanner failed: " .. tostring(bind_err))
            end
        else
            print("[im_weixin] confirmed without ilink_user_id; peer not auto-bound")
        end
        logins[session_id] = nil
        -- Start long-poll loop (carry scanner for fallback auto-bind on first matching msg).
        pcall(M.start, {
            user_id = user_id,
            account_id = account_id,
            credential = bot_token,
            config = cfg,
        })
        return {
            ok = true,
            status = "confirmed",
            account = row,
            scanner_user_id = scanner_peer,
            binding = binding,
            auto_bound = not not binding,
        }
    end

    if status == "expired" then
        return { ok = false, status = "expired", session_id = session_id, error = "QR expired" }
    end

    if status == "binded_redirect" then
        logins[session_id] = nil
        return {
            ok = true,
            status = "confirmed",
            already_connected = true,
            message = "already bound",
        }
    end

    if status == "need_verifycode" then
        return {
            ok = true,
            status = "need_verifycode",
            session_id = session_id,
            qrcode_url = L.qrcode_url,
            message = "enter verify code from WeChat",
        }
    end

    return {
        ok = true,
        status = status,
        session_id = session_id,
        qrcode_url = L.qrcode_url,
    }
end

-- ── Message helpers ──────────────────────────────────────────────────────

local MessageItemType_TEXT = 1
local MessageType_BOT = 2
local MessageType_USER = 1
local MessageState_FINISH = 2
local MAX_INLINE_B64 = 4 * 1024 * 1024 -- ~4MB binary threshold for multimodal inline
-- Inbound documents (pdf/docx/xlsx) are inlined too so the agent can forward
-- them to the LLM as-is (mime set owned by multimodal.is_doc_mime).

local function is_media_item_type(t)
    t = tonumber(t)
    return t == 2 or t == 3 or t == 4 or t == 5
end

--- Recurse one MessageItem for plain text (TEXT / voice ASR). Used by ref_msg.
local function item_plain_text(item)
    if type(item) ~= "table" then return "" end
    local t = tonumber(item.type)
    if t == MessageItemType_TEXT or t == 1 then
        local s = item.text_item and item.text_item.text
        if type(s) == "string" then return s end
        return ""
    end
    if t == 3 then
        local vt = item.voice_item and item.voice_item.text
        if type(vt) == "string" then return vt end
    end
    return ""
end

--- Build quote prefix from ref_msg (title + nested text). Media-only refs leave
-- body as current text; media is collected separately via iter_media_items.
local function format_ref_prefix(ref)
    if type(ref) ~= "table" then return "" end
    local nested = ref.message_item
    if type(nested) == "table" and is_media_item_type(nested.type) then
        -- Quoted media goes to media list; do not duplicate into body.
        local title = type(ref.title) == "string" and ref.title or ""
        if title ~= "" then
            return "[引用: " .. title .. "]\n"
        end
        local kind = ({ [2] = "image", [3] = "voice", [4] = "file", [5] = "video" })[tonumber(nested.type)]
        return "[引用: " .. (kind or "media") .. "]\n"
    end
    local parts = {}
    if type(ref.title) == "string" and ref.title ~= "" then
        table.insert(parts, ref.title)
    end
    local body = item_plain_text(nested)
    if body ~= "" then
        table.insert(parts, body)
    end
    if #parts == 0 then return "" end
    return "[引用: " .. table.concat(parts, " | ") .. "]\n"
end

local function extract_text(msg)
    if type(msg) ~= "table" then return "" end
    local list = msg.item_list
    if type(list) ~= "table" then return "" end
    local parts = {}
    for _, item in ipairs(list) do
        if type(item) == "table" and (item.type == MessageItemType_TEXT or item.type == 1) then
            local t = item.text_item and item.text_item.text
            if type(t) ~= "string" then t = "" end
            local prefix = format_ref_prefix(item.ref_msg)
            if prefix ~= "" or t ~= "" then
                table.insert(parts, prefix .. t)
            end
        elseif type(item) == "table" and tonumber(item.type) == 3 then
            -- Voice ASR text if server provided
            local vt = item.voice_item and item.voice_item.text
            if type(vt) == "string" and vt ~= "" then
                local prefix = format_ref_prefix(item.ref_msg)
                table.insert(parts, prefix .. vt)
            end
        end
    end
    return table.concat(parts, "\n")
end

local function client_id()
    return string.format("luan-wx-%d-%d", now(), math.random(10000, 99999))
end

--- Media under target_slug sandbox: workspace_base/.im_media/weixin/
-- @return abs_dir, rel_dir
local function media_dir_for(user_id, target_slug)
    local im_core = require "im_core"
    local abs, rel
    if type(im_core.im_media_dir) == "function" then
        abs, rel = im_core.im_media_dir(user_id, target_slug, "weixin")
    else
        local base = (documentRoot or "") .. "workspaces/" .. tostring(user_id or 0)
        rel = ".im_media/weixin"
        abs = base .. "/" .. rel
    end
    pcall(function()
        local wxm = require "im_weixin_media"
        wxm.ensure_dir(abs)
    end)
    return abs, rel or ".im_media/weixin"
end

local function make_api_post(rt)
    return function(endpoint, body_tbl)
        local base = ensure_slash(rt.base_url or DEFAULT_BASE_URL)
        local url = base .. endpoint
        if type(body_tbl) ~= "table" then body_tbl = json.object() end
        if not body_tbl.base_info then
            body_tbl.base_info = build_base_info()
        end
        local body = json.encode(body_tbl)
        local r, err = http_post(url, common_headers(rt.token), body, API_TIMEOUT_S)
        if not r then return nil, err end
        if r.responseCode and r.responseCode >= 400 then
            return nil, "http " .. tostring(r.responseCode)
        end
        local data, jerr = parse_json_body(r)
        if not data then return nil, jerr end
        return data
    end
end

-- Returns media_list, stats { attempted, ok, failed, last_err, reason? }
local function collect_inbound_media(rt, msg)
    local media_list = json.array()
    local stats = {
        attempted = 0,
        ok = 0,
        failed = 0,
        last_err = nil,
        reason = nil,
        iter_n = 0,
    }
    local ok_m, wxm = pcall(require, "im_weixin_media")
    if not ok_m or type(wxm) ~= "table" then
        -- Capture real require/load error (e.g. openssl.cipher package missing).
        local err = ok_m and "im_weixin_media returned non-table" or tostring(wxm)
        stats.last_err = "im_weixin_media load failed: " .. err
        stats.reason = "module_load"
        print("[im_weixin] collect_inbound_media: require im_weixin_media FAILED: " .. err)
        return media_list, stats
    end
    print("[im_weixin] collect_inbound_media: module ok DEBUG="
        .. tostring(wxm.DEBUG) .. " cipher_via=openssl.field_or_require")

    local wraps = wxm.iter_media_items(msg)
    stats.iter_n = type(wraps) == "table" and #wraps or 0
    -- Prefer binding target_slug so files sit in the same sandbox as the IM turn.
    local target_slug = rt.target_slug
    if type(target_slug) ~= "string" or target_slug == "" then
        pcall(function()
            local im_core = require "im_core"
            local peer = tostring(msg.from_user_id or rt.scanner_user_id or "")
            if peer ~= "" then
                local b = im_core.resolve_binding("weixin", rt.account_id, peer)
                if b then target_slug = b.target_slug end
            end
            if (not target_slug or target_slug == "") and type(im_core.default_target_slug) == "function" then
                target_slug = im_core.default_target_slug()
            end
        end)
    end
    local dir, rel_dir = media_dir_for(rt.user_id, target_slug)
    local debug_root = dir .. "/_debug"
    local msg_tag = tostring(msg.message_id or msg.seq or now())
    local cdn = (rt.config and rt.config.cdn_base_url) or wxm.DEFAULT_CDN_BASE

    -- Dump raw item_list summary for offline diagnosis (no binary).
    do
        local types = {}
        local n_items = 0
        if type(msg.item_list) == "table" then
            for _, it in ipairs(msg.item_list) do
                n_items = n_items + 1
                if type(it) == "table" then
                    table.insert(types, tostring(it.type))
                end
            end
            if n_items == 0 then
                for k, it in pairs(msg.item_list) do
                    if type(it) == "table" then
                        n_items = n_items + 1
                        table.insert(types, tostring(k) .. "=" .. tostring(it.type))
                    end
                end
            end
        end
        print(string.format(
            "[im_weixin] collect_inbound_media msg=%s item_n=%d types=[%s] media_iter=%d dir=%s",
            msg_tag, n_items, table.concat(types, ","), stats.iter_n, dir))
        pcall(function()
            wxm.ensure_dir(debug_root)
            local okj, j = pcall(json.encode, {
                message_id = msg.message_id,
                seq = msg.seq,
                from_user_id = msg.from_user_id,
                message_type = msg.message_type,
                item_list = msg.item_list,
            })
            if okj and type(j) == "string" then
                wxm.write_file(debug_root .. "/" .. msg_tag .. ".msg.json", j)
            end
        end)
    end

    if stats.iter_n == 0 then
        stats.reason = "no_media_items"
        stats.last_err = "iter_media_items empty"
        return media_list, stats
    end

    for i, wrap in ipairs(wraps) do
        stats.attempted = stats.attempted + 1
        local tag = string.format("%s_%d_%s", msg_tag, i, tostring(wrap.kind or "m"))
        local item_debug = debug_root .. "/" .. tag
        print(string.format(
            "[im_weixin] media[%d/%d] begin kind=%s type=%s debug_dir=%s",
            i, stats.iter_n, tostring(wrap.kind), tostring(wrap.type), item_debug))
        local dec, derr = wxm.decrypt_item(wrap, {
            cdn_base_url = cdn,
            debug = true,
            debug_dir = item_debug,
            debug_tag = tag,
        })
        if not dec then
            stats.failed = stats.failed + 1
            stats.last_err = tostring(derr)
            stats.reason = stats.reason or "decrypt_failed"
            print("[im_weixin] media decrypt failed kind="
                .. tostring(wrap.kind) .. " tag=" .. tag .. ": " .. tostring(derr)
                .. " (cipher/meta under " .. item_debug .. ")")
        else
            local ext = wxm.ext_for_mime(dec.mime)
            local fname = string.format("%s_%d_%s%s",
                msg_tag, i, dec.kind, ext)
            local path = dir .. "/" .. fname
            local wok, werr = wxm.write_file(path, dec.bytes)
            if not wok then
                stats.failed = stats.failed + 1
                stats.last_err = tostring(werr)
                stats.reason = stats.reason or "write_failed"
                print("[im_weixin] media write failed: " .. tostring(werr))
            else
                stats.ok = stats.ok + 1
                local abs_path = path
                local rel_path = (rel_dir or ".im_media/weixin") .. "/" .. fname
                print(string.format(
                    "[im_weixin] media ok kind=%s mime=%s size=%d path=%s abs=%s",
                    tostring(dec.kind), tostring(dec.mime),
                    tonumber(dec.size) or 0, rel_path, abs_path))
                local entry = {
                    kind = dec.kind,
                    mime = dec.mime,
                    -- Agent-facing path: relative to target_slug sandbox.
                    path = rel_path,
                    size = dec.size,
                    meta = dec.meta or json.object(),
                }
                -- Voice: no silk-wasm in sandbox — keep raw SILK as archive; prefer ASR text.
                if dec.kind == "voice" then
                    entry.mime = entry.mime or "audio/silk"
                    entry.archive_only = true
                    entry.note = "raw SILK archive (no silk→wav transcode); use ASR text if present"
                    if type(dec.meta) == "table" and type(dec.meta.asr_text) == "string"
                        and dec.meta.asr_text ~= "" then
                        entry.asr_text = dec.meta.asr_text
                    end
                end
                if (dec.kind == "image" or multimodal.is_doc_mime(dec.mime))
                    and dec.size and dec.size <= MAX_INLINE_B64 then
                    local ok_b, b64 = pcall(base64.encode, dec.bytes)
                    if ok_b and type(b64) == "string" then
                        entry.data_base64 = b64
                    end
                end
                if dec.kind == "file" and type(dec.meta) == "table" then
                    entry.file_name = dec.meta.file_name
                end
                table.insert(media_list, entry)
            end
        end
    end
    print(string.format(
        "[im_weixin] collect_inbound_media done ok=%d failed=%d attempted=%d last_err=%s",
        stats.ok, stats.failed, stats.attempted, tostring(stats.last_err)))
    return media_list, stats
end

-- ── getUpdates loop ──────────────────────────────────────────────────────

-- Dev slash commands (openclaw parity): /echo, /toggle-debug — do not run WA.
-- Use M.send at runtime (not local post_sendmessage) so upvalues resolve after load.
local debug_mode_by_account = {}

local function try_slash_command(rt, peer_id, context_token, text, received_at_ms)
    if type(text) ~= "string" then return false end
    local trimmed = text:match("^%s*(.-)%s*$") or ""
    if trimmed:sub(1, 1) ~= "/" then return false end
    local cmd, args = trimmed:match("^(/[%w%-_]+)%s*(.*)$")
    if not cmd then return false end
    cmd = string.lower(cmd)
    args = args or ""
    local account_id = rt.account_id
    local function reply(body)
        pcall(function()
            M.send({
                account_id = account_id,
                peer_id = peer_id,
                text = tostring(body or ""),
                kind = "final",
                raw_ref = {
                    context_token = context_token,
                },
            })
        end)
    end
    if cmd == "/echo" then
        if args ~= "" then reply(args) end
        local event_ts = tonumber(received_at_ms) or 0
        local now_ms = math.floor(now() * 1000)
        local platform_delay = event_ts > 0 and string.format("%dms", now_ms - event_ts) or "N/A"
        reply(table.concat({
            "⏱ 通道耗时",
            "├ 事件时间: " .. (event_ts > 0 and tostring(event_ts) or "N/A"),
            "├ 平台→插件: " .. platform_delay,
            "└ 插件处理: ok",
        }, "\n"))
        return true
    end
    if cmd == "/toggle-debug" then
        local on = not debug_mode_by_account[account_id]
        debug_mode_by_account[account_id] = on
        reply(on and "Debug 模式已开启" or "Debug 模式已关闭")
        return true
    end
    return false
end

--- Stable inbound id for idempotency (avoid random fallback → re-ingest storms).
local function stable_inbound_message_id(msg, peer_id)
    if type(msg) ~= "table" then
        return "wx-empty"
    end
    local mid = msg.message_id or msg.client_id or msg.seq
    if mid ~= nil and tostring(mid) ~= "" then
        return tostring(mid)
    end
    -- Last resort: content hash (no wall-clock/random — must survive getUpdates replay).
    local parts = {
        tostring(peer_id or msg.from_user_id or ""),
        tostring(msg.create_time_ms or msg.session_id or ""),
        tostring(msg.context_token or ""),
    }
    local text_bits = {}
    if type(msg.item_list) == "table" then
        for _, it in ipairs(msg.item_list) do
            if type(it) == "table" then
                table.insert(text_bits, tostring(it.type or ""))
                if type(it.text_item) == "table" and type(it.text_item.text) == "string" then
                    table.insert(text_bits, it.text_item.text:sub(1, 200))
                end
            end
        end
    end
    parts[#parts + 1] = table.concat(text_bits, "|")
    local raw = table.concat(parts, "\0")
    local h = 2166136261
    for i = 1, #raw do
        h = (h * 16777619 + raw:byte(i)) % 4294967296
    end
    return string.format("wx-h-%08x-%d", h, #raw)
end

local function process_inbound_msg(rt, msg)
    if type(msg) ~= "table" then return end
    -- Only user messages (message_type USER=1); skip bot echoes.
    if msg.message_type ~= nil and tonumber(msg.message_type) == MessageType_BOT then
        return
    end
    local peer_id = tostring(msg.from_user_id or "")
    if peer_id == "" then return end
    local text = extract_text(msg)
    local message_id = stable_inbound_message_id(msg, peer_id)
    local context_token = msg.context_token
    local im_core = require "im_core"
    -- Drop getUpdates replays before slash / media / WA (message_id must be stable).
    if im_core.idempotency_seen("weixin", rt.account_id, message_id) then
        print("[im_weixin] duplicate msg=" .. message_id)
        return
    end
    -- Slash commands before media download / WA turn; mark so replay does not re-run /echo.
    if try_slash_command(rt, peer_id, context_token, text, msg.create_time_ms) then
        print("[im_weixin] slash handled peer=" .. peer_id .. " text_head=" .. tostring(text):sub(1, 40))
        pcall(im_core.idempotency_mark, "weixin", rt.account_id, message_id, rt.user_id or 0)
        return
    end
    local media_list, media_stats = collect_inbound_media(rt, msg)
    media_stats = media_stats or { attempted = 0, ok = 0, failed = 0 }

    -- Pure-media messages must not be silently dropped when CDN decrypt fails.
    if text == "" and (type(media_list) ~= "table" or #media_list == 0) then
        local reason = media_stats.reason
        if media_stats.attempted > 0 or reason == "decrypt_failed"
            or reason == "write_failed" then
            text = "[IM media download failed"
                .. (media_stats.last_err and (": " .. tostring(media_stats.last_err)) or "")
                .. "]"
            print("[im_weixin] media-only msg with failed download; still ingesting peer="
                .. peer_id .. " err=" .. tostring(media_stats.last_err)
                .. " reason=" .. tostring(reason))
        elseif reason == "module_load" then
            -- require(im_weixin_media) failed — do NOT label as "unsupported types".
            text = "[IM media module error"
                .. (media_stats.last_err and (": " .. tostring(media_stats.last_err)) or "")
                .. "]"
            print("[im_weixin] media module load failed peer=" .. peer_id
                .. " err=" .. tostring(media_stats.last_err))
        else
            -- No text and no media items at all (e.g. unknown item types).
            local types = {}
            if type(msg.item_list) == "table" then
                for _, it in ipairs(msg.item_list) do
                    if type(it) == "table" then
                        table.insert(types, tostring(it.type))
                    end
                end
            end
            if #types > 0 then
                text = "[IM unsupported item types: " .. table.concat(types, ",")
                    .. (media_stats.last_err and ("; " .. tostring(media_stats.last_err)) or "")
                    .. "]"
                print("[im_weixin] unsupported items peer=" .. peer_id
                    .. " types=" .. table.concat(types, ",")
                    .. " reason=" .. tostring(reason)
                    .. " last_err=" .. tostring(media_stats.last_err))
            else
                return
            end
        end
    end

    print(string.format(
        "[im_weixin] inbound peer=%s msg=%s text_len=%d media_ok=%d/%d reason=%s last_err=%s",
        peer_id, message_id, #(text or ""), media_stats.ok or 0, media_stats.attempted or 0,
        tostring(media_stats.reason), tostring(media_stats.last_err)))

    -- Prefetch typing_ticket (openclaw does this per inbound). Best-effort — sendtyping
    -- resolves from the bounded shared cache if prefetch fails or its entry expires.
    resolve_typing_ticket({
        rt = rt,
        account_id = rt.account_id,
        token = rt.token,
        base_url = rt.base_url,
        peer_id = peer_id,
        context_token = context_token,
    })

    local raw_ref = {
        context_token = context_token,
        session_id = msg.session_id,
        group_id = msg.group_id,
        from_user_id = msg.from_user_id,
        to_user_id = msg.to_user_id,
        seq = msg.seq,
    }

    local inbound = {
        channel = "weixin",
        account_id = rt.account_id,
        peer_id = peer_id,
        message_id = message_id,
        text = text,
        media = media_list,
        raw_ref = raw_ref,
        received_at = math.floor((tonumber(msg.create_time_ms) or (now() * 1000)) / 1000),
    }

    local im_core = require "im_core"

    -- WeChat: no bind codes. Owner peer is QR scanner (ilink_user_id).
    -- Late bind: inbound from stored scanner_user_id if binding missing.
    if not im_core.resolve_binding("weixin", rt.account_id, peer_id)
        and rt.user_id and rt.scanner_user_id
        and tostring(rt.scanner_user_id) == peer_id then
        local binding, berr = im_core.bind_peer(
            rt.user_id, "weixin", rt.account_id, peer_id,
            { display_name = "WeChat (QR scanner)" }
        )
        if binding then
            print("[im_weixin] late auto-bind scanner peer=" .. peer_id)
        else
            print("[im_weixin] late auto-bind failed: " .. tostring(berr))
        end
    end

    local res, err = im_core.ingest(inbound)
    if not res and err then
        print("[im_weixin] ingest error: " .. tostring(err))
    elseif res and res.unbound then
        print("[im_weixin] unbound peer=" .. peer_id)
    elseif res and res.duplicate then
        print("[im_weixin] duplicate msg=" .. message_id)
    end
end

local function poll_once(rt)
    local base = ensure_slash(rt.base_url or DEFAULT_BASE_URL)
    local url = base .. "ilink/bot/getupdates"
    local body = json.encode({
        get_updates_buf = rt.get_updates_buf or "",
        base_info = build_base_info(),
    })
    local headers = common_headers(rt.token)
    -- Long poll: server may hold ~35s with no bytes; fan.http timeout is low-speed idle.
    local idle_s = tonumber(rt.long_poll_timeout) or LONG_POLL_TIMEOUT_S
    if idle_s < 35 then idle_s = 35 end
    local r, err = http_post(url, headers, body, idle_s)
    if not r then
        if is_idle_timeout_err(err) then
            -- Normal long-poll exit: no messages this window.
            return { ret = 0, msgs = json.array(), get_updates_buf = rt.get_updates_buf }
        end
        return nil, err
    end
    -- Some stacks put timeout only in r.error while still returning a table.
    if r.error and is_idle_timeout_err(r.error) then
        return { ret = 0, msgs = json.array(), get_updates_buf = rt.get_updates_buf }
    end
    if r.responseCode and r.responseCode >= 400 then
        return nil, "getupdates http " .. tostring(r.responseCode) .. " " .. tostring(r.body or "")
    end
    local data, jerr = parse_json_body(r)
    if not data then return nil, jerr end
    return data
end

local function run_loop(account_id)
    local rt = runtimes[account_id]
    if not rt then return end
    print("[im_weixin] monitor start account=" .. tostring(account_id)
        .. " base=" .. tostring(rt.base_url or DEFAULT_BASE_URL))
    local failures = 0
    while rt and not rt.stop do
        if is_session_paused(account_id) then
            print("[im_weixin] getUpdates skip: session paused account=" .. tostring(account_id))
            fan.sleep(30)
            rt = runtimes[account_id]
        else
            local resp, err = poll_once(rt)
            if rt.stop then break end
            if not resp then
                failures = failures + 1
                print("[im_weixin] getUpdates error: " .. tostring(err) .. " (" .. failures .. ")")
                if failures >= 3 then
                    fan.sleep(30)
                    failures = 0
                else
                    fan.sleep(2)
                end
            else
                local is_err = (resp.ret ~= nil and resp.ret ~= 0)
                    or (resp.errcode ~= nil and resp.errcode ~= 0)
                if is_err then
                    local code = resp.errcode or resp.ret
                    if tonumber(code) == STALE_TOKEN_ERRCODE then
                        print("[im_weixin] stale token for " .. tostring(account_id) .. " → need_reauth")
                        mark_need_reauth(rt.user_id, account_id)
                        break
                    end
                    failures = failures + 1
                    print("[im_weixin] getUpdates ret=" .. tostring(resp.ret) ..
                        " errcode=" .. tostring(resp.errcode) .. " " .. tostring(resp.errmsg or ""))
                    fan.sleep(failures >= 3 and 30 or 2)
                    if failures >= 3 then failures = 0 end
                else
                    failures = 0
                    if type(resp.get_updates_buf) == "string" then
                        rt.get_updates_buf = resp.get_updates_buf
                        save_sync_buf(rt.user_id, account_id, resp.get_updates_buf)
                    end
                    if type(resp.longpolling_timeout_ms) == "number" and resp.longpolling_timeout_ms > 0 then
                        rt.long_poll_timeout = math.max(10, math.floor(resp.longpolling_timeout_ms / 1000))
                    end
                    local msgs = resp.msgs
                    if type(msgs) == "table" then
                        for _, msg in ipairs(msgs) do
                            local ok_p, perr = pcall(process_inbound_msg, rt, msg)
                            if not ok_p then
                                print("[im_weixin] process msg error: " .. tostring(perr))
                            end
                        end
                    end
                end
            end
        end
    end
    print("[im_weixin] monitor stop account=" .. tostring(account_id))
    if runtimes[account_id] and runtimes[account_id].stop then
        runtimes[account_id] = nil
    end
end

function M.start(account_cfg)
    if type(account_cfg) ~= "table" then return nil, "account_cfg required" end
    local account_id = account_cfg.account_id
    local token = account_cfg.credential
    local user_id = account_cfg.user_id
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    if type(token) ~= "string" or token == "" then
        -- Try load from DB.
        local row = load_account_row(user_id, account_id)
        if row then
            token = row.credential
            user_id = user_id or row.user_id
            if not account_cfg.config then
                account_cfg.config = decode_cfg(row.config_json)
            end
        end
    end
    if type(token) ~= "string" or token == "" then
        return nil, "credential (bot token) required"
    end
    local cfg = account_cfg.config or decode_cfg(account_cfg.config_json)
    local base_url = cfg.base_url or DEFAULT_BASE_URL
    local scanner_user_id = nil
    if type(cfg.scanner_user_id) == "string" and cfg.scanner_user_id ~= "" then
        scanner_user_id = cfg.scanner_user_id
    elseif cfg.scanner_user_id ~= nil then
        scanner_user_id = tostring(cfg.scanner_user_id)
    end
    -- Stop previous loop if any.
    if runtimes[account_id] then
        runtimes[account_id].stop = true
    end
    local buf = ""
    if type(cfg.get_updates_buf) == "string" then
        buf = cfg.get_updates_buf
    else
        buf = load_sync_buf(user_id, account_id)
    end
    runtimes[account_id] = {
        account_id = account_id,
        user_id = user_id,
        token = token,
        base_url = base_url,
        scanner_user_id = scanner_user_id,
        config = cfg,
        get_updates_buf = buf,
        long_poll_timeout = LONG_POLL_TIMEOUT_S,
        stop = false,
    }
    -- Ensure scanner peer binding exists (e.g. redeploy / restart after QR).
    if user_id and scanner_user_id then
        local im_core = require "im_core"
        if not im_core.resolve_binding("weixin", account_id, scanner_user_id) then
            local b, berr = im_core.bind_peer(
                user_id, "weixin", account_id, scanner_user_id,
                { display_name = "WeChat (QR scanner)" }
            )
            if not b then
                print("[im_weixin] start auto-bind failed: " .. tostring(berr))
            end
        end
    end
    -- Clear stale pause on intentional start (user re-authed / restarted).
    session_pause_until[account_id] = nil
    -- notifystart is HTTP (may yield) — keep it off the caller coroutine.
    coroutine.wrap(function()
        pcall(notify_lifecycle, token, base_url, "notifystart", cfg)
        local rt = runtimes[account_id]
        if not rt or rt.stop then
            return
        end
        run_loop(account_id)
    end)()
    return { ok = true, account_id = account_id }
end

function M.stop(account_id)
    local rt = runtimes[account_id]
    if rt then
        rt.stop = true
        pcall(notify_lifecycle, rt.token, rt.base_url, "notifystop", rt.config)
    end
    return true
end

local function send_typing(rt_or_opts, peer_id, status, context_token, account_id)
    -- status: 1=typing, 2=cancel. Requires typing_ticket from getconfig.
    local token = rt_or_opts.token
    local base_url = rt_or_opts.base_url or DEFAULT_BASE_URL
    local ticket, terr = resolve_typing_ticket({
        rt = rt_or_opts.rt,
        account_id = account_id or rt_or_opts.account_id,
        token = token,
        base_url = base_url,
        peer_id = peer_id,
        context_token = context_token,
        typing_ticket = rt_or_opts.typing_ticket,
    })
    if type(ticket) ~= "string" or ticket == "" then
        print(string.format(
            "[im_weixin] sendtyping SKIP peer=%s status=%s reason=no typing_ticket err=%s",
            tostring(peer_id), tostring(status or 1), tostring(terr or "empty")))
        return { ok = true, skipped = true, reason = "no typing_ticket" }
    end
    local url = ensure_slash(base_url) .. "ilink/bot/sendtyping"
    local body = json.encode({
        ilink_user_id = tostring(peer_id),
        typing_ticket = ticket,
        status = status or 1,
        base_info = build_base_info(),
    })
    local r, err = http_post(url, common_headers(token), body, 10)
    if not r then
        print(string.format(
            "[im_weixin] sendtyping FAIL peer=%s status=%s http_err=%s",
            tostring(peer_id), tostring(status or 1), tostring(err)))
        return { ok = false, error = err }
    end
    if r.responseCode and r.responseCode >= 400 then
        local msg = "sendtyping http " .. tostring(r.responseCode)
        print(string.format(
            "[im_weixin] sendtyping FAIL peer=%s status=%s %s body_head=%s",
            tostring(peer_id), tostring(status or 1), msg,
            type(r.body) == "string" and r.body:sub(1, 200) or ""))
        return { ok = false, error = msg }
    end
    local data = parse_json_body(r) or {}
    if data.ret and tonumber(data.ret) ~= 0 then
        local msg = tostring(data.errmsg or ("ret=" .. tostring(data.ret)))
        print(string.format(
            "[im_weixin] sendtyping FAIL peer=%s status=%s ret=%s err=%s",
            tostring(peer_id), tostring(status or 1), tostring(data.ret), msg))
        return { ok = false, error = msg }
    end
    print(string.format(
        "[im_weixin] sendtyping ok peer=%s status=%s",
        tostring(peer_id), tostring(status or 1)))
    return { ok = true, kind = (status == 2) and "typing_cancel" or "typing" }
end

-- Soft advisory length for text (iLink has no hard public limit like TG 4096;
-- very long single bubbles are still risky — prefer agent multi im_send_text).
local TEXT_SOFT_MAX = 4000

-- opts optional: { cfg, run_id }
local function post_sendmessage(token, base_url, peer_id, context_token, item, user_id, account_id, opts)
    opts = type(opts) == "table" and opts or {}
    if is_session_paused(account_id) then
        return { ok = false, error = "session paused (stale token; reauth required)" }
    end
    local cid = client_id()
    -- Strip markdown markers on TEXT items for WeChat bubble readability.
    if type(item) == "table" and type(item.text_item) == "table"
        and type(item.text_item.text) == "string" then
        item = {
            type = item.type,
            text_item = { text = strip_md_for_weixin(item.text_item.text) },
        }
        -- Preserve other optional fields if present.
        if item.create_time_ms then end -- no-op; rebuilt minimal TEXT item
    end
    local item_list = json.array()
    table.insert(item_list, item)
    local item_type = type(item) == "table" and item.type or nil
    local text_len = 0
    if type(item) == "table" and type(item.text_item) == "table"
        and type(item.text_item.text) == "string" then
        text_len = #item.text_item.text
    end
    if not context_token or context_token == "" then
        print(string.format(
            "[im_weixin] sendmessage WARN no context_token peer=%s type=%s text_len=%d (reply may fail)",
            tostring(peer_id), tostring(item_type), text_len))
    end
    local msg = {
        from_user_id = "",
        to_user_id = tostring(peer_id),
        client_id = cid,
        message_type = MessageType_BOT,
        message_state = MessageState_FINISH,
        item_list = item_list,
        context_token = context_token,
    }
    if type(opts.run_id) == "string" and opts.run_id ~= "" then
        msg.run_id = opts.run_id
    end
    local req = {
        msg = msg,
        base_info = build_base_info(opts.cfg),
    }
    local url = ensure_slash(base_url or DEFAULT_BASE_URL) .. "ilink/bot/sendmessage"
    local body = json.encode(req)
    local r, err = http_post(url, common_headers(token), body, API_TIMEOUT_S)
    if not r then
        local emsg = err or "sendmessage failed"
        print(string.format(
            "[im_weixin] sendmessage FAIL peer=%s type=%s http_err=%s",
            tostring(peer_id), tostring(item_type), tostring(emsg)))
        return { ok = false, error = emsg }
    end
    if r.responseCode and r.responseCode >= 400 then
        local emsg = "sendmessage http " .. tostring(r.responseCode)
        print(string.format(
            "[im_weixin] sendmessage FAIL peer=%s type=%s %s body_head=%s",
            tostring(peer_id), tostring(item_type), emsg,
            type(r.body) == "string" and r.body:sub(1, 200) or ""))
        return { ok = false, error = emsg }
    end
    local data = parse_json_body(r) or {}
    if data.ret and data.ret ~= 0 then
        if tonumber(data.ret) == STALE_TOKEN_ERRCODE or tonumber(data.errcode) == STALE_TOKEN_ERRCODE then
            mark_need_reauth(user_id, account_id)
            print("[im_weixin] sendmessage stale token → need_reauth account="
                .. tostring(account_id))
        end
        local emsg = tostring(data.errmsg or ("ret=" .. tostring(data.ret)))
        print(string.format(
            "[im_weixin] sendmessage FAIL peer=%s type=%s ret=%s err=%s",
            tostring(peer_id), tostring(item_type), tostring(data.ret), emsg))
        return { ok = false, error = emsg }
    end
    print(string.format(
        "[im_weixin] sendmessage ok peer=%s type=%s text_len=%d client_id=%s",
        tostring(peer_id), tostring(item_type), text_len, cid))
    return { ok = true, message_id = cid }
end

function M.send(outbound)
    if type(outbound) ~= "table" then
        return { ok = false, error = "outbound required" }
    end
    local account_id = outbound.account_id
    local peer_id = outbound.peer_id
    local text = outbound.text or outbound.caption or ""
    local kind = outbound.kind or "final"
    local media_kind = outbound.media_kind
    if type(account_id) ~= "string" or account_id == "" then
        print("[im_weixin] send FAIL: account_id required")
        return { ok = false, error = "account_id required" }
    end
    if peer_id == nil or tostring(peer_id) == "" then
        print("[im_weixin] send FAIL: peer_id required account=" .. tostring(account_id))
        return { ok = false, error = "peer_id required" }
    end
    local rt = runtimes[account_id]
    local token, base_url, user_id, cfg
    if rt then
        token, base_url, user_id = rt.token, rt.base_url, rt.user_id
        cfg = rt.config
    else
        local row = load_account_row(nil, account_id)
        if not row then
            print("[im_weixin] send FAIL: account not found " .. tostring(account_id))
            return { ok = false, error = "weixin account not found" }
        end
        token = row.credential
        user_id = row.user_id
        cfg = decode_cfg(row.config_json)
        base_url = cfg.base_url or DEFAULT_BASE_URL
    end
    if type(token) ~= "string" or token == "" then
        print("[im_weixin] send FAIL: token missing account=" .. tostring(account_id))
        return { ok = false, error = "weixin token missing" }
    end
    local context_token = nil
    if type(outbound.raw_ref) == "table" then
        context_token = outbound.raw_ref.context_token
    end
    if kind == "typing" or kind == "progress" then
        return send_typing({
            rt = rt,
            account_id = account_id,
            token = token,
            base_url = base_url,
        }, peer_id, 1, context_token, account_id)
    end
    if kind == "typing_cancel" then
        return send_typing({
            rt = rt,
            account_id = account_id,
            token = token,
            base_url = base_url,
        }, peer_id, 2, context_token, account_id)
    end

    -- Media outbound: image / voice / file / video via CDN.
    if media_kind == "image" or media_kind == "voice"
        or media_kind == "file" or media_kind == "video" then
        local ok_m, wxm = pcall(require, "im_weixin_media")
        if not ok_m or type(wxm) ~= "table" then
            local err = ok_m and "non-table" or tostring(wxm)
            print("[im_weixin] send media: require im_weixin_media FAILED: " .. err)
            return { ok = false, error = "im_weixin_media load failed: " .. err }
        end
        local media_args = type(outbound.media) == "table" and outbound.media or outbound
        local bytes, lerr = wxm.load_bytes_from_args(media_args)
        if not bytes then
            print(string.format(
                "[im_weixin] send media load FAIL kind=%s err=%s path=%s",
                tostring(media_kind), tostring(lerr),
                tostring(media_args and media_args.path)))
            return { ok = false, error = tostring(lerr or "load media failed") }
        end
        local upload_type = wxm.UPLOAD_FILE
        if media_kind == "image" then upload_type = wxm.UPLOAD_IMAGE
        elseif media_kind == "video" then upload_type = wxm.UPLOAD_VIDEO
        elseif media_kind == "voice" then upload_type = wxm.UPLOAD_VOICE
        elseif media_kind == "file" then upload_type = wxm.UPLOAD_FILE
        end
        local api_rt = rt or {
            token = token,
            base_url = base_url,
            user_id = user_id,
            account_id = account_id,
        }
        print(string.format(
            "[im_weixin] send media begin kind=%s bytes=%d peer=%s has_ctx=%s",
            tostring(media_kind), #bytes, tostring(peer_id),
            tostring(context_token ~= nil and context_token ~= "")))
        local uploaded, uerr = wxm.upload_bytes(bytes, peer_id, upload_type, {
            api_post = make_api_post(api_rt),
            cdn_base_url = (cfg and cfg.cdn_base_url) or wxm.DEFAULT_CDN_BASE,
        })
        if not uploaded then
            print("[im_weixin] send media CDN upload FAIL: " .. tostring(uerr))
            return { ok = false, error = tostring(uerr or "cdn upload failed") }
        end
        local media_item
        if media_kind == "image" then
            media_item = wxm.make_image_item(uploaded)
        elseif media_kind == "video" then
            media_item = wxm.make_video_item(uploaded, outbound.play_length)
        elseif media_kind == "voice" then
            media_item = wxm.make_voice_item(uploaded, {
                encode_type = outbound.encode_type or 6,
                playtime = outbound.playtime_ms,
                sample_rate = 16000,
            })
        else
            media_item = wxm.make_file_item(uploaded, outbound.file_name or "file.bin")
        end
        -- Caption as separate TEXT message first (openclaw style).
        -- One MessageItem per sendmessage request.
        local send_opts = {
            cfg = cfg,
            run_id = type(outbound.run_id) == "string" and outbound.run_id or nil,
        }
        local last
        if type(text) == "string" and text ~= "" then
            last = post_sendmessage(token, base_url, peer_id, context_token,
                wxm.make_text_item(text), user_id, account_id, send_opts)
            if not last.ok then return last end
        end
        last = post_sendmessage(token, base_url, peer_id, context_token,
            media_item, user_id, account_id, send_opts)
        return last
    end

    -- Tool progress bubbles (MessageItem type 11/12) — optional; client may ignore.
    if kind == "tool_call_start" or kind == "tool_call_result" then
        local send_opts = {
            cfg = cfg,
            run_id = type(outbound.run_id) == "string" and outbound.run_id or nil,
        }
        local tool_name = tostring(outbound.tool_name or outbound.name or "tool")
        local tool_call_id = outbound.tool_call_id and tostring(outbound.tool_call_id) or nil
        local item
        if kind == "tool_call_start" then
            item = {
                type = 11,
                create_time_ms = math.floor(now() * 1000),
                is_completed = false,
                tool_call_start_item = {
                    tool_name = tool_name,
                    tool_call_id = tool_call_id,
                },
            }
        else
            item = {
                type = 12,
                create_time_ms = math.floor(now() * 1000),
                is_completed = true,
                tool_call_result_item = {
                    tool_name = tool_name,
                    tool_call_id = tool_call_id,
                    status = tostring(outbound.status or "completed"),
                },
            }
        end
        return post_sendmessage(token, base_url, peer_id, context_token, item, user_id, account_id, send_opts)
    end

    -- Plain text / error final.
    if text == "" and (kind == "final" or kind == "error") then
        print(string.format(
            "[im_weixin] send skip empty text kind=%s peer=%s",
            tostring(kind), tostring(peer_id)))
        return { ok = true, skipped = true, reason = "empty text" }
    end
    if type(text) == "string" and #text > TEXT_SOFT_MAX then
        print(string.format(
            "[im_weixin] send text long len=%d soft_max=%d peer=%s (no auto-chunk; may fail upstream)",
            #text, TEXT_SOFT_MAX, tostring(peer_id)))
    end
    local item = {
        type = MessageItemType_TEXT,
        text_item = { text = text },
    }
    local send_opts = {
        cfg = cfg,
        run_id = type(outbound.run_id) == "string" and outbound.run_id or nil,
    }
    return post_sendmessage(token, base_url, peer_id, context_token, item, user_id, account_id, send_opts)
end

--- Resume active weixin accounts after process reload (best-effort).
function M.resume_all()
    pcall(function()
        ctxpool:safe(function(ctx)
            local rows = ctx.im_account("select",
                "where channel=? and status=?", "weixin", "active")
            if not rows then return end
            for _, row in ipairs(rows) do
                if type(row.credential) == "string" and row.credential ~= "" then
                    pcall(M.start, {
                        user_id = row.user_id,
                        account_id = row.account_id,
                        credential = row.credential,
                        config_json = row.config_json,
                    })
                end
            end
        end)
    end)
end

return M
