local fan = require "fan"
local pool = require "fan.pool"

local function encode_cmd(args)
    local parts = {"*" .. #args .. "\r\n"}
    for _, arg in ipairs(args) do
        local s = tostring(arg)
        parts[#parts + 1] = "$" .. #s .. "\r\n" .. s .. "\r\n"
    end
    return table.concat(parts)
end

local function read_line(conn)
    local line = ""
    while true do
        local chunk = conn:receive(1)
        if not chunk then return nil end
        line = line .. chunk
        if line:sub(-2) == "\r\n" then
            return line:sub(1, -3)
        end
    end
end

local function read_reply(conn)
    local line = read_line(conn)
    if not line then error("redis: disconnected") end
    local prefix = line:sub(1, 1)
    local body = line:sub(2)

    if prefix == "+" then
        return body
    elseif prefix == "-" then
        error("redis command rejected: " .. body)
    elseif prefix == ":" then
        return tonumber(body)
    elseif prefix == "$" then
        local len = tonumber(body)
        if len == -1 then return nil end
        local data = conn:receive(len)
        if not data then error("redis: disconnected") end
        local terminator = conn:receive(2)
        if terminator ~= "\r\n" then error("redis: invalid bulk string") end
        return data
    elseif prefix == "*" then
        local count = tonumber(body)
        if count == -1 then return nil end
        local arr = {}
        for i = 1, count do
            local val, err = read_reply(conn)
            if err then return nil, err end
            arr[i] = val
        end
        return arr
    end
    error("redis: unknown reply type: " .. prefix)
end

local M = {}

function M.new(opts)
    local host = opts.host or "127.0.0.1"
    local port = opts.port or 6379
    local password = opts.password

    local timeout = opts.timeout or 3

    local redis_pool = pool.new({
        max = opts.pool_size or 4,
        new = function()
            local conn = fan.tcp.connect(host, port, {
                connect_timeout = timeout,
                write_timeout = timeout,
                read_timeout = timeout,
            })
            if not conn or conn.disconnected then
                return nil
            end
            local initialized = pcall(function()
                if password and password ~= "" then
                    conn:send(encode_cmd({"AUTH", password}))
                    if read_reply(conn) ~= "OK" then error("redis: authentication failed") end
                end
                conn:send(encode_cmd({"PING"}))
                if read_reply(conn) ~= "PONG" then error("redis: invalid PING response") end
            end)
            if not initialized then
                pcall(function() conn:close() end)
                return nil
            end
            return conn
        end,
        close = function(conn)
            if conn then conn:close() end
        end,
        health = function(conn)
            return conn ~= nil and not conn.disconnected
        end,
    })

    local client = {}

    local function exec(fn)
        local conn = redis_pool:get()
        if not conn then error("redis: no connection available") end
        local ok, result = pcall(fn, conn)
        if ok then
            redis_pool:put(conn)
            return result
        end
        -- A failed read may follow a successful write. Never replay an operation
        -- (especially a partially executed pipeline) with unknown side effects.
        pcall(function() conn:close() end)
        redis_pool:put(nil)
        error(result)
    end

    function client:get(key)
        return exec(function(conn)
            conn:send(encode_cmd({"GET", key}))
            return read_reply(conn)
        end)
    end

    function client:set(key, value)
        return exec(function(conn)
            conn:send(encode_cmd({"SET", key, value}))
            local reply = read_reply(conn)
            return reply == "OK"
        end)
    end

    function client:del(key)
        return exec(function(conn)
            conn:send(encode_cmd({"DEL", key}))
            local reply = read_reply(conn)
            return reply and reply >= 1
        end)
    end

    function client:scan(pattern, cursor)
        return exec(function(conn)
            conn:send(encode_cmd({"SCAN", cursor or "0", "MATCH", pattern, "COUNT", "100"}))
            return read_reply(conn)
        end)
    end

    function client:scan_del(prefix)
        return exec(function(conn)
            local cursor = "0"
            local pattern = prefix .. "*"
            repeat
                conn:send(encode_cmd({"SCAN", cursor, "MATCH", pattern, "COUNT", "100"}))
                local reply = read_reply(conn)
                if type(reply) ~= "table" or type(reply[1]) ~= "string" or type(reply[2]) ~= "table" then
                    error("redis: invalid SCAN response")
                end
                cursor = reply[1]
                local keys = reply[2]
                if #keys > 0 then
                    local del_args = {"DEL"}
                    for _, k in ipairs(keys) do del_args[#del_args + 1] = k end
                    conn:send(encode_cmd(del_args))
                    if type(read_reply(conn)) ~= "number" then error("redis: invalid DEL response") end
                end
            until cursor == "0"
            return true
        end)
    end

    function client:pipeline(cmds)
        return exec(function(conn)
            local buf = {}
            for _, cmd in ipairs(cmds) do
                buf[#buf + 1] = encode_cmd(cmd)
            end
            conn:send(table.concat(buf))
            local results = {}
            for i = 1, #cmds do
                results[i] = read_reply(conn)
            end
            return results
        end)
    end

    return client
end

return M
