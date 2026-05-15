-- Telegram Bot API adapter (M3).
-- Inbound: getUpdates long-poll (default) OR webhook; media via getFile → .im_media/telegram.
-- Outbound: sendMessage + media (sendPhoto/Document/Video/Voice) with 4096-char text chunking.
-- Module: require("im_adapters_telegram"); id must be "telegram".

local json = require "fan.json"
local http = require "fan.http"
local md5 = require "md5"
local base64 = require "base64"
local ctxpool = require "ctxpool"
local fan = require "fan"
local lfs = require "lfs"
local multimodal = require "multimodal"

local M = {
    id = "telegram",
    label = "Telegram Bot",
}

-- Runtime token cache: account_id -> { token, user_id, webhook_secret }
local accounts = {}
-- Long-poll runtimes: account_id -> { stop, offset, token, user_id, ... }
local poll_runtimes = {}

local TG_API = "https://api.telegram.org"
local MAX_MESSAGE_LEN = 4096
local MAX_CAPTION_LEN = 1024
-- Bot API long-poll window (seconds). HTTP client timeout must be larger.
local POLL_TIMEOUT_S = 25
local POLL_HTTP_TIMEOUT_S = 40
-- Inline vision for inbound images (same ballpark as WeChat).
local MAX_INLINE_B64 = 4 * 1024 * 1024
-- Inbound documents (pdf/docx/xlsx) are inlined too so the agent can forward
-- them to the LLM as-is (mime set owned by multimodal.is_doc_mime).

local function now()
    return os.time()
end

local function random_secret()
    local parts = {}
    for i = 1, 16 do
        parts[i] = string.format("%02x", math.random(0, 255))
    end
    return table.concat(parts)
end

local function decode_config(cfg)
    if type(cfg) == "table" then return cfg end
    if type(cfg) ~= "string" or cfg == "" then return json.object() end
    local ok, t = pcall(json.decode, cfg)
    if ok and type(t) == "table" then return t end
    return json.object()
end

local function encode_config(t)
    if type(t) ~= "table" then return "{}" end
    if next(t) == nil then return "{}" end
    local ok, s = pcall(json.encode, t)
    return (ok and s) or "{}"
end

--- Ensure account row has webhook_secret in config_json; return secret.
-- Loads existing secret from DB when existing_config_json has none (avoid regenerating).
function M.ensure_webhook_secret(user_id, account_id, existing_config_json)
    local cfg = decode_config(existing_config_json)
    if type(cfg.webhook_secret) == "string" and #cfg.webhook_secret >= 16 then
        return cfg.webhook_secret, cfg
    end
    -- Prefer secret already stored on the account row.
    if tonumber(user_id) and type(account_id) == "string" and account_id ~= "" then
        pcall(function()
            ctxpool:safe(function(ctx)
                local row = ctx.im_account("one",
                    "where user_id=? and channel=? and account_id=?",
                    tonumber(user_id), "telegram", account_id)
                if row then
                    local db_cfg = decode_config(row.config_json)
                    if type(db_cfg.webhook_secret) == "string" and #db_cfg.webhook_secret >= 16 then
                        cfg = db_cfg
                    end
                end
            end)
        end)
        if type(cfg.webhook_secret) == "string" and #cfg.webhook_secret >= 16 then
            return cfg.webhook_secret, cfg
        end
    end
    cfg.webhook_secret = random_secret()
    if tonumber(user_id) and type(account_id) == "string" and account_id ~= "" then
        pcall(function()
            ctxpool:safe(function(ctx)
                local row = ctx.im_account("one",
                    "where user_id=? and channel=? and account_id=?",
                    tonumber(user_id), "telegram", account_id)
                if row then
                    local db_cfg = decode_config(row.config_json)
                    db_cfg.webhook_secret = cfg.webhook_secret
                    row.config_json = encode_config(db_cfg)
                    row.updated_at = now()
                    row:update()
                    cfg = db_cfg
                end
            end)
        end)
    end
    return cfg.webhook_secret, cfg
end

--- Resolve bot account by webhook path hook_id (secret or account_id).
-- @return { user_id, account_id, credential, webhook_secret, display_name } or nil, err
function M.resolve_hook(hook_id)
    if type(hook_id) ~= "string" or hook_id == "" then
        return nil, "hook_id required"
    end
    local found
    pcall(function()
        ctxpool:safe(function(ctx)
            -- Prefer exact account_id match.
            local by_id = ctx.im_account("select",
                "where channel=? and account_id=? and status=?",
                "telegram", hook_id, "active")
            if by_id and by_id[1] then
                found = by_id[1]
                return
            end
            -- Scan for webhook_secret in config_json (bounded: active telegram rows).
            local rows = ctx.im_account("select",
                "where channel=? and status=?", "telegram", "active")
            if not rows then return end
            for _, row in ipairs(rows) do
                local cfg = decode_config(row.config_json)
                if cfg.webhook_secret == hook_id then
                    found = row
                    return
                end
            end
        end)
    end)
    if not found then return nil, "unknown webhook" end
    local cfg = decode_config(found.config_json)
    local secret = cfg.webhook_secret or ""
    -- Cache for send.
    accounts[found.account_id] = {
        token = found.credential or "",
        user_id = found.user_id,
        webhook_secret = secret,
    }
    return {
        user_id = found.user_id,
        account_id = found.account_id,
        credential = found.credential or "",
        webhook_secret = secret,
        display_name = found.display_name or "",
        config = cfg,
    }
end

local function get_token(account_id)
    local cached = accounts[account_id]
    if cached and cached.token and cached.token ~= "" then
        return cached.token
    end
    local token
    pcall(function()
        ctxpool:safe(function(ctx)
            local row = ctx.im_account("one",
                "where channel=? and account_id=? and status=?",
                "telegram", account_id, "active")
            if row and row.credential and row.credential ~= "" then
                token = row.credential
                accounts[account_id] = {
                    token = token,
                    user_id = row.user_id,
                    webhook_secret = decode_config(row.config_json).webhook_secret,
                }
            end
        end)
    end)
    return token
end

local function is_idle_timeout_err(err)
    if type(err) ~= "string" or err == "" then return false end
    local e = string.lower(err)
    return e:find("timeout", 1, true) ~= nil
        or e:find("timed out", 1, true) ~= nil
        or e:find("time%-out", 1, true) ~= nil
end

