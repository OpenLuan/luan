-- UTF-8 validation and sanitization, preferring LuaFan native helpers.
-- The pure-Lua fallback is intentionally self-contained for older runtimes.
local fan = require "fan"

local REPLACEMENT = "\xEF\xBF\xBD"

-- Decode one UTF-8 code point at byte index i. Return its byte length, or 0
-- when the sequence is malformed (including overlongs, surrogates and truncation).
local function decode_one(s, i, n)
    local b1 = s:byte(i)
    if not b1 then return 0 end
    if b1 < 0x80 then return 1 end
    if b1 < 0xC2 then return 0 end

    if b1 <= 0xDF then
        if i + 1 > n then return 0 end
        local b2 = s:byte(i + 1)
        if b2 < 0x80 or b2 > 0xBF then return 0 end
        return 2
    end

    if b1 <= 0xEF then
        if i + 2 > n then return 0 end
        local b2, b3 = s:byte(i + 1, i + 2)
        if b3 < 0x80 or b3 > 0xBF then return 0 end
        if b1 == 0xE0 then
            if b2 < 0xA0 or b2 > 0xBF then return 0 end
        elseif b1 == 0xED then
            if b2 < 0x80 or b2 > 0x9F then return 0 end
        elseif b2 < 0x80 or b2 > 0xBF then
            return 0
        end
        return 3
    end

    if b1 <= 0xF4 then
        if i + 3 > n then return 0 end
        local b2, b3, b4 = s:byte(i + 1, i + 3)
        if b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then return 0 end
        if b1 == 0xF0 then
            if b2 < 0x90 or b2 > 0xBF then return 0 end
        elseif b1 == 0xF4 then
            if b2 < 0x80 or b2 > 0x8F then return 0 end
        elseif b2 < 0x80 or b2 > 0xBF then
            return 0
        end
        return 4
    end
    return 0
end

local function pure_is_valid_utf8(s)
    if s == nil then return true end
    if type(s) ~= "string" then return false end
    local n, i = #s, 1
    while i <= n do
        local length = decode_one(s, i, n)
        if length == 0 then return false end
        i = i + length
    end
    return true
end

local function pure_sanitize_utf8(s)
    if s == nil then return "" end
    if type(s) ~= "string" then return nil end

    local n, i = #s, 1
    while i <= n do
        local length = decode_one(s, i, n)
        if length == 0 then break end
        i = i + length
    end
    if i > n then return s end

    local out = {s:sub(1, i - 1)}
    while i <= n do
        local length = decode_one(s, i, n)
        if length > 0 then
            out[#out + 1] = s:sub(i, i + length - 1)
            i = i + length
        else
            out[#out + 1] = REPLACEMENT
            i = i + 1
        end
    end
    return table.concat(out)
end

local M = {
    is_valid_utf8 = fan.is_valid_utf8 or pure_is_valid_utf8,
    sanitize_utf8 = fan.sanitize_utf8 or pure_sanitize_utf8,
}

-- Truncate string to at most max_bytes bytes without splitting a UTF-8 multi-byte sequence.
function M.truncate(s, max_bytes)
    if not s or #s <= max_bytes then return s end
    if max_bytes <= 0 then return "" end
    local t = s:sub(1, max_bytes)
    local b = t:byte(max_bytes)
    if b < 0x80 then return t end
    local i = max_bytes
    while i > 0 and t:byte(i) >= 0x80 and t:byte(i) < 0xC0 do i = i - 1 end
    if i > 0 and t:byte(i) >= 0xC0 then
        local lead = t:byte(i)
        local expected = lead >= 0xF0 and 4 or lead >= 0xE0 and 3 or 2
        if max_bytes - i + 1 < expected then return t:sub(1, i - 1) end
    end
    return t
end

-- Replace non-UTF-8 binary strings with a placeholder.
-- Returns the original value when it's valid UTF-8 or not a string.
function M.sanitize_binary_field(value, label)
    if type(value) == "string" and not M.is_valid_utf8(value) then
        return "[binary data, " .. #value .. " bytes]"
    end
    return value
end

return M
