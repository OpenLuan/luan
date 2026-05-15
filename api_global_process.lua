-- Root-only runtime-wide process API; never requires the caller to know a slug.
local H = require "api_helpers"
local Auth = require "api_auth"
local background = require "background_process"
local active = require "process_manager"
local json = require "fan.json"
local M = {}

local function integer(value, minimum, maximum)
    local n = tonumber(value)
    if not n or n ~= n or n == math.huge or n < minimum or n > maximum or n % 1 ~= 0 then return nil end
    return n
end

local function require_access(req, resp, scope)
    return Auth.require_root(req, resp) and Auth.require_scope(req, resp, scope, nil)
end

local function rows()
    local out = background.list_global()
    local seen = {}
    for _, item in ipairs(out) do seen[item.id] = true end
    for _, item in ipairs(active.list()) do
        if not seen[item.id] then out[#out + 1] = item end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

local function find(id)
    local item = background.get_global(id)
    if item then return item end
    for _, entry in ipairs(active.list()) do if entry.id == id then return entry end end
end

local function error_response(resp, code)
    local status = code == "not_found" and 404 or code == "already_ended" and 409
        or code == "full_log_unavailable" and 503 or 400
    return H.error_resp(resp, status, code)
end

function M.list(req, resp)
    if not require_access(req, resp, "process:read") then return end
    local p = req.params or {}
    local uid = p.user_id ~= nil and integer(p.user_id, 1, 9007199254740991) or nil
    local limit = p.limit == nil and 100 or integer(p.limit, 1, 500)
    local offset = p.offset == nil and 0 or integer(p.offset, 0, 9007199254740991)
    local states = {running=true, completed=true, failed=true, killed=true, timed_out=true}
    if (p.user_id ~= nil and not uid) or not limit or not offset
        or (p.slug ~= nil and (type(p.slug) ~= "string" or not p.slug:match("^[%w_%-]+$")))
        or (p.status ~= nil and not states[p.status]) then
        return error_response(resp, "invalid_filter")
    end
    local items, total = json.array(), 0
    for _, item in ipairs(rows()) do
        local owner = item.owner or {}
        if (uid == nil or tostring(owner.user_id) == tostring(uid))
            and (p.slug == nil or owner.slug == p.slug)
            and (p.status == nil or item.status == p.status) then
            total = total + 1
            if total > offset and #items < limit then items[#items + 1] = item end
        end
    end
    return H.json_resp(resp, {ok=true, processes=items, total=total, offset=offset, limit=limit,
        has_more=offset + #items < total, scope="runtime"})
end

function M.get(req, resp, value)
    if not require_access(req, resp, "process:read") then return end
    local id = integer(value, 1, 9007199254740991)
    if not id then return error_response(resp, "invalid_process_id") end
    local item = find(id)
    if not item then return error_response(resp, "not_found") end
    return H.json_resp(resp, {ok=true, process=item})
end

function M.log(req, resp, value)
    if not require_access(req, resp, "process:read") then return end
    local id = integer(value, 1, 9007199254740991)
    local p = req.params or {}
    local offset = p.offset == nil and 0 or integer(p.offset, 0, 9007199254740991)
    local limit = p.limit == nil and 32768 or integer(p.limit, 1, 65536)
    local stream = p.stream or "stdout"
    if not id or not offset or not limit or (stream ~= "stdout" and stream ~= "stderr") then
        return error_response(resp, "invalid_log_request")
    end
    local result, err = background.read_global_log(id, stream, offset, limit)
    if not result then
        if err == "not_found" and find(id) then err = "full_log_unavailable" end
        return error_response(resp, err)
    end
    result.ok = true
    return H.json_resp(resp, result)
end

function M.kill(req, resp, value)
    local user = require_access(req, resp, "process:kill")
    if not user then return end
    local id = integer(value, 1, 9007199254740991)
    if not id then return error_response(resp, "invalid_process_id") end
    local item = find(id)
    if not item then return error_response(resp, "not_found") end
    if item.status ~= "running" then return error_response(resp, "already_ended") end
    local termination = {source = user._api_token and "api" or "user_ui", user_id = user.id}
    local result, err = background.kill_global(id, termination)
    if not result and err == "not_found" then
        if not active.close_by_id(id, "root_global_kill", termination) then return error_response(resp, "already_ended") end
        item.status, item.done, item.killed = "killed", true, true
        item.close_reason = "root_global_kill"
        item.termination_source, item.terminated_by_user_id = termination.source, termination.user_id
        result = item
    elseif not result then return error_response(resp, err) end
    local owner = result.owner or {}
    print("[process-audit] action=kill actor=" .. tostring(user.id) .. " id=" .. tostring(id)
        .. " owner=" .. tostring(owner.user_id) .. " slug=" .. tostring(owner.slug))
    return H.json_resp(resp, {ok=true, process=result})
end

return M
