-- mcp_client_site.lua: Streamable Site MCP client (in-process site handler dispatch).
-- Lets MCP config target a same-account LUAN site endpoint without API tokens.

local json = require "fan.json"
local ctxpool = require "ctxpool"

local M = {}
local mt = {}
mt.__index = mt

local active_dispatches = {}

local function normalize_path(path)
    path = tostring(path or "mcp")
    path = path:gsub("^/+", ""):gsub("/+$", "")
    if path == "" then path = "mcp" end
    if path:find("..", 1, true) or path:find("//", 1, true) then
        return nil, "invalid site MCP path"
    end
    if not path:match("^[%w_%-/%.]+$") then
        return nil, "invalid site MCP path"
    end
    return path
end

local function load_user(user_id)
    local uid = tonumber(user_id)
    if not uid then return nil, "user_id required" end
    local user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", uid)
    end)
    if not user or (user.disabled and user.disabled ~= 0) then
        return nil, "user not found or disabled"
    end
    return {
        id = user.id,
        username = user.username,
        role = user.role,
    }
end

local function check_site(user_id, slug)
    if type(slug) ~= "string" or slug == "" then return nil, "site_slug required" end
    if not slug:match("^[a-zA-Z0-9][a-zA-Z0-9_%-]*$") then return nil, "invalid site_slug" end
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if not site then return nil, "site not found: " .. slug end
    local kind = type(site.kind) == "string" and site.kind or "local"
    if kind == "proxy" or kind == "remote_hands" then return nil, "site-streamable requires a local site" end
    return true
end

local function make_req(user, slug, path, body_str, headers, session_id)
    local req_headers = json.object()
    req_headers["Content-Type"] = "application/json; charset=utf-8"
    req_headers["Accept"] = "application/json, text/event-stream"
    if type(headers) == "table" then
        for k, v in pairs(headers) do req_headers[k] = v end
    end
    if session_id then req_headers["Mcp-Session-Id"] = session_id end
    return {
        method = "POST",
        path = "/" .. slug .. "/" .. path,
        params = json.object(),
        headers = req_headers,
        body = body_str,
        user = user,
        is_websocket_upgrade = function() return false end,
    }
end

local function header_value(headers, name)
    if type(headers) ~= "table" then return nil end
    local exact = headers[name]
    if exact ~= nil then return exact end
    local lname = name:lower()
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == lname then return v end
    end
    return nil
end

local function make_resp()
    local resp = {
        headers = json.object(),
        responseCode = nil,
        status = nil,
        body_parts = json.array(),
    }
    function resp:addheader(k, v)
        if type(k) == "string" then self.headers[k] = tostring(v or "") end
    end
    function resp:reply(code, status, body)
        self.responseCode = tonumber(code) or 200
        self.status = status or "OK"
        self.body_parts = json.array()
        if body ~= nil then table.insert(self.body_parts, tostring(body)) end
    end
    function resp:reply_start(code, status)
        self.responseCode = tonumber(code) or 200
        self.status = status or "OK"
        self.body_parts = json.array()
    end
    function resp:reply_chunk(chunk)
        if chunk ~= nil then table.insert(self.body_parts, tostring(chunk)) end
    end
    function resp:reply_end()
        if not self.responseCode then self.responseCode = 200 end
        if not self.status then self.status = "OK" end
    end
    return resp
end

function M.connect(opts)
    opts = opts or {}
    local user, uerr = load_user(opts.user_id)
    if not user then return nil, uerr end
    local slug = opts.site_slug or opts.slug
    local ok_site, serr = check_site(user.id, slug)
    if not ok_site then return nil, serr end
    local path, perr = normalize_path(opts.path or opts.endpoint_path)
    if not path then return nil, perr end

    local client = {
        _user = user,
        _site_slug = slug,
        _path = path,
        _headers = type(opts.headers) == "table" and opts.headers or nil,
        _next_id = 1,
        _tools = nil,
        _initialized = false,
        _session_id = nil,
        _server_info = json.object(),
    }
    setmetatable(client, mt)

    local client_info = opts.clientInfo or {name = "luan-mcp-site", version = "1.0"}
    local init_resp, init_err = client:call("initialize", json.object({
        protocolVersion = "2024-11-05",
        capabilities = json.object(),
        clientInfo = client_info,
    }), tonumber(opts.init_timeout) or 30)
    if not init_resp then return nil, "initialize failed: " .. tostring(init_err) end
    if init_resp.error then return nil, "initialize error: " .. json.encode(init_resp.error) end
    client._server_info = init_resp.result and init_resp.result.serverInfo or json.object()
    client._initialized = true
    client:notify("notifications/initialized")
    return client
