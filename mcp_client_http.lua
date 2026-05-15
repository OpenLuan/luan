-- mcp_client_http.lua: HTTP / Streamable-HTTP MCP client using fan.http
-- Communicates with MCP servers over HTTP POST (JSON-RPC 2.0).
-- Streamable-HTTP: accepts SSE responses (text/event-stream).

local fan = require "fan"
local http = require "fan.http"
local json = require "fan.json"
local local_http_guard = require "local_http_guard"

local M = {}
local mt = {}
mt.__index = mt

-- Connect to an HTTP MCP server and perform initialization handshake.
-- opts.url: server endpoint URL (required)
-- opts.headers: optional extra request headers (e.g. Authorization)
-- opts.transport: "http" | "streamable-http"
-- opts.clientInfo: optional {name=..., version=...}
-- opts.init_timeout: optional timeout for initialize (default 30s)
-- Returns client object or nil, error
function M.connect(opts)
    opts = opts or {}
    local url = opts.url
    if not url or url == "" then return nil, "url required" end

    local transport = opts.transport or "http"
    local base_headers = {
        ["Content-Type"] = "application/json",
    }
    if transport == "streamable-http" then
        base_headers["Accept"] = "application/json, text/event-stream"
    end
    if type(opts.headers) == "table" then
        for k, v in pairs(opts.headers) do
            base_headers[k] = v
        end
    end

    local client = {
        _url = url,
        _transport = transport,
        _headers = base_headers,
        _next_id = 1,
        _tools = nil,
        _initialized = false,
        _session_id = nil,
        _server_info = {},
    }
    setmetatable(client, mt)

    -- MCP initialize handshake
    local client_info = opts.clientInfo or {name = "luan-mcp-http", version = "1.0"}
    local init_timeout = tonumber(opts.init_timeout) or 30
    local init_resp, init_err = client:call("initialize", {
        protocolVersion = "2024-11-05",
        capabilities = json.object(),
        clientInfo = client_info,
    }, init_timeout)
    if not init_resp then
        return nil, "initialize failed: " .. tostring(init_err)
    end
    if init_resp.error then
        return nil, "initialize error: " .. json.encode(init_resp.error)
    end

    client._server_info = init_resp.result and init_resp.result.serverInfo or {}
    client._initialized = true

    -- Send notifications/initialized
    client:notify("notifications/initialized")

    return client
end

-- Internal: send a JSON-RPC request via HTTP POST and parse response
function mt:_post(body_obj, timeout_sec)
    local body_str = json.encode(body_obj)
    local req_headers = {}
    for k, v in pairs(self._headers) do req_headers[k] = v end
    if self._session_id then
        req_headers["Mcp-Session-Id"] = self._session_id
    end
    req_headers = local_http_guard.headers_for_url(self._url, req_headers)

    local r = http.post({
        url = self._url,
        headers = req_headers,
        body = body_str,
        timeout = timeout_sec or 30,
    })

    if not r or r.error then
        return nil, "HTTP request failed: " .. (r and r.error or "no response")
    end

    -- Capture session ID from response headers
    if r.headers then
        local sid = r.headers["mcp-session-id"] or r.headers["Mcp-Session-Id"]
        if sid and sid ~= "" then
            self._session_id = sid
        end
    end

    if r.responseCode < 200 or r.responseCode >= 300 then
        return nil, "HTTP " .. r.responseCode .. ": " .. (r.body or ""):sub(1, 200)
    end

    if not r.body or r.body == "" then
        -- No content (e.g. 202 Accepted for notifications)
        return {result = json.object()}
    end

    -- Check content-type for SSE
    local content_type = ""
    if r.headers then
        content_type = r.headers["content-type"] or r.headers["Content-Type"] or ""
    end

    if content_type:find("text/event%-stream") then
        -- Parse SSE: extract last JSON-RPC response from event stream
        return self:_parse_sse(r.body)
    end

    -- Plain JSON response
    local ok, resp = pcall(json.decode, r.body)
    if not ok then return nil, "invalid JSON response: " .. r.body:sub(1, 200) end
    return resp
end

-- Parse SSE stream and return the last JSON-RPC response message
function mt:_parse_sse(body)
    local last_data = nil
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        if line:sub(1, 6) == "data: " then
            last_data = line:sub(7)
        elseif line:sub(1, 5) == "data:" then
            last_data = line:sub(6)
        end
    end
    if not last_data then
        return nil, "no data in SSE response"
    end
    local ok, resp = pcall(json.decode, last_data)
    if not ok then return nil, "invalid JSON in SSE data: " .. last_data:sub(1, 200) end
    return resp
end

-- Send a JSON-RPC request and wait for response
-- Returns response table {id=..., result=...} or {id=..., error=...}
-- Returns nil, errstring on failure
function mt:call(method, params, timeout_sec)
    local id = self._next_id
    self._next_id = id + 1
    local req = {jsonrpc = "2.0", id = id, method = method, params = params or json.object()}
    return self:_post(req, timeout_sec)
end

-- Send a JSON-RPC notification (no id, no response expected)
function mt:notify(method, params)
    local req = {jsonrpc = "2.0", method = method, params = params or json.object()}
    self:_post(req, 5)  -- fire and forget, short timeout
end

-- List available tools
function mt:list_tools()
    local resp, err = self:call("tools/list", json.object())
    if not resp then return nil, tostring(err) end
    if resp.error then return nil, json.encode(resp.error) end
    local tools = resp.result and resp.result.tools or {}
    self._tools = tools
    return tools
end

-- Call a specific tool by name with arguments
function mt:call_tool(name, arguments, timeout_sec)
    local resp, err = self:call("tools/call", {name = name, arguments = arguments or json.object()}, timeout_sec)
    if not resp then return nil, tostring(err) end
    if resp.error then return nil, json.encode(resp.error) end
    return resp.result
end

-- Diagnostic info (for consistency with stdio client)
function mt:diagnostic()
    if not self._initialized then return " [not initialized]" end
    return ""
end

function mt:_diagnostic_suffix()
    return self:diagnostic()
end

-- Close (no-op for HTTP, no persistent connection to tear down)
function mt:close()
    self._initialized = false
end

return M
