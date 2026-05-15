-- multimodal.lua: Canonical multimodal user content helpers.
-- Internal part shape (stored / load_for_ai):
--   {type="text", text="..."}
--   {type="image", mime="image/png", data="<raw base64 without data: prefix>"}
-- Provider adapters convert this shape to API-specific formats.

local json = require "fan.json"
local base64 = require "base64"

local M = {}

local MAX_IMAGES = 4
local MAX_IMAGE_B64 = 6 * 1024 * 1024 -- ~4.5MB binary after decode
-- Vision providers (OpenAI Responses etc.) reject smaller than 8×8.
local MIN_IMAGE_DIM = 8
local ALLOWED_MIME = {
    ["image/png"] = true,
    ["image/jpeg"] = true,
    ["image/jpg"] = true,
    ["image/webp"] = true,
    ["image/gif"] = true,
}

-- Documents are sent to the LLM as-is (no local extraction). Support is
-- channel-dependent: Responses uploads pdf/docx/xlsx; Anthropic/Gemini accept
-- PDF; chat/completions gets a text placeholder.
local MAX_DOCS = 2
local MAX_DOC_B64 = 15 * 1024 * 1024 -- ~11MB binary after decode
local ALLOWED_DOC_MIME = {
    ["application/pdf"] = true,
    ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"] = true, -- .docx
    ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"] = true,       -- .xlsx
}

local function normalize_mime(m)
    if type(m) ~= "string" or m == "" then return "image/png" end
    m = m:lower():match("^%s*(.-)%s*$") or m
    if m == "image/jpg" then m = "image/jpeg" end
    if not ALLOWED_MIME[m] then return nil end
    return m
end

local function normalize_doc_mime(m)
    if type(m) ~= "string" or m == "" then return nil end
    m = m:lower():match("^%s*(.-)%s*$") or m
    if not ALLOWED_DOC_MIME[m] then return nil end
    return m
end

-- Cheap doc-mime test for IM inbound / HTTP adapters (single source of truth).
M.is_doc_mime = function(m)
    return normalize_doc_mime(m) ~= nil
end

-- Strip data-URL prefix if present; return pure base64.
local function strip_data_url(s)
    if type(s) ~= "string" then return nil end
    local b64 = s:match("^data:[^;]+;base64,(.+)$")
    if b64 then return b64 end
    -- reject obvious non-base64 noise
    if s:match("%s") then
        s = s:gsub("%s+", "")
    end
    return s
end

local function u16be(bin, off)
    local b1, b2 = bin:byte(off, off + 1)
    if not b1 or not b2 then return nil end
    return b1 * 256 + b2
end

local function u32be(bin, off)
    local b1, b2, b3, b4 = bin:byte(off, off + 3)
    if not b1 then return nil end
    return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

