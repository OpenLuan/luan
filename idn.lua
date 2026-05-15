-- idn.lua: UTF-8 hostname to ASCII IDNA/Punycode labels.
-- This implements RFC 3492 Punycode for ordinary Unicode domain labels.

local M = {}

local BASE = 36
local TMIN = 1
local TMAX = 26
local SKEW = 38
local DAMP = 700
local INITIAL_BIAS = 72
local INITIAL_N = 128
local DELIMITER = "-"

local function utf8_codepoints(s)
    local out = {}
    local i = 1
    while i <= #s do
        local b1 = s:byte(i)
        local cp
        local width
        if b1 < 0x80 then
            cp, width = b1, 1
        elseif b1 >= 0xC2 and b1 <= 0xDF then
            local b2 = s:byte(i + 1)
            if not b2 or b2 < 0x80 or b2 > 0xBF then return nil, "invalid UTF-8 hostname" end
            cp, width = (b1 - 0xC0) * 0x40 + b2 - 0x80, 2
        elseif b1 >= 0xE0 and b1 <= 0xEF then
            local b2, b3 = s:byte(i + 1), s:byte(i + 2)
            if not b2 or not b3 or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
                return nil, "invalid UTF-8 hostname"
            end
            cp, width = (b1 - 0xE0) * 0x1000 + (b2 - 0x80) * 0x40 + b3 - 0x80, 3
            if cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF) then return nil, "invalid Unicode hostname" end
        elseif b1 >= 0xF0 and b1 <= 0xF4 then
            local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
            if not b2 or not b3 or not b4 or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then
                return nil, "invalid UTF-8 hostname"
            end
            cp, width = (b1 - 0xF0) * 0x40000 + (b2 - 0x80) * 0x1000 + (b3 - 0x80) * 0x40 + b4 - 0x80, 4
            if cp < 0x10000 or cp > 0x10FFFF then return nil, "invalid Unicode hostname" end
        else
            return nil, "invalid UTF-8 hostname"
        end
        table.insert(out, cp)
        i = i + width
    end
    return out
end

local function encode_digit(d)
    if d < 26 then return string.char(string.byte("a") + d) end
    return string.char(string.byte("0") + d - 26)
end

local function adapt(delta, num_points, first_time)
    if first_time then delta = math.floor(delta / DAMP) else delta = math.floor(delta / 2) end
    delta = delta + math.floor(delta / num_points)
    local k = 0
    while delta > math.floor(((BASE - TMIN) * TMAX) / 2) do
        delta = math.floor(delta / (BASE - TMIN))
        k = k + BASE
    end
    return k + math.floor(((BASE - TMIN + 1) * delta) / (delta + SKEW))
end

local function punycode(label)
    local cps, cp_err = utf8_codepoints(label)
    if not cps then return nil, cp_err end
    local output = {}
    local basic = 0
    for _, cp in ipairs(cps) do
        if cp < 0x80 then
            table.insert(output, string.char(cp >= 65 and cp <= 90 and cp + 32 or cp))
            basic = basic + 1
        end
    end
    local handled = basic
    if basic == #cps then return table.concat(output) end
    if basic > 0 then table.insert(output, DELIMITER) end
    local n, delta, bias = INITIAL_N, 0, INITIAL_BIAS
    while handled < #cps do
        local m
        for _, cp in ipairs(cps) do
            if cp >= n and (not m or cp < m) then m = cp end
        end
        if not m then return nil, "invalid hostname label" end
        if m - n > math.floor((0x7FFFFFFF - delta) / (handled + 1)) then return nil, "hostname label overflow" end
        delta = delta + (m - n) * (handled + 1)
        n = m
        for _, cp in ipairs(cps) do
            if cp < n then
                delta = delta + 1
                if delta > 0x7FFFFFFF then return nil, "hostname label overflow" end
            elseif cp == n then
                local q = delta
                local k = BASE
                while true do
                    local t = k <= bias and TMIN or (k >= bias + TMAX and TMAX or k - bias)
                    if q < t then break end
                    table.insert(output, encode_digit(t + ((q - t) % (BASE - t))))
                    q = math.floor((q - t) / (BASE - t))
                    k = k + BASE
                end
                table.insert(output, encode_digit(q))
                bias = adapt(delta, handled + 1, handled == basic)
                delta = 0
                handled = handled + 1
            end
        end
        delta = delta + 1
        n = n + 1
    end
    local result = table.concat(output)
    if #result > 63 then return nil, "hostname label exceeds 63 bytes" end
    return "xn--" .. result
end

function M.to_ascii(hostname)
    if type(hostname) ~= "string" or hostname == "" then return nil, "hostname required" end
    if hostname:sub(1, 1) == "[" and hostname:sub(-1) == "]" then return hostname end
    local trailing_dot = hostname:sub(-1) == "."
    local source = trailing_dot and hostname:sub(1, -2) or hostname
    if source == "" then return nil, "hostname required" end
    local labels = {}
    for label in (source .. "."):gmatch("([^.]*)%.") do
        if label == "" then return nil, "empty hostname label" end
        local ascii, err = punycode(label)
        if not ascii then return nil, err end
        table.insert(labels, ascii)
    end
    local result = table.concat(labels, ".")
    if #result > 253 then return nil, "hostname exceeds 253 bytes" end
    return result .. (trailing_dot and "." or "")
end

function M.normalize_url(url)
    if type(url) ~= "string" or url == "" then return nil, "url required" end
    local scheme, authority, rest = url:match("^(https?://)([^/%?#]*)(.*)$")
    if not scheme then return url end
    local userinfo, hostport = authority:match("^(.*@)(.*)$")
    if not hostport then hostport = authority end
    local host, port = hostport, ""
    if hostport:sub(1, 1) == "[" then
        host, port = hostport:match("^(%b[])(.*)$")
    else
        local h, p = hostport:match("^(.*):([0-9]+)$")
        if h then host, port = h, ":" .. p end
    end
    if not host or host == "" then return nil, "hostname required" end
    local ascii, err = M.to_ascii(host)
    if not ascii then return nil, err end
    return scheme .. (userinfo or "") .. ascii .. port .. rest
end

M.punycode = punycode
return M
