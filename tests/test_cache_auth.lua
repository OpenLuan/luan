-- Isolated user mutation hooks: no database, authentication or network side effects.
local json = require "fan.json"
return function()
    local root = WORKDIR or ""
    local manager = assert(loadfile(root .. "cache_manager.lua"))()
    local tools = manager.new("roles.tools", {label = "fixture", default = 8})
    local providers = manager.new("roles.providers", {label = "fixture", default = 8})
    local user = {id = 7, username = "fixture", role = "user", identity_uuid = "fixture-uuid",
        update = function() end, delete = function() end}
    local helpers = {
        parse_json_body = function(req) return req.data end,
        json_resp = function(resp, data) resp.status, resp.data = 200, data; return resp end,
        error_resp = function(resp, status, err) resp.status, resp.error = status, err; return resp end,
    }
    local modules = {
        api_helpers = helpers, ["fan.json"] = json, ["fan.utils"] = {}, jwt = {},
        ctxpool = {safe = function(_, fn) return fn({user = function() return user end}) end},
        auth_cache = {set = function() end, del = function() end, del_prefix = function() end},
        auth_identity = {is_disabled = function(value) return value ~= nil and value ~= false and value ~= 0 and value ~= "0" end},
        cache_manager = manager,
    }
    local env = setmetatable({require = function(name) return assert(modules[name], name) end}, {__index = _G})
    local api = assert(loadfile(root .. "api_auth.lua", "t", env))()
    api.require_admin = function() return {role = "root"} end
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local function fill() tools:set(7, true); providers:set(7, true); tools:set(8, true); providers:set(8, true) end
    fill()
    local updated = {}; api.update_user({data = {role = "admin"}}, updated, "7")
    check("successful update invalidates both derived role caches", updated.status == 200
        and tools:get(7) == nil and providers:get(7) == nil)
    check("update preserves other users", tools:get(8) == true and providers:get(8) == true)
    fill()
    local failed = api.update_user({data = {role = "invalid"}}, {}, "7")
    check("failed update does not invalidate", failed.status == 403 and tools:get(7) == true and providers:get(7) == true)
    local deleted = {}; api.delete_user({}, deleted, "7")
    check("successful deletion invalidates both derived caches", deleted.status == 200 and tools:get(7) == nil and providers:get(7) == nil)
    check("deletion preserves other users", tools:get(8) == true and providers:get(8) == true)
    user = nil
    local missing = {}; api.delete_user({}, missing, "7")
    check("missing user deletion fails without global clearing", missing.status == 404 and tools:get(8) == true)
    print("cache auth checks=" .. count)
    return true
end
