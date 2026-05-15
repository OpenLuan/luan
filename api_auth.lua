-- api_auth.lua: Authentication, user management handlers extracted from handle.api
-- Depends on: ctxpool, jwt, auth_cache, json, H (api_helpers)

local H = require "api_helpers"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local utils = require "fan.utils"
local jwt = require "jwt"
local auth_cache = require "auth_cache"
local identity = require "auth_identity"

local JWT_SECRET = auth_cache.jwt_secret
local SESSION_TTL = 30 * 24 * 60 * 60
local SESSION_REFRESH_THRESHOLD = 15 * 24 * 60 * 60
local maybe_refresh_session

local M = {}

-- Injected from api.lua after require (breaks circular dep)
-- M._read_config = function() ... end
-- M._get_user_config = function() ... end

function M.get_current_user(req, resp)
    local token = H.get_token_from_request(req)
    if not token then return nil end
    -- JWT session tokens: full access. Legacy tokens without exp remain valid
    -- for this request and are upgraded when a response exists.
    local payload = jwt.verify(token, JWT_SECRET)
    if payload then
        local user = identity.resolve(payload)
        if not user then return nil end
        if maybe_refresh_session then maybe_refresh_session(req, resp, payload, token) end
        return user, payload, token
    end
    -- API tokens may be Management API tokens (api=true) or site-only tokens
    -- (api=false with an explicit site list). Keep the parsed permission envelope
    -- on the request user so site routes and API routes can enforce their own rules.
    local row = ctxpool:safe(function(ctx)
        return ctx.api_token("one", "where token=?", token)
    end)
    if not row then return nil end
    local perms = nil
    if row.permissions and row.permissions ~= "" then
        local ok, p = pcall(json.decode, row.permissions)
        if ok and type(p) == "table" then perms = p end
    end
    if not perms then return nil end
    if perms.api ~= true then
        if type(perms.sites) ~= "table" or #perms.sites == 0 then return nil end
        perms.api = false
    end
    local user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", row.user_id)
    end)
    if not user or identity.is_disabled(user.disabled) then return nil end
    return {
        id = user.id,
        username = user.username,
        role = user.role,
        _api_token = true,
        _api_permissions = perms,
    }
end

-- API tokens with api=true and no scopes have full Management API access.
-- When scopes are present, they opt into fine-grained Management API access.
-- The site list remains an independent Site Web Service restriction.
local function has_scope(user, scope)
    if not user or not user._api_token then return true end
    local perms = user._api_permissions or {}
    if perms.api ~= true then return false end
    if type(perms.scopes) ~= "table" then return true end
    for _, value in ipairs(perms.scopes) do
        if value == scope or value == "*" then return true end
    end
    return false
end
M.has_scope = has_scope

local function site_allowed(user, slug)
    if not user or not user._api_token or not slug or slug == "" then return true end
    local sites = (user._api_permissions or {}).sites
    if sites == nil then return true end
    if type(sites) ~= "table" or #sites == 0 then return false end
    for _, value in ipairs(sites) do
        if value == "*" or value == slug then return true end
    end
    return false
end
M.site_allowed = site_allowed

function M.all_sites_allowed(user)
    if not user or not user._api_token then return true end
    local sites = (user._api_permissions or {}).sites
    if sites == nil then return true end
    if type(sites) ~= "table" then return false end
    for _, value in ipairs(sites) do
        if value == "*" then return true end
    end
    return false
end

function M.require_scope(req, resp, scope, slug)
    local user = M.get_current_user(req)
    if not user or (user._api_token and (user._api_permissions or {}).api ~= true) then
        H.error_resp(resp, 401, "login required")
        return nil
    end
    if not site_allowed(user, slug) then
        H.error_resp(resp, 403, "token is not allowed for this site")
        return nil
    end
    if not has_scope(user, scope) then
        H.error_resp(resp, 403, "token scope required: " .. tostring(scope))
        return nil
    end
    return user
end

local VALID_SCOPES = {
    ["sites:read"] = true, ["sites:write"] = true,
    ["files:read"] = true, ["files:write"] = true,
    ["chat:read"] = true, ["chat:write"] = true,
    ["tools:execute"] = true,
    ["process:read"] = true, ["process:kill"] = true,
    ["cron:read"] = true, ["cron:write"] = true, ["cron:execute"] = true,
    ["logs:read"] = true, ["llm_traces:read"] = true, ["llm_traces:delete"] = true,
    ["usage:read"] = true, ["usage:delete"] = true,
    ["providers:read"] = true, ["providers:write"] = true,
    ["pricing:read"] = true, ["pricing:write"] = true,
    ["tokens:read"] = true, ["tokens:write"] = true,
    ["users:read"] = true, ["users:write"] = true,
    ["memory:read"] = true, ["memory:write"] = true,
    ["widgets:read"] = true, ["widgets:write"] = true,
}
M.VALID_SCOPES = VALID_SCOPES

