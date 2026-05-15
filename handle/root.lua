local json = require "fan.json"
local ctxpool = require "ctxpool"
local Auth = require "api_auth"

local function get_current_user(req, resp)
    return Auth.get_current_user(req, resp)
end

local function get_user_root_redirect(user)
    if not user then return nil end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user.id)
    end)
    if not db_user then return nil end
    local config_str = db_user.config
    if not config_str or config_str == "" or config_str == "{}" then return nil end
    local ok, config = pcall(json.decode, config_str)
    if not ok or type(config) ~= "table" then return nil end
    return config.root_redirect
end

local function resolve_anonymous_user()
    local service = require "service"
    local svc = service.get("site_routes")
    local anon_id = svc and svc.get_config and tonumber(svc.get_config("anonymous_user_id"))
    if not anon_id or anon_id <= 0 then return nil end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", anon_id)
    end)
    -- tinyint 0 is truthy in Lua; only non-zero means disabled
    if not db_user or (db_user.disabled and db_user.disabled ~= 0) then return nil end
    return {
        id = db_user.id,
        username = db_user.username,
        role = db_user.role,
        _anonymous = true,
    }
end

local function onGet(req, resp)
    local user = get_current_user(req, resp)
    if user and user._api_token then user = nil end
    local anonymous = false
    if not user then
        user = resolve_anonymous_user()
        if not user then
            resp:addheader("Location", "/_login.html?redirect=/")
            resp:reply(302, "Found", "")
            return
        end
        anonymous = true
    end

    local target = get_user_root_redirect(user)

    if not target or target == "" then
        if anonymous then
            -- Anonymous must have an explicit site root_redirect on the configured account.
            resp:addheader("Location", "/_login.html?redirect=/")
            resp:reply(302, "Found", "")
            return
        end
        if user.role == "root" or user.role == "admin" then
            target = "_admin"
        else
            target = "_agent"
        end
    end

    -- Never serve admin/agent UI for anonymous visitors.
    if anonymous and (target == "_admin" or target == "_agent") then
        resp:addheader("Location", "/_login.html?redirect=/")
        resp:reply(302, "Found", "")
        return
    end

    if target == "_agent" or target == "_admin" then
        local fpath = (WORKDIR or "") .. "web/_" .. target:sub(2) .. "/index.html"
        if target == "_agent" then fpath = (WORKDIR or "") .. "web/_agent/index.html" end
        if target == "_admin" then fpath = (WORKDIR or "") .. "web/_admin/index.html" end
        local f = io.open(fpath, "r")
        if f then
            local content = f:read("*a")
            f:close()
            resp:addheader("Content-Type", "text/html; charset=UTF-8")
            resp:reply(200, "OK", content)
        else
            resp:addheader("Location", "/" .. target .. "/index.html")
            resp:reply(302, "Found", "")
        end
    else
        local service = require "service"
        local svc = service.get("site_routes")
        if svc and svc.serve_site then
            if not anonymous then req.user = user end
            svc.serve_site(user.id, target, "", req, resp)
        else
            resp:addheader("Location", "/_agent/index.html")
            resp:reply(302, "Found", "")
        end
    end
end

return {
    route = "/",
    onGet = onGet,
}
