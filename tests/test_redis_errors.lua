-- RESP errors, initialization and uncertain writes; no real Redis connection.
return function()
    local count, closed, operations = 0, 0, 0
    local mode, reject_ping, reject_auth, require_auth = "reject", false, false, false
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local function connection()
        local conn = {buffer = "", authenticated = false}
        function conn:send(command)
            if command:find("AUTH", 1, true) then
                self.authenticated = not reject_auth
                self.buffer = reject_auth and "-ERR fixture rejection\r\n" or "+OK\r\n"
            elseif command:find("PING", 1, true) then
                self.buffer = (reject_ping or require_auth and not self.authenticated)
                    and "-NOAUTH fixture rejection\r\n" or "+PONG\r\n"
            else
                operations = operations + 1
                if mode == "reject" then self.buffer = "-ERR fixture rejection\r\n"
                elseif mode == "unknown" then self.buffer = "?fixture\r\n"
                elseif mode == "partial" then self.buffer = "+OK\r\n-ERR fixture rejection\r\n"
                else self.buffer = "$-1\r\n" end
            end
        end
        function conn:receive(n)
            local result = self.buffer:sub(1, n); self.buffer = self.buffer:sub(n + 1)
            return result ~= "" and result or nil
        end
        function conn:close() closed = closed + 1 end
        return conn
    end
    local env = setmetatable({require = function(name)
        if name == "fan" then return {tcp = {connect = function() return connection() end}} end
        if name == "fan.pool" then return {new = function(opts)
            return {get = function() return opts.new() end, put = function() end}
        end} end
        error(name)
    end}, {__index = _G})
    local module = assert(loadfile((WORKDIR or "") .. "redis_client.lua", "t", env))()
    local client = module.new({host = "fixture.invalid"})
    for _, op in ipairs({"get", "set", "del", "scan_del", "pipeline"}) do
        local before = operations
        local ok, err = pcall(function()
            if op == "pipeline" then return client:pipeline({{"SET", "fixture", "x"}}) end
            return client[op](client, "fixture", "x")
        end)
        check(op .. " server rejection propagates", not ok and tostring(err):find("fixture rejection", 1, true) ~= nil)
        check(op .. " is not replayed", operations == before + 1)
    end
    mode = "miss"
    check("legitimate nil GET remains a miss", client:get("fixture") == nil)
    reject_ping = true
    local before = closed
    local ok = pcall(client.get, client, "fixture")
    check("rejected PING closes initialization connection", not ok and closed == before + 1)
    reject_ping, reject_auth = false, true
    before = closed
    local password_client = module.new({host = "fixture.invalid", password = "fixture-password"})
    ok = pcall(password_client.get, password_client, "fixture")
    check("rejected AUTH closes initialization connection", not ok and closed == before + 1)
    reject_auth, require_auth = false, true
    ok = pcall(password_client.get, password_client, "fixture")
    check("password authentication happens before PING", ok)
    require_auth, mode = false, "unknown"
    ok = pcall(client.get, client, "fixture")
    check("unknown RESP type is an error, not a miss", not ok)
    mode = "miss"
    ok = pcall(client.scan_del, client, "fixture")
    check("invalid SCAN cannot report deletion success", not ok)
    mode = "partial"; before = operations
    ok = pcall(client.pipeline, client, {{"SET", "fixture", "x"}, {"INVALID"}})
    check("partially executed pipeline errors without replay", not ok and operations == before + 1)
    print("redis errors checks=" .. count)
    return true
end