local ROOT_ONLY_SCOPES = {
    ["process:read"] = true, ["process:kill"] = true,
    ["llm_traces:read"] = true, ["llm_traces:delete"] = true,
    ["usage:read"] = true, ["usage:delete"] = true,
    ["providers:read"] = true, ["providers:write"] = true,
    ["pricing:read"] = true, ["pricing:write"] = true,
    ["tokens:read"] = true, ["tokens:write"] = true,
    ["users:read"] = true, ["users:write"] = true,
}
M.ROOT_ONLY_SCOPES = ROOT_ONLY_SCOPES

function M.validate_api_permissions(actor, permissions)
    if type(permissions) ~= "table" then
        return nil, "permissions must be an object"
    end
    local api_enabled = permissions.api == true
    if not api_enabled and (type(permissions.sites) ~= "table" or #permissions.sites == 0) then
        return nil, "site-only tokens require at least one site"
    end
    local restricted_actor = actor and actor._api_token and (actor._api_permissions or {}).api ~= true
    if restricted_actor and api_enabled then
        return nil, "token cannot grant Management API"
    end
    if restricted_actor and permissions.sites == nil then
        return nil, "restricted token must specify sites"
    end
    if permissions.sites ~= nil and type(permissions.sites) ~= "table" then
        return nil, "permissions.sites must be an array"
    end
    local sites = nil
    if permissions.sites ~= nil then
        sites = json.array()
        for _, site in ipairs(permissions.sites) do
            if type(site) ~= "string" or site == "" then
                return nil, "permissions.sites must contain non-empty strings"
            end
            if actor and actor._api_token and not site_allowed(actor, site) then
                return nil, "token cannot grant site: " .. site
            end
            table.insert(sites, site)
        end
    end
    local scopes = nil
    if permissions.scopes ~= nil then
        if type(permissions.scopes) ~= "table" then
            return nil, "permissions.scopes must be an array"
        end
        scopes = json.array()
        for _, scope in ipairs(permissions.scopes) do
            if type(scope) ~= "string" or not VALID_SCOPES[scope] then
                return nil, "unknown API token scope: " .. tostring(scope)
            end
            if actor and actor._api_token and not has_scope(actor, scope) then
                return nil, "token cannot grant scope: " .. scope
            end
            if ROOT_ONLY_SCOPES[scope] and (not actor or actor.role ~= "root") then
                return nil, "root required for scope: " .. scope
            end
            table.insert(scopes, scope)
        end
    end
    local out = {api = api_enabled, sites = sites}
    if api_enabled and scopes then out.scopes = scopes end
    return out
end

local function is_management_user(user)
    return user and (not user._api_token or (user._api_permissions or {}).api == true)
end

local function is_cookie_session(req)
    local headers = req and req.headers or {}
    local auth = headers["Authorization"] or headers["authorization"]
    local api_key = headers["X-Api-Key"] or headers["x-api-key"]
    return not auth and not api_key
end

local function new_session_token(payload)
    local now = os.time()
    return jwt.sign({sub = payload.sub, jti = payload.jti, iat = now, exp = now + SESSION_TTL}, JWT_SECRET)
end

maybe_refresh_session = function(req, resp, payload, token)
    if not resp or not payload or not token or not is_cookie_session(req) then return end
    if req._luan_session_refreshed then return end
    local exp = tonumber(payload.exp)
    if not exp or exp - os.time() <= SESSION_REFRESH_THRESHOLD then
        local refreshed = new_session_token(payload)
        resp:addheader("Set-Cookie", H.session_cookie_name() .. "=" .. refreshed .. "; Path=/; HttpOnly; Max-Age=" .. SESSION_TTL)
        req._luan_session_refreshed = true
    end
end

function M.require_login(req, resp)
    local user = M.get_current_user(req, resp)
    if not is_management_user(user) then
        H.error_resp(resp, 401, "login required")
        return nil
    end
    return user
end

function M.require_admin(req, resp)
    local user = M.get_current_user(req, resp)
    if not is_management_user(user) or (user.role ~= "admin" and user.role ~= "root") then
        H.error_resp(resp, 403, "admin required")
        return nil
    end
    return user
end

function M.require_root(req, resp)
    local user = M.get_current_user(req, resp)
    if not is_management_user(user) or user.role ~= "root" then
        H.error_resp(resp, 403, "root required")
        return nil
    end
    return user
end

function M.require_web_root(req, resp)
    local user = M.get_current_user(req, resp)
    if not user or user._api_token or user.role ~= "root" then
        H.error_resp(resp, 403, "web root session required")
        return nil
    end
    return user
end

function M.auth_register(req, resp)
    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local username = data.username
    local password = data.password
    if not username or #username < 2 or #username > 64 then
        return H.error_resp(resp, 400, "username must be 2-64 characters")
    end
    if not password or #password < 4 then
        return H.error_resp(resp, 400, "password must be at least 4 characters")
    end
    if not username:match("^[a-zA-Z0-9_%-]+$") then
        return H.error_resp(resp, 400, "username can only contain letters, numbers, _ and -")
    end

    local has_users = ctxpool:safe(function(ctx)
        return ctx.user("one", "where 1=1") ~= nil
    end)

    local role = "user"
    if not has_users then
        local activation_key = os.getenv("ACTIVATION_KEY") or ""
        if #activation_key < 6 then
            return H.error_resp(resp, 403, "server ACTIVATION_KEY not configured or too short (min 6 chars), please set it in environment variables")
        end
        if not data.activation_key or data.activation_key ~= activation_key then
            return H.error_resp(resp, 403, "invalid activation key")
        end
        role = "root"
    else
        local cfg = M._read_config()
        if cfg.registration_open ~= true then
            return H.error_resp(resp, 403, "registration is closed")
        end
    end

    local salt = string.format("%08x", math.random(0, 0x7FFFFFFF))
    local pw_hash = salt .. ":" .. H.hash_password(password, salt)
    local identity_uuid = H.generate_uuid()

    local user, err = ctxpool:safe(function(ctx)
        local existing = ctx.user("one", "where username=?", username)
        if existing then return nil, "username already exists" end
        return ctx.user("new", {
            username = username,
            password_hash = pw_hash,
            role = role,
            identity_uuid = identity_uuid,
            created_at = math.floor(utils.gettime()),
        })
    end)

    if not user then return H.error_resp(resp, 409, err or "registration failed") end

    local cache_key = "auth:" .. user.id .. ":" .. identity_uuid
    auth_cache.set(cache_key, {
        id = user.id,
        username = user.username,
        role = user.role,
    })

    local now = os.time()
    local token = jwt.sign({sub = user.id, jti = identity_uuid, iat = now, exp = now + SESSION_TTL}, JWT_SECRET)
    resp:addheader("Set-Cookie", H.session_cookie_name() .. "=" .. token .. "; Path=/; HttpOnly; Max-Age=" .. SESSION_TTL)
    H.json_resp(resp, {token = token, user = {id = user.id, username = user.username, role = user.role}}, 201)
end

function M.auth_login(req, resp)
    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local username = data.username
    local password = data.password
    if not username or not password then
        return H.error_resp(resp, 400, "username and password required")
    end

    local user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where username=?", username)
    end)
    if not user then return H.error_resp(resp, 401, "invalid credentials") end

    local salt, stored_hash = user.password_hash:match("^(%x+):(.+)$")
    if not salt or H.hash_password(password, salt) ~= stored_hash then
        return H.error_resp(resp, 401, "invalid credentials")
    end

    if identity.is_disabled(user.disabled) then
        return H.error_resp(resp, 403, "account disabled")
    end

    local identity_uuid = user.identity_uuid
    if data.exclusive or not identity_uuid or identity_uuid == "" then
        local old_uuid = identity_uuid
        identity_uuid = H.generate_uuid()
        ctxpool:safe(function(ctx)
            local u = ctx.user("one", "where id=?", user.id)
            u.identity_uuid = identity_uuid
            u:update()
        end)
        if old_uuid and old_uuid ~= "" then
            auth_cache.del("auth:" .. user.id .. ":" .. old_uuid)
        end
    end

    local cache_key = "auth:" .. user.id .. ":" .. identity_uuid
    auth_cache.set(cache_key, {
        id = user.id,
        username = user.username,
        role = user.role,
    })

    local now = os.time()
    local token = jwt.sign({sub = user.id, jti = identity_uuid, iat = now, exp = now + SESSION_TTL}, JWT_SECRET)
    resp:addheader("Set-Cookie", H.session_cookie_name() .. "=" .. token .. "; Path=/; HttpOnly; Max-Age=" .. SESSION_TTL)
    H.json_resp(resp, {token = token, user = {id = user.id, username = user.username, role = user.role}})
