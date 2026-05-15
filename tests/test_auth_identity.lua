-- Isolated identity/entrypoint regression; no real database, users or sockets.
local json = require "fan.json"
return function()
    local root = WORKDIR or ""
    local count, reads, generation = 0, 0, 0
    local row, unavailable, token_payload
    local cache = json.object()
    local function check(name, value)
        assert(value, name); count = count + 1; print("PASS " .. name)
    end
    local pool = {safe = function(_, fn)
        if unavailable then error("fixture database unavailable") end
        return fn({user = function(_, _, id, uuid)
            reads = reads + 1
            if row and row.id == id and (uuid == nil or row.identity_uuid == uuid) then return row end
        end, api_token = function() return json.array() end})
    end}
    local modules = {ctxpool = pool, ["fan.json"] = json, ["fan.utils"] = json.object()}
    local env = setmetatable({require = function(name) return assert(modules[name], name) end}, {__index = _G})
    local identity = assert(loadfile(root .. "auth_identity.lua", "t", env))()
    modules.auth_identity = identity
    modules.auth_cache = {
        jwt_secret = "fixture-secret-not-production",
        get = function() error("JWT must not trust cache") end,
        set = function(key, value) cache[key] = value end,
        del = function(key) cache[key] = nil end,
        del_prefix = function(prefix)
            for key in pairs(cache) do if key:sub(1, #prefix) == prefix then cache[key] = nil end end
        end,
    }
    modules.jwt = {verify = function() return token_payload end,
        sign = function(payload) return "refreshed:" .. payload.jti end}
    modules.api_helpers = {
        get_token_from_request = function() return "fixture-token" end,
        parse_json_body = function(req) return req.data end,
        json_resp = function(resp, data) resp.status, resp.data = 200, data end,
        error_resp = function(resp, code, err) resp.status, resp.error = code, err; return resp end,
        generate_uuid = function() generation = generation + 1; return "new-generation-" .. generation end,
        session_cookie_name = function() return "fixture_cookie" end,
        legacy_session_cookie_name = function() return "legacy_cookie" end,
    }
    modules.cache_manager = {delete_entry = function() end}
    local api = assert(loadfile(root .. "api_auth.lua", "t", env))()
    -- Load the real site resolver function without initializing the site service.
    local file = assert(io.open(root .. "service/site_routes.lua", "r"))
    local source = file:read("*a"); file:close()
    local resolver = assert(source:match("(function get_request_user%(req%).-)\nlocal function find_handler"))
    env.jwt, env.auth_cache, env.identity, env.ctxpool, env.json = modules.jwt, modules.auth_cache, identity, pool, json
    env.JWT_SECRET = modules.auth_cache.jwt_secret
    assert(load(resolver, "site authentication fixture", "t", env))()
    local req = {headers = json.object()}
    local function reset()
        row = {id = 7, username = "fixture", role = "admin", disabled = 0, identity_uuid = "uuid-a",
            update = function() end, delete = function() row = nil end}
        token_payload = {sub = 7, jti = "uuid-a", exp = os.time() + 86400 * 30}
        unavailable = false
    end
    local function both(name, expected)
        local a, b = api.get_current_user(req), env.get_request_user(req)
        check(name, expected and a and b and a.id == b.id and a.role == b.role
            or not expected and a == nil and b == nil)
    end
    reset(); both("cache miss/preload window resolves current identity at both entries", true)
    cache["auth:7:uuid-a"] = {id = 7, role = "root"}
    both("stale cache cannot grant stale role", true)
    check("current role returned instead of cache role", api.get_current_user(req).role == "admin")
    row.role = "user"; both("role downgrade applies to both entries", true)
    check("downgraded role is current", api.get_current_user(req).role == "user")
    for _, value in ipairs({1, 2, "1", true}) do
        row.disabled = value; both("disabled representation " .. tostring(value) .. " denied", false)
    end
    row.disabled = 0
    -- Simulate a case-insensitive / trailing-space-insensitive DB collation.
    local lookup = pool.safe
    pool.safe = function(_, fn) return fn({user = function() return row end}) end
    token_payload.jti = "UUID-A"; both("collation case match cannot authorize JWT", false)
    token_payload.jti = "uuid-a "; both("collation space match cannot authorize JWT", false)
    pool.safe = lookup; token_payload.jti = "uuid-a"
    row.identity_uuid = "uuid-b"
    both("UUID rotation rejects stale JWT even if cache retained", false)
    token_payload.jti = "uuid-b"; both("rotated JWT resolves", true)
    row = nil; both("deleted user denied even if cache retained", false)
    reset(); unavailable = true; both("database outage fails closed", false)
    unavailable = false; both("database recovery resolves current identity", true)
    local before = reads
    for _, bad in ipairs({{sub = -1, jti = "x"}, {sub = 1.5, jti = "x"}, {sub = json.object(), jti = "x"},
        {sub = 7, jti = json.object()}, {sub = 7, jti = ""}, {jti = "x"}}) do
        check("malformed identity rejected", identity.resolve(bad) == nil)
    end
    check("malformed claims do not query database", reads == before)
    token_payload = {sub = "7", jti = "uuid-a"}; both("legacy numeric string id accepted", true)
    api.require_admin = function() return {role = "root"} end
    local resp = {addheader = function(self) self.cookies = (self.cookies or 0) + 1 end}
    api.update_user({data = {disabled = true}}, resp, "7")
    check("disable persists and rotates UUID", resp.status == 200 and row.disabled == 1 and row.identity_uuid ~= "uuid-a")
    check("disable removes all cached identities", next(cache) == nil)
    both("disabled JWT denied at both entries", false)
    api.update_user({data = {disabled = false}}, resp, "7")
    both("reenabling cannot resurrect pre-disable JWT", false)
    token_payload.jti = row.identity_uuid; both("fresh generation works after enable", true)
    row.disabled = 1; local denied_resp = {addheader = function() error("disabled session must not refresh") end}
    check("disabled session is not refreshed", api.get_current_user(req, denied_resp) == nil)
    row.disabled = 0
    local validation_reads = reads
    api.update_user({data = {disabled = 0}}, resp, "7")
    check("nonboolean disabled input rejected before DB lookup", resp.status == 403
        and resp.error == "disabled must be boolean" and reads == validation_reads and row.disabled == 0)
    api.auth_logout({body = json.encode({all = true}), headers = json.object()}, resp)
    both("logout all rotates authoritative generation", false)
    token_payload.jti = row.identity_uuid; both("post-logout generation is current", true)
    api.delete_user(req, resp, "7"); both("user deletion invalidates both entries", false)
    reset()
    local restarted = assert(loadfile(root .. "auth_identity.lua", "t", env))()
    check("resolver reload does not require cache preload", restarted.resolve(token_payload) ~= nil)
    -- Exercise the actual Management chat guard with current permission envelopes.
    file = assert(io.open(root .. "handle/api.lua", "r"))
    source = file:read("*a"); file:close()
    local guard = assert(source:match("(local function auth_check%(%)\n.-\n        end)\n        %-%- Accept"))
    local current = {id = 7, role = "user", _api_token = true,
        _api_permissions = {api = true, scopes = {"chat:read"}, sites = {"fixture"}}}
    local guard_env = setmetatable({Auth = {get_current_user = function() return current end,
        has_scope = api.has_scope, site_allowed = api.site_allowed},
        req = {websocket_close = function() end}, user = {id = 7, role = "user"}, slug = "fixture"}, {__index = _G})
    local auth_check = assert(load(guard .. "\nreturn auth_check", "chat guard fixture", "t", guard_env))()
    check("chat guard accepts current scope and site", auth_check())
    current._api_permissions.scopes = json.array()
    check("chat scope removal revokes existing connection", not auth_check())
    current._api_permissions.scopes = {"chat:read"}; current._api_permissions.sites = {"other"}
    check("chat site removal revokes existing connection", not auth_check())
    current._api_permissions.sites = {"fixture"}; current._api_permissions.api = false
    check("Management permission removal revokes existing connection", not auth_check())
    print("identity checks=" .. count)
    return true
end
