-- http_compat.lua: compatibility surface for legacy webase callers.
-- LuaFan v2 exposes fan.http with {status, headers, body}; Luan still has
-- callers using fan.http.core's table-form verbs and responseCode/error.
-- LuaFan M20+ handles onreceive/onheader natively in both HTTP backends;
-- this shim forwards those callbacks and never invokes onreceive again after
-- the response completes, avoiding duplicate full-body delivery.

local http = require "fan.http"

local M = {}

local function normalize_opts(arg, method)
    local opts
    if type(arg) == "string" then
        opts = {url = arg}
    elseif type(arg) == "table" then
        opts = {}
        for k, v in pairs(arg) do opts[k] = v end
    else
        return nil, "http request requires a URL or options table"
    end
    if not opts.url or opts.url == "" then
        return nil, "http request requires opts.url"
    end
    opts.method = method or opts.method
    if opts.verify == nil and opts.ssl_verifypeer ~= nil then
        opts.verify = opts.ssl_verifypeer ~= 0 and opts.ssl_verifypeer ~= false
    end
    if opts.verify_host == nil and opts.ssl_verifyhost ~= nil then
        opts.verify_host = opts.ssl_verifyhost ~= 0 and opts.ssl_verifyhost ~= false
    end
    return opts
end

local function request(arg, method)
    local opts, err = normalize_opts(arg, method)
    if not opts then return {error = err} end
    local onprogress = opts.onprogress
    opts.onprogress = nil
    local response, request_err = http.request(opts)
    if not response then
        return {error = tostring(request_err or "HTTP request failed")}
    end
    if onprogress then
        pcall(onprogress, 0, response.body and #response.body or 0, 0, opts.body and #opts.body or 0)
    end
    return {
        status = response.status,
        reason = response.reason,
        headers = response.headers,
        body = response.body,
        responseCode = response.status,
        -- Transport-level failure info (nil on success). Preserving it lets
        -- callers like sap_ai_core.lua distinguish TLS/DNS/connect errors
        -- from HTTP non-2xx (both have status==0 vs status==4xx).
        error = response.error,
    }
end

function M.request(opts)
    return request(opts)
end

function M.get(arg)
    return request(arg, "GET")
end

function M.post(arg)
    return request(arg, "POST")
end

function M.put(arg)
    return request(arg, "PUT")
end

function M.patch(arg)
    return request(arg, "PATCH")
end

function M.delete(arg)
    return request(arg, "DELETE")
end

function M.head(arg)
    return request(arg, "HEAD")
end

M.escape = http.escape
M.unescape = http.unescape
M.parse_url = http.parse_url
M.urlencode = http.urlencode
M.cookiejar = http.cookiejar
M.cainfo = http.cainfo
M.capath = http.capath

return M