-- Best-effort width/height from common image headers (no full decode).
-- Returns w, h or nil when format unknown / truncated.
local function image_dimensions(bin)
    if type(bin) ~= "string" or #bin < 10 then return nil end
    -- PNG
    if bin:sub(1, 8) == "\137PNG\r\n\26\n" and #bin >= 24 then
        if bin:sub(13, 16) == "IHDR" then
            return u32be(bin, 17), u32be(bin, 21)
        end
    end
    -- GIF
    if (bin:sub(1, 6) == "GIF87a" or bin:sub(1, 6) == "GIF89a") and #bin >= 10 then
        local w = bin:byte(7) + bin:byte(8) * 256
        local h = bin:byte(9) + bin:byte(10) * 256
        return w, h
    end
    -- JPEG: scan for SOF0/1/2/3
    if bin:sub(1, 2) == "\255\216" then
        local i = 3
        local n = #bin
        while i + 8 < n do
            if bin:byte(i) ~= 0xFF then
                i = i + 1
            else
                local marker = bin:byte(i + 1)
                if not marker then break end
                if marker == 0xD8 or marker == 0xD9 or (marker >= 0xD0 and marker <= 0xD7) then
                    i = i + 2
                elseif marker == 0x01 then
                    i = i + 2
                else
                    local seglen = u16be(bin, i + 2)
                    if not seglen or seglen < 2 then break end
                    -- SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
                    if (marker >= 0xC0 and marker <= 0xC3)
                        or (marker >= 0xC5 and marker <= 0xC7)
                        or (marker >= 0xC9 and marker <= 0xCB)
                        or (marker >= 0xCD and marker <= 0xCF) then
                        if i + 8 <= n then
                            local h = u16be(bin, i + 5)
                            local w = u16be(bin, i + 7)
                            return w, h
                        end
                        break
                    end
                    i = i + 2 + seglen
                end
            end
        end
    end
    -- WebP (RIFF....WEBP)
    if bin:sub(1, 4) == "RIFF" and bin:sub(9, 12) == "WEBP" and #bin >= 30 then
        local fourcc = bin:sub(13, 16)
        if fourcc == "VP8X" and #bin >= 30 then
            -- canvas width/height are 24-bit little-endian minus 1
            local w = bin:byte(25) + bin:byte(26) * 256 + bin:byte(27) * 65536 + 1
            local h = bin:byte(28) + bin:byte(29) * 256 + bin:byte(30) * 65536 + 1
            return w, h
        elseif fourcc == "VP8 " and #bin >= 30 then
            -- lossy: frame tag then 3 bytes 0x9d 0x01 0x2a then 16-bit le width/height
            local sig = bin:sub(24, 26)
            if sig == "\157\1\42" then
                local w = bin:byte(27) + bin:byte(28) * 256
                local h = bin:byte(29) + bin:byte(30) * 256
                return w % 16384, h % 16384
            end
        elseif fourcc == "VP8L" and #bin >= 25 then
            -- lossless: signature 0x2f then 14-bit w-1 / h-1 packed
            if bin:byte(21) == 0x2F then
                local b0, b1, b2, b3 = bin:byte(22, 25)
                local bits = b0 + b1 * 256 + b2 * 65536 + b3 * 16777216
                local w = (bits % 16384) + 1
                local h = (math.floor(bits / 16384) % 16384) + 1
                return w, h
            end
        end
    end
    return nil
end

-- Decode just enough base64 prefix to read headers (~4KB binary).
local function decode_image_prefix(b64)
    if type(b64) ~= "string" or b64 == "" then return nil end
    -- ~5500 chars ≈ 4KB decoded
    local chunk = b64:sub(1, 5500)
    -- pad for decoder
    local pad = #chunk % 4
    if pad > 0 then chunk = chunk .. string.rep("=", 4 - pad) end
    local ok, bin = pcall(base64.decode, chunk)
    if ok and type(bin) == "string" and #bin > 0 then return bin end
    return nil
end

local function validate_image_dims(b64)
    local bin = decode_image_prefix(b64)
    if not bin then return true end -- cannot parse header: allow (client already checked)
    local w, h = image_dimensions(bin)
    if not w or not h then return true end
    if w < MIN_IMAGE_DIM or h < MIN_IMAGE_DIM then
        return false, string.format(
            "image too small (%dx%d); both width and height must be at least %d pixels",
            w, h, MIN_IMAGE_DIM)
    end
    return true
end

-- Validate + normalize a single image spec (data shape).
-- Entry: {mime=?, data=base64 or data-url} (also accepts base64/b64 keys).
-- Returns mime, data or nil, err.
function M.normalize_image(img)
    if type(img) ~= "table" then
        return nil, "invalid image"
    end
    local mime = normalize_mime(img.mime or img.media_type or img.type)
    local data = strip_data_url(img.data or img.base64 or img.b64)
    if not mime then
        return nil, "unsupported image mime type"
    end
    if not data or data == "" then
        return nil, "image data required"
    end
    if #data > MAX_IMAGE_B64 then
        return nil, "image too large"
    end
    -- light base64 charset check (allow padding)
    if not data:match("^[A-Za-z0-9+/=]+$") then
        return nil, "invalid image data encoding"
    end
    local ok_dim, dim_err = validate_image_dims(data)
    if not ok_dim then
        return nil, dim_err
    end
    return mime, data
end

