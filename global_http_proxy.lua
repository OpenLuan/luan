-- global_http_proxy.lua: process-wide HTTP proxy policy for fan.http and child processes.
-- Raw fan.tcp sockets are intentionally not proxied.

local M = {}
local proxy_url = nil
local installed = false
local raw_http_methods = {}

local function valid_proxy_url(value)
    if type(value) ~= "string" then return nil, "global_http_proxy must be a string" end
    local value_trimmed = value:match("^%s*(.-)%s*$") or ""
    if value_trimmed == "" then return nil, "proxy URL is empty" end
    if value_trimmed:find("[%c%s]") then return nil, "proxy URL must not contain whitespace or control characters" end
    local scheme, authority, suffix = value_trimmed:match("^([%a][%w%+%.%-]*)://([^/?#]+)(.*)$")
    scheme = scheme and scheme:lower()
    if (scheme ~= "http" and scheme ~= "https") or not authority or authority == "" then
        return nil, "proxy URL must be an http:// or https:// URL with a host"
    end
    if suffix ~= "" and suffix ~= "/" then
        return nil, "proxy URL must not contain a path, query, or fragment"
    end
    local hostport = authority:match("^.*@(.+)$") or authority
    if hostport == "" or hostport == ":" then return nil, "proxy URL host is required" end
    if hostport:sub(1, 1) == "[" then
        local ipv6, port = hostport:match("^%[([%x:%.]+)%](.*)$")
        if not ipv6 or (port ~= "" and not port:match("^:%d+$")) then
            return nil, "invalid proxy host"
        end
        if port ~= "" then
            local number = tonumber(port:sub(2))
            if not number or number < 1 or number > 65535 then
                return nil, "proxy port must be between 1 and 65535"
            end
        end
    else
        if hostport:find("[/%?#]") then return nil, "invalid proxy host" end
        local host, port = hostport:match("^([^:]+):(%d+)$")
        if not host then host = hostport:match("^([^:]+)$") end
        if not host or host == "" then return nil, "proxy URL host is required" end
        if port and (tonumber(port) < 1 or tonumber(port) > 65535) then
            return nil, "proxy port must be between 1 and 65535"
        end
    end
    return value_trimmed
end

local function target_info(url)
    if type(url) ~= "string" then return nil, nil end
    local scheme, authority = url:match("^([%a][%w%+%.%-]*)://([^/?#]+)")
    if not scheme then return nil, nil end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then return nil, nil end
    authority = authority:match("^.*@(.+)$") or authority
    local host
    if authority:sub(1, 1) == "[" then
        host = authority:match("^%[([^%]]+)%]")
    else
        host = authority:match("^([^:]+)")
    end
    return scheme:lower(), host and host:lower() or nil
end

local function is_loopback(url)
    local _, host = target_info(url)
    if not host then return false end
    if host == "localhost" or host == "::1" then return true end
    local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    return a == 127 and b and b <= 255 and c and c <= 255 and d and d <= 255
end

local function c_backend_available()
    local ok, fan = pcall(require, "fan")
    if not ok or type(fan) ~= "table" then return false end
    local backend = fan.http_c
    return type(backend) == "table" and backend.available ~= false and type(backend.request) == "function"
end


local function copy_options(opts)
    local copy = {}
    for key, value in pairs(opts) do copy[key] = value end
    return copy
end

-- Apply the configured proxy to an HTTP options table. Returns options, error.
function M.apply_http_options(opts, transport, proxy_override)
    if type(opts) == "string" then opts = {url = opts} end
    local effective_proxy = proxy_override or proxy_url
    if type(opts) ~= "table" or not effective_proxy then return opts end
    local scheme = target_info(opts.url)
    if not scheme or is_loopback(opts.url) then return opts end
    if transport ~= "curlimp" and (opts.backend == "lua" or rawget(_G, "__FAN_HTTP_BACKEND_DEFAULT") == "lua" or not c_backend_available()) then
        return nil, "global HTTP proxy is configured, but the pure-Lua HTTP backend does not support proxies"
    end
    local copy = copy_options(opts)
    copy.proxy = effective_proxy
    copy.proxyport = nil
    copy.proxyuser = nil
    copy.proxypassword = nil
    if scheme == "https" then copy.proxytunnel = 1 end
    return copy
end

function M.set(value, enabled)
    if enabled == false or value == nil or value == "" then
        proxy_url = nil
        return true
    end
    local normalized, err = valid_proxy_url(value)
    if not normalized then return nil, err end
    proxy_url = normalized
    return true
end

function M.get()
    return proxy_url
end

function M.validate(value)
    if value == nil or value == "" then return nil end
    return valid_proxy_url(value)
end

function M.is_loopback(url)
    return is_loopback(url)
end

function M.test_http_proxy(value, opts)
    local normalized, err = valid_proxy_url(value)
    if not normalized then return nil, err end
    opts = opts or {}
    local request = opts.request or raw_http_methods.get
    if type(request) ~= "function" then return nil, "fan.http.get is unavailable" end
    local options = {
        url = opts.url or "https://example.com/",
        timeout = opts.timeout or 8,
        conntimeout = opts.conntimeout or 4,
        follow_redirects = false,
    }
    local modified, apply_err = M.apply_http_options(options, nil, normalized)
    if not modified then return nil, apply_err end
    local ok, response = pcall(request, modified)
    if not ok or type(response) ~= "table" or response.error then
        return nil, "proxy request failed"
    end
    local status = tonumber(response.responseCode or response.status) or 0
    if status < 200 or status >= 300 then return nil, "proxy request failed", status end
    return {ok = true, status = status}
end

function M.install()
    if installed then return true end
    local ok, http = pcall(require, "fan.http")
    if not ok or type(http) ~= "table" then return nil, "fan.http is unavailable" end
    local wrapped = false
    for _, name in ipairs({"request", "get", "post", "put", "patch", "delete", "head"}) do
        local raw_method = http[name]
        if type(raw_method) == "function" then
            raw_http_methods[name] = raw_method
            local method_fn = raw_method
            http[name] = function(arg)
                local modified, err = M.apply_http_options(arg)
                if not modified then return nil, err end
                return method_fn(modified)
            end
            wrapped = true
        end
    end
    if not wrapped then return nil, "fan.http methods are unavailable" end
    installed = true
    return true
end

function M.bash_env()
    if not proxy_url then return nil end
    local no_proxy = os.getenv("NO_PROXY") or os.getenv("no_proxy") or ""
    local entries, seen = {}, {}
    local function add(value)
        value = value:match("^%s*(.-)%s*$") or ""
        if value ~= "" and not seen[value:lower()] then
            seen[value:lower()] = true
            entries[#entries + 1] = value
        end
    end
    for item in no_proxy:gmatch("[^,]+") do add(item) end
    add("localhost")
    add("127.0.0.1")
    add("::1")
    local bypass = table.concat(entries, ",")
    return {
        http_proxy = proxy_url,
        https_proxy = proxy_url,
        HTTP_PROXY = proxy_url,
        HTTPS_PROXY = proxy_url,
        no_proxy = bypass,
        NO_PROXY = bypass,
    }
end

M.install()
return M
