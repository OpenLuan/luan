-- im_weixin_media.lua: Weixin iLink CDN media (AES-128-ECB).
-- MessageItem types: 1 TEXT, 2 IMAGE, 3 VOICE, 4 FILE, 5 VIDEO (openclaw-weixin aligned).
-- UploadMediaType: 1 IMAGE, 2 VIDEO, 3 FILE, 4 VOICE.

local json = require "fan.json"
local http = require "fan.http"
local base64 = require "base64"
local md5 = require "md5"
local openssl = require "openssl"
local lfs = require "lfs"

-- lua-openssl registers cipher as openssl.cipher field; package "openssl.cipher"
-- may be missing on host (amalgamate). Prefer field, fall back to require.
local cipher = openssl.cipher
if type(cipher) ~= "table" then
    local ok_c, c = pcall(require, "openssl.cipher")
    if ok_c and type(c) == "table" then
        cipher = c
    else
        error("openssl.cipher unavailable: " .. tostring(c))
    end
end

local M = {}

M.DEFAULT_CDN_BASE = "https://novac2c.cdn.weixin.qq.com/c2c"
-- When true (or opts.debug), log each step and dump ciphertext under debug_dir.
M.DEBUG = true

-- MessageItem.type
M.ITEM_TEXT = 1
M.ITEM_IMAGE = 2
M.ITEM_VOICE = 3
M.ITEM_FILE = 4
M.ITEM_VIDEO = 5

-- getuploadurl media_type
M.UPLOAD_IMAGE = 1
M.UPLOAD_VIDEO = 2
M.UPLOAD_FILE = 3
M.UPLOAD_VOICE = 4

local ITEM_KIND = {
    [1] = "text",
    [2] = "image",
    [3] = "voice",
    [4] = "file",
    [5] = "video",
}

local function aes_ecb_padded_size(n)
    n = tonumber(n) or 0
    return math.ceil((n + 1) / 16) * 16
end

local function dbg_enabled(opts)
    if opts and opts.debug == false then return false end
    if opts and opts.debug == true then return true end
    return M.DEBUG == true
end

local function dlog(opts, msg)
    if not dbg_enabled(opts) then return end
    print("[im_weixin_media] " .. tostring(msg))
end

