-- Channel authentication checks without real sockets or background loops.
local json = require "fan.json"
return function()
    local root = WORKDIR or ""
    local timers = json.array()
    local env = setmetatable({require = function(name)
        if name == "fan.json" then return json end
        if name == "fan" then return {sleep = function() coroutine.yield() end} end
        error(name)
    end}, {__index = _G})
    env.coroutine = {wrap = function(fn)
        local co = coroutine.create(fn); timers[#timers + 1] = co
        return function() assert(coroutine.resume(co)) end
    end}
    local Channel = assert(loadfile(root .. "channel.lua", "t", env))()
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local function fixture()
        local req = {state = "open", sent = 0, pings = 0}
        function req:websocket_state() return self.state end
        function req:websocket_close(code) self.state, self.code = "closed", code end
        function req:websocket_send() self.sent = self.sent + 1 end
        function req:websocket_ping() self.pings = self.pings + 1 end
        function req:websocket_receive() coroutine.yield(); return "fixture", 1 end
        return req
    end
    local function subscribe(channel, req, on_message, auth)
        local co = coroutine.create(function() channel:subscribe_ws("fixture", req, on_message, auth) end)
        assert(coroutine.resume(co)); return co
    end
    local allowed, messages = true, 0
    local channel = Channel.new(); local req = fixture()
    local co = subscribe(channel, req, function() messages = messages + 1 end, function() return allowed end)
    channel:publish_raw("fixture", "before"); check("authorized push works", req.sent == 1)
    allowed = false; assert(coroutine.resume(co))
    check("revoked inbound message not dispatched", messages == 0 and req.state == "closed")
    check("revoked subscription removed", not channel:has_subscribers("fixture"))
    channel = Channel.new(); req = fixture(); allowed = true
    co = subscribe(channel, req, nil, function() return allowed end)
    allowed = false; channel:publish_raw("fixture", "after")
    check("revoked outgoing event blocked", req.sent == 0 and req.code == 1008)
    channel = Channel.new(); req = fixture(); allowed = true
    co = subscribe(channel, req, nil, function() return allowed end)
    allowed = false; assert(coroutine.resume(timers[#timers]))
    check("idle keepalive closes revoked connection", req.pings == 0 and req.code == 1008)
    channel = Channel.new(); req = fixture()
    co = subscribe(channel, req, nil, function() error("database unavailable") end)
    channel:publish_raw("fixture", "after")
    check("auth check failure blocks data", req.sent == 0 and req.code == 1008)
    channel = Channel.new(); req = fixture(); co = subscribe(channel, req)
    channel:publish_raw("fixture", "legacy")
    check("unguarded channel preserves compatibility", req.sent == 1)
    channel = Channel.new()
    local survivor = {apt = {disconnected = false}, reply_chunk = function() end}
    local leaving = {apt = {disconnected = false}}
    function leaving:reply_chunk()
        table.remove(channel._conns.fixture, 2)
        coroutine.yield()
        error("fixture revoked")
    end
    channel._conns.fixture = {survivor, leaving}
    local push = coroutine.create(function() channel:publish_raw("fixture", "race") end)
    assert(coroutine.resume(push)); assert(coroutine.resume(push))
    check("yielding revoked connection cannot remove another subscriber", channel._conns.fixture[1] == survivor)
    print("channel auth checks=" .. count)
    return true
end