-- @param opts optional { timeout?, conntimeout? }
local function tg_api(token, method, body_tbl, opts)
    if type(token) ~= "string" or token == "" then
        return nil, "bot token missing"
    end
    opts = type(opts) == "table" and opts or {}
    local url = TG_API .. "/bot" .. token .. "/" .. method
    local headers = { ["Content-Type"] = "application/json; charset=utf-8" }
    local body = nil
    if body_tbl ~= nil then
        local ok, enc = pcall(json.encode, body_tbl)
        if not ok then return nil, "encode failed" end
        body = enc
    end
    local timeout = tonumber(opts.timeout) or 30
    local conntimeout = tonumber(opts.conntimeout) or 10
    local r = http.post({
        url = url,
        headers = headers,
        body = body or "{}",
        timeout = timeout,
        conntimeout = conntimeout,
    })
    if not r or r.error then
        local err = (r and r.error) or "http error"
        if is_idle_timeout_err(err) then
            return nil, err, "idle_timeout"
        end
        return nil, err
    end
    if r.responseCode and r.responseCode >= 400 then
        local err_msg = "telegram http " .. tostring(r.responseCode)
        if type(r.body) == "string" and r.body ~= "" then
            local ok, j = pcall(json.decode, r.body)
            if ok and type(j) == "table" and j.description then
                err_msg = err_msg .. ": " .. tostring(j.description)
            end
        end
        return nil, err_msg
    end
    if type(r.body) ~= "string" or r.body == "" then
        return { ok = true }
    end
    local ok, j = pcall(json.decode, r.body)
    if not ok or type(j) ~= "table" then
        return nil, "invalid telegram response"
    end
    if j.ok == false then
        return nil, tostring(j.description or "telegram api error")
    end
    return j
end

local function basename_path(path)
    if type(path) ~= "string" or path == "" then return nil end
    local name = path:match("([^/\\]+)$")
    if type(name) == "string" and name ~= "" then
        return name:gsub('["\r\n]', "_")
    end
    return nil
end

local function guess_mime(filename, media_kind, hint)
    if type(hint) == "string" and hint ~= "" then return hint end
    local lower = type(filename) == "string" and filename:lower() or ""
    if lower:match("%.png$") then return "image/png" end
    if lower:match("%.jpe?g$") then return "image/jpeg" end
    if lower:match("%.gif$") then return "image/gif" end
    if lower:match("%.webp$") then return "image/webp" end
    if lower:match("%.mp4$") then return "video/mp4" end
    if lower:match("%.mov$") then return "video/quicktime" end
    if lower:match("%.ogg$") or lower:match("%.opus$") then return "audio/ogg" end
    if lower:match("%.mp3$") then return "audio/mpeg" end
    if lower:match("%.pdf$") then return "application/pdf" end
    if media_kind == "image" then return "image/jpeg" end
    if media_kind == "video" then return "video/mp4" end
    if media_kind == "voice" then return "audio/ogg" end
    return "application/octet-stream"
end

local function default_filename(media_kind, mime)
    if media_kind == "image" then
        if mime == "image/png" then return "image.png" end
        if mime == "image/webp" then return "image.webp" end
        if mime == "image/gif" then return "image.gif" end
        return "image.jpg"
    end
    if media_kind == "video" then return "video.mp4" end
    if media_kind == "voice" then return "voice.ogg" end
    return "file.bin"
end

--- Load raw bytes from tool media args: data_base64 | path | url (same contract as WeChat).
local function load_media_bytes(args)
    if type(args) ~= "table" then return nil, "media args required" end
    if type(args.data_base64) == "string" and args.data_base64 ~= "" then
        local s = args.data_base64
        local bare = s:match("^data:[^;]+;base64,(.+)$") or s
        bare = bare:gsub("%s+", "")
        local ok, bin = pcall(base64.decode, bare)
        if not ok or type(bin) ~= "string" or bin == "" then
            return nil, "invalid data_base64"
        end
        return bin
    end
    if type(args.path) == "string" and args.path ~= "" then
        local f, err = io.open(args.path, "rb")
        if not f then return nil, "open failed: " .. tostring(err or args.path) end
        local bin = f:read("*a")
        f:close()
        if type(bin) ~= "string" or bin == "" then
            return nil, "empty file: " .. args.path
        end
        return bin
    end
    if type(args.url) == "string" and args.url:match("^https?://") then
        local r = http.get({
            url = args.url,
            timeout = 90,
            conntimeout = 15,
        })
        if not r or r.error then
            return nil, (r and r.error) or "http get failed"
        end
        if r.responseCode and r.responseCode >= 400 then
            return nil, "http " .. tostring(r.responseCode)
        end
        if type(r.body) ~= "string" or r.body == "" then
            return nil, "empty download body"
        end
        return r.body
    end
    return nil, "data_base64, path, or url required"
end

