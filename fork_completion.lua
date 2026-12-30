-- Fork completion queue; delivers completed fork results to the parent thread.
local json = require "fan.json"

local M = {}
local jobs = {}
local pending = {}
local wake
local sequence = 0
local epoch = tostring(require("fan").gettime()):gsub("%W", "")

local function key(owner)
    return tostring(owner.user_id) .. ":" .. owner.slug .. ":" .. (owner.thread_id or "main")
end

local function copy_config(config)
    if type(config) ~= "table" then return nil end
    local out = {}
    for k, v in pairs(config) do out[k] = v end
    return out
end

local function remove_job(job)
    jobs[job.fork_thread_id] = nil
    local queue = pending[key(job.owner)]
    if queue then
        for i = #queue, 1, -1 do
            if queue[i] == job then table.remove(queue, i) end
        end
        if #queue == 0 then pending[key(job.owner)] = nil end
    end
end

local function enqueue(job)
    if not job.done or job.cancelled or job.satisfied or job.queued then return end
    job.queued = true
    local sk = key(job.owner)
    pending[sk] = pending[sk] or {}
    pending[sk][#pending[sk] + 1] = job
    if wake then
        local ok, err = pcall(wake, job.owner)
        if not ok then print("[fork-completion] wake failed: " .. tostring(err)) end
    end
end

function M.set_wake(fn)
    local previous = wake
    wake = fn
    return previous
end

function M.register(owner, fork_thread_id, config)
    if type(owner) ~= "table" or type(fork_thread_id) ~= "string" or fork_thread_id == "" then
        return nil
    end
    local job = {
        fork_thread_id = fork_thread_id,
        owner = {user_id=owner.user_id, slug=owner.slug, thread_id=owner.thread_id or "main"},
        config = copy_config(config),
    }
    jobs[fork_thread_id] = job
    return job
end

function M.completed(job)
    if type(job) ~= "table" or job.cancelled then return end
    job.done = true
    enqueue(job)
end

function M.resume_config(user_id, slug, thread_id)
    local queue = pending[key({user_id=user_id, slug=slug, thread_id=thread_id})]
    for _, job in ipairs(queue or {}) do
        if not job.cancelled and job.config then return copy_config(job.config) end
    end
    return nil, "no pending fork completion"
end

function M.has(user_id, slug, thread_id)
    return pending[key({user_id=user_id, slug=slug, thread_id=thread_id})] ~= nil
end

function M.cancel(fork_thread_id)
    local job = jobs[fork_thread_id]
    if not job then return false end
    job.cancelled = true
    remove_job(job)
    return true
end

function M.clear(user_id, slug, thread_id)
    local prefix = tostring(user_id) .. ":" .. slug .. ":"
    local exact = thread_id and key({user_id=user_id, slug=slug, thread_id=thread_id})
    for k in pairs(pending) do
        if k == exact or (not exact and k:sub(1, #prefix) == prefix) then pending[k] = nil end
    end
    for tid, job in pairs(jobs) do
        local k = key(job.owner)
        if k == exact or (not exact and k:sub(1, #prefix) == prefix) then
            job.cancelled = true
            jobs[tid] = nil
        end
    end
end

local function result_for(ch, fork_thread_id, auto_notified)
    local msgs = ch:load_for_ai(fork_thread_id) or {}
    local source_tip = auto_notified
        and "This fork result was automatically injected by the system after fork completion. It was not requested by the main agent. Do not claim that you called fork_result. After processing this result, call fork with action=delete and this thread_id to remove the completed temporary fork."
        or "This fork result was returned by an explicit fork_result request."
    for i = #msgs, 1, -1 do
        local msg = msgs[i]
        if msg and msg.role == "assistant" and type(msg.content) == "string"
            and msg.content ~= "" and not (msg.tool_calls and #msg.tool_calls > 0) then
            return {
                ok=true,
                thread_id=fork_thread_id,
                content=msg.content,
                auto_notified=auto_notified == true,
                notification_source=auto_notified and "fork_completion" or "explicit_fork_result",
                cleanup_required=auto_notified == true,
                tip=source_tip,
            }
        end
    end
    return {
        ok=true,
        pending=true,
        thread_id=fork_thread_id,
        auto_notified=auto_notified == true,
        notification_source=auto_notified and "fork_completion" or "explicit_fork_result",
        cleanup_required=auto_notified == true,
        hint="fork completed without a final assistant message",
        tip=source_tip,
    }
end

function M.take_result(user_id, slug, thread_id, fork_thread_id, ch)
    local job = jobs[fork_thread_id]
    if not job or key(job.owner) ~= key({user_id=user_id, slug=slug, thread_id=thread_id})
        or not job.done then return nil end
    local result = result_for(ch, fork_thread_id, false)
    job.satisfied = true
    remove_job(job)
    return result
end

function M.drain(user_id, slug, thread_id, messages, ch, persist, emit)
    local sk = key({user_id=user_id, slug=slug, thread_id=thread_id})
    local queue = pending[sk]
    if not queue then return false end
    pending[sk] = nil
    local injected = false
    for index, job in ipairs(queue) do
        if not job.cancelled and not job.satisfied then
            sequence = sequence + 1
            local call_id = "fork_result_" .. epoch .. "_" .. tostring(sequence)
            local arguments = json.encode({
                action="result",
                thread_id=job.fork_thread_id,
                auto_notified=true,
            })
            local result = json.encode(result_for(ch, job.fork_thread_id, true))
            local assistant = {role="assistant", tool_calls=json.array({{
                id=call_id, type="function", ["function"]={name="fork", arguments=arguments},
            }})}
            local tool = {role="tool", name="fork", tool_call_id=call_id, content=result}
            local ok, err = pcall(persist, assistant, tool)
            if not ok then
                local remaining = {}
                for i = index, #queue do remaining[#remaining + 1] = queue[i] end
                for _, later in ipairs(pending[sk] or {}) do remaining[#remaining + 1] = later end
                pending[sk] = remaining
                error(err, 0)
            end
            job.satisfied = true
            jobs[job.fork_thread_id] = nil
            messages[#messages + 1] = assistant
            messages[#messages + 1] = tool
            injected = true
            if emit then
                pcall(emit, {type="tool_call", name="fork", arguments=arguments, id=call_id})
                pcall(emit, {type="tool_result", name="fork", id=call_id, tool_call_id=call_id, content=result})
            end
        end
    end
    return injected
end

return M
