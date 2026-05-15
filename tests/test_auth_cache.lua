-- Isolated auth-cache backend tests. No real Redis/network or shared module state.
return function()
    local root = WORKDIR or ""
    local checks = 0

    local function check(name, value)
        assert(value, name)
        checks = checks + 1
        print("PASS " .. name)
    end

    local function make_cache(options)
        options = options or {}
        local redis_data = {}
        local values = {}
        local next_id = 0
        local calls = {get = 0, set = 0, del = 0, scan_del = 0, pipeline = 0}
        local logs = {}
        local json = {}

        function json.encode(value)
            next_id = next_id + 1
            local token = "json:" .. next_id
            values[token] = value
            return token
        end

        function json.decode(raw)
            if raw == "malformed" then error("invalid JSON fixture") end
            if raw == "scalar" then return "not-a-table" end
            if raw == "json:null" then return nil end
            local value = values[raw]
            if value == nil then error("unknown JSON fixture") end
            return value
        end

        local client = {}
        function client:get(key)
            calls.get = calls.get + 1
            if options.get_error then error("mock GET failure") end
            if options.get_error_tuple then return nil, "mock GET error" end
            return redis_data[key]
        end
        function client:set(key, raw)
            calls.set = calls.set + 1
            if options.set_error then error("mock SET failure") end
            if options.set_false then return false end
            redis_data[key] = raw
            return true
        end
        function client:del(key)
            calls.del = calls.del + 1
            if options.del_error then error("mock DEL failure") end
            local existed = redis_data[key] ~= nil
            redis_data[key] = nil
            return existed
        end
        function client:scan_del(prefix)
            calls.scan_del = calls.scan_del + 1
            if options.scan_del_error then error("mock SCAN_DEL failure") end
            for key in pairs(redis_data) do
                if key:sub(1, #prefix) == prefix then redis_data[key] = nil end
            end
            return true
        end
        function client:pipeline(commands)
            calls.pipeline = calls.pipeline + 1
            if options.pipeline_error then error("mock PIPELINE failure") end
            local results = {}
            for i, command in ipairs(commands) do
                if command[1] == "SET" then
                    redis_data[command[2]] = command[3]
                    results[i] = "OK"
                else
                    results[i] = false
                end
            end
            return results
        end

        local env_vars = {REDIS_HOST = options.redis and "mock-redis" or nil, JWT_SECRET = "stable-secret-for-test"}
        local fake_os = {getenv = function(name) return env_vars[name] end}
        local env = setmetatable({
            require = function(name)
                if name == "fan.json" then return json end
                if name == "redis_client" then
                    return {new = function() return client end}
                end
                error("unexpected require: " .. tostring(name))
            end,
            os = fake_os,
            print = function(message) logs[#logs + 1] = tostring(message) end,
            math = math,
            string = string,
            table = table,
            pairs = pairs,
            ipairs = ipairs,
            type = type,
            tostring = tostring,
            tonumber = tonumber,
            pcall = pcall,
            error = error,
        }, {__index = _G})
        local cache = assert(loadfile(root .. "auth_cache.lua", "t", env))()
        return cache, redis_data, values, json, calls, logs
    end

    local cache, redis_data, values, json, calls = make_cache({})
    cache.set("auth:5:stale", {id = 5, username = "stale"})
    cache.preload({
        {id = 1, identity_uuid = "n", username = "nil", disabled = nil},
        {id = 2, identity_uuid = "f", username = "false", disabled = false},
        {id = 3, identity_uuid = "z", username = "zero", disabled = 0},
        {id = 4, identity_uuid = "s", username = "string-zero", disabled = "0"},
        {id = 5, identity_uuid = "one", username = "disabled", disabled = 1},
        {id = 6, identity_uuid = "true", username = "disabled", disabled = true},
        {id = 7, identity_uuid = "other", username = "disabled", disabled = "false"},
    })
    check("memory preload permits only nil/false/0/'0' disabled values",
        cache.get("auth:1:n") ~= nil and cache.get("auth:2:f") ~= nil
        and cache.get("auth:3:z") ~= nil and cache.get("auth:4:s") ~= nil
        and cache.get("auth:5:one") == nil and cache.get("auth:5:stale") == nil
        and cache.get("auth:6:true") == nil and cache.get("auth:7:other") == nil)
    check("memory backend keeps JWT secret unchanged", cache.jwt_secret == "stable-secret-for-test")

    cache, redis_data, values, json, calls = make_cache({redis = true})
    cache.set("auth:20:stale", {id = 20, username = "cached"})
    redis_data["auth:20:stale"] = nil
    check("healthy Redis miss clears local copy and returns nil", cache.get("auth:20:stale") == nil)
    local mirror_options = {redis = true}
    cache, redis_data, values, json, calls = make_cache(mirror_options)
    local mirrored = {id = 21, username = "from-redis"}
    redis_data["auth:21:uuid"] = json.encode(mirrored)
    check("Redis GET hit returns decoded table", cache.get("auth:21:uuid").username == "from-redis")
    mirror_options.get_error = true
    check("successful Redis GET mirrors value into memory", cache.get("auth:21:uuid").username == "from-redis")

    cache, redis_data, values, json, calls = make_cache({redis = true, set_false = true})
    local key = "auth:30:uuid"
    redis_data[key] = json.encode({id = 30, username = "old"})
    cache.set(key, {id = 30, username = "new"})
    local get_calls = calls.get
    check("failed SET enters sticky memory-only mode", cache.get(key).username == "new" and calls.get == get_calls)

    cache, redis_data, values, json, calls = make_cache({redis = true, del_error = true})
    key = "auth:31:uuid"
    redis_data[key] = json.encode({id = 31, username = "stale"})
    cache.preload({{id = 31, identity_uuid = "uuid", username = "cached", disabled = 0}})
    cache.del(key)
    get_calls = calls.get
    check("failed DEL cannot resurrect old Redis value", cache.get(key) == nil and calls.get == get_calls)

    cache, redis_data, values, json, calls = make_cache({redis = true, get_error = true})
    key = "auth:32:uuid"
    cache.set(key, {id = 32, username = "local"})
    check("GET exception uses local memory and degrades", cache.get(key).username == "local")
    local prior_gets = calls.get
    cache.get(key)
    check("GET exception degradation is sticky", calls.get == prior_gets)

    cache, redis_data, values, json, calls = make_cache({redis = true, get_error_tuple = true})
    cache.set("auth:33:uuid", {id = 33, username = "local"})
    check("explicit Redis error tuple uses memory", cache.get("auth:33:uuid").username == "local")

    cache, redis_data, values, json, calls = make_cache({redis = true})
    key = "auth:40:uuid"
    cache.set(key, {id = 40, username = "local"})
    redis_data[key] = "malformed"
    check("malformed Redis JSON uses memory without exposing invalid value", cache.get(key).username == "local")

    cache, redis_data, values, json, calls = make_cache({redis = true})
    redis_data["auth:41:uuid"] = "scalar"
    check("well-formed non-table Redis JSON is rejected", cache.get("auth:41:uuid") == nil)

    cache, redis_data, values, json, calls = make_cache({redis = true})
    redis_data["auth:50:old"] = json.encode({id = 50, username = "old"})
    redis_data["auth:50:also-old"] = json.encode({id = 50, username = "old"})
    redis_data["auth:500:keep"] = json.encode({id = 500, username = "neighbor"})
    cache.preload({
        {id = 50, identity_uuid = "new", username = "disabled", disabled = "1"},
        {id = 51, identity_uuid = "allowed", username = "enabled", disabled = "0"},
    })
    check("disabled preload deletes only matching auth:id: prefix",
        redis_data["auth:50:old"] == nil and redis_data["auth:50:also-old"] == nil
        and redis_data["auth:500:keep"] ~= nil and redis_data["auth:51:allowed"] ~= nil)

    cache, redis_data, values, json, calls = make_cache({redis = true, pipeline_error = true})
    cache.preload({{id = 55, identity_uuid = "uuid", username = "preloaded", disabled = 0}})
    local preload_gets = calls.get
    check("pipeline failure degrades while keeping preload in memory",
        cache.get("auth:55:uuid").username == "preloaded" and calls.get == preload_gets)

    cache, redis_data, values, json, calls = make_cache({redis = true, scan_del_error = true})
    cache.set("auth:56:uuid", {id = 56, username = "stale"})
    cache.preload({{id = 56, identity_uuid = "uuid", username = "disabled", disabled = 1}})
    local prefix_gets = calls.get
    check("disabled-prefix Redis failure degrades without restoring local entry",
        cache.get("auth:56:uuid") == nil and calls.get == prefix_gets)

    cache, redis_data, values, json, calls = make_cache({redis = true})
    key = "auth:60:absent"
    cache.del(key)
    check("Redis DEL false for an absent key is not treated as failure", calls.del == 1
        and cache.get(key) == nil and calls.get == 1)

    cache, redis_data, values, json, calls, logs = make_cache({redis = true, set_false = true})
    cache.set("secret-key-must-not-be-logged", {token = "secret-token-must-not-be-logged"})
    local combined_logs = table.concat(logs, "\n")
    check("degradation logs disclose neither keys nor tokens",
        not combined_logs:find("secret%-key%-must%-not%-be%-logged")
        and not combined_logs:find("secret%-token%-must%-not%-be%-logged"))

    print("auth_cache checks=" .. checks)
    return true
end
