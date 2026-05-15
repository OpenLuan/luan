-- JWT identity authority shared by Management API and site routes.
-- Cache entries are hints only: even a cache hit cannot prove that a user is
-- enabled, still exists, or owns the current session generation.
local ctxpool = require "ctxpool"
local M = {}

function M.is_disabled(value)
    return value ~= nil and value ~= false and value ~= 0 and value ~= "0"
end

function M.resolve(payload)
    if type(payload) ~= "table" then return nil end
    local id = payload.sub
    if type(id) ~= "number" and type(id) ~= "string" then return nil end
    id = tonumber(id)
    local uuid = payload.jti
    if not id or id < 1 or id > 9007199254740991 or id % 1 ~= 0
        or type(uuid) ~= "string" or uuid == "" then return nil end
    -- Always consult the database, including after Redis outage/recovery. Do
    -- not memoize on the request: role/UUID changes must affect the next check.
    local ok, user = pcall(function()
        return ctxpool:safe(function(ctx)
            local row = ctx.user("one", "where id=? and identity_uuid=?", id, uuid)
            -- Database collations may ignore case or trailing spaces; a session
            -- generation must match byte-for-byte regardless of the backend.
            if not row or row.identity_uuid ~= uuid or M.is_disabled(row.disabled) then return nil end
            return {id = row.id, username = row.username, role = row.role}
        end)
    end)
    if not ok then return nil end
    return user
end

return M
