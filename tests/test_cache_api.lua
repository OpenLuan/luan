-- Controller tests use an isolated registry/configuration and never mutate the service.
local json = require "fan.json"
return function()
    local root = WORKDIR or ""
    local manager = assert(loadfile(root .. "cache_manager.lua"))()
    local fixture = manager.new("fixture", {label = "fixture", default = 2})
    local allowed, writable, reads = true, true, 0
    local cfg = json.object()
    local helpers = {
        json_resp = function(_, value) return {status = 200, data = value} end,
        error_resp = function(_, status, message) return {status = status, error = message} end,
        parse_json_body = function(req) return req.data end,
    }
    local modules = {
        api_helpers = helpers,
        api_auth = {require_web_root = function() return allowed end},
        api_config = {
            read_config = function() reads = reads + 1; return json.decode(json.encode(cfg)) end,
            write_config = function(value) if not writable then return false end; cfg = value; return true end,
        },
        cache_manager = manager,
        ["providers.openai-responses"] = true,
        ["providers.sap_ai_core"] = true,
        cdp = true,
        im_adapters_weixin = true,
    }
    local env = setmetatable({require = function(name) return assert(modules[name], name) end}, {__index = _G})
    local api = assert(loadfile(root .. "api_caches.lua", "t", env))()
    local count = 0
    local function check(name, condition)
        assert(condition, name); count = count + 1; print("PASS " .. name)
    end
    allowed = false
    check("unauthorized methods stop before config access", api.get({}, {}) == nil
        and api.put({data = {limits = {fixture = 0}}}, {}) == nil
        and api.clear({data = {id = "all"}}, {}) == nil and reads == 0)
    allowed = true; writable = false
    fixture:set("a", "value")
    local failed = api.put({data = {limits = {fixture = 0}}}, {})
    check("persistence failure preserves active policy", failed.status == 500
        and manager.snapshot().items[1].limit == 2 and fixture:get("a") == "value")
    writable = true
    local saved = api.put({data = {limits = {fixture = 0}}}, {})
    check("valid save persists and applies", saved.status == 200 and cfg.cache_limits.fixture == 0
        and manager.snapshot().items[1].count == 0)
    check("invalid policy rejected", api.put({data = {limits = json.array()}}, {}).status == 400)
    check("unknown clear rejected", api.clear({data = {id = "missing"}}, {}).status == 400)
    check("non-string clear rejected", api.clear({data = {id = json.null}}, {}).status == 400)
    check("all clear returns bounded metadata", api.clear({data = {id = "all"}}, {}).data.ok)
    cfg.cache_limits["webfile.body_cache"] = 99
    local cleaned = api.put({data = {limits = {fixture = 1}}}, {})
    check("saving a valid patch removes obsolete persisted IDs", cleaned.status == 200
        and cfg.cache_limits["webfile.body_cache"] == nil and cfg.cache_limits.fixture == 1)
    check("obsolete IDs remain invalid API patches", api.put({data = {limits = {["webfile.body_cache"] = 1}}}, {}).status == 400)
    print("cache API checks=" .. count)
    return true
end
