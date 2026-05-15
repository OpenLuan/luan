local json = require "fan.json"
local fan = require "fan"

local WsConn = {}
WsConn.__index = WsConn

function WsConn.new(req, auth_check)
    return setmetatable({
        req = req,
        auth_check = auth_check,
        _is_ws = true,
        apt = {disconnected = false},
    }, WsConn)
end

function WsConn:check_auth()
    if not self.auth_check then return end
    local ok, allowed = pcall(self.auth_check)
    if not ok or not allowed then
        self.apt.disconnected = true
        pcall(self.req.websocket_close, self.req, 1008, "")
        error("authentication revoked")
    end
end

function WsConn:reply_chunk(data)
    self:check_auth()
    if self.req:websocket_state() ~= "open" then
        self.apt.disconnected = true
        error("websocket closed")
    end
    self.req:websocket_send(data, 0x1)
end

function WsConn:keepalive()
    self:check_auth()
    if self.req:websocket_state() ~= "open" then
        self.apt.disconnected = true
        error("websocket closed")
    end
    self.req:websocket_ping("")
end

-- Authentication can yield while another coroutine removes a subscription.
-- Remove by identity, never by an index captured before that yield.
local function remove_conn(conns, conn)
    for i = #conns, 1, -1 do
        if conns[i] == conn then table.remove(conns, i); return end
    end
end

local Channel = {}
Channel.__index = Channel

function Channel.new(opts)
    opts = opts or {}
    local self = setmetatable({
        _conns = {},
        _keepalive_interval = opts.keepalive_interval or 15,
        _on_keepalive = opts.on_keepalive,
    }, Channel)
    self:_start_keepalive()
    return self
end

function Channel:_start_keepalive()
    local self_ref = self
    coroutine.wrap(function()
        while true do
            fan.sleep(self_ref._keepalive_interval)
            for key, conns in pairs(self_ref._conns) do
                if self_ref._on_keepalive then
                    self_ref._on_keepalive(key, self_ref)
                end
                local snapshot = {table.unpack(conns)}
                for i = #snapshot, 1, -1 do
                    local conn = snapshot[i]
                    local ok
                    if conn._is_ws then
                        ok = pcall(conn.keepalive, conn)
                    else
                        ok = pcall(conn.reply_chunk, conn, ": keepalive\n\n")
                    end
                    if not ok then
                        pcall(function() if conn.apt then conn.apt.disconnected = true end end)
                        remove_conn(conns, conn)
                    end
                end
                if #conns == 0 then
                    self_ref._conns[key] = nil
                end
            end
        end
    end)()
end

function Channel:subscribe(key, resp)
    if not self._conns[key] then
        self._conns[key] = {}
    end
    table.insert(self._conns[key], resp)

    pcall(function()
        while not (resp.apt and resp.apt.disconnected) do
            fan.sleep(1)
        end
    end)

    local conns = self._conns[key]
    if conns then
        for i = #conns, 1, -1 do
            if conns[i] == resp then
                table.remove(conns, i)
                break
            end
        end
        if #conns == 0 then
            self._conns[key] = nil
        end
    end
    pcall(resp.reply_end, resp)
end

--- Subscribe a WebSocket to the channel.
-- Optional on_message(data, opcode, req) for client→server frames (text/binary).
-- Close frames always end the loop; on_message errors are swallowed.
function Channel:subscribe_ws(key, req, on_message, auth_check)
    local conn = WsConn.new(req, auth_check)

    if not self._conns[key] then
        self._conns[key] = {}
    end
    table.insert(self._conns[key], conn)

    pcall(function()
        while req:websocket_state() == "open" do
            local data, opcode = req:websocket_receive()
            if not data then break end
            if opcode == 0x8 then break end
            conn:check_auth()
            if on_message and (opcode == 0x1 or opcode == 0x2 or opcode == nil
                or opcode == "text" or opcode == "binary") then
                pcall(on_message, data, opcode, req)
            end
        end
    end)

    conn.apt.disconnected = true
    local conns = self._conns[key]
    if conns then
        for i = #conns, 1, -1 do
            if conns[i] == conn then
                table.remove(conns, i)
                break
            end
        end
        if #conns == 0 then
            self._conns[key] = nil
        end
    end
    pcall(req.websocket_close, req, 1000, "")
end

function Channel:publish(key, event_data)
    local raw = "data: " .. json.encode(event_data) .. "\n\n"
    self:publish_raw(key, raw)
end

function Channel:publish_raw(key, raw_str)
    local conns = self._conns[key]
    if not conns then return end
    local snapshot = {table.unpack(conns)}
    for i = #snapshot, 1, -1 do
        local conn = snapshot[i]
        local ok = pcall(conn.reply_chunk, conn, raw_str)
        if not ok then
            pcall(function() if conn.apt then conn.apt.disconnected = true end end)
            remove_conn(conns, conn)
        end
    end
end

function Channel:has_subscribers(key)
    local conns = self._conns[key]
    return conns ~= nil and #conns > 0
end

function Channel:connections(key)
    return self._conns[key]
end

return Channel
