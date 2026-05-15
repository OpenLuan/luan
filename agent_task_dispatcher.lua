-- agent_task_dispatcher.lua: target-aware Workspace Agent task execution.
local json = require "fan.json"
local fan = require "fan"
local remote_hands = require "remote_hands"
local agent_target = require "agent_target"

local M = {}

local function is_remote(target)
    return target.kind == "proxy" or target.kind == "remote_hands"
end

local function proxy_json(user_id, slug, method, path, value, timeout)
    local body = value and json.encode(value) or nil
    local result, code, message = remote_hands.proxy_api_request(
        user_id, slug, method, path, {
            ["content-type"] = "application/json; charset=utf-8",
            ["accept"] = "application/json",
        }, body, timeout or 60)
    if not result then return nil, message or code or "remote agent unavailable" end
    if result.ok == false then
        local remote_error = result.error
        if type(remote_error) == "table" then
            remote_error = remote_error.message or remote_error.code
        end
        return nil, tostring(remote_error or "remote agent request failed")
    end
    local status = tonumber(result.status or result.responseCode) or 200
    if status >= 400 then return nil, "remote agent returned HTTP " .. tostring(status) end
    local ok, decoded = pcall(json.decode, result.body or "")
    if not ok or type(decoded) ~= "table" then
        return nil, "invalid remote agent response"
    end
    return decoded
end

local function last_assistant(history)
    local messages = history and history.messages
    if type(messages) ~= "table" then return "" end
    for i = #messages, 1, -1 do
        local item = messages[i]
        if type(item) == "table" and item.role == "assistant" then
            return item.content or item.text or ""
        end
    end
    return ""
end

local function remote_dispatch(user_id, slug, prompt, provider, opts)
    local thread_id = "dispatch_" .. tostring(slug)
    if opts and opts.clear then
        local cleared, clear_err = proxy_json(user_id, slug, "POST", "/chat", {
            clear = true,
            thread_id = thread_id,
        }, 60)
        if not cleared then return nil, clear_err end
    end
    local ack, err = proxy_json(user_id, slug, "POST", "/chat", {
        message = prompt,
        provider = provider,
        thread_id = thread_id,
    }, 60)
    if not ack then return nil, err end
    local session_id = ack.session_id
    thread_id = ack.thread_id or thread_id
    if type(session_id) ~= "string" or session_id == "" then
        return nil, "remote agent did not return session_id"
    end

    local deadline = os.time() + 300
    while os.time() < deadline do
        local snapshot, snapshot_err = proxy_json(user_id, slug, "POST", "/chat", {
            history = true,
            thread_id = thread_id,
        }, 60)
        if snapshot then
            if snapshot.active == false then
                if snapshot.error then return nil, tostring(snapshot.error) end
                return last_assistant(snapshot)
            end
        elseif snapshot_err and snapshot_err ~= "remote agent unavailable" then
            return nil, snapshot_err
        end
        fan.sleep(0.5)
    end
    return nil, "remote agent timeout"
end

function M.dispatch(user_id, slug, prompt, provider, local_runner, opts)
    local target, err = agent_target.resolve(user_id, slug)
    if not target then return nil, err end
    if is_remote(target) then
        if not target.available then return nil, "remote client offline" end
        return remote_dispatch(user_id, slug, prompt, provider, opts)
    end
    if type(local_runner) ~= "function" then return nil, "local agent runner unavailable" end
    return local_runner(slug, prompt, provider)
end

function M.resolve(user_id, slug)
    return agent_target.resolve(user_id, slug)
end

return M
