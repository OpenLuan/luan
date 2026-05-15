-- local_http_guard.lua: prevent recursive local HTTP request chains.
-- Context is coroutine-local because fan.http yields while other requests run.

local fan = require "fan"

local M = {}
local contexts = {}
local DEFAULT_MAX_DEPTH = 8

local function coroutine_key()
    return tostring(coroutine.running() or "main")
end

local function header_value(headers, name)
    if type(headers) ~= "table" then return nil end
    local exact = headers[name]
    if exact ~= nil then return exact end
    local lower = name:lower()
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == lower then return v end
    end
    return nil
end

local function new_call_id()
    return string.format("%d-%d", math.floor(fan.gettime() * 1000), math.random(100000, 999999))
end

local function max_depth()
    local n = tonumber(os.getenv("MAX_LOCAL_HTTP_DEPTH")) or DEFAULT_MAX_DEPTH
    if n < 1 then n = DEFAULT_MAX_DEPTH end
    return math.floor(n)
end

local function parse_depth(headers)
    local raw = header_value(headers, "X-Luan-Call-Depth")
    if raw == nil or raw == "" then return 0 end
    raw = tostring(raw)
    if not raw:match("^%d+$") then return nil, "invalid X-Luan-Call-Depth" end
    local n = tonumber(raw)
    if not n or n == math.huge then return nil, "invalid X-Luan-Call-Depth" end
    return n
end

function M.max_depth()
    return max_depth()
end

function M.inspect_headers(headers)
    local depth, err = parse_depth(headers)
    if depth == nil then return nil, err, "invalid" end
    if depth > max_depth() then
        return nil, "recursive local HTTP call blocked at depth " .. tostring(depth), "blocked"
    end
    return {
        call_id = header_value(headers, "X-Luan-Call-Id") or new_call_id(),
        depth = depth,
    }
end

function M.push(headers)
    local ctx, err, kind = M.inspect_headers(headers)
    if not ctx then return nil, err, kind end
    local key = coroutine_key()
    local previous = contexts[key]
    contexts[key] = ctx
    return previous, ctx
end

function M.pop(previous)
    local key = coroutine_key()
    contexts[key] = previous
end

function M.current()
    return contexts[coroutine_key()]
end

function M.child_headers(headers)
    local ctx = M.current()
    if not ctx then return headers end
    local out = {}
    if type(headers) == "table" then
        for k, v in pairs(headers) do out[k] = v end
    end
    out["X-Luan-Call-Id"] = ctx.call_id
    out["X-Luan-Call-Depth"] = tostring(ctx.depth + 1)
    return out
end

function M.is_loopback_url(url)
    if type(url) ~= "string" then return false end
    local host = url:match("^[%a][%w+.-]*://(%b[])")
        or url:match("^[%a][%w+.-]*://([^/:]+)")
    if not host then return false end
    host = host:lower()
    return host == "localhost" or host == "127.0.0.1" or host == "[::1]" or host == "::1"
end

function M.headers_for_url(url, headers)
    if M.is_loopback_url(url) then return M.child_headers(headers) end
    return headers
end

return M