--- Multipart POST for Bot API file uploads (sendPhoto etc.).
-- @param fields plain string fields (chat_id, caption, …)
-- @param file { name, filename, content_type, data }
local function tg_api_multipart(token, method, fields, file, opts)
    if type(token) ~= "string" or token == "" then
        return nil, "bot token missing"
    end
    if type(file) ~= "table" or type(file.data) ~= "string" then
        return nil, "file data required"
    end
    opts = type(opts) == "table" and opts or {}
    local boundary = string.format("----luanTg%08x%08x", math.random(0, 0xffffffff), now())
    local chunks = {}
    if type(fields) == "table" then
        for k, v in pairs(fields) do
            if v ~= nil and k ~= nil then
                table.insert(chunks, "--" .. boundary .. "\r\n")
                table.insert(chunks, 'Content-Disposition: form-data; name="'
                    .. tostring(k) .. '"\r\n\r\n')
                table.insert(chunks, tostring(v) .. "\r\n")
            end
        end
    end
    local fname = tostring(file.filename or "file.bin"):gsub('["\r\n\\]', "_")
    local ctype = file.content_type or "application/octet-stream"
    local field_name = tostring(file.name or "document")
    table.insert(chunks, "--" .. boundary .. "\r\n")
    table.insert(chunks, 'Content-Disposition: form-data; name="' .. field_name
        .. '"; filename="' .. fname .. '"\r\n')
    table.insert(chunks, "Content-Type: " .. ctype .. "\r\n\r\n")
    table.insert(chunks, file.data)
    table.insert(chunks, "\r\n--" .. boundary .. "--\r\n")
    local body = table.concat(chunks)
    local url = TG_API .. "/bot" .. token .. "/" .. method
    local r = http.post({
        url = url,
        headers = {
            ["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
        },
        body = body,
        timeout = tonumber(opts.timeout) or 120,
        conntimeout = tonumber(opts.conntimeout) or 20,
    })
    if not r or r.error then
        return nil, (r and r.error) or "http error"
    end
    if r.responseCode and r.responseCode >= 400 then
        local err_msg = "telegram http " .. tostring(r.responseCode)
        if type(r.body) == "string" and r.body ~= "" then
            local ok, j = pcall(json.decode, r.body)
            if ok and type(j) == "table" and j.description then
                err_msg = err_msg .. ": " .. tostring(j.description)
            end
        end
        return nil, err_msg
    end
    if type(r.body) ~= "string" or r.body == "" then
        return { ok = true }
    end
    local ok, j = pcall(json.decode, r.body)
    if not ok or type(j) ~= "table" then
        return nil, "invalid telegram response"
    end
    if j.ok == false then
        return nil, tostring(j.description or "telegram api error")
    end
    return j
end

local function media_method_field(media_kind)
    if media_kind == "image" then return "sendPhoto", "photo", "upload_photo" end
    if media_kind == "video" then return "sendVideo", "video", "upload_video" end
    if media_kind == "voice" then return "sendVoice", "voice", "upload_voice" end
    return "sendDocument", "document", "upload_document"
end

--- Split caption for Bot API: first part ≤ MAX_CAPTION_LEN (prefer newline), rest follows as text.
-- @return caption_head, caption_rest (rest may be "")
local function split_caption(caption)
    if type(caption) ~= "string" or caption == "" then
        return "", ""
    end
    if #caption <= MAX_CAPTION_LEN then
        return caption, ""
    end
    local cut = MAX_CAPTION_LEN
    -- Prefer breaking at last newline in the last ~200 bytes of the head window.
    local window = caption:sub(1, MAX_CAPTION_LEN)
    local nl = window:match(".*\n()")
    if type(nl) == "number" and nl > (MAX_CAPTION_LEN - 200) then
        cut = nl - 1
    end
    if cut < 1 then cut = MAX_CAPTION_LEN end
    local head = caption:sub(1, cut)
    local rest = caption:sub(cut + 1):gsub("^%s+", "")
    return head, rest
end

--- After media is sent, push caption overflow as follow-up sendMessage chunks (best-effort).
local function send_caption_overflow(token, chat_id, rest, primary_mid)
    if type(rest) ~= "string" or rest == "" then
        return primary_mid, 0, nil
    end
    local chunks = M.split_text(rest, MAX_MESSAGE_LEN)
    local last_id = primary_mid
    local sent = 0
    for _, chunk in ipairs(chunks) do
        if type(chunk) == "string" and chunk ~= "" then
            local res, err = tg_api(token, "sendMessage", {
                chat_id = chat_id,
                text = chunk,
                disable_web_page_preview = true,
            })
            if not res then
                return last_id, sent, err or "sendMessage overflow failed"
            end
            sent = sent + 1
            if res.result and res.result.message_id then
                last_id = tostring(res.result.message_id)
            end
        end
    end
    return last_id, sent, nil
end

--- Send photo/document/video/voice via Bot API.
-- media: { path?, data_base64?, url?, mime?, file_name? }
-- Caption >1024: head on media, remainder as follow-up sendMessage (not silent drop).
local function send_media(token, chat_id, media_kind, outbound)
    local media = type(outbound.media) == "table" and outbound.media or {}
    -- Allow top-level path/url/data for convenience.
    if not media.path and outbound.path then media.path = outbound.path end
    if not media.url and outbound.url then media.url = outbound.url end
    if not media.data_base64 and outbound.data_base64 then
        media.data_base64 = outbound.data_base64
    end
    if not media.mime and outbound.mime then media.mime = outbound.mime end
    local full_caption = outbound.caption or outbound.text or ""
    if type(full_caption) ~= "string" then full_caption = "" end
    local caption, caption_rest = split_caption(full_caption)
    local method, field, action = media_method_field(media_kind)
    pcall(function()
        tg_api(token, "sendChatAction", { chat_id = chat_id, action = action })
    end)

    local file_name = outbound.file_name or media.file_name
        or basename_path(media.path)
    local mime = guess_mime(file_name, media_kind, media.mime)
    if not file_name or file_name == "" then
        file_name = default_filename(media_kind, mime)
    end

    local function finish_ok(mid, extra)
        local last_id, overflow_n, oerr = send_caption_overflow(
            token, chat_id, caption_rest, mid)
        local out = {
            ok = true,
            message_id = last_id or mid,
            media_kind = media_kind,
            media_message_id = mid,
            caption_overflow = overflow_n or 0,
        }
        if type(extra) == "table" then
            for k, v in pairs(extra) do out[k] = v end
        end
        if oerr then
            -- Media already delivered; surface overflow failure without failing the send.
            out.caption_overflow_error = tostring(oerr)
            print("[im_telegram] caption overflow sendMessage fail: " .. tostring(oerr))
        end
        return out
    end

    -- Prefer remote URL without re-download when no local bytes.
    local has_local = (type(media.path) == "string" and media.path ~= "")
        or (type(media.data_base64) == "string" and media.data_base64 ~= "")
    if (not has_local) and type(media.url) == "string" and media.url:match("^https?://") then
        local body = {
            chat_id = chat_id,
        }
        body[field] = media.url
        if caption ~= "" then body.caption = caption end
        local res, err = tg_api(token, method, body, { timeout = 90, conntimeout = 20 })
        if not res then
            return { ok = false, error = err or (method .. " failed") }
        end
        local mid = res.result and res.result.message_id
        mid = mid and tostring(mid) or nil
        return finish_ok(mid)
    end

    local bytes, lerr = load_media_bytes(media)
    if not bytes then
        return { ok = false, error = tostring(lerr or "load media failed") }
    end
    local fields = { chat_id = tostring(chat_id) }
    if caption ~= "" then fields.caption = caption end
    local res, err = tg_api_multipart(token, method, fields, {
        name = field,
        filename = file_name,
        content_type = mime,
        data = bytes,
    }, { timeout = 120 })
    if not res then
        return { ok = false, error = err or (method .. " multipart failed") }
    end
    local mid = res.result and res.result.message_id
    mid = mid and tostring(mid) or nil
    return finish_ok(mid, { bytes = #bytes })
end

--- Resolve chat/user via Bot API getChat (Settings link peer).
-- Must sit after local tg_api (Lua local visibility).
-- @return { peer_id, display_name, chat_type, username? } or nil, err
function M.resolve_peer(account_id, peer_id)
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    if peer_id == nil or peer_id == "" then
        return nil, "peer_id required"
    end
    local token = get_token(account_id)
    if not token then
        return nil, "telegram token not found for account"
    end
    local chat_id = peer_id
    if type(peer_id) == "string" and peer_id:match("^-?%d+$") then
        chat_id = tonumber(peer_id) or peer_id
    end
    local res, err = tg_api(token, "getChat", { chat_id = chat_id })
    if not res then
        return nil, err or "getChat failed"
    end
    local chat = res.result
    if type(chat) ~= "table" or chat.id == nil then
        return nil, "chat not found"
    end
    local display_name = ""
    if type(chat.title) == "string" and chat.title ~= "" then
        display_name = chat.title
    else
        local parts = {}
        if type(chat.first_name) == "string" then table.insert(parts, chat.first_name) end
        if type(chat.last_name) == "string" then table.insert(parts, chat.last_name) end
        display_name = table.concat(parts, " ")
        if display_name == "" and type(chat.username) == "string" then
            display_name = chat.username
        end
    end
    return {
        peer_id = tostring(chat.id),
        display_name = display_name,
        chat_type = chat.type,
        username = type(chat.username) == "string" and chat.username or nil,
    }
end

--- Split text into Telegram-safe chunks (byte-oriented, prefer newline breaks).
function M.split_text(text, max_len)
    max_len = tonumber(max_len) or MAX_MESSAGE_LEN
    text = tostring(text or "")
    if #text == 0 then return { "" } end
    if #text <= max_len then return { text } end
    local parts = {}
    while #text > max_len do
        local chunk = text:sub(1, max_len)
        local br = nil
        -- Prefer last newline in the second half of the chunk.
        local search_from = math.floor(max_len / 2)
        for i = max_len, search_from, -1 do
            if chunk:sub(i, i) == "\n" then
                br = i
                break
            end
        end
        if not br then
            -- Prefer last space.
            for i = max_len, search_from, -1 do
                local c = chunk:sub(i, i)
                if c == " " or c == "\t" then
                    br = i
                    break
                end
            end
        end
        if br and br > 0 then
            chunk = text:sub(1, br)
            text = text:sub(br + 1)
        else
            text = text:sub(max_len + 1)
        end
        -- Trim leading newlines on remainder
        table.insert(parts, chunk)
        text = text:gsub("^\n+", "")
    end
    if #text > 0 then table.insert(parts, text) end
    if #parts == 0 then table.insert(parts, "") end
    return parts
end

local function stop_poll(account_id)
    local rt = poll_runtimes[account_id]
    if rt then
        rt.stop = true
    end
end

local function poll_once(rt)
    if not rt or not rt.token then
        return nil, "no runtime"
    end
    local body = {
        timeout = POLL_TIMEOUT_S,
        allowed_updates = json.array(),
    }
    table.insert(body.allowed_updates, "message")
    table.insert(body.allowed_updates, "edited_message")
    if type(rt.offset) == "number" and rt.offset > 0 then
        body.offset = rt.offset
    end
    local res, err, kind = tg_api(rt.token, "getUpdates", body, {
        timeout = POLL_HTTP_TIMEOUT_S,
        conntimeout = 15,
    })
    if not res then
        if kind == "idle_timeout" or is_idle_timeout_err(err) then
            -- Long-poll idle exit: no updates this window.
            return { ok = true, result = json.array() }
        end
        return nil, err or "getUpdates failed"
    end
    return res
end

local function run_poll_loop(account_id)
    local rt = poll_runtimes[account_id]
    if not rt then return end
    print("[im_telegram] poll start account=" .. tostring(account_id))
    local failures = 0
    while rt and not rt.stop do
        local resp, err = poll_once(rt)
        if rt.stop then break end
        if not resp then
            failures = failures + 1
            print("[im_telegram] getUpdates error: " .. tostring(err)
                .. " (" .. tostring(failures) .. ")")
            -- Common: webhook still set → must deleteWebhook for getUpdates.
            if type(err) == "string" and err:lower():find("webhook", 1, true) then
                local dres, derr = tg_api(rt.token, "deleteWebhook", {
                    drop_pending_updates = false,
                })
                print("[im_telegram] deleteWebhook after conflict: "
                    .. (dres and "ok" or tostring(derr)))
            end
            fan.sleep(failures >= 3 and 10 or 2)
            if failures >= 5 then failures = 0 end
        else
            failures = 0
            local list = resp.result
            if type(list) == "table" then
                for _, upd in ipairs(list) do
                    if type(upd) == "table" then
                        local uid = tonumber(upd.update_id)
                        if uid and (not rt.offset or uid + 1 > rt.offset) then
                            rt.offset = uid + 1
                        end
                        local ok_h, herr = pcall(M.handle_update, upd, {
                            account_id = account_id,
                            user_id = rt.user_id,
                            credential = rt.token,
                            webhook_secret = rt.webhook_secret,
                        })
                        if not ok_h then
                            print("[im_telegram] handle_update error: " .. tostring(herr))
                        end
                    end
                end
            end
        end
        rt = poll_runtimes[account_id]
    end
    print("[im_telegram] poll stop account=" .. tostring(account_id))
    if poll_runtimes[account_id] and poll_runtimes[account_id].stop then
        poll_runtimes[account_id] = nil
    end
end

--- Start bot runtime.
-- Default inbound mode = getUpdates long-poll (LAN-friendly).
-- Pass webhook_url (absolute https) to register setWebhook and skip poll.
-- Pass mode="webhook" without url to only cache token (external setWebhook).
-- Pass mode="poll" | poll=true to force poll even if webhook_url present (clears webhook).
function M.start(account_cfg)
    if type(account_cfg) ~= "table" then return nil, "account_cfg required" end
    local account_id = account_cfg.account_id
    local token = account_cfg.credential
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    if type(token) ~= "string" or token == "" then
        return nil, "credential (bot token) required"
    end
    local secret = nil
    if type(account_cfg.config_json) == "string" then
        secret = decode_config(account_cfg.config_json).webhook_secret
    elseif type(account_cfg.config) == "table" then
        secret = account_cfg.config.webhook_secret
    end
    if type(account_cfg.webhook_secret) == "string" then
        secret = account_cfg.webhook_secret
    end
    accounts[account_id] = {
        token = token,
        user_id = account_cfg.user_id,
        webhook_secret = secret,
    }

    local mode = account_cfg.mode
    if type(mode) ~= "string" or mode == "" then
        if account_cfg.poll == true then
            mode = "poll"
        elseif type(account_cfg.webhook_url) == "string" and account_cfg.webhook_url ~= "" then
            mode = "webhook"
        else
            mode = "poll"
        end
    end
    mode = string.lower(mode)

    -- Stop any previous poll loop for this account.
    stop_poll(account_id)

    if mode == "webhook" then
        if type(account_cfg.webhook_url) == "string" and account_cfg.webhook_url ~= "" then
            local body = {
                url = account_cfg.webhook_url,
                drop_pending_updates = false,
                allowed_updates = json.array(),
            }
            table.insert(body.allowed_updates, "message")
            table.insert(body.allowed_updates, "edited_message")
            if secret and secret ~= "" then
                body.secret_token = secret
            end
            local res, err = tg_api(token, "setWebhook", body)
            if not res then
                return nil, err or "setWebhook failed"
            end
            return { ok = true, mode = "webhook", webhook = true }
        end
        -- Token cached only; caller registers webhook separately.
        return { ok = true, mode = "webhook", webhook = false }
    end

    -- mode == poll (default): long-poll in a dedicated coroutine.
    -- deleteWebhook uses fan.http (yields) — keep off the entry coroutine
    -- (resume_all / service start); HTTP handler cos are fine but wrap is uniform.
    poll_runtimes[account_id] = {
        account_id = account_id,
        user_id = account_cfg.user_id,
        token = token,
        webhook_secret = secret,
        offset = nil,
        stop = false,
        started_at = now(),
    }
    coroutine.wrap(function()
        local dres, derr = tg_api(token, "deleteWebhook", {
            drop_pending_updates = false,
        })
        if not dres then
            -- Non-fatal: may already be clear; getUpdates will error if webhook still set.
            print("[im_telegram] deleteWebhook: " .. tostring(derr or "failed"))
        end
        local rt = poll_runtimes[account_id]
        if not rt or rt.stop then
            return
        end
        run_poll_loop(account_id)
    end)()
    return { ok = true, mode = "poll", poll = true }
end

function M.stop(account_id)
    if type(account_id) == "string" then
        stop_poll(account_id)
        accounts[account_id] = nil
    end
    return true
end

--- Whether a getUpdates loop is running for this account.
function M.is_polling(account_id)
    local rt = poll_runtimes[account_id]
    return rt ~= nil and not rt.stop
end

function M.poll_status(account_id)
    local rt = poll_runtimes[account_id]
    if not rt or rt.stop then
        return { polling = false }
    end
    return {
        polling = true,
        offset = rt.offset,
        started_at = rt.started_at,
        user_id = rt.user_id,
    }
end

--- Resume active telegram accounts in poll mode after process reload.
function M.resume_all()
    pcall(function()
        ctxpool:safe(function(ctx)
            local rows = ctx.im_account("select",
                "where channel=? and status=?", "telegram", "active")
            if not rows then return end
            for _, row in ipairs(rows) do
                if type(row.credential) == "string" and row.credential ~= "" then
                    local cfg = decode_config(row.config_json)
                    -- Skip accounts that prefer webhook (explicit config).
                    local prefer_webhook = cfg.inbound_mode == "webhook"
                        or (type(cfg.webhook_url) == "string" and cfg.webhook_url ~= "")
                    if not prefer_webhook then
                        pcall(M.start, {
                            user_id = row.user_id,
                            account_id = row.account_id,
                            credential = row.credential,
                            config_json = row.config_json,
                            mode = "poll",
                        })
                    end
                end
            end
        end)
    end)
end

--- Absolute webhook URL for this bot (account_id path; secret_token still set on register).
-- @param base_url e.g. "https://example.com" (no trailing slash required)
function M.webhook_url_for(base_url, account_id)
    if type(base_url) ~= "string" or base_url == "" then
        return nil, "base_url required"
    end
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    local base = base_url:gsub("%s+", ""):gsub("/+$", "")
    if not base:match("^https://") then
        return nil, "base_url must be https:// (Telegram requires HTTPS webhooks)"
    end
    return base .. "/_api/im/telegram/webhook/" .. account_id
end

local function load_webhook_secret(account_id)
    local cached = accounts[account_id]
    if cached and type(cached.webhook_secret) == "string" and cached.webhook_secret ~= "" then
        return cached.webhook_secret
    end
    local secret
    pcall(function()
        ctxpool:safe(function(ctx)
            local row = ctx.im_account("one",
                "where channel=? and account_id=? and status=?",
                "telegram", account_id, "active")
            if row then
                secret = decode_config(row.config_json).webhook_secret
                if row.credential and row.credential ~= "" then
                    accounts[account_id] = {
                        token = row.credential,
                        user_id = row.user_id,
                        webhook_secret = secret,
                    }
                end
            end
        end)
    end)
    return secret
end

--- Register or update Telegram setWebhook for this bot.
-- @param account_id bot account id
-- @param webhook_url absolute https URL, or pass opts.base_url to build path
-- @param opts { base_url?, drop_pending_updates? }
-- @return { ok, url, result? } or nil, err
function M.set_webhook(account_id, webhook_url, opts)
    opts = type(opts) == "table" and opts or {}
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    local url = webhook_url
    if (type(url) ~= "string" or url == "") and type(opts.base_url) == "string" then
        local built, berr = M.webhook_url_for(opts.base_url, account_id)
        if not built then return nil, berr end
        url = built
    end
    if type(url) ~= "string" or url == "" then
        return nil, "webhook_url or base_url required"
    end
    if not url:match("^https://") then
        return nil, "webhook URL must be https://"
    end
    local token = get_token(account_id)
    if not token then
        return nil, "telegram token not found for account"
    end
    local secret = load_webhook_secret(account_id)
    local body = {
        url = url,
        drop_pending_updates = opts.drop_pending_updates == true,
        allowed_updates = json.array(),
    }
    table.insert(body.allowed_updates, "message")
    table.insert(body.allowed_updates, "edited_message")
    if type(secret) == "string" and secret ~= "" then
        body.secret_token = secret
    end
    local res, err = tg_api(token, "setWebhook", body)
    if not res then
        return nil, err or "setWebhook failed"
    end
    return {
        ok = true,
        url = url,
        description = res.description,
        result = res.result,
    }
end

--- Query Telegram getWebhookInfo for this bot.
-- @return { ok, url, pending_update_count, last_error_date, last_error_message, ... } or nil, err
function M.get_webhook_info(account_id)
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    local token = get_token(account_id)
    if not token then
        return nil, "telegram token not found for account"
    end
    local res, err = tg_api(token, "getWebhookInfo")
    if not res then
        return nil, err or "getWebhookInfo failed"
    end
    local info = type(res.result) == "table" and res.result or res
    return {
        ok = true,
        url = info.url or "",
        has_custom_certificate = info.has_custom_certificate,
        pending_update_count = info.pending_update_count,
        last_error_date = info.last_error_date,
        last_error_message = info.last_error_message,
        max_connections = info.max_connections,
        ip_address = info.ip_address,
        allowed_updates = info.allowed_updates,
    }
end

function M.send(outbound)
    if type(outbound) ~= "table" then
        return { ok = false, error = "outbound required" }
    end
    local account_id = outbound.account_id
    local peer_id = outbound.peer_id
    local text = outbound.text or ""
    local kind = outbound.kind or "final"
    if type(account_id) ~= "string" or account_id == "" then
        return { ok = false, error = "account_id required" }
    end
    if type(peer_id) ~= "string" and type(peer_id) ~= "number" then
        return { ok = false, error = "peer_id required" }
    end
    local token = get_token(account_id)
    if not token then
        return { ok = false, error = "telegram token not found for account" }
    end
    local chat_id = peer_id
    if type(peer_id) == "string" and peer_id:match("^-?%d+$") then
        chat_id = tonumber(peer_id) or peer_id
    end
    -- Typing / progress: ChatAction only (no message spam).
    if kind == "typing" or kind == "progress" then
        local res, err = tg_api(token, "sendChatAction", {
            chat_id = chat_id,
            action = "typing",
        })
        if not res then
            return { ok = false, error = err or "sendChatAction failed" }
        end
        return { ok = true, kind = kind }
    end
    if kind == "typing_cancel" then
        return { ok = true, kind = kind }
    end
    -- Media: photo / document / video / voice (Bot API multipart or URL).
    local mk = outbound.media_kind
    if mk == "image" or mk == "voice" or mk == "file" or mk == "video" then
        return send_media(token, chat_id, mk, outbound)
    end
    local chunks = M.split_text(text, MAX_MESSAGE_LEN)
    local last_id = nil
    local sent = 0
    for _, chunk in ipairs(chunks) do
        if chunk == nil then chunk = "" end
        if chunk ~= "" or (#chunks == 1) then
            local res, err = tg_api(token, "sendMessage", {
                chat_id = chat_id,
                text = chunk,
                disable_web_page_preview = true,
            })
            if not res then
                return { ok = false, error = err or "sendMessage failed", sent = sent }
            end
            sent = sent + 1
            if res.result and res.result.message_id then
                last_id = tostring(res.result.message_id)
            end
        end
    end
    return { ok = true, message_id = last_id, chunks = sent }
end

--- Best-effort reaction on a user message (e.g. 👀 while agent is working).
-- emoji nil/"" clears reactions. Requires Bot API ≥7.0; failures are non-fatal.
-- @return { ok=true } or { ok=false, error=... }
function M.set_message_reaction(account_id, chat_id, message_id, emoji)
    if type(account_id) ~= "string" or account_id == "" then
        return { ok = false, error = "account_id required" }
    end
    if chat_id == nil or message_id == nil or message_id == "" then
        return { ok = false, error = "chat_id and message_id required" }
    end
    local token = get_token(account_id)
    if not token then
        return { ok = false, error = "telegram token not found for account" }
    end
    local cid = chat_id
    if type(chat_id) == "string" and chat_id:match("^-?%d+$") then
        cid = tonumber(chat_id) or chat_id
    end
    local mid = message_id
    if type(message_id) == "string" and message_id:match("^%d+$") then
        mid = tonumber(message_id) or message_id
    end
    local reaction = json.array()
    if type(emoji) == "string" and emoji ~= "" then
        table.insert(reaction, { type = "emoji", emoji = emoji })
    end
    local res, err = tg_api(token, "setMessageReaction", {
        chat_id = cid,
        message_id = mid,
        reaction = reaction,
    })
    if not res then
        return { ok = false, error = err or "setMessageReaction failed" }
    end
    return { ok = true }
end

local function ensure_dir(path)
    if type(path) ~= "string" or path == "" then return false end
    local cur = path:sub(1, 1) == "/" and "" or nil
    for part in string.gmatch(path, "[^/]+") do
        if cur == nil then
            cur = part
        elseif cur == "" then
            cur = "/" .. part
        else
            cur = cur .. "/" .. part
        end
        local attr = lfs.attributes(cur)
        if not attr then
            local ok, err = lfs.mkdir(cur)
            if not ok then
                -- race: may already exist
                attr = lfs.attributes(cur)
                if not attr or attr.mode ~= "directory" then
                    return false, err
                end
            end
        elseif attr.mode ~= "directory" then
            return false, "not a directory: " .. cur
        end
    end
    return true
end

--- Media under target_slug sandbox: workspace_base/.im_media/telegram/
-- @return abs_dir, rel_dir (".im_media/telegram")
local function media_dir_for(user_id, target_slug)
    local im_core = require "im_core"
    local abs, rel
    if type(im_core.im_media_dir) == "function" then
        abs, rel = im_core.im_media_dir(user_id, target_slug, "telegram")
    else
        local base = (documentRoot or "") .. "workspaces/" .. tostring(user_id or 0)
        rel = ".im_media/telegram"
        abs = base .. "/" .. rel
    end
    pcall(ensure_dir, abs)
    return abs, rel or ".im_media/telegram"
end

local function write_bin(path, data)
    local f, err = io.open(path, "wb")
    if not f then return nil, err end
    f:write(data or "")
    f:close()
    return true
end

local function ext_for_kind_mime(kind, mime, file_name)
    if type(file_name) == "string" then
        local ext = file_name:match("%.([%w]+)$")
        if ext and #ext <= 8 then return "." .. ext:lower() end
    end
    mime = type(mime) == "string" and mime:lower() or ""
    if mime:find("png", 1, true) then return ".png" end
    if mime:find("webp", 1, true) then return ".webp" end
    if mime:find("gif", 1, true) then return ".gif" end
    if mime:find("jpeg", 1, true) or mime:find("jpg", 1, true) then return ".jpg" end
    if mime:find("mp4", 1, true) then return ".mp4" end
    if mime:find("ogg", 1, true) then return ".ogg" end
    if mime:find("mpeg", 1, true) or mime:find("mp3", 1, true) then return ".mp3" end
    if mime:find("pdf", 1, true) then return ".pdf" end
    if kind == "image" then return ".jpg" end
    if kind == "video" then return ".mp4" end
    if kind == "voice" then return ".ogg" end
    return ".bin"
end

--- Bot API getFile → download bytes from file_path.
local function download_tg_file(token, file_id)
    if type(file_id) ~= "string" or file_id == "" then
        return nil, "file_id required"
    end
    local info, err = tg_api(token, "getFile", { file_id = file_id })
    if not info then return nil, err or "getFile failed" end
    local result = info.result
    if type(result) ~= "table" or type(result.file_path) ~= "string" or result.file_path == "" then
        return nil, "getFile missing file_path"
    end
    local url = TG_API .. "/file/bot" .. token .. "/" .. result.file_path
    local r = http.get({
        url = url,
        timeout = 120,
        conntimeout = 20,
    })
    if not r or r.error then
        return nil, (r and r.error) or "file download failed"
    end
    if r.responseCode and r.responseCode >= 400 then
        return nil, "file http " .. tostring(r.responseCode)
    end
    if type(r.body) ~= "string" or r.body == "" then
        return nil, "empty file body"
    end
    return {
        bytes = r.body,
        file_path = result.file_path,
        file_size = result.file_size or #r.body,
    }
end

local function push_file_ref(list, kind, file_id, meta)
    if type(file_id) ~= "string" or file_id == "" then return end
    table.insert(list, {
        kind = kind,
        file_id = file_id,
        meta = meta or json.object(),
    })
end

--- Collect downloadable media refs from a Telegram Message.
local function iter_tg_media_refs(msg)
    local refs = json.array()
    if type(msg) ~= "table" then return refs end
    if type(msg.photo) == "table" then
        -- Largest size is last in Bot API photo array.
        local best = nil
        for _, p in ipairs(msg.photo) do
            if type(p) == "table" and type(p.file_id) == "string" then
                best = p
            end
        end
        if best then
            push_file_ref(refs, "image", best.file_id, {
                width = best.width,
                height = best.height,
                file_unique_id = best.file_unique_id,
            })
        end
    end
    if type(msg.document) == "table" and type(msg.document.file_id) == "string" then
        local d = msg.document
        push_file_ref(refs, "file", d.file_id, {
            file_name = d.file_name,
            mime_type = d.mime_type,
            file_unique_id = d.file_unique_id,
        })
    end
    if type(msg.video) == "table" and type(msg.video.file_id) == "string" then
        local v = msg.video
        push_file_ref(refs, "video", v.file_id, {
            file_name = v.file_name,
            mime_type = v.mime_type,
            duration = v.duration,
            width = v.width,
            height = v.height,
        })
    end
    if type(msg.voice) == "table" and type(msg.voice.file_id) == "string" then
        local v = msg.voice
        push_file_ref(refs, "voice", v.file_id, {
            mime_type = v.mime_type or "audio/ogg",
            duration = v.duration,
        })
    end
    if type(msg.audio) == "table" and type(msg.audio.file_id) == "string" then
        local a = msg.audio
        push_file_ref(refs, "file", a.file_id, {
            file_name = a.file_name or (a.title and (tostring(a.title) .. ".mp3")) or "audio.mp3",
            mime_type = a.mime_type or "audio/mpeg",
            duration = a.duration,
            title = a.title,
            performer = a.performer,
        })
    end
    if type(msg.animation) == "table" and type(msg.animation.file_id) == "string" then
        local a = msg.animation
        push_file_ref(refs, "file", a.file_id, {
            file_name = a.file_name or "animation.mp4",
            mime_type = a.mime_type or "video/mp4",
            width = a.width,
            height = a.height,
        })
    end
    if type(msg.video_note) == "table" and type(msg.video_note.file_id) == "string" then
        local v = msg.video_note
        push_file_ref(refs, "video", v.file_id, {
            file_name = "video_note.mp4",
            mime_type = "video/mp4",
            duration = v.duration,
            length = v.length,
        })
    end
    if type(msg.sticker) == "table" and type(msg.sticker.file_id) == "string" then
        local s = msg.sticker
        local kind = "file"
        local mime = "image/webp"
        local name = "sticker.webp"
        if s.is_animated then
            mime = "application/x-tgsticker"
            name = "sticker.tgs"
        elseif s.is_video then
            kind = "video"
            mime = "video/webm"
            name = "sticker.webm"
        end
        push_file_ref(refs, kind, s.file_id, {
            file_name = name,
            mime_type = mime,
            emoji = s.emoji,
            set_name = s.set_name,
        })
    end
    return refs
end

--- Download inbound media; write under {workspace_base}/.im_media/telegram/.
-- entry.path is **slug-relative** (e.g. .im_media/telegram/foo.jpg) for agent tools.
-- @return media_list, stats
local function collect_inbound_media(token, user_id, msg, message_id, target_slug)
    local media_list = json.array()
    local stats = {
        attempted = 0,
        ok = 0,
        failed = 0,
        last_err = nil,
        reason = nil,
    }
    if type(token) ~= "string" or token == "" then
        stats.reason = "no_token"
        stats.last_err = "token missing"
        return media_list, stats
    end
    local refs = iter_tg_media_refs(msg)
    if #refs == 0 then
        stats.reason = "no_media_items"
        return media_list, stats
    end
    local dir, rel_dir = media_dir_for(user_id, target_slug)
    local tag = tostring(message_id or msg.message_id or now())
    for i, ref in ipairs(refs) do
        stats.attempted = stats.attempted + 1
        local dl, derr = download_tg_file(token, ref.file_id)
        if not dl then
            stats.failed = stats.failed + 1
            stats.last_err = tostring(derr)
            stats.reason = stats.reason or "download_failed"
            print("[im_telegram] inbound media download fail kind="
                .. tostring(ref.kind) .. " err=" .. tostring(derr))
        else
            local meta = type(ref.meta) == "table" and ref.meta or json.object()
            local mime = meta.mime_type
                or guess_mime(meta.file_name, ref.kind, nil)
            local file_name = meta.file_name
            local ext = ext_for_kind_mime(ref.kind, mime, file_name)
            local fname = string.format("%s_%d_%s%s", tag, i, tostring(ref.kind or "m"), ext)
            local abs_path = dir .. "/" .. fname
            local rel_path = (rel_dir or ".im_media/telegram") .. "/" .. fname
            local wok, werr = write_bin(abs_path, dl.bytes)
            if not wok then
                stats.failed = stats.failed + 1
                stats.last_err = tostring(werr)
                stats.reason = stats.reason or "write_failed"
                print("[im_telegram] inbound media write fail: " .. tostring(werr))
            else
                stats.ok = stats.ok + 1
                local entry = {
                    kind = ref.kind,
                    mime = mime,
                    -- Agent-facing path: relative to target_slug sandbox.
                    path = rel_path,
                    size = dl.file_size or #dl.bytes,
                    meta = meta,
                }
                if type(file_name) == "string" and file_name ~= "" then
                    entry.file_name = file_name
                end
                if (ref.kind == "image" or multimodal.is_doc_mime(mime)) and #dl.bytes <= MAX_INLINE_B64 then
                    local ok_b, b64 = pcall(base64.encode, dl.bytes)
                    if ok_b and type(b64) == "string" then
                        entry.data_base64 = b64
                    end
                end
                if ref.kind == "voice" then
                    entry.note = "telegram voice (typically OGG/Opus)"
                end
                table.insert(media_list, entry)
                print(string.format(
                    "[im_telegram] inbound media ok kind=%s size=%d path=%s abs=%s",
                    tostring(ref.kind), entry.size, rel_path, abs_path))
            end
        end
    end
    return media_list, stats
end

--- Extract bind code from /start payload.
-- Telegram: "/start CODE" or "/start@BotName CODE"
function M.parse_start_code(text)
    if type(text) ~= "string" then return nil end
    local code = text:match("^/start@[%w_]+%s+([%w%-]+)%s*$")
        or text:match("^/start%s+([%w%-]+)%s*$")
    if code and code ~= "" then return code end
    return nil
end

--- Map Telegram Update → ImInbound fields (no ingest; media filled in handle_update).
-- @return inbound table or nil, err; second return may be { kind="start_bind", code=... }
function M.update_to_inbound(update, account_id)
    if type(update) ~= "table" then return nil, "update required" end
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    local msg = update.message or update.edited_message
    if type(msg) ~= "table" then
        return nil, "no message in update"
    end
    local chat = msg.chat
    if type(chat) ~= "table" or chat.id == nil then
        return nil, "no chat id"
    end
    local peer_id = tostring(chat.id)
    local message_id = tostring(msg.message_id or update.update_id or ("tg-" .. now()))
    local text = ""
    if type(msg.text) == "string" then
        text = msg.text
    elseif type(msg.caption) == "string" then
        text = msg.caption
    end
    local from = msg.from
    local display_name = ""
    if type(from) == "table" then
        local parts = {}
        if type(from.first_name) == "string" then table.insert(parts, from.first_name) end
        if type(from.last_name) == "string" then table.insert(parts, from.last_name) end
        display_name = table.concat(parts, " ")
        if display_name == "" and type(from.username) == "string" then
            display_name = from.username
        end
    end
    local tg_message_id = msg.message_id
    local inbound = {
        channel = "telegram",
        account_id = account_id,
        peer_id = peer_id,
        message_id = message_id,
        text = text,
        media = json.array(),
        raw_ref = {
            update_id = update.update_id,
            chat_id = chat.id,
            chat_type = chat.type,
            message_id = tg_message_id,
            from_id = from and from.id or nil,
            display_name = display_name,
        },
        received_at = tonumber(msg.date) or now(),
    }
    local code = M.parse_start_code(text)
    if code then
        return inbound, { kind = "start_bind", code = code, display_name = display_name }
    end
    return inbound, nil
end

--- Handle a full webhook body for one bot account (after auth).
-- Calls im_core for bind + ingest. Returns result table for HTTP response.
function M.handle_update(update, account_row)
    local im_core = require "im_core"
    if type(account_row) ~= "table" or type(account_row.account_id) ~= "string" then
        return { ok = false, error = "account required" }
    end
    local account_id = account_row.account_id
    -- Cache token for subsequent send.
    if type(account_row.credential) == "string" and account_row.credential ~= "" then
        accounts[account_id] = {
            token = account_row.credential,
            user_id = account_row.user_id,
            webhook_secret = account_row.webhook_secret,
        }
    end

    local inbound, extra = M.update_to_inbound(update, account_id)
    if not inbound then
        -- Non-message updates: ack quietly.
        return { ok = true, ignored = true, reason = tostring(extra or "ignored") }
    end

    if type(extra) == "table" and extra.kind == "start_bind" then
        local binding, berr = im_core.complete_bind(
            "telegram", account_id, inbound.peer_id, extra.code,
            { display_name = extra.display_name or "" }
        )
        if binding then
            pcall(M.send, {
                channel = "telegram",
                account_id = account_id,
                peer_id = inbound.peer_id,
                text = "Linked to LUAN. You can chat here — same history as the web Workspace Agent.",
                kind = "final",
                raw_ref = inbound.raw_ref,
            })
            -- Mark this /start message idempotent without running a turn on the code text.
            im_core.idempotency_mark("telegram", account_id, inbound.message_id, binding.user_id)
            return { ok = true, bound = true, binding = {
                user_id = binding.user_id,
                peer_id = binding.peer_id,
                account_id = binding.account_id,
            } }
        else
            pcall(M.send, {
                channel = "telegram",
                account_id = account_id,
                peer_id = inbound.peer_id,
                text = "Bind failed: " .. tostring(berr or "invalid code") ..
                    ". Open Settings → Messaging, generate a code, then send /start CODE.",
                kind = "error",
                raw_ref = inbound.raw_ref,
            })
            im_core.idempotency_mark("telegram", account_id, inbound.message_id, 0)
            return { ok = false, bind_error = tostring(berr or "invalid code") }
        end
    end

    -- Bare /start without code → hint.
    if type(inbound.text) == "string" and inbound.text:match("^/start") then
        pcall(M.send, {
            channel = "telegram",
            account_id = account_id,
            peer_id = inbound.peer_id,
            text = "Send /start <CODE> using a bind code from LUAN Settings → Messaging.",
            kind = "final",
            raw_ref = inbound.raw_ref,
        })
        im_core.idempotency_mark("telegram", account_id, inbound.message_id, 0)
        return { ok = true, hint = true }
    end

    -- Inbound media: getFile + save under {target_slug}/.im_media/telegram (best-effort).
    do
        local msg = update.message or update.edited_message
        local token = get_token(account_id)
            or (type(account_row.credential) == "string" and account_row.credential)
        -- Prefer binding target_slug so media lands in the same sandbox as the IM turn.
        local target_slug = nil
        pcall(function()
            local b = im_core.resolve_binding("telegram", account_id, inbound.peer_id)
            if b then
                target_slug = b.target_slug
            end
        end)
        if type(target_slug) ~= "string" or target_slug == "" then
            target_slug = (type(im_core.default_target_slug) == "function"
                and im_core.default_target_slug()) or "__workspace_agent__"
        end
        local media_list, stats = collect_inbound_media(
            token, account_row.user_id, msg, inbound.message_id, target_slug)
        stats = stats or {}
        inbound.media = media_list
        local n_media = type(media_list) == "table" and #media_list or 0
        if (inbound.text == nil or inbound.text == "") and n_media == 0 then
            if (stats.attempted or 0) > 0 then
                inbound.text = "[IM media download failed"
                    .. (stats.last_err and (": " .. tostring(stats.last_err)) or "")
                    .. "]"
            else
                -- Non-text, non-media (e.g. contact/location) — still ack path may ignore empty.
                return { ok = true, ignored = true, reason = "empty non-media message" }
            end
        end
        print(string.format(
            "[im_telegram] inbound peer=%s msg=%s text_len=%d media_ok=%d/%d",
            tostring(inbound.peer_id), tostring(inbound.message_id),
            #(inbound.text or ""), stats.ok or 0, stats.attempted or 0))
    end

    -- Acknowledge: eyes on the user message + typing while agent runs (best-effort).
    do
        local raw = inbound.raw_ref or {}
        local chat_id = raw.chat_id or inbound.peer_id
        local mid = raw.message_id or inbound.message_id
        pcall(M.set_message_reaction, account_id, chat_id, mid, "👀")
        pcall(M.send, {
            channel = "telegram",
            account_id = account_id,
            peer_id = inbound.peer_id,
            kind = "typing",
            raw_ref = inbound.raw_ref,
        })
    end

    local res, err = im_core.ingest(inbound)
    if not res then
        return { ok = false, error = tostring(err or "ingest failed") }
    end
    return { ok = true, ingest = res }
end

--- Redact token for logs.
function M.redact_token(token)
    if type(token) ~= "string" or token == "" then return "" end
    if #token <= 8 then return "****" end
    return token:sub(1, 4) .. "…" .. token:sub(-4)
end

--- Stable default account_id from bot token (bot id before ':').
function M.account_id_from_token(token)
    if type(token) ~= "string" then return nil end
    local id = token:match("^(%d+):")
    if id then return id end
    local dig = md5.new():update(token):digest()
    return "tg-" .. tostring(dig):sub(1, 12)
end

return M
