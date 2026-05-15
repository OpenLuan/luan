-- Persists provider_group failover state (fail_count) so the "best ordering"
-- survives process restarts. Counters live directly on provider objects
-- (both global ones in .config.json and per-user ones in user.config),
-- since the same provider serves all users and a shared count is meaningful.

local json = require "fan.json"
local ctxpool = require "ctxpool"
local config_utils = require "config_utils"

local M = {}

local function persist_scope(scope, user_id, updates)
    if not updates or next(updates) == nil then return true end
    if scope == "global" then
        local cfg = config_utils.read_global_config()
        local providers = cfg.ai_providers or {}
        local changed = false
        for _, p in ipairs(providers) do
            local nv = updates[p.name]
            if nv ~= nil and (p.fail_count or 0) ~= nv then
                p.fail_count = nv > 0 and nv or nil  -- omit zero to keep JSON clean
                changed = true
            end
        end
        if changed then
            cfg.ai_providers = providers
            if not config_utils.write_global_config(cfg) then return false end
        end
        return true
    elseif scope == "user" then
        if not user_id then return false end
        local ok = ctxpool:safe(function(ctx)
            local u = ctx.user("one", "where id=?", user_id)
            if not u then return false end
            local cfg_str = u.config or ""
            local cok, cfg = pcall(json.decode, cfg_str ~= "" and cfg_str or "{}")
            if not cok or type(cfg) ~= "table" then cfg = {} end
            local providers = cfg.ai_providers or {}
            local changed = false
            for _, p in ipairs(providers) do
                local nv = updates[p.name]
                if nv ~= nil and (p.fail_count or 0) ~= nv then
                    p.fail_count = nv > 0 and nv or nil
                    changed = true
                end
            end
            if changed then
                cfg.ai_providers = providers
                u.config = json.encode(cfg)
                u:update()
            end
            return true
        end)
        return ok and true or false
    end
    return false
end

-- Write back fail_count values for providers whose names appear in `dirty`.
-- dirty: { [provider_name] = { scope = "global"|"user", fail_count = N } }
-- Returns true if both writes succeeded (or were no-ops).
function M.persist(user_id, dirty)
    if not dirty or next(dirty) == nil then return true end
    local g_updates, u_updates = {}, {}
    for name, info in pairs(dirty) do
        if info.scope == "global" then g_updates[name] = info.fail_count
        elseif info.scope == "user" then u_updates[name] = info.fail_count end
    end
    local ok_g = persist_scope("global", nil, g_updates)
    local ok_u = persist_scope("user", user_id, u_updates)
    return ok_g and ok_u
end

return M