end

function mt:_dispatch(body_obj, timeout_sec)
    local svc = require("service").get("site_routes")
    if not svc or type(svc.serve_site) ~= "function" then
        return nil, "site_routes service unavailable"
    end
    local dispatch_timeout = tonumber(timeout_sec) or 30
    local active_key = tostring(coroutine.running() or "main") .. "\0" .. tostring(self._user.id) .. "\0" .. self._site_slug .. "\0" .. self._path
    if active_dispatches[active_key] then
        return nil, "recursive site-streamable MCP dispatch blocked"
    end
    local body_str = json.encode(body_obj)
    local req = make_req(self._user, self._site_slug, self._path, body_str, self._headers, self._session_id)
    local resp = make_resp()
    active_dispatches[active_key] = true
    local ok, err = pcall(svc.serve_site, self._user.id, self._site_slug, self._path, req, resp, dispatch_timeout)
    active_dispatches[active_key] = nil
    if not ok then return nil, "site dispatch failed: " .. tostring(err) end
    local status = resp.responseCode or 204
    local body = table.concat(resp.body_parts or json.array(), "")
    local headers = resp.headers or json.object()
    local sid = header_value(headers, "mcp-session-id")
    if sid and sid ~= "" then self._session_id = sid end
    if status < 200 or status >= 300 then
        return nil, "HTTP " .. status .. ": " .. body:sub(1, 200)
    end
    if body == "" then return { result = json.object() } end
    local content_type = header_value(headers, "content-type") or ""
    if content_type:find("text/event%-stream") then
        return self:_parse_sse(body)
    end
    local ok_json, decoded = pcall(json.decode, body)
    if not ok_json then return nil, "invalid JSON response: " .. body:sub(1, 200) end
    return decoded
end

function mt:_parse_sse(body)
    local last_data = nil
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        if line:sub(1, 6) == "data: " then
            last_data = line:sub(7)
        elseif line:sub(1, 5) == "data:" then
            last_data = line:sub(6)
        end
    end
    if not last_data then return nil, "no data in SSE response" end
    local ok, resp = pcall(json.decode, last_data)
    if not ok then return nil, "invalid JSON in SSE data: " .. last_data:sub(1, 200) end
    return resp
end

function mt:call(method, params, timeout_sec)
    local id = self._next_id
    self._next_id = id + 1
    local req = json.object({ jsonrpc = "2.0", id = id, method = method, params = params or json.object() })
    return self:_dispatch(req, timeout_sec)
end

function mt:notify(method, params)
    local req = json.object({ jsonrpc = "2.0", method = method, params = params or json.object() })
    self:_dispatch(req, 5)
end

function mt:list_tools()
    local resp, err = self:call("tools/list", json.object())
    if not resp then return nil, tostring(err) end
    if resp.error then return nil, json.encode(resp.error) end
    local tools = resp.result and resp.result.tools or json.array()
    self._tools = tools
    return tools
end

function mt:call_tool(name, arguments)
    local resp, err = self:call("tools/call", json.object({ name = name, arguments = arguments or json.object() }))
    if not resp then return nil, tostring(err) end
    if resp.error then return nil, json.encode(resp.error) end
    return resp.result
end

function mt:diagnostic()
    if not self._initialized then return " [not initialized]" end
    return " [site:" .. tostring(self._site_slug) .. "/" .. tostring(self._path) .. "]"
end

function mt:_diagnostic_suffix()
    return self:diagnostic()
end

function mt:close()
    self._initialized = false
end

return M
