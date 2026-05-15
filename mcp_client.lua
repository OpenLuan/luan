-- mcp_client.lua: stdio MCP client using fan.popen.spawn
-- Spawns a subprocess (e.g. xcrun mcpbridge), communicates via newline-delimited JSON-RPC 2.0.

local fan = require "fan"
local popen = require "fan.popen"
local json = require "fan.json"

local M = {}
local mt = {}
mt.__index = mt

-- Spawn a subprocess and initialize MCP connection
-- opts.command: string or array (the command to run)
-- opts.env: optional environment variables table
-- opts.clientInfo: optional {name=..., version=...}
-- Returns client object or nil, error
function M.connect(opts)
    opts = opts or {}
    local command = opts.command
    if not command then return nil, "command required" end

    -- Ensure subprocess PATH contains common Homebrew / system bins so shebangs
    -- like `#!/usr/bin/env node` work even when the parent (GUI app) launched
    -- with a stripped PATH.
    local child_env = {}
    if type(opts.env) == "table" then
        for k, v in pairs(opts.env) do child_env[k] = v end
    end
    if not child_env.PATH then
        local parts = {}
        local seen = {}
        local function add(p)
            if p and p ~= "" and not seen[p] then seen[p] = true; table.insert(parts, p) end
        end
        for p in (os.getenv("PATH") or ""):gmatch("[^:]+") do add(p) end
        for _, p in ipairs({"/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"}) do
            add(p)
        end
        child_env.PATH = table.concat(parts, ":")
    end

    local client = {
        _proc = nil,
        _buf = "",
        _responses = {},
        _stderr = {},
        _stderr_size = 0,
        _next_id = 1,
        _tools = nil,
        _initialized = false,
    }
    setmetatable(client, mt)

    local proc, err = popen.spawn {
        command = command,
        env = child_env,
        onread = function(data)
            client._buf = client._buf .. data
            while true do
                local nl = client._buf:find("\n")
                if not nl then break end
                local line = client._buf:sub(1, nl - 1)
                client._buf = client._buf:sub(nl + 1)
                table.insert(client._responses, line)
            end
        end,
        onstderr = function(data)
            io.stderr:write("[mcp-stderr] " .. data)
            -- Keep last ~4KB of stderr for error reporting
            table.insert(client._stderr, data)
            client._stderr_size = client._stderr_size + #data
            while client._stderr_size > 4096 and #client._stderr > 1 do
                client._stderr_size = client._stderr_size - #client._stderr[1]
                table.remove(client._stderr, 1)
            end
        end,
        ondisconnected = function(msg, exit_code)
            client._disconnected = true
            client._exit_code = exit_code
            client._disconnect_msg = msg
        end,
    }

    if not proc then
        local cmd0 = type(command) == "table" and command[1] or tostring(command)
        return nil, "spawn failed (" .. tostring(cmd0) .. "): " .. tostring(err)
    end
    client._proc = proc

    -- MCP initialize handshake. Cold start can take a long time when the command
    -- is something like `npx -y git+https://...` (git clone + npm install).
    local client_info = opts.clientInfo or {name = "luan-mcp-client", version = "1.0"}
    local init_timeout = tonumber(opts.init_timeout) or 120
    local init_resp, init_err = client:call("initialize", {
        protocolVersion = "2024-11-05",
        capabilities = json.object(),
        clientInfo = client_info,
    }, init_timeout)
    if not init_resp then
        local detail = client:_diagnostic_suffix()
        client:close()
        return nil, "initialize failed: " .. tostring(init_err) .. detail
    end
    if init_resp.error then
        client:close()
        return nil, "initialize error: " .. json.encode(init_resp.error)
    end

    client._server_info = init_resp.result and init_resp.result.serverInfo or {}
    client._initialized = true

    -- Send notifications/initialized (no response expected)
    client:notify("notifications/initialized")
    fan.sleep(0.2)

    return client
end

-- Internal: build diagnostic suffix from stderr + exit state
function mt:_diagnostic_suffix()
    local parts = {}
    if self._disconnected then
        table.insert(parts, "process exited" ..
            (self._exit_code and (" (code " .. tostring(self._exit_code) .. ")") or ""))
    end
    local stderr_text = table.concat(self._stderr or {})
    stderr_text = stderr_text:gsub("^%s+", ""):gsub("%s+$", "")
    if #stderr_text > 0 then
        if #stderr_text > 500 then
            stderr_text = "..." .. stderr_text:sub(-500)
        end
        table.insert(parts, "stderr: " .. stderr_text)
    end
    if #parts == 0 then return "" end
    return " [" .. table.concat(parts, "; ") .. "]"
end

function mt:diagnostic()
    return self:_diagnostic_suffix()
end

-- Internal: read one response line, with optional timeout
-- If timeout_sec is nil or <= 0, waits indefinitely (only returns on response or disconnect).
function mt:_read_response(timeout_sec)
    local deadline = (timeout_sec and timeout_sec > 0) and (fan.gettime() + timeout_sec) or nil
    local interval = 0.05
    while true do
        if #self._responses > 0 then
            local line = table.remove(self._responses, 1)
            return line
        end
        if self._disconnected and #self._responses == 0 then
            return nil, "process exited before response"
        end
        if deadline and fan.gettime() >= deadline then
            return nil, "timeout (" .. timeout_sec .. "s)"
        end
        fan.sleep(interval)
        if interval < 0.2 then interval = interval * 2 end
    end
end

-- Internal: send a JSON-RPC message (raw object)
function mt:_send(obj)
    if self._disconnected then return nil, "disconnected" end
    local line = json.encode(obj)
    self._proc:send(line .. "\n")
end

-- Send a JSON-RPC request and wait for response
-- Returns response table {id=..., result=...} or {id=..., error=...}
-- Returns nil, errstring on timeout/disconnect
-- timeout_sec = nil or 0 → wait indefinitely (until response or disconnect)
function mt:call(method, params, timeout_sec)
    local id = self._next_id
    self._next_id = id + 1
    self:_send({jsonrpc = "2.0", id = id, method = method, params = params or json.object()})
    local line, err = self:_read_response(timeout_sec)
    if not line then return nil, err end
    local ok, resp = pcall(json.decode, line)
    if not ok then return nil, "invalid JSON: " .. line:sub(1, 100) end
    return resp
end

-- Send a JSON-RPC notification (no id, no response expected)
function mt:notify(method, params)
    self:_send({jsonrpc = "2.0", method = method, params = params or json.object()})
end

-- List available tools
-- Returns array of tool descriptors or nil, err
function mt:list_tools()
    local resp, err = self:call("tools/list", json.object())
    if not resp then return nil, tostring(err) .. self:_diagnostic_suffix() end
    if resp.error then return nil, json.encode(resp.error) end
    local tools = resp.result and resp.result.tools or {}
    self._tools = tools
    return tools
end

-- Call a specific tool by name with arguments
-- Returns {content=...} result or nil, err
function mt:call_tool(name, arguments)
    local resp, err = self:call("tools/call", {name = name, arguments = arguments or json.object()})
    if not resp then return nil, tostring(err) .. self:_diagnostic_suffix() end
    if resp.error then return nil, json.encode(resp.error) end
    return resp.result
end

-- Close the subprocess
function mt:close()
    if self._proc then
        self._proc:close()
        self._proc = nil
    end
    self._initialized = false
end

return M
