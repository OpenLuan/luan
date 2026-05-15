-- archive.lua — Pure-Lua archive extraction (zip, tar, tar.gz, gz)
local zlib = require "zlib"
local lfs = require "lfs"
local iconv = require "iconv"
local utf8_util = require "utf8_util"

local M = {}

local function ensure_parents(path)
    local parts = {}
    for p in path:gmatch("[^/]+") do table.insert(parts, p) end
    -- Remove filename
    parts[#parts] = nil
    local cur = ""
    for _, p in ipairs(parts) do
        cur = cur .. "/" .. p
        lfs.mkdir(cur)
    end
end

-- Pure-Lua tar extraction
function M.extract_tar(tar_data, target_dir)
    local pos = 1
    local len = #tar_data
    while pos + 511 <= len do
        local header = tar_data:sub(pos, pos + 511)
        if header:match("^\0+$") then break end
        local name = header:sub(1, 100):match("^([^\0]+)")
        if not name then break end
        local prefix = header:sub(346, 500):match("^([^\0]+)")
        if prefix and prefix ~= "" then name = prefix .. "/" .. name end
        local size_str = header:sub(125, 136):match("^([^\0 ]+)")
        local size = tonumber(size_str, 8) or 0
        local typeflag = header:sub(157, 157)
        pos = pos + 512
        if typeflag == "5" or name:sub(-1) == "/" then
            local dir_path = target_dir .. "/" .. name:gsub("/+$", "")
            ensure_parents(dir_path .. "/x")
            lfs.mkdir(dir_path)
        elseif typeflag == "" or typeflag == "0" or typeflag == "\0" then
            local file_data = tar_data:sub(pos, pos + size - 1)
            local full = target_dir .. "/" .. name
            ensure_parents(full)
            local f = io.open(full, "wb")
            if f then f:write(file_data); f:close() end
        end
        pos = pos + math.ceil(size / 512) * 512
    end
end

-- Raw deflate (ZIP method 8). Use zlib.inflate only: zlib.decompress(..., -15)
-- fails on many multi-block / dynamic-Huffman streams from common zippers
-- (e.g. macOS Archive Utility), while inflate handles them correctly.
local function inflate_raw(raw)
    if raw == "" then return "" end
    local once = true
    local ok, stream = pcall(zlib.inflate, function()
        if not once then return nil end
        once = false
        return raw
    end, -15)
    if ok and stream then
        local data
        ok, data = pcall(function() return stream:read("*a") end)
        pcall(function() stream:close() end)
        if ok and data then return data end
    end
    local direct_ok, direct = pcall(zlib.decompress, raw, -15)
    if direct_ok and direct then return direct end
    return nil, direct or stream or "inflate failed"
end

-- Gzip stream (tar.gz / .gz). zlib.decompress(..., 31) fails on many multi-block
-- gzip streams (e.g. system `tar czf` output) with "failed to process zlib
-- stream"; streaming inflate with windowBits 31 handles them correctly.
local function inflate_gzip(data)
    if data == "" then return "" end
    local once = true
    local ok, stream = pcall(zlib.inflate, function()
        if not once then return nil end
        once = false
        return data
    end, 31)
    if not ok or not stream then
        return nil, stream or "gzip inflate init failed"
    end
    local out
    ok, out = pcall(function() return stream:read("*a") end)
    pcall(function() stream:close() end)
    if not ok then return nil, out end
    return out
end

local U32_MAX = 4294967295
local U16_MAX = 65535

local function u16_le(s, p)
    local a, b = s:byte(p, p + 1)
    if not a or not b then return 0 end
    return a + b * 256
end

local function u32_le(s, p)
    local a, b, c, d = s:byte(p, p + 3)
    if not a then return 0 end
    return a + b * 256 + c * 65536 + d * 16777216
end

-- 64-bit little-endian as Lua number (exact for values that fit in double mantissa
-- and full integer range on Lua 5.3+; archives larger than RAM are not extractable anyway).
local function u64_le(s, p)
    local lo = u32_le(s, p)
    local hi = u32_le(s, p + 4)
    return hi * 4294967296 + lo
end

-- Sanitize archive entry path: block traversal, absolute paths, NUL.
-- Returns relative path using "/" separators, or nil, err.
local function safe_entry_path(name)
    if type(name) ~= "string" or name == "" then
        return nil, "empty entry name"
    end
    if name:find("\0", 1, true) then
        return nil, "NUL in entry name"
    end
    name = name:gsub("\\", "/")
    -- Windows drive / UNC
    if name:match("^%a:[/\\]") or name:sub(1, 2) == "//" then
        return nil, "absolute path not allowed"
    end
    if name:sub(1, 1) == "/" then
        return nil, "absolute path not allowed"
    end
    local is_dir = name:sub(-1) == "/"
    local parts = {}
    for part in name:gmatch("[^/]+") do
        if part == ".." then
            return nil, "path traversal not allowed"
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    if #parts == 0 then
        return nil, "empty path after sanitize"
    end
    local safe = table.concat(parts, "/")
    if is_dir then safe = safe .. "/" end
    return safe
end

-- General-purpose bit 11: entry name/comment are UTF-8.
local function flags_utf8(flags)
    return (math.floor((flags or 0) / 2048) % 2) == 1
end

-- Info-ZIP Unicode Path Extra Field (0x7075): version(1) + crc32(4) + utf8 name.
local function unicode_path_from_extra(extra)
    if not extra or extra == "" then return nil end
    local p = 1
    while p + 3 <= #extra do
        local hdr = u16_le(extra, p)
        local sz = u16_le(extra, p + 2)
        local data_start = p + 4
        if data_start + sz - 1 > #extra then break end
        if hdr == 0x7075 and sz >= 5 then
            -- skip version + name CRC; remainder is UTF-8 path
            local uname = extra:sub(data_start + 5, data_start + sz - 1)
            if uname ~= "" and utf8_util.is_valid_utf8(uname) then
                return uname
            end
        end
        p = data_start + sz
    end
    return nil
end

-- Lazy iconv converters: legacy zip names -> UTF-8.
local iconv_to_utf8 = {}
local function get_to_utf8(charset)
    local cd = iconv_to_utf8[charset]
    if cd ~= nil then return cd or nil end
    local ok, conv = pcall(iconv.new, "UTF-8", charset)
    if ok and conv then
        iconv_to_utf8[charset] = conv
        return conv
    end
    iconv_to_utf8[charset] = false
    return nil
end

-- Prefer encodings common in ZIP tools (order matters for ambiguous bytes).
-- Valid UTF-8 is accepted before this list. Among legacy multi-byte encodings,
-- try East-Asian code pages before CP437: many CP437 "successes" are mojibake
-- for GBK/SJIS names, while real CP437 graphic names are rarer in practice.
local LEGACY_NAME_CHARSETS = {
    "GBK",         -- Chinese Windows tools without UTF-8 flag
    "GB18030",
    "SHIFT_JIS",   -- Japanese
    "CP932",
    "BIG5",
    "CP437",       -- ZIP historical default (Info-ZIP / PKZIP)
    "WINDOWS-1252",
    "ISO-8859-1",
}

local function try_iconv_to_utf8(raw, charset)
    local cd = get_to_utf8(charset)
    if not cd then return nil end
    local ok, out, err = pcall(function()
        return cd:iconv(raw)
    end)
    if not ok or not out or out == "" or err then return nil end
    if not utf8_util.is_valid_utf8(out) then return nil end
    -- Reject conversion that only produced replacement-ish empty-ish results
    if out:find("\0", 1, true) then return nil end
    return out
end

-- Decode ZIP entry name bytes to UTF-8 for filesystem paths.
-- Priority: Info-ZIP 0x7075 unicode path > GPBF bit 11 > valid UTF-8 > iconv fallbacks.
local function decode_entry_name(raw_name, flags, extra)
    if type(raw_name) ~= "string" or raw_name == "" then
        return raw_name
    end
    local unicode = unicode_path_from_extra(extra)
    if unicode then return unicode end

    if flags_utf8(flags) then
        if utf8_util.is_valid_utf8(raw_name) then
            return raw_name
        end
        -- Flag set but invalid: sanitize rather than invent a legacy encoding
        return utf8_util.sanitize_utf8(raw_name)
    end

    if utf8_util.is_valid_utf8(raw_name) then
        return raw_name
    end

    for _, cs in ipairs(LEGACY_NAME_CHARSETS) do
        local converted = try_iconv_to_utf8(raw_name, cs)
        if converted then return converted end
    end

    -- Last resort: drop invalid UTF-8 sequences so paths stay usable
    return utf8_util.sanitize_utf8(raw_name)
end

-- Parse extra field for Zip64 extended info (header id 0x0001).
-- Fields appear only for values that were 0xFFFF/0xFFFFFFFF in the fixed header, in order:
-- uncomp_size (8), comp_size (8), local_off (8), disk_start (4).
local function apply_zip64_extra(extra, need_uncomp, need_comp, need_off, uncomp, comp, local_off)
    local p = 1
    while p + 3 <= #extra do
        local hdr = u16_le(extra, p)
        local sz = u16_le(extra, p + 2)
        local data_start = p + 4
        if data_start + sz - 1 > #extra then break end
        if hdr == 0x0001 then
            local q = data_start
            local end_q = data_start + sz
            if need_uncomp and q + 7 < end_q then
                uncomp = u64_le(extra, q); q = q + 8
            end
            if need_comp and q + 7 < end_q then
                comp = u64_le(extra, q); q = q + 8
            end
            if need_off and q + 7 < end_q then
                local_off = u64_le(extra, q); q = q + 8
            end
            return uncomp, comp, local_off
        end
        p = data_start + sz
    end
    return uncomp, comp, local_off
end

-- Locate classic EOCD (PK\\5\\6). Returns 1-based index or nil.
local function find_eocd(zip_data)
    local len = #zip_data
    local min_pos = math.max(1, len - 65557)
    for i = len - 21, min_pos, -1 do
        if zip_data:sub(i, i + 3) == "PK\5\6" then
            return i
        end
    end
    return nil
end

-- Resolve CD offset/size/total from EOCD, upgrading via Zip64 if needed.
local function resolve_cd_location(zip_data, eocd)
    local total = u16_le(zip_data, eocd + 10)
    local cd_size = u32_le(zip_data, eocd + 12)
    local cd_offset = u32_le(zip_data, eocd + 16) -- 0-based

    local need_zip64 = (total == U16_MAX) or (cd_size == U32_MAX) or (cd_offset == U32_MAX)
    if not need_zip64 then
        return total, cd_size, cd_offset
    end

    -- Zip64 EOCD locator sits immediately before classic EOCD (20 bytes fixed).
    local loc = eocd - 20
    if loc < 1 or zip_data:sub(loc, loc + 3) ~= "PK\6\7" then
        -- Search a small window for locator (comment/padding edge cases)
        loc = nil
        local search_from = math.max(1, eocd - 256)
        for i = eocd - 20, search_from, -1 do
            if zip_data:sub(i, i + 3) == "PK\6\7" then
                loc = i
                break
            end
        end
    end
    if not loc then
        return total, cd_size, cd_offset
    end

    local z64_off = u64_le(zip_data, loc + 8) -- 0-based
    local z64 = z64_off + 1
    if z64 + 55 > #zip_data or zip_data:sub(z64, z64 + 3) ~= "PK\6\6" then
        return total, cd_size, cd_offset
    end

    local z64_total = u64_le(zip_data, z64 + 32)
    local z64_cd_size = u64_le(zip_data, z64 + 40)
    local z64_cd_offset = u64_le(zip_data, z64 + 48)
    if total == U16_MAX then total = z64_total end
    if cd_size == U32_MAX then cd_size = z64_cd_size end
    if cd_offset == U32_MAX then cd_offset = z64_cd_offset end
    return total, cd_size, cd_offset
end

-- Parse central directory into ordered entries with reliable sizes/offsets.
local function parse_central_directory(zip_data)
    local eocd = find_eocd(zip_data)
    if not eocd then return nil end
    local total, cd_size, cd_offset = resolve_cd_location(zip_data, eocd)
    if total == 0 and cd_size == 0 then return {} end
    if cd_offset < 0 or cd_size < 0 then return nil end
    if cd_offset + cd_size > #zip_data then return nil end

    local entries = {}
    local pos = cd_offset + 1 -- 1-based
    local endp = cd_offset + cd_size
    while pos + 45 <= endp + 1 do
        if zip_data:sub(pos, pos + 3) ~= "PK\1\2" then break end
        local flags = u16_le(zip_data, pos + 8)
        local method = u16_le(zip_data, pos + 10)
        local comp_size = u32_le(zip_data, pos + 20)
        local uncomp_size = u32_le(zip_data, pos + 24)
        local name_len = u16_le(zip_data, pos + 28)
        local extra_len = u16_le(zip_data, pos + 30)
        local comment_len = u16_le(zip_data, pos + 32)
        local local_off = u32_le(zip_data, pos + 42) -- 0-based
        local name = zip_data:sub(pos + 46, pos + 45 + name_len)
        local extra = zip_data:sub(pos + 46 + name_len, pos + 45 + name_len + extra_len)
        local need_u = (uncomp_size == U32_MAX)
        local need_c = (comp_size == U32_MAX)
        local need_o = (local_off == U32_MAX)
        if need_u or need_c or need_o then
            uncomp_size, comp_size, local_off = apply_zip64_extra(
                extra, need_u, need_c, need_o, uncomp_size, comp_size, local_off
            )
        end
        entries[#entries + 1] = {
            name = name,
            extra = extra,
            flags = flags,
            method = method,
            comp_size = comp_size,
            uncomp_size = uncomp_size,
            local_off = local_off,
        }
        pos = pos + 46 + name_len + extra_len + comment_len
    end
    if #entries == 0 and total > 0 then return nil end
    return entries
end

local function write_entry(target_dir, safe_name, content)
    local full = target_dir .. "/" .. safe_name
    ensure_parents(full)
    local f = io.open(full, "wb")
    if not f then return nil, "cannot write " .. safe_name end
    f:write(content)
    f:close()
    return true
end

local function extract_one(zip_data, target_dir, name, method, flags, comp_size, uncomp_size, data_start, extra)
    local decoded = decode_entry_name(name, flags, extra)
    local safe, serr = safe_entry_path(decoded)
    if not safe then
        return nil, (serr or "bad path") .. ": " .. tostring(decoded or name):sub(1, 120)
    end
    if safe:sub(-1) == "/" then
        local dir_path = target_dir .. "/" .. safe:gsub("/+$", "")
        ensure_parents(dir_path .. "/x")
        lfs.mkdir(dir_path)
        return true
    end
    -- encrypted
    if (flags % 2) == 1 then
        return nil, "encrypted entry not supported: " .. safe
    end
    if type(comp_size) ~= "number" or comp_size < 0 then
        return nil, "invalid comp_size for " .. safe
    end
    local content
    if method == 0 then
        local n = uncomp_size
        if (not n or n == 0) and comp_size > 0 then n = comp_size end
        n = n or 0
        if n < 0 or data_start + n - 1 > #zip_data then
            return nil, "stored entry OOB: " .. safe
        end
        content = zip_data:sub(data_start, data_start + n - 1)
    elseif method == 8 then
        if data_start + comp_size - 1 > #zip_data then
            return nil, "deflate entry OOB: " .. safe
        end
        local raw = zip_data:sub(data_start, data_start + comp_size - 1)
        local err
        content, err = inflate_raw(raw)
        if not content then
            return nil, "deflate failed for " .. safe .. ": " .. tostring(err)
        end
    else
        return nil, "unsupported compression method " .. tostring(method) .. " for " .. safe
    end
    return write_entry(target_dir, safe, content)
end

-- Resolve local header at 0-based offset; apply Zip64 extra when sizes are 0xFFFFFFFF.
local function read_local_header(zip_data, local_off_0)
    local pos = local_off_0 + 1
    if pos + 29 > #zip_data then return nil, "local header OOB" end
    if zip_data:sub(pos, pos + 3) ~= "PK\3\4" then
        return nil, "bad local header signature"
    end
    local flags = u16_le(zip_data, pos + 6)
    local method = u16_le(zip_data, pos + 8)
    local comp_size = u32_le(zip_data, pos + 18)
    local uncomp_size = u32_le(zip_data, pos + 22)
    local name_len = u16_le(zip_data, pos + 26)
    local extra_len = u16_le(zip_data, pos + 28)
    local name = zip_data:sub(pos + 30, pos + 29 + name_len)
    local extra = zip_data:sub(pos + 30 + name_len, pos + 29 + name_len + extra_len)
    local need_u = (uncomp_size == U32_MAX)
    local need_c = (comp_size == U32_MAX)
    if need_u or need_c then
        uncomp_size, comp_size = apply_zip64_extra(
            extra, need_u, need_c, false, uncomp_size, comp_size, 0
        )
    end
    local data_start = pos + 30 + name_len + extra_len
    return {
        flags = flags,
        method = method,
        comp_size = comp_size,
        uncomp_size = uncomp_size,
        name = name,
        extra = extra,
        data_start = data_start,
        pos = pos,
        zip64_sizes = need_u or need_c,
    }
end

-- Pure-Lua zip extraction (stored + deflate).
-- Prefer central directory for sizes (avoids fragile PK\\7\\8 scans in payload).
-- Supports Zip64 EOCD/extra; decodes entry names to UTF-8; rejects path traversal.
function M.extract_zip(zip_data, target_dir)
    local errors = {}
    local cd = parse_central_directory(zip_data)
    if cd then
        for _, e in ipairs(cd) do
            local lh, lerr = read_local_header(zip_data, e.local_off)
            if not lh then
                errors[#errors + 1] = e.name .. ": " .. tostring(lerr)
            else
                -- CD sizes are authoritative when local header zeroed (bit 3) or Zip64
                local comp = e.comp_size
                local uncomp = e.uncomp_size
                if (comp == 0 or comp == U32_MAX) and lh.comp_size > 0 and lh.comp_size ~= U32_MAX then
                    comp = lh.comp_size
                end
                if (uncomp == 0 or uncomp == U32_MAX) and lh.uncomp_size > 0 and lh.uncomp_size ~= U32_MAX then
                    uncomp = lh.uncomp_size
                end
                -- Prefer CD extra (0x7075 often only there); fall back to local extra
                local extra = e.extra
                if (not extra or extra == "") and lh.extra then extra = lh.extra end
                local ok, err = extract_one(
                    zip_data, target_dir, e.name, e.method, e.flags,
                    comp, uncomp, lh.data_start, extra
                )
                if not ok then errors[#errors + 1] = err or e.name end
            end
        end
        if #errors > 0 then
            error("zip extract incomplete (" .. #errors .. " errors): " .. table.concat(errors, "; "):sub(1, 500))
        end
        return true
    end

    -- Fallback: sequential local-file scan (no / truncated central directory)
    local pos = 1
    local len = #zip_data
    while pos + 29 <= len do
        if zip_data:sub(pos, pos + 3) ~= "PK\3\4" then break end
        local lh = read_local_header(zip_data, pos - 1)
        if not lh then break end
        local flags, method = lh.flags, lh.method
        local comp_size, uncomp_size = lh.comp_size, lh.uncomp_size
        local name, data_start = lh.name, lh.data_start
        local has_dd = (math.floor(flags / 8) % 2) == 1
        local use_zip64_dd = lh.zip64_sizes
            or comp_size == U32_MAX or uncomp_size == U32_MAX
            or (has_dd and comp_size == 0 and uncomp_size == 0 and lh.zip64_sizes)
        if has_dd and (comp_size == 0 or comp_size == U32_MAX) then
            -- Descriptor: optional "PK\7\8" + crc32 + comp + uncomp
            -- Classic: 4+4+4; Zip64: 4+8+8 after optional sig.
            local search = data_start
            local dd, dd_comp, dd_uncomp, dd_len
            while true do
                local found = zip_data:find("PK\7\8", search, true)
                if not found then break end
                -- try classic 32-bit sizes
                local c32 = u32_le(zip_data, found + 8)
                local u32v = u32_le(zip_data, found + 12)
                if data_start + c32 == found then
                    dd, dd_comp, dd_uncomp, dd_len = found, c32, u32v, 16
                    break
                end
                -- try Zip64 sizes (sig + crc + 8 + 8 = 24)
                if found + 23 <= len then
                    local c64 = u64_le(zip_data, found + 8)
                    local u64v = u64_le(zip_data, found + 16)
                    if c64 >= 0 and data_start + c64 == found then
                        dd, dd_comp, dd_uncomp, dd_len = found, c64, u64v, 24
                        break
                    end
                end
                if not dd then
                    dd, dd_comp, dd_uncomp, dd_len = found, found - data_start, u32v, 16
                end
                search = found + 1
            end
            if not dd then
                errors[#errors + 1] = name .. ": missing data descriptor"
                break
            end
            comp_size = dd_comp
            uncomp_size = dd_uncomp
            pos = dd + (dd_len or 16)
        else
            pos = data_start + comp_size
            if has_dd then
                if zip_data:sub(pos, pos + 3) == "PK\7\8" then
                    -- skip classic or zip64 descriptor
                    if use_zip64_dd and pos + 23 <= len then
                        pos = pos + 24
                    else
                        pos = pos + 16
                    end
                end
            end
        end
        local ok, err = extract_one(
            zip_data, target_dir, name, method, flags,
            comp_size, uncomp_size, data_start, lh.extra
        )
        if not ok then errors[#errors + 1] = err or name end
    end
    if #errors > 0 then
        error("zip extract incomplete (" .. #errors .. " errors): " .. table.concat(errors, "; "):sub(1, 500))
    end
    return true
end

-- Decompress .gz file data, return decompressed bytes (nil, err on failure)
function M.decompress_gz(data)
    return inflate_gzip(data)
end

local function add_list_entry(entries, name)
    local safe, err = safe_entry_path(name)
    if not safe then return nil, err end
    entries[#entries + 1] = {path = safe:gsub("/+$", ""), is_dir = safe:sub(-1) == "/"}
    return true
end

-- Read archive members without writing anything to disk.
function M.list(file_path, full_path)
    local f = io.open(full_path, "rb")
    if not f then return nil, "cannot open file" end
    local data = f:read("*a")
    f:close()
    local entries = {}
    local lower = file_path:lower()
    if lower:match("%.zip$") then
        local parsed = parse_central_directory(data)
        if not parsed then return nil, "invalid zip archive" end
        for _, entry in ipairs(parsed) do
            local decoded = decode_entry_name(entry.name, entry.flags, entry.extra)
            local ok, err = add_list_entry(entries, decoded)
            if not ok then return nil, err end
        end
    elseif lower:match("%.tar%.gz$") or lower:match("%.tgz$") or lower:match("%.tar$") then
        local tar_data = data
        if not lower:match("%.tar$") then
            local decompressed, err = inflate_gzip(data)
            if not decompressed then return nil, "gzip decompress failed: " .. tostring(err) end
            tar_data = decompressed
        end
        local pos = 1
        while pos + 511 <= #tar_data do
            local header = tar_data:sub(pos, pos + 511)
            if header:match("^\0+$") then break end
            local name = header:sub(1, 100):match("^([^\0]+)")
            if not name then break end
            local prefix = header:sub(346, 500):match("^([^\0]+)")
            if prefix and prefix ~= "" then name = prefix .. "/" .. name end
            local size = tonumber(header:sub(125, 136):match("^([^\0 ]+)"), 8) or 0
            local ok, err = add_list_entry(entries, name)
            if not ok then return nil, err end
            pos = pos + 512 + math.ceil(size / 512) * 512
        end
    elseif lower:match("%.gz$") then
        local name = file_path:match("([^/]+)$"):gsub("%.gz$", "")
        local ok, err = add_list_entry(entries, name)
        if not ok then return nil, err end
    else
        return nil, "unsupported archive format"
    end
    return entries
end

-- High-level: extract archive to target_dir based on filename
function M.extract(file_path, full_path, target_dir)
    local f = io.open(full_path, "rb")
    if not f then return nil, "cannot open file" end
    local data = f:read("*a")
    f:close()

    if file_path:match("%.zip$") then
        M.extract_zip(data, target_dir)
    elseif file_path:match("%.tar%.gz$") or file_path:match("%.tgz$") then
        local tar_data, derr = inflate_gzip(data)
        if not tar_data then return nil, "gzip decompress failed: " .. tostring(derr) end
        M.extract_tar(tar_data, target_dir)
    elseif file_path:match("%.tar$") then
        M.extract_tar(data, target_dir)
    elseif file_path:match("%.gz$") then
        local decompressed, derr = inflate_gzip(data)
        if not decompressed then return nil, "gzip decompress failed: " .. tostring(derr) end
        local out_name = full_path:gsub("%.gz$", "")
        local of = io.open(out_name, "wb")
        if of then of:write(decompressed); of:close() end
    else
        return nil, "unsupported archive format"
    end
    return true
end

return M
