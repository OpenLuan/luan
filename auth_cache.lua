local json = require "fan.json"

local JWT_SECRET_HINT = "set_min_16_chars_or_random_on_restart"
local jwt_secret = os.getenv("JWT_SECRET")
if not jwt_secret or #jwt_secret < 16 or jwt_secret == JWT_SECRET_HINT then
    local parts = {}
    for i = 1, 32 do parts[i] = string.format("%02x", math.random(0, 255)) end
    jwt_secret = table.concat(parts)
    print("[auth] JWT_SECRET not configured, using random value (sessions lost on restart)")
end

local M = {}
M.jwt_secret = jwt_secret

local REDIS_HOST = os.getenv("REDIS_HOST")
local REDIS_PORT = tonumber(os.getenv("REDIS_PORT")) or 6379
local store = {}

local function mem_get(key) return store[key] end
local function mem_set(key, value) store[key] = value end
local function mem_del(key) store[key] = nil end

local function mem_del_prefix(prefix)
    local to_del = {}
    for key in pairs(store) do
        if key:sub(1, #prefix) == prefix then
            to_del[#to_del + 1] = key
        end
    end
    for _, key in ipairs(to_del) do store[key] = nil end
end

local function user_enabled(user)
    local disabled = user.disabled
    return disabled == nil or disabled == false or disabled == 0 or disabled == "0"
end

local function user_key(user)
    return "auth:" .. tostring(user.id) .. ":" .. user.identity_uuid
end

local function user_value(user)
    return {id = user.id, username = user.username, role = user.role}
end

local function mem_preload(users)
    for _, user in ipairs(users) do
        if user_enabled(user) and user.identity_uuid and user.identity_uuid ~= "" then
            mem_set(user_key(user), user_value(user))
        elseif not user_enabled(user) and user.id ~= nil then
            mem_del_prefix("auth:" .. tostring(user.id) .. ":")
        end
    end
end

if REDIS_HOST and REDIS_HOST ~= "" then
    local redis_client = require "redis_client"
    local rc = redis_client.new({host = REDIS_HOST, port = REDIS_PORT, password = os.getenv("REDIS_PASSWORD")})
    local degraded = false

    local function mark_degraded(operation)
        if not degraded then
            degraded = true
            print("[auth] Redis " .. operation .. " failed; using memory-only mode until restart")
        end
    end

    local function redis_call(operation, fn)
        if degraded then return nil, "degraded" end
        local ok, result, err = pcall(fn)
        if not ok then
            mark_degraded(operation)
            return nil, "exception"
        end
        if err ~= nil then
            mark_degraded(operation)
            return nil, "redis-error"
        end
        return result
    end

    function M.get(key)
        if degraded then return mem_get(key) end
        local raw, err = redis_call("GET", function() return rc:get(key) end)
        if err then return mem_get(key) end
        if raw == nil then
            mem_del(key)
            return nil
        end
        if type(raw) ~= "string" then
            mark_degraded("GET response")
            return mem_get(key)
        end
        local ok, value = pcall(json.decode, raw)
        if not ok or type(value) ~= "table" then
            mark_degraded("GET decode")
            return mem_get(key)
        end
        mem_set(key, value)
        return value
    end

    function M.set(key, value)
        mem_set(key, value)
        if degraded then return end
        local ok, err = redis_call("SET", function() return rc:set(key, json.encode(value)) end)
        if err or (ok ~= true and ok ~= "OK") then mark_degraded("SET") end
    end

    function M.del(key)
        mem_del(key)
        if degraded then return end
        local _, err = redis_call("DEL", function() return rc:del(key) end)
        if err then mark_degraded("DEL") end
    end

    function M.del_prefix(prefix)
        mem_del_prefix(prefix)
        if degraded then return end
        local result, err = redis_call("prefix delete", function() return rc:scan_del(prefix) end)
        if err or (result ~= true and result ~= 1 and result ~= "OK") then
            mark_degraded("prefix delete")
        end
    end

    function M.preload(users)
        mem_preload(users)
        if degraded then return end

        local cmds = {}
        local disabled_prefixes = {}
        for _, user in ipairs(users) do
            if not user_enabled(user) then
                if user.id ~= nil then
                    disabled_prefixes["auth:" .. tostring(user.id) .. ":"] = true
                end
            elseif user.identity_uuid and user.identity_uuid ~= "" then
                cmds[#cmds + 1] = {"SET", user_key(user), json.encode(user_value(user))}
            end
        end

        for prefix in pairs(disabled_prefixes) do
            local result, err = redis_call("preload delete", function() return rc:scan_del(prefix) end)
            if err or (result ~= true and result ~= 1 and result ~= "OK") then
                mark_degraded("preload delete")
                return
            end
        end

        if #cmds > 0 then
            local results, err = redis_call("preload", function() return rc:pipeline(cmds) end)
            if err or type(results) ~= "table" then
                mark_degraded("preload")
                return
            end
            for i = 1, #cmds do
                local result = results[i]
                if result ~= true and result ~= "OK" then
                    mark_degraded("preload")
                    return
                end
            end
            if #results ~= #cmds then mark_degraded("preload") end
        end
    end

    print("[auth] using Redis backend (" .. REDIS_HOST .. ":" .. REDIS_PORT .. ")")
else
    M.get = mem_get
    M.set = mem_set
    M.del = mem_del
    M.del_prefix = mem_del_prefix
    M.preload = mem_preload
end

return M
