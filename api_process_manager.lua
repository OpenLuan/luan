-- api_process_manager.lua: root-only observe/terminate for active one-shot processes.
-- The process_manager registry is in-memory per Lua env; entries exist only while a
-- process is running (mostly long-lived bash tasks that have not yet timed out).

local H = require "api_helpers"
local Auth = require "api_auth"
local process_manager = require "process_manager"
local background = require "background_process"

local M = {}

function M.download_log(req, resp, route_slug, process_id)
    local user = Auth.require_root(req, resp)
    if not user then return end
    if type(route_slug) ~= "string" or route_slug == "" or not route_slug:match("^[%w_%-]+$") then
        return H.error_resp(resp, 400, "valid slug required")
    end
    local id = tonumber(process_id)
    if not id or id < 1 or id % 1 ~= 0 then return H.error_resp(resp, 400, "valid process id required") end
    local started = false
    local stderr_started = false
    local ok, err = background.stream_log(user.id, route_slug, id, function(stream, chunk)
        if not started then
            resp:addheader("Content-Type", "text/plain; charset=utf-8")
            resp:addheader("Content-Disposition", "attachment; filename=process-" .. tostring(id) .. "-log.txt")
            resp:reply_start(200, "OK")
            started = true
        end
        if stream == "stderr" and not stderr_started then
            resp:reply_chunk("\n===== stderr =====\n")
            stderr_started = true
        end
        resp:reply_chunk(chunk)
    end)
    if not ok then
        if started then
            resp:reply_end()
        else
            return H.error_resp(resp, err == "not_found" and 404 or 503, err or "log download failed")
        end
        return
    end
    if not started then
        resp:addheader("Content-Type", "text/plain; charset=utf-8")
        resp:addheader("Content-Disposition", "attachment; filename=process-" .. tostring(id) .. "-log.txt")
        resp:reply_start(200, "OK")
    end
    resp:reply_end()
end

-- GET .../process-manager: list active processes.
function M.list(req, resp, route_slug)
    local user = Auth.require_root(req, resp)
    if not user then return end
    local params = req.params or {}
    if route_slug or params.background ~= nil then
        local slug = route_slug or params.slug
        if params.background ~= "true" or type(slug) ~= "string" or slug == "" or not slug:match("^[%w_%-]+$") then
            return H.error_resp(resp, 400, "background=true and valid slug required")
        end
        return H.json_resp(resp, {ok = true, processes = background.list(user.id, slug)})
    end
    H.json_resp(resp, { ok = true, processes = process_manager.list() })
end

-- Site-scoped tool-cell termination never touches another user or site.
function M.kill_tool(req, resp, slug)
    local user = Auth.require_root(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    if type(data.tool_call_id) ~= "string" or data.tool_call_id == "" then
        return H.error_resp(resp, 400, "tool_call_id required")
    end
    if slug ~= "__workspace_agent__" then
        local _, site = require("remote_hands").get_site_kind(user.id, slug)
        if not site then return H.error_resp(resp, 404, "site not found") end
    end
    local closed = 0
    for _, process in ipairs(process_manager.list()) do
        local owner = process.owner
        if type(owner) == "table" and tostring(owner.user_id) == tostring(user.id)
            and owner.slug == slug and owner.tool_call_id == data.tool_call_id then
            if process_manager.close_by_id(process.id, "tool_cell_kill",
                {source = user._api_token and "api" or "user_ui", user_id = user.id}) then closed = closed + 1 end
        end
    end
    if closed == 0 then return H.error_resp(resp, 404, "no active process for tool_call_id") end
    return H.json_resp(resp, {ok = true, closed = closed})
end

-- POST .../process-manager/kill: terminate processes by:
--   { all = true }              -- kill all active processes
--   { id = <number> }           -- kill single process by registry id
--   { tool_call_id = "call_x" } -- kill processes tagged with owner.tool_call_id
--                                  (used by the tool-cell right-click Kill menu)
function M.kill(req, resp, route_slug)
    local user = Auth.require_root(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local termination = {source = user._api_token and "api" or "user_ui", user_id = user.id}
    if route_slug or data.background ~= nil then
        local slug = route_slug or data.slug
        if data.background ~= true or type(slug) ~= "string" or slug == "" or not slug:match("^[%w_%-]+$") then
            return H.error_resp(resp, 400, "background=true and valid slug required")
        end
        local id = tonumber(data.id)
        if not id or id < 1 or id % 1 ~= 0 or data.all or data.tool_call_id then
            return H.error_resp(resp, 400, "background kill requires a single process id")
        end
        local result, err = require("background_process").kill(user.id, slug, id, termination)
        if not result then return H.error_resp(resp, 404, err) end
        return H.json_resp(resp, {ok = true, process = result})
    end
    if data.all == true then
        local closed = process_manager.close_all("admin_kill_all", termination)
        return H.json_resp(resp, { ok = true, closed = closed })
    end
    if type(data.tool_call_id) == "string" and data.tool_call_id ~= "" then
        local closed = process_manager.close_by_tool_call_id(
            data.tool_call_id, "tool_cell_kill", termination)
        if closed == 0 then
            return H.error_resp(resp, 404, "no active process for tool_call_id")
        end
        return H.json_resp(resp, { ok = true, tool_call_id = data.tool_call_id, closed = closed })
    end
    local id = tonumber(data.id)
    if not id then return H.error_resp(resp, 400, "id, tool_call_id, or all=true required") end
    local ok = process_manager.close_by_id(id, "admin_kill", termination)
    if not ok then return H.error_resp(resp, 404, "process not found or already ended") end
    H.json_resp(resp, { ok = true, id = id })
end

return M