end

function M.auth_logout(req, resp)
    local body = req.body
    local logout_all = false
    if body and #body > 0 then
        local ok, data = pcall(json.decode, body)
        if ok and type(data) == "table" and data.all then
            logout_all = true
        end
    end

    if logout_all then
        local user = M.get_current_user(req)
        if user then
            local new_uuid = H.generate_uuid()
            ctxpool:safe(function(ctx)
                local u = ctx.user("one", "where id=?", user.id)
                if u then
                    local old_uuid = u.identity_uuid
                    u.identity_uuid = new_uuid
                    u:update()
                    if old_uuid and old_uuid ~= "" then
                        auth_cache.del("auth:" .. user.id .. ":" .. old_uuid)
                    end
                end
            end)
        end
    end

    resp:addheader("Set-Cookie", H.session_cookie_name() .. "=; Path=/; HttpOnly; Max-Age=0")
    -- Clear the pre-port-isolation cookie too; otherwise a legacy browser
    -- cookie would immediately authenticate the user again after logout.
    resp:addheader("Set-Cookie", H.legacy_session_cookie_name() .. "=; Path=/; HttpOnly; Max-Age=0")
    H.json_resp(resp, {ok = true})
end

function M.auth_me(req, resp)
    local user = M.require_login(req, resp)
    if not user then return end
    local uc = M._get_user_config(user.id)
    local out = {id = user.id, username = user.username, role = user.role,
                 timezone = uc.timezone or ""}
    H.json_resp(resp, out)