-- Validate + normalize a single document spec (data shape).
-- Entry: {mime=?, data=base64 or data-url} (also accepts base64/b64 keys).
-- Returns mime, data or nil, err.
function M.normalize_document(doc)
    if type(doc) ~= "table" then
        return nil, "invalid document"
    end
    local mime = normalize_doc_mime(doc.mime or doc.media_type or doc.type)
    if not mime then
        return nil, "unsupported document type (pdf/docx/xlsx only)"
    end
    local data = strip_data_url(doc.data or doc.base64 or doc.b64)
    if not data or data == "" then
        return nil, "document data required"
    end
    if #data > MAX_DOC_B64 then
        return nil, "document too large"
    end
    if not data:match("^[A-Za-z0-9+/=]+$") then
        return nil, "invalid document data encoding"
    end
    return mime, data
end

-- Build canonical content from plain text + optional images/documents arrays.
-- images: [{mime=?, data=base64 or data-url}, ...] (data shape)
--         or [{mime=?, path="media/<fname>"}, ...] (reference shape,
--            already validated + persisted by media_store)
-- documents: same shapes, doc mime only (pdf/docx/xlsx)
-- Returns content (string | parts array), err
function M.build_user_content(text, images, documents)
    local t = type(text) == "string" and text or ""
    local imgs = type(images) == "table" and images or nil
    local docs = type(documents) == "table" and documents or nil
    if (not imgs or #imgs == 0) and (not docs or #docs == 0) then
        if t == "" then return nil, "message must be a non-empty string" end
        return t
    end

    local parts = json.array()
    if t ~= "" then
        table.insert(parts, { type = "text", text = t })
    end

    local last_err = nil

    local doc_count = 0
    for _, doc in ipairs(docs or {}) do
        if doc_count >= MAX_DOCS then break end
        if type(doc) == "table" then
            if type(doc.path) == "string" and not doc.data and not doc.base64 and not doc.b64 then
                -- reference shape: server-generated path (sanitized by caller)
                local mime = normalize_doc_mime(doc.mime)
                if mime and doc.path:match("^media/[%w%-]+%.[%w]+$") then
                    table.insert(parts, { type = "document", mime = mime, path = doc.path })
                    doc_count = doc_count + 1
                end
            else
                local mime, data, err = M.normalize_document(doc)
                if mime and data then
                    table.insert(parts, { type = "document", mime = mime, data = data })
                    doc_count = doc_count + 1
                elseif err then
                    last_err = err
                end
            end
        end
    end

    local img_count = 0
    for _, img in ipairs(imgs or {}) do
        if img_count >= MAX_IMAGES then break end
        if type(img) == "table" then
            if type(img.path) == "string" and not img.data and not img.base64 and not img.b64 then
                -- reference shape: server-generated path (sanitized by caller)
                local mime = normalize_mime(img.mime)
                if mime and img.path:match("^media/[%w%-]+%.[%w]+$") then
                    table.insert(parts, { type = "image", mime = mime, path = img.path })
                    img_count = img_count + 1
                end
            else
                local mime, data, err = M.normalize_image(img)
                if mime and data then
                    table.insert(parts, { type = "image", mime = mime, data = data })
                    img_count = img_count + 1
                elseif err then
                    last_err = err
                end
            end
        end
    end

    if #parts == 0 then
        return nil, last_err or "message, images or documents required"
    end
    -- text-only after filter
    if doc_count == 0 and img_count == 0 then
        if last_err then return nil, last_err end
        if t == "" then return nil, "no valid attachments" end
        return t
    end
    return parts
end

-- Hydrate path-image parts for AI transport: returns a NEW content array when
-- any path-image needs base64 reassembly (original array untouched). Loader is
-- function(path) -> base64. A status text part is inserted before each
-- hydrated image so the model knows the image is already provided visually.
function M.prepare_for_ai(content, loader)
    if type(content) ~= "table" then return content end
    local out = nil
    for i, p in ipairs(content) do
        if type(p) == "table" and (p.type == "image" or p.type == "document")
           and type(p.path) == "string" and type(p.data) ~= "string" and p.ignored ~= true then
            local b64 = loader and loader(p.path)
            out = out or json.array()
            for j = 1, i - 1 do out[j] = content[j] end
            if b64 then
                local label = p.type == "image"
                    and "[image attached: " .. p.path .. "; already provided to the vision model]"
                    or "[document attached: " .. p.path .. "; already provided to the model]"
                table.insert(out, { type = "text", text = label })
                table.insert(out, { type = p.type, mime = p.mime, path = p.path, data = b64 })
            else
                -- read failed: keep the reference shape (adapters emit a
                -- "[<type>: path]" text fallback; the attachment is not dropped)
                out[i] = p
            end
        elseif out then
            out[i] = p
        end
    end
    if not out then return content end
    return out
end

function M.is_multimodal(content)
    return type(content) == "table"
end

function M.text_preview(content, max_len)
    max_len = max_len or 200
    if type(content) == "string" then
        if #content > max_len then return content:sub(1, max_len) .. "…" end
        return content
    end
    if type(content) ~= "table" then return "" end
    local texts = {}
    local n_img = 0
    local n_doc = 0
    for _, p in ipairs(content) do
        if type(p) == "table" then
            if p.type == "text" and type(p.text) == "string" and p.text ~= "" then
                table.insert(texts, p.text)
            elseif p.type == "image" then
                n_img = n_img + 1
            elseif p.type == "document" then
                n_doc = n_doc + 1
            end
        end
    end
    local s = table.concat(texts, "\n")
    if n_img > 0 then
        local tag = "[" .. tostring(n_img) .. " image" .. (n_img > 1 and "s" or "") .. "]"
        s = (s ~= "" and (s .. "\n" .. tag)) or tag
    end
    if n_doc > 0 then
        local tag = "[" .. tostring(n_doc) .. " document" .. (n_doc > 1 and "s" or "") .. "]"
        s = (s ~= "" and (s .. "\n" .. tag)) or tag
    end
    if #s > max_len then return s:sub(1, max_len) .. "…" end
    return s
end

-- OpenAI chat/completions (+ compatible): content parts
function M.to_openai_chat_content(content)
    if type(content) == "string" then return content end
    if type(content) ~= "table" then return "" end
    local out = json.array()
    for _, p in ipairs(content) do
        if type(p) == "table" then
            if p.type == "text" then
                table.insert(out, json.object({ type = "text", text = p.text or "" }))
            elseif p.type == "image" and p.ignored == true then
                table.insert(out, json.object({ type = "text", text = "[image ignored]" }))
            elseif p.type == "image" and type(p.path) == "string" and type(p.data) ~= "string" then
                table.insert(out, json.object({ type = "text", text = "[image: " .. p.path .. "]" }))
            elseif p.type == "image" and type(p.data) == "string" then
                local mime = p.mime or "image/png"
                table.insert(out, json.object({
                    type = "image_url",
                    image_url = json.object({ url = "data:" .. mime .. ";base64," .. p.data }),
                }))
            elseif p.type == "document" then
                -- chat/completions has no document channel — placeholder only
                -- (no local extraction by design).
                local ref = type(p.path) == "string" and p.path or "attachment"
                table.insert(out, json.object({ type = "text", text = "[document: " .. ref .. "]" }))
            end
        end
    end
    return out
end

-- OpenAI Responses API input_text / input_image parts
function M.to_responses_content(content)
    if type(content) == "string" then
        return json.array({ json.object({ type = "input_text", text = content }) })
    end
    if type(content) ~= "table" then
        return json.array({ json.object({ type = "input_text", text = "" }) })
    end
    local out = json.array()
    for _, p in ipairs(content) do
        if type(p) == "table" then
            if p.type == "text" then
                table.insert(out, json.object({ type = "input_text", text = p.text or "" }))
            elseif p.type == "image" and p.ignored == true then
                table.insert(out, json.object({ type = "input_text", text = "[image ignored]" }))
            elseif p.type == "image" and type(p.path) == "string" and type(p.data) ~= "string" then
                table.insert(out, json.object({ type = "input_text", text = "[image: " .. p.path .. "]" }))
            elseif p.type == "image" and type(p.data) == "string" then
                local mime = p.mime or "image/png"
                table.insert(out, json.object({
                    type = "input_image",
                    image_url = "data:" .. mime .. ";base64," .. p.data,
                }))
            elseif p.type == "file_ref" then
                -- Resolved by the adapter (uploaded file): Responses input_file item.
                local item = json.object({ type = "input_file", file_id = p.file_id or "" })
                if type(p.filename) == "string" and p.filename ~= "" then item.filename = p.filename end
                table.insert(out, item)
            elseif p.type == "document" then
                -- Not uploaded (adapter skipped/unsupported): text placeholder.
                local ref = type(p.path) == "string" and p.path or "attachment"
                table.insert(out, json.object({ type = "input_text", text = "[document: " .. ref .. "]" }))
            end
        end
    end
    if #out == 0 then
        table.insert(out, json.object({ type = "input_text", text = "" }))
    end
    return out
end

-- Anthropic Messages API
function M.to_anthropic_content(content)
    if type(content) == "string" then return content end
    if type(content) ~= "table" then return "" end
    local out = json.array()
    for _, p in ipairs(content) do
        if type(p) == "table" then
            if p.type == "text" then
                table.insert(out, json.object({ type = "text", text = p.text or "" }))
            elseif p.type == "image" and p.ignored == true then
                table.insert(out, json.object({ type = "text", text = "[image ignored]" }))
            elseif p.type == "image" and type(p.path) == "string" and type(p.data) ~= "string" then
                table.insert(out, json.object({ type = "text", text = "[image: " .. p.path .. "]" }))
            elseif p.type == "image" and type(p.data) == "string" then
                table.insert(out, json.object({
                    type = "image",
                    source = json.object({
                        type = "base64",
                        media_type = p.mime or "image/png",
                        data = p.data,
                    }),
                }))
            elseif p.type == "document" then
                -- Anthropic document blocks support PDF only; docx/xlsx fall back
                -- to a text placeholder (no local extraction by design).
                if type(p.data) == "string" and (p.mime or "") == "application/pdf" then
                    table.insert(out, json.object({
                        type = "document",
                        source = json.object({
                            type = "base64",
                            media_type = "application/pdf",
                            data = p.data,
                        }),
                    }))
                else
                    local ref = type(p.path) == "string" and p.path or "attachment"
                    table.insert(out, json.object({ type = "text", text = "[document: " .. ref .. "]" }))
                end
            end
        end
    end
    return out
end

-- Gemini generateContent parts (REST camelCase)
function M.to_gemini_parts(content)
    local parts = json.array()
    if type(content) == "string" then
        table.insert(parts, json.object({ text = content }))
        return parts
    end
    if type(content) ~= "table" then return parts end
    for _, p in ipairs(content) do
        if type(p) == "table" then
            if p.type == "text" then
                table.insert(parts, json.object({ text = p.text or "" }))
            elseif p.type == "image" and p.ignored == true then
                table.insert(parts, json.object({ text = "[image ignored]" }))
            elseif p.type == "image" and type(p.path) == "string" and type(p.data) ~= "string" then
                table.insert(parts, json.object({ text = "[image: " .. p.path .. "]" }))
            elseif p.type == "image" and type(p.data) == "string" then
                table.insert(parts, json.object({
                    inlineData = json.object({
                        mimeType = p.mime or "image/png",
                        data = p.data,
                    }),
                }))
            elseif p.type == "document" then
                -- Gemini inlineData supports PDF (and images); docx/xlsx fall back
                -- to a text placeholder (no local extraction by design).
                if type(p.data) == "string" and (p.mime or "") == "application/pdf" then
                    table.insert(parts, json.object({
                        inlineData = json.object({
                            mimeType = "application/pdf",
                            data = p.data,
                        }),
                    }))
                else
                    local ref = type(p.path) == "string" and p.path or "attachment"
                    table.insert(parts, json.object({ text = "[document: " .. ref .. "]" }))
                end
            end
        end
    end
    return parts
end

return M
