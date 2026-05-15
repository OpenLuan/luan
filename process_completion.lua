-- Background completion queue; delivers ordinary process get tool pairs.
local json = require "fan.json"
local M = {}
local pending = {}
local jobs = {}
local wake
local sequence = 0
local epoch = tostring(require("fan").gettime()):gsub("%W", "")

local function key(owner)
    return tostring(owner.user_id) .. ":" .. owner.slug .. ":" .. (owner.thread_id or "main")
end

local function enqueue(job)
    if not job.done or not job.armed or job.queued or job.cancelled or job.satisfied
        or (job.waiters and job.waiters > 0) then return end
    job.queued = true
    local sk = key(job.owner)
    pending[sk] = pending[sk] or {}
    pending[sk][#pending[sk] + 1] = job
    if wake then
        local ok, err = pcall(wake, job.owner)
        if not ok then print("[process-completion] wake failed: " .. tostring(err)) end
    end
end

function M.set_wake(fn)
    local previous = wake
    wake = fn
    return previous
end

function M.register(process)
    local owner = process.owner
    if type(owner) ~= "table" or process.foreground == true or owner.background ~= true
        or type(owner.tool_call_id) ~= "string" or owner.tool_call_id == "" then return end
    -- Keep notification eligibility independent of later caller mutations.
    jobs[process.id] = {id=process.id, owner={user_id=owner.user_id,slug=owner.slug,
        thread_id=owner.thread_id,tool_call_id=owner.tool_call_id,background=true}}
end

function M.forget(id)
    jobs[id] = nil
end

function M.arm(id)
    local job = jobs[id]
    if not job then return end
    job.armed = true
    enqueue(job)
end

local function copy_config(config)
    if type(config) ~= "table" then return nil end
    local copy = {}
    for k, v in pairs(config) do copy[k] = v end
    return copy
end

function M.arm_batch(user_id, slug, thread_id, calls, config)
    local sk = key({user_id=user_id,slug=slug,thread_id=thread_id})
    for _, job in pairs(jobs) do
        if not job.armed and not job.cancelled and key(job.owner) == sk then
            for _, tc in ipairs(calls or {}) do
                local fn = tc["function"]
                local decoded, args = pcall(json.decode, type(fn) == "table" and fn.arguments or "")
                if tc.id == job.owner.tool_call_id and type(fn) == "table" and fn.name == "bash"
                    and decoded and type(args) == "table" and args.background == true then
                    -- Private runtime state only; never expose credentials in owner/history.
                    job.config = copy_config(config)
                    M.arm(job.id)
                    break
                end
            end
        end
    end
end

function M.resume_config(user_id, slug, thread_id)
    local queue = pending[key({user_id=user_id,slug=slug,thread_id=thread_id})]
    for _, job in ipairs(queue or {}) do
        if not job.cancelled then
            if not job.config then return nil, "background launch provider configuration unavailable" end
            return copy_config(job.config)
        end
    end
    return nil, "no pending process completion"
end

function M.completed(process)
    local job = jobs[process.id]
    if not job then return end
    job.done = true
    if job.satisfied then return end
    enqueue(job)
end

function M.begin_get(id, user_id, slug, thread_id)
    local job = jobs[tonumber(id)]
    if not job or job.cancelled or job.satisfied then return nil end
    if user_id ~= nil and key(job.owner) ~= key({user_id=user_id,slug=slug,thread_id=thread_id}) then
        return nil
    end
    job.waiters = (job.waiters or 0) + 1
    return true
end

function M.end_get(id, completed)
    local job = jobs[tonumber(id)]
    if not job then return end
    job.waiters = math.max(0, (job.waiters or 1) - 1)
    if completed then
        job.satisfied = true
        job.config = nil
        job.queued = false
        local sk = key(job.owner)
        local queue = pending[sk]
        if queue then
            for i = #queue, 1, -1 do if queue[i] == job then table.remove(queue, i) end end
            if #queue == 0 then pending[sk] = nil end
        end
    elseif job.done then
        enqueue(job)
    end
end

function M.has(user_id, slug, thread_id)
    return pending[key({user_id=user_id,slug=slug,thread_id=thread_id})] ~= nil
end

-- Cancel only jobs that already exist. New tasks on the same thread still notify.
function M.clear(user_id, slug, thread_id)
    local prefix = tostring(user_id) .. ":" .. slug .. ":"
    local sk = thread_id and key({user_id=user_id,slug=slug,thread_id=thread_id})
    for k in pairs(pending) do
        if k == sk or (not sk and k:sub(1, #prefix) == prefix) then pending[k] = nil end
    end
    for _, job in pairs(jobs) do
        local k = key(job.owner)
        if k == sk or (not sk and k:sub(1, #prefix) == prefix) then
            job.cancelled = true
            job.config = nil
        end
    end
end

function M.drain(user_id, slug, thread_id, messages, persist, emit, execute)
    local sk = key({user_id=user_id,slug=slug,thread_id=thread_id})
    local queue = pending[sk]
    if not queue then return false end
    -- Detach the batch before any yielding operation; later completions form a new batch.
    pending[sk] = nil
    local injected = false
    for index, item in ipairs(queue) do
        if not item.cancelled and not item.satisfied and (item.waiters or 0) > 0 then
            -- The explicit reader owns delivery until its claim is released.
            item.queued = false
        elseif not item.cancelled and not item.satisfied then
            sequence = sequence + 1
            local call_id = "process_" .. epoch .. "_" .. tostring(sequence)
            local args = {action="get",id=item.id,wait_seconds=0}
            local arguments = json.encode(args)
            local ok, result = pcall(execute, args, {internal_completion=true})
            if not ok then result = json.encode({error=tostring(result)}) end
            if result == nil then result = json.encode({error="process get returned no result"}) end
            if type(result) ~= "string" then result = json.encode(result) end
            local assistant = {role="assistant",tool_calls=json.array({{
                id=call_id,type="function",["function"]={name="process",arguments=arguments}}})}
            local tool = {role="tool",tool_call_id=call_id,content=result}
            if persist then
                local saved, err = pcall(persist, assistant, tool)
                if not saved then
                    -- Keep undelivered items available for the next safe drain.
                    local remaining = {}
                    for i = index, #queue do remaining[#remaining + 1] = queue[i] end
                    for _, later in ipairs(pending[sk] or {}) do remaining[#remaining + 1] = later end
                    pending[sk] = remaining
                    error(err, 0)
                end
            end
            item.config = nil
            messages[#messages + 1] = assistant
            messages[#messages + 1] = tool
            injected = true
            if emit then
                pcall(emit, {type="tool_call",name="process",arguments=arguments,id=call_id})
                pcall(emit, {type="tool_result",name="process",id=call_id,tool_call_id=call_id,content=result})
            end
        end
    end
    return injected
end
return M