end

function M.auth_change_password(req, resp)
    local user = M.require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local password = data.password
    if not password or #password < 4 then
        return H.error_resp(resp, 400, "password must be at least 4 characters")
    end
    local salt = string.format("%08x", math.random(0, 0x7FFFFFFF))
    local pw_hash = salt .. ":" .. H.hash_password(password, salt)
    ctxpool:safe(function(ctx)
        local u = ctx.user("one", "where id=?", user.id)
        if u then u.password_hash = pw_hash; u:update() end
    end)
    H.json_resp(resp, {ok = true})
end

-- Root info / reset root password.
-- GET: return root username (requires activation_key query param; always available).
-- PUT: reset root password (requires ALLOW_RESET_ROOT=1 env + activation_key + new_password).
function M.auth_root_info(req, resp)
    local activation_key = os.getenv("ACTIVATION_KEY") or ""
    if #activation_key < 6 then
        return H.error_resp(resp, 500, "ACTIVATION_KEY not configured")
    end

    if req.method == "GET" then
        local key = req.params and req.params.activation_key or ""
        if key ~= activation_key then
            return H.error_resp(resp, 403, "invalid activation key")
        end
        local root_user = ctxpool:safe(function(ctx)
            return ctx.user("one", "where role='root'")
        end)
        if not root_user then
            return H.error_resp(resp, 404, "no root user found")
        end
        return H.json_resp(resp, {username = root_user.username})
    end

    if req.method == "PUT" then
        if os.getenv("ALLOW_RESET_ROOT") ~= "1" then
            return H.error_resp(resp, 403, "reset root password is not enabled")
        end
        local data = H.parse_json_body(req, resp)
        if not data then return end
        if not data.activation_key or data.activation_key ~= activation_key then
            return H.error_resp(resp, 403, "invalid activation key")
        end
        local new_password = data.new_password
        if not new_password or #new_password < 4 then
            return H.error_resp(resp, 400, "new_password must be at least 4 characters")
        end
        local root_user = ctxpool:safe(function(ctx)
            return ctx.user("one", "where role='root'")
        end)
        if not root_user then
            return H.error_resp(resp, 404, "no root user found")
        end
        local salt = string.format("%08x", math.random(0, 0x7FFFFFFF))
        local pw_hash = salt .. ":" .. H.hash_password(new_password, salt)
        ctxpool:safe(function(ctx)
            local u = ctx.user("one", "where id=?", root_user.id)
            if u then u.password_hash = pw_hash; u:update() end
        end)
        return H.json_resp(resp, {ok = true, username = root_user.username})
    end

    return H.error_resp(resp, 405, "method not allowed")
end

function M.auth_status(req, resp)
    local has_users = ctxpool:safe(function(ctx)
        return ctx.user("one", "where 1=1") ~= nil
    end)
    local activation_key = os.getenv("ACTIVATION_KEY") or ""
    local key_valid = #activation_key >= 6
    local cfg = M._read_config()
    local registration_open = cfg.registration_open == true
    H.json_resp(resp, {
        has_users = has_users,
        needs_activation_key = not has_users,
        activation_key_configured = has_users or key_valid,
        registration_open = registration_open,
    })
end

