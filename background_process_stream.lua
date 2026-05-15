-- background_process_stream.lua: private process controls and logs per chat WebSocket.
local background = require "background_process"
local M = {}

function M.connection(user, slug, send)
    local cancel, subscription_id
    local closed = false
    local function clear()
        if cancel then cancel(); cancel = nil end
        subscription_id = nil
    end
    local function close()
        closed = true
        clear()
    end
    local function handle(body)
        if type(body) ~= "table" then return false end
        local control = body.type == "process_list" or body.type == "process_kill"
        if not control and body.type ~= "process_log_subscribe" and body.type ~= "process_log_unsubscribe" then return false end
        if closed then return true end
        if control then
            local token = body.request_id
            if type(token) ~= "string" or #token < 1 or #token > 128 then return true end
            local action = body.type == "process_list" and "list" or "kill"
            local result = {type = "process_result", request_id = token, action = action, slug = slug, ok = false}
            if user.role ~= "root" or user._api_token then
                result.error = "forbidden"
            elseif body.slug ~= nil or body.user_id ~= nil or body.owner ~= nil
                or body.all ~= nil or body.tool_call_id ~= nil then
                result.error = "invalid_request"
            elseif action == "list" then
                result.ok = true
                result.processes = background.list(user.id, slug)
                -- Tool-call lookup is connection-private, never part of slug broadcasts.
                local call_ids = {}
                for _, process in ipairs(require("process_manager").list()) do
                    local owner = process.owner
                    if owner and tostring(owner.user_id) == tostring(user.id) and owner.slug == slug then
                        call_ids[process.id] = owner.tool_call_id
                    end
                end
                for _, process in ipairs(result.processes) do process.tool_call_id = call_ids[process.id] end
            else
                local id = body.id
                if type(id) ~= "number" or id < 1 or id % 1 ~= 0 or id == math.huge then
                    result.error = "invalid_request"
                else
                    result.id = id
                    result.process = background.kill(user.id, slug, id, {source = "user_ui", user_id = user.id})
                    result.ok = result.process ~= nil
                    if not result.ok then result.error = "not_found" end
                end
            end
            send(result)
            return true
        end
        if body.type == "process_log_unsubscribe" then
            if body.subscription_id == subscription_id then clear() end
            return true
        end
        clear()
        local token = body.subscription_id
        if type(token) ~= "string" or #token < 1 or #token > 128 then return true end
        local id = body.id
        local allowed = user.role == "root" and not user._api_token
        if not allowed or type(id) ~= "number" or id < 1 or id % 1 ~= 0 or id == math.huge then
            send({type = "process_log_error", subscription_id = token,
                error = allowed and "not_found" or "forbidden"})
            return true
        end
        subscription_id = token
        local log_mode = body.tail ~= nil and {tail = body.tail} or body.full == true
        local subscribed, err = background.subscribe_log(user.id, slug, id, token, function(event)
            if closed or subscription_id ~= token then return false end
            return send(event)
        end, log_mode)
        if closed or subscription_id ~= token then
            if subscribed then subscribed() end
        else
            cancel = subscribed
            if not cancel and err ~= "disconnected" then
                send({type = "process_log_error", id = id, subscription_id = token, error = "not_found"})
            end
        end
        return true
    end
    return {handle = handle, close = close}
end

return M