local function summarize_str(s, maxn)
    maxn = maxn or 48
    if type(s) ~= "string" then return "nil" end
    local head = s:sub(1, maxn):gsub("[%z\1-\31]", ".")
    return string.format("len=%d head=%q", #s, head)
end

local function media_ref_summary(media)
    if type(media) ~= "table" then return "media=nil" end
    local eqp = media.encrypt_query_param
    local full = media.full_url
    local ak = media.aes_key
    return string.format(
        "eqp=%s full_url=%s aes_key=%s encrypt_type=%s",
        summarize_str(eqp, 24),
        type(full) == "string" and string.format("len=%d", #full) or "nil",
        summarize_str(ak, 20),
        tostring(media.encrypt_type))
end

function M.item_kind(type_num)
    return ITEM_KIND[tonumber(type_num) or -1]
end

--- Parse CDNMedia.aes_key / ImageItem.aeskey into raw 16-byte AES key.
-- Accepts (aligned with openclaw-weixin):
--   - base64(raw 16 bytes)
--   - base64(32-char hex string)  → decode base64 then hex→raw
--   - bare 32-char hex string
--   - raw 16-byte binary string
function M.parse_aes_key(aes_key)
    if type(aes_key) ~= "string" or aes_key == "" then
        return nil, "aes_key required"
    end
    local s = aes_key:gsub("%s+", "")
    -- Bare 32-char hex (ImageItem.aeskey inbound).
    if #s == 32 and s:match("^[0-9a-fA-F]+$") then
        local raw = openssl.hex(s, false)
        if type(raw) == "string" and #raw == 16 then
            return raw
        end
    end
    -- Raw 16 bytes already.
    if #s == 16 and not s:match("^[A-Za-z0-9+/=]+$") then
        return s
    end
    if #s == 16 then
        -- Ambiguous: could be raw binary that looks base64-ish; prefer as raw key.
        -- Also try base64 below if decrypt fails at call site.
        return s
    end
    local ok, decoded = pcall(base64.decode, s)
    if not ok or type(decoded) ~= "string" then
        return nil, "aes_key base64 decode failed"
    end
    if #decoded == 16 then
        return decoded
    end
    if #decoded == 32 and decoded:match("^[0-9a-fA-F]+$") then
        local raw = openssl.hex(decoded, false)
        if type(raw) == "string" and #raw == 16 then
            return raw
        end
    end
    return nil, string.format(
        "aes_key must be 16 raw bytes or 32-char hex (got decoded_len=%d)", #decoded)
end

function M.build_cdn_download_url(encrypted_query_param, cdn_base)
    cdn_base = cdn_base or M.DEFAULT_CDN_BASE
    if type(cdn_base) == "string" and cdn_base:sub(-1) == "/" then
        cdn_base = cdn_base:sub(1, -2)
    end
    local q = encrypted_query_param or ""
    return tostring(cdn_base) .. "/download?encrypted_query_param="
        .. (http.escape and http.escape(q) or q)
end

function M.build_cdn_upload_url(cdn_base, upload_param, filekey)
    cdn_base = cdn_base or M.DEFAULT_CDN_BASE
    if type(cdn_base) == "string" and cdn_base:sub(-1) == "/" then
        cdn_base = cdn_base:sub(1, -2)
    end
    return tostring(cdn_base) .. "/upload?encrypted_query_param="
        .. (http.escape and http.escape(upload_param) or upload_param)
        .. "&filekey=" .. (http.escape and http.escape(filekey) or filekey)
end

local function http_get_bin(url, timeout_s)
    local r = http.get({
        url = url,
        timeout = timeout_s or 90,
        conntimeout = 15,
    })
    if not r then return nil, "http get failed" end
    if r.error then return nil, r.error end
    if r.responseCode and r.responseCode >= 400 then
        return nil, "http " .. tostring(r.responseCode)
    end
    if type(r.body) ~= "string" or r.body == "" then
        return nil, "empty body"
    end
    return r.body, r
end

local function http_post_bin(url, body, timeout_s)
    local r = http.post({
        url = url,
        headers = { ["Content-Type"] = "application/octet-stream" },
        body = body or "",
        timeout = timeout_s or 90,
        conntimeout = 15,
    })
    if not r then return nil, "http post failed" end
    if r.error then return nil, r.error end
    return r
end

local function header_get(r, name)
    if type(r) ~= "table" then return nil end
    local lower = name:lower()
    local headers = r.headers or r.header
    if type(headers) == "table" then
        for k, v in pairs(headers) do
            if type(k) == "string" and k:lower() == lower then
                return v
            end
        end
    end
    if type(r.getheader) == "function" then
        local v = r:getheader(name) or r:getheader(lower)
        if v then return v end
    end
    return nil
end

function M.encrypt_aes_ecb(plaintext, key16)
    if type(plaintext) ~= "string" or type(key16) ~= "string" or #key16 ~= 16 then
        return nil, "encrypt args"
    end
    local ok, out = pcall(cipher.encrypt, "aes-128-ecb", plaintext, key16)
    if not ok or type(out) ~= "string" then
        return nil, "encrypt failed: " .. tostring(out)
    end
    return out
end

function M.decrypt_aes_ecb(ciphertext, key16)
    if type(ciphertext) ~= "string" or type(key16) ~= "string" or #key16 ~= 16 then
        return nil, "decrypt args"
    end
    local ok, out = pcall(cipher.decrypt, "aes-128-ecb", ciphertext, key16)
    if not ok or type(out) ~= "string" then
        return nil, "decrypt failed: " .. tostring(out)
    end
    return out
end

function M.md5_hex(data)
    local m = md5.new()
    m:update(data or "")
    return m:digest()
end

function M.guess_image_mime(bin)
    if type(bin) ~= "string" or #bin < 3 then return "image/jpeg" end
    if bin:sub(1, 8) == "\137PNG\r\n\26\n" then return "image/png" end
    if bin:sub(1, 2) == "\255\216" then return "image/jpeg" end
    if bin:sub(1, 6) == "GIF87a" or bin:sub(1, 6) == "GIF89a" then return "image/gif" end
    if bin:sub(1, 4) == "RIFF" and bin:sub(9, 12) == "WEBP" then return "image/webp" end
    return "image/jpeg"
end

function M.ext_for_mime(mime)
    mime = tostring(mime or ""):lower()
    if mime:find("png", 1, true) then return ".png" end
    if mime:find("webp", 1, true) then return ".webp" end
    if mime:find("gif", 1, true) then return ".gif" end
    if mime:find("wav", 1, true) then return ".wav" end
    if mime:find("silk", 1, true) then return ".silk" end
    if mime:find("mp3", 1, true) then return ".mp3" end
    if mime:find("mp4", 1, true) or mime:find("video", 1, true) then return ".mp4" end
    if mime:find("jpeg", 1, true) or mime:find("jpg", 1, true) then return ".jpg" end
    return ".bin"
end

function M.ensure_dir(path)
    if type(path) ~= "string" or path == "" then return false end
    if lfs.attributes(path, "mode") == "directory" then return true end
    local acc = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        acc = (acc == "/" and "/" or (acc ~= "" and acc .. "/" or "")) .. part
        if acc ~= "" and not lfs.attributes(acc, "mode") then
            pcall(lfs.mkdir, acc)
        end
    end
    return lfs.attributes(path, "mode") == "directory"
end

function M.write_file(path, data)
    local f, err = io.open(path, "wb")
    if not f then return nil, err end
    f:write(data or "")
    f:close()
    return path
end

function M.read_file(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local data = f:read("*a")
    f:close()
    return data
end

--- Best-effort write under debug_dir (creates parents). Returns path or nil.
function M.debug_write(debug_dir, name, data)
    if type(debug_dir) ~= "string" or debug_dir == "" then return nil end
    if type(name) ~= "string" or name == "" then return nil end
    M.ensure_dir(debug_dir)
    local path = debug_dir .. "/" .. name
    local ok, err = M.write_file(path, data or "")
    if not ok then
        print("[im_weixin_media] debug_write failed path=" .. path .. " err=" .. tostring(err))
        return nil
    end
    return path
end

--- Download + decrypt CDN media (or plain if no key).
-- media: { encrypt_query_param?, full_url?, aes_key? }
-- opts: { cdn_base_url?, aeskey_hex? | aes_key?, debug?, debug_dir?, debug_tag? }
--   debug_dir: dump ciphertext / failed plaintext attempts under this path
function M.download_decrypt(media, opts)
    opts = opts or {}
    if type(media) ~= "table" then return nil, "media required" end
    local tag = tostring(opts.debug_tag or "cdn")
    local full_url = media.full_url
    local eqp = media.encrypt_query_param
    dlog(opts, string.format("download_decrypt[%s] begin %s", tag, media_ref_summary(media)))
    if (type(full_url) ~= "string" or full_url == "")
        and (type(eqp) ~= "string" or eqp == "") then
        dlog(opts, string.format("download_decrypt[%s] no url/param", tag))
        return nil, "no download url/param"
    end

    -- Collect candidate keys (openclaw: prefer image_item.aeskey hex, else media.aes_key).
    local keys = {}
    local key_labels = {}
    local key_err
    local function try_add(src, label)
        if type(src) ~= "string" or src == "" then
            dlog(opts, string.format("download_decrypt[%s] key skip %s (empty)", tag, label))
            return
        end
        local k, kerr = M.parse_aes_key(src)
        if k then
            table.insert(keys, k)
            table.insert(key_labels, label)
            dlog(opts, string.format(
                "download_decrypt[%s] key ok %s src=%s raw_len=%d",
                tag, label, summarize_str(src, 16), #k))
        else
            key_err = (key_err or "") .. label .. ":" .. tostring(kerr) .. "; "
            dlog(opts, string.format(
                "download_decrypt[%s] key fail %s src=%s err=%s",
                tag, label, summarize_str(src, 16), tostring(kerr)))
        end
    end
    try_add(opts.aeskey_hex or opts.aes_key, "item.aeskey")
    try_add(media.aes_key, "media.aes_key")

    local url = full_url
    if type(url) ~= "string" or url == "" then
        url = M.build_cdn_download_url(eqp, opts.cdn_base_url or M.DEFAULT_CDN_BASE)
    end
    -- Log host only (query may be long/sensitive-ish).
    local url_host = type(url) == "string" and (url:match("^https?://[^/?#]+") or url:sub(1, 64)) or "?"
    dlog(opts, string.format(
        "download_decrypt[%s] GET host=%s url_len=%d keys=%d",
        tag, url_host, type(url) == "string" and #url or 0, #keys))

    local body, err = http_get_bin(url, 90)
    if not body then
        dlog(opts, string.format("download_decrypt[%s] GET failed: %s", tag, tostring(err)))
        return nil, err
    end
    dlog(opts, string.format(
        "download_decrypt[%s] GET ok body_len=%d md5=%s",
        tag, #body, M.md5_hex(body)))

    if dbg_enabled(opts) and type(opts.debug_dir) == "string" and opts.debug_dir ~= "" then
        local p = M.debug_write(opts.debug_dir, tag .. ".cipher.bin", body)
        dlog(opts, string.format("download_decrypt[%s] cipher dump=%s", tag, tostring(p)))
        local meta = string.format(
            "tag=%s\nurl_host=%s\nurl_len=%d\nbody_len=%d\nbody_md5=%s\n%s\nkeys=%d key_err=%s\n",
            tag, url_host, type(url) == "string" and #url or 0, #body, M.md5_hex(body),
            media_ref_summary(media), #keys, tostring(key_err))
        M.debug_write(opts.debug_dir, tag .. ".meta.txt", meta)
    end

    if #keys == 0 then
        -- No key: only valid for rare plain CDN objects.
        if key_err and key_err ~= "" then
            dlog(opts, string.format("download_decrypt[%s] no keys after parse: %s", tag, key_err))
            return nil, "aes_key parse failed (" .. key_err .. ") and ciphertext needs decryption"
        end
        dlog(opts, string.format("download_decrypt[%s] no key; returning raw body", tag))
        if dbg_enabled(opts) and type(opts.debug_dir) == "string" then
            M.debug_write(opts.debug_dir, tag .. ".plain.raw.bin", body)
        end
        return body
    end

    local last_derr
    for ki, key in ipairs(keys) do
        local plain, derr = M.decrypt_aes_ecb(body, key)
        if plain then
            local mime_guess = M.guess_image_mime(plain)
            dlog(opts, string.format(
                "download_decrypt[%s] decrypt ok key=%s/%s plain_len=%d md5=%s mime_guess=%s",
                tag, ki, key_labels[ki] or "?", #plain, M.md5_hex(plain), mime_guess))
            if dbg_enabled(opts) and type(opts.debug_dir) == "string" then
                local ext = M.ext_for_mime(mime_guess)
                M.debug_write(opts.debug_dir, tag .. ".plain" .. ext, plain)
            end
            return plain
        end
        last_derr = derr
        dlog(opts, string.format(
            "download_decrypt[%s] decrypt fail key=%s/%s: %s",
            tag, ki, key_labels[ki] or "?", tostring(derr)))
        -- Still dump first 64 bytes of "decrypted" attempt is unavailable on fail;
        -- dump key fingerprint only (md5 of key material) for offline check.
        if dbg_enabled(opts) and type(opts.debug_dir) == "string" then
            M.debug_write(
                opts.debug_dir,
                string.format("%s.key%d_%s.hex", tag, ki, key_labels[ki] or "k"),
                openssl.hex(key) .. "\n")
        end
    end
    dlog(opts, string.format("download_decrypt[%s] all keys failed last=%s", tag, tostring(last_derr)))
    return nil, last_derr or "decrypt failed"
end

--- Upload plaintext to Weixin CDN.
-- media_type: UploadMediaType (1 image, 2 video, 3 file, 4 voice)
-- opts.api_post(endpoint, body_table) -> resp, err
function M.upload_bytes(plaintext, to_user_id, media_type, opts)
    opts = opts or {}
    if type(plaintext) ~= "string" or plaintext == "" then
        return nil, "plaintext required"
    end
    if to_user_id == nil or tostring(to_user_id) == "" then
        return nil, "to_user_id required"
    end
    local api_post = opts.api_post
    if type(api_post) ~= "function" then
        return nil, "api_post required"
    end
    media_type = tonumber(media_type) or M.UPLOAD_FILE
    local cdn_base = opts.cdn_base_url or M.DEFAULT_CDN_BASE
    local rawsize = #plaintext
    local rawfilemd5 = M.md5_hex(plaintext)
    local filesize = aes_ecb_padded_size(rawsize)
    local filekey = openssl.hex(openssl.random(16))
    local aes_raw = openssl.random(16)
    local aes_hex = openssl.hex(aes_raw)

    local body = {
        filekey = filekey,
        media_type = media_type,
        to_user_id = tostring(to_user_id),
        rawsize = rawsize,
        rawfilemd5 = rawfilemd5,
        filesize = filesize,
        no_need_thumb = true,
        aeskey = aes_hex,
    }
    local resp, err = api_post("ilink/bot/getuploadurl", body)
    if not resp then return nil, err or "getuploadurl failed" end
    if resp.ret and resp.ret ~= 0 then
        return nil, tostring(resp.errmsg or ("getuploadurl ret=" .. tostring(resp.ret)))
    end

    local upload_full = type(resp.upload_full_url) == "string"
        and (resp.upload_full_url:match("^%s*(.-)%s*$") or "") or ""
    local upload_param = resp.upload_param
    local cdn_url
    if upload_full ~= "" then
        cdn_url = upload_full
    elseif type(upload_param) == "string" and upload_param ~= "" then
        cdn_url = M.build_cdn_upload_url(cdn_base, upload_param, filekey)
    else
        return nil, "getuploadurl: no upload_full_url or upload_param"
    end

    local ciphertext, eerr = M.encrypt_aes_ecb(plaintext, aes_raw)
    if not ciphertext then return nil, eerr end

    local download_param
    local last_err
    print(string.format("[weixin_media] cdn upload: url=%s size=%d type=%s",
        tostring(cdn_url):sub(1, 120), #ciphertext, tostring(media_type)))
    for attempt = 1, 3 do
        local r, post_err = http_post_bin(cdn_url, ciphertext, 90)
        if not r then
            last_err = "cdn post failed: " .. tostring(post_err or "no response")
        elseif r.responseCode and r.responseCode >= 400 and r.responseCode < 500 then
            local body_hint = type(r.body) == "string" and r.body:sub(1, 200) or ""
            return nil, "CDN client error " .. tostring(r.responseCode) .. (body_hint ~= "" and (": " .. body_hint) or "")
        elseif r.responseCode and r.responseCode ~= 200 then
            local body_hint = type(r.body) == "string" and r.body:sub(1, 200) or ""
            last_err = "CDN status " .. tostring(r.responseCode) .. (body_hint ~= "" and (": " .. body_hint) or "")
        else
            download_param = header_get(r, "x-encrypted-param")
            if download_param and download_param ~= "" then
                break
            end
            last_err = "CDN missing x-encrypted-param"
        end
        if last_err and attempt < 3 then
            print(string.format("[weixin_media] cdn upload attempt %d failed: %s", attempt, last_err))
            pcall(function()
                require("fan").sleep(0.5 * attempt)
            end)
        end
    end
    if not download_param or download_param == "" then
        return nil, last_err or "CDN upload failed"
    end

    -- openclaw send path: aes_key = base64(utf8(hex_string of key))
    local aes_key_b64 = base64.encode(aes_hex)
    return {
        filekey = filekey,
        download_param = download_param,
        aes_key_b64 = aes_key_b64,
        aes_hex = aes_hex,
        file_size = rawsize,
        file_size_ciphertext = filesize,
        media_type = media_type,
    }
end

function M.cdn_media_ref(uploaded)
    return {
        encrypt_query_param = uploaded.download_param,
        aes_key = uploaded.aes_key_b64,
        encrypt_type = 1,
    }
end

function M.make_image_item(uploaded)
    return {
        type = M.ITEM_IMAGE,
        image_item = {
            media = M.cdn_media_ref(uploaded),
            mid_size = uploaded.file_size_ciphertext,
        },
    }
end

function M.make_video_item(uploaded, play_length)
    return {
        type = M.ITEM_VIDEO,
        video_item = {
            media = M.cdn_media_ref(uploaded),
            video_size = uploaded.file_size_ciphertext,
            play_length = play_length,
            video_md5 = nil,
        },
    }
end

function M.make_file_item(uploaded, file_name)
    return {
        type = M.ITEM_FILE,
        file_item = {
            media = M.cdn_media_ref(uploaded),
            file_name = file_name or "file.bin",
            md5 = nil,
            len = tostring(uploaded.file_size or 0),
        },
    }
end

function M.make_voice_item(uploaded, meta)
    meta = meta or {}
    return {
        type = M.ITEM_VOICE,
        voice_item = {
            media = M.cdn_media_ref(uploaded),
            encode_type = meta.encode_type or 6, -- silk default
            bits_per_sample = meta.bits_per_sample,
            sample_rate = meta.sample_rate or 16000,
            playtime = meta.playtime,
            text = meta.text,
        },
    }
end

function M.make_text_item(text)
    return {
        type = M.ITEM_TEXT,
        text_item = { text = tostring(text or "") },
    }
end

--- Walk item_list; return list of { kind, type, image_item|voice_item|... }.
-- Tolerates sparse / non-array JSON lists (pairs fallback after ipairs).
function M.iter_media_items(msg)
    -- Also walk ref_msg.message_item so quoted media is downloaded (openclaw parity).
    local out = json.array()
    if type(msg) ~= "table" then return out end
    local list = msg.item_list
    if type(list) ~= "table" then return out end

    local function consider(item, seen)
        if type(item) ~= "table" then return end
        if seen[item] then return end
        seen[item] = true
        local t = tonumber(item.type)
        local kind = ITEM_KIND[t]
        if kind and kind ~= "text" then
            table.insert(out, {
                kind = kind,
                type = t,
                item = item,
            })
        end
        -- Quoted / reply payload may nest another MessageItem under ref_msg.
        local ref = item.ref_msg
        if type(ref) == "table" and type(ref.message_item) == "table" then
            consider(ref.message_item, seen)
        end
    end

    local seen = {}
    local n_ipairs = 0
    for _, item in ipairs(list) do
        n_ipairs = n_ipairs + 1
        consider(item, seen)
    end
    -- Sparse / object-shaped arrays: pick up numeric keys ipairs missed.
    if n_ipairs == 0 or #list ~= n_ipairs then
        for k, item in pairs(list) do
            if type(k) == "number" or (type(k) == "string" and k:match("^%d+$")) then
                consider(item, seen)
            end
        end
    end
    return out
end

--- Decode one media MessageItem → plaintext bytes + meta.
-- opts: cdn_base_url?, debug?, debug_dir?, debug_tag?
function M.decrypt_item(item_wrap, opts)
    opts = opts or {}
    local item = item_wrap.item or item_wrap
    local t = tonumber(item.type) or item_wrap.type
    local kind = ITEM_KIND[t]
    local tag = tostring(opts.debug_tag or (kind or "item"))
    dlog(opts, string.format(
        "decrypt_item[%s] type=%s kind=%s keys=%s",
        tag, tostring(t), tostring(kind),
        type(item) == "table" and table.concat((function()
            local ks = {}
            for k in pairs(item) do table.insert(ks, tostring(k)) end
            table.sort(ks)
            return ks
        end)(), ",") or "?"))
    if not kind or kind == "text" then
        return nil, "not media"
    end
    local media, aeskey_hex, extra = nil, nil, json.object()
    local used_thumb = false
    if kind == "image" and type(item.image_item) == "table" then
        local img = item.image_item
        -- Prefer original media; fall back to thumb_media if needed.
        media = img.media
        if type(media) ~= "table"
            or ((type(media.encrypt_query_param) ~= "string" or media.encrypt_query_param == "")
                and (type(media.full_url) ~= "string" or media.full_url == "")) then
            media = img.thumb_media
            used_thumb = true
        end
        aeskey_hex = type(img.aeskey) == "string" and img.aeskey or nil
        dlog(opts, string.format(
            "decrypt_item[%s] image_item thumb=%s aeskey=%s %s",
            tag, tostring(used_thumb), summarize_str(aeskey_hex, 16), media_ref_summary(media)))
        if dbg_enabled(opts) and type(opts.debug_dir) == "string" then
            local okj, j = pcall(json.encode, {
                type = t,
                image_item = {
                    aeskey = img.aeskey,
                    media = img.media,
                    thumb_media = img.thumb_media,
                    mid_size = img.mid_size,
                    thumb_size = img.thumb_size,
                },
            })
            if okj and type(j) == "string" then
                M.debug_write(opts.debug_dir, tag .. ".item.json", j)
            end
        end
    elseif kind == "voice" and type(item.voice_item) == "table" then
        local v = item.voice_item
        media = v.media
        extra.encode_type = v.encode_type
        extra.playtime = v.playtime
        extra.sample_rate = v.sample_rate
        extra.asr_text = v.text
        dlog(opts, string.format("decrypt_item[%s] voice %s", tag, media_ref_summary(media)))
    elseif kind == "file" and type(item.file_item) == "table" then
        local f = item.file_item
        media = f.media
        extra.file_name = f.file_name
        extra.len = f.len
        extra.md5 = f.md5
        dlog(opts, string.format(
            "decrypt_item[%s] file name=%s %s",
            tag, tostring(f.file_name), media_ref_summary(media)))
    elseif kind == "video" and type(item.video_item) == "table" then
        local v = item.video_item
        media = v.media
        if type(media) ~= "table"
            or ((type(media.encrypt_query_param) ~= "string" or media.encrypt_query_param == "")
                and (type(media.full_url) ~= "string" or media.full_url == "")) then
            media = v.thumb_media
            used_thumb = true
        end
        extra.play_length = v.play_length
        extra.video_md5 = v.video_md5
        dlog(opts, string.format(
            "decrypt_item[%s] video thumb=%s %s",
            tag, tostring(used_thumb), media_ref_summary(media)))
    else
        dlog(opts, string.format(
            "decrypt_item[%s] missing *item body for kind=%s", tag, tostring(kind)))
        return nil, "unsupported item structure (no " .. tostring(kind) .. "_item)"
    end
    if type(media) ~= "table" then
        dlog(opts, string.format("decrypt_item[%s] no media ref", tag))
        return nil, "no media ref"
    end
    if (type(media.encrypt_query_param) ~= "string" or media.encrypt_query_param == "")
        and (type(media.full_url) ~= "string" or media.full_url == "") then
        dlog(opts, string.format("decrypt_item[%s] empty media ref fields", tag))
        return nil, "no encrypt_query_param/full_url"
    end
    local plain, err = M.download_decrypt(media, {
        cdn_base_url = opts.cdn_base_url,
        aeskey_hex = aeskey_hex,
        debug = opts.debug,
        debug_dir = opts.debug_dir,
        debug_tag = tag,
    })
    if not plain then
        dlog(opts, string.format("decrypt_item[%s] download_decrypt failed: %s", tag, tostring(err)))
        return nil, err
    end
    local mime = "application/octet-stream"
    if kind == "image" then
        mime = M.guess_image_mime(plain)
    elseif kind == "voice" then
        mime = "audio/silk"
    elseif kind == "video" then
        mime = "video/mp4"
    elseif kind == "file" and type(extra.file_name) == "string" then
        local name = extra.file_name:lower()
        if name:match("%.png$") then mime = "image/png"
        elseif name:match("%.jpe?g$") then mime = "image/jpeg"
        elseif name:match("%.pdf$") then mime = "application/pdf"
        elseif name:match("%.mp4$") then mime = "video/mp4"
        elseif name:match("%.zip$") then mime = "application/zip"
        end
    end
    extra.used_thumb = used_thumb or nil
    dlog(opts, string.format(
        "decrypt_item[%s] ok mime=%s size=%d", tag, mime, #plain))
    return {
        kind = kind,
        bytes = plain,
        mime = mime,
        meta = extra,
        size = #plain,
    }
end

--- Resolve bytes from tool args: data_base64 | path | url
function M.load_bytes_from_args(args)
    if type(args) ~= "table" then return nil, "args required" end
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
        local bin, err = M.read_file(args.path)
        if not bin then return nil, err or "read path failed" end
        return bin
    end
    if type(args.url) == "string" and args.url:match("^https?://") then
        local bin, err = http_get_bin(args.url, 90)
        if not bin then return nil, err end
        return bin
    end
    return nil, "data_base64, path, or url required"
end

return M