function M.list_users(req, resp)
    if not M.require_admin(req, resp) then return end
    local users = ctxpool:safe(function(ctx)
        return ctx.user("select", "order by id")
    end)
    local result = json.array()
    if users then
        for _, u in ipairs(users) do
            table.insert(result, {id = u.id, username = u.username, role = u.role, disabled = u.disabled or 0, instruction_count = u.instruction_count or 0, created_at = u.created_at})
        end
    end
    H.json_resp(resp, result)
end

function M.create_user(req, resp)
    if not M.require_admin(req, resp) then return end
    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local username = data.username
    local password = data.password
    if not username or #username < 2 then return H.error_resp(resp, 400, "username required") end
    if not password or #password < 4 then return H.error_resp(resp, 400, "password required (min 4 chars)") end
    if not username:match("^[a-zA-Z0-9_%-]+$") then
        return H.error_resp(resp, 400, "invalid username format")
    end

    local salt = string.format("%08x", math.random(0, 0x7FFFFFFF))
    local pw_hash = salt .. ":" .. H.hash_password(password, salt)

    local identity_uuid = H.generate_uuid()
    local user, err = ctxpool:safe(function(ctx)
        local existing = ctx.user("one", "where username=?", username)
        if existing then return nil, "username already exists" end
        return ctx.user("new", {
            username = username,
            password_hash = pw_hash,
            role = data.role or "user",
            identity_uuid = identity_uuid,
            created_at = math.floor(utils.gettime()),
        })
    end)
    if not user then return H.error_resp(resp, 409, err or "create failed") end
    H.json_resp(resp, {id = user.id, username = user.username, role = user.role}, 201)
end

function M.update_user(req, resp, user_id)
    local caller = M.require_admin(req, resp)
    if not caller then return end
    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    if data.disabled ~= nil and type(data.disabled) ~= "boolean" then
        return H.error_resp(resp, 403, "disabled must be boolean")
    end
    local caller_role = caller.role

    local result, err = ctxpool:safe(function(ctx)
        local user = ctx.user("one", "where id=?", tonumber(user_id))
        if not user then return nil, "user not found" end

        if data.role ~= nil then
            if caller_role ~= "root" then return nil, "only root can change roles" end
            if data.role ~= "admin" and data.role ~= "user" then return nil, "role must be admin or user" end
            if user.role == "root" then return nil, "cannot change root role" end
            user.role = data.role
        end

        if data.disabled ~= nil then
            if user.role == "root" then return nil, "cannot disable root" end
            if caller_role == "admin" and user.role ~= "user" then
                return nil, "admin can only disable/enable users"
            end
            if data.disabled then user.identity_uuid = H.generate_uuid() end
            user.disabled = data.disabled and 1 or 0
        end

        if data.password and #data.password >= 4 then
            local salt = string.format("%08x", math.random(0, 0x7FFFFFFF))
            user.password_hash = salt .. ":" .. H.hash_password(data.password, salt)
        end
        user:update()
        auth_cache.del_prefix("auth:" .. user.id .. ":")
        if not identity.is_disabled(user.disabled) and user.identity_uuid and user.identity_uuid ~= "" then
            auth_cache.set("auth:" .. user.id .. ":" .. user.identity_uuid, {
                id = user.id,
                username = user.username,
                role = user.role,
            })
        end
        if identity.is_disabled(user.disabled) then
            local tokens = ctx.api_token("list", "where user_id=?", user.id)
            for _, t in ipairs(tokens or {}) do
                auth_cache.del("api_token:" .. t.token)
            end
        end
        return {id = user.id, username = user.username, role = user.role, disabled = user.disabled or 0}
    end)
    if not result then return H.error_resp(resp, err == "user not found" and 404 or 403, err or "update failed") end
    require("cache_manager").delete_entry("roles.tools", result.id)
    require("cache_manager").delete_entry("roles.providers", result.id)
    H.json_resp(resp, result)
end

function M.delete_user(req, resp, user_id)
    local caller = M.require_admin(req, resp)
    if not caller then return end
    if caller.role ~= "root" then return H.error_resp(resp, 403, "only root can delete users") end
    local deleted = ctxpool:safe(function(ctx)
        local user = ctx.user("one", "where id=?", tonumber(user_id))
        if not user then return false end
        user:delete()
        auth_cache.del_prefix("auth:" .. user.id .. ":")
        return true
    end)
    if not deleted then return H.error_resp(resp, 404, "user not found") end
    require("cache_manager").delete_entry("roles.tools", tonumber(user_id))
    require("cache_manager").delete_entry("roles.providers", tonumber(user_id))
    H.json_resp(resp, {ok = true})
end

return M
