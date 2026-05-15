-- process_manager.lua: shared lifecycle for one-shot external processes.

local fan = require "fan"
local wait_poll = require "wait_poll"
local popen = require "fan.popen"
local json = require "fan.json"

local M = {}
local active = {}
local next_id = 0

local function append_limited(state, field, size_field, truncated_field, data, limit)
    if type(data) ~= "string" or data == "" or state[truncated_field] then return end
    local size = state[size_field]
    if not limit then
        state[field][#state[field] + 1] = data
        state[size_field] = size + #data
        return
    end
    local room = limit - size
    if room <= 0 then
        state[truncated_field] = true
        state.truncated = true
        return
    end
    if #data > room then
        state[field][#state[field] + 1] = data:sub(1, room)
        state[size_field] = limit
        state[truncated_field] = true
        state.truncated = true
    else
        state[field][#state[field] + 1] = data
        state[size_field] = size + #data
    end
end

-- close_process(state, reason, opts?)
-- opts.killed marks explicit termination; opts.termination records trusted caller provenance.
-- Timeouts / cancellation / truncation keep separate flags and no user attribution.
local function close_process(state, reason, opts)
    if state.closed then return end
    state.closed = true
    state.done = true
    state.close_reason = reason
    if opts and opts.killed then
        state.killed = true
        local termination = opts.termination
        state.termination_source = type(termination) == "table" and termination.source or "unknown"
        state.terminated_by_user_id = type(termination) == "table" and termination.user_id or nil
    end
    local proc = state.proc
    state.proc = nil
    if proc then pcall(function() proc:close() end) end
    if state.flush_output then state.flush_output() end
    active[state.id] = nil
    local on_kill = state.on_kill
    state.on_kill = nil
    if opts and opts.killed and on_kill then pcall(on_kill, state) end
end

function M.spawn(opts)
    opts = opts or {}
    next_id = next_id + 1
    local state = {
        id = next_id,
        owner = opts.owner,
        command = type(opts.command) == "table" and table.concat(opts.command, " ") or opts.command,
        on_kill = opts.on_kill,
        cwd = opts.cwd,
        started_at = fan.gettime(),
        done = false,
        closed = false,
        exit_code = nil,
        disconnect = nil,
        stdout = {},
        stderr = {},
        stdout_size = 0,
        stderr_size = 0,
        truncated = false,
    }
    local limit = tonumber(opts.capture_limit)
    if limit and limit < 0 then limit = 0 end

    local function deliver(stream, data, final)
        if opts.output_filter then
            local ok, filtered = pcall(opts.output_filter, stream, data, final == true)
            if not ok or type(filtered) ~= "string" then
                state.close_requested = "output_filter_error"
                return
            end
            data = filtered
        end
        append_limited(state, stream, stream .. "_size", stream .. "_truncated", data, limit)
        if state[stream .. "_truncated"] and opts.close_on_truncate then state.close_requested = "truncated" end
        local callback
        if stream == "stdout" then callback = opts.onread else callback = opts.onstderr end
        if callback then pcall(callback, data, state) end
    end

    if opts.output_filter then
        state.flush_output = function()
            if state.output_flushed then return end
            state.output_flushed = true
            deliver("stdout", "", true)
            deliver("stderr", "", true)
        end
    end
    local proc, spawn_err = popen.spawn({
        command = opts.command,
        env = opts.env,
        clear_env = opts.clear_env == true,
        capture_stderr = opts.capture_stderr == true,
        process_group = opts.process_group == true,
        onread = function(data) deliver("stdout", data) end,
        onstderr = function(data) deliver("stderr", data) end,
        ondisconnected = function(msg, code)
            if state.flush_output then state.flush_output() end
            state.exit_code = code
            state.disconnect = msg
            close_process(state, "disconnected")
            if opts.ondisconnected then pcall(opts.ondisconnected, msg, code, state) end
        end,
    })
    if not proc then return nil, spawn_err end
    state.proc = proc
    active[state.id] = state
    return state
end

function M.close(state, reason)
    if not state then return false end
    close_process(state, reason or "closed")
    return true
end

-- Optional timeout grace is used by transfers that must save partial data.
-- Signal the owned leader while pipes remain open; normal callbacks can finish
-- cleanup. All other callers keep the immediate close policy.
local function timeout_process(state, opts)
    state.timed_out = true
    local grace = tonumber(opts.timeout_grace) or 0
    if grace > 0 and type(opts.on_timeout) == "function" and state.proc then
        grace = math.min(grace, 5)
        local ok, signaled = pcall(opts.on_timeout, state.proc)
        if ok and signaled then
            local deadline = fan.gettime() + grace
            while not state.done and fan.gettime() < deadline do wait_poll.pause(deadline) end
        end
    end
    close_process(state, "timeout")
end

function M.run(opts)
    opts = opts or {}
    local state, spawn_err = M.spawn(opts)
    if not state then return nil, "spawn failed: " .. tostring(spawn_err) end

    local timeout = tonumber(opts.timeout) or 120
    if timeout < 0.1 then timeout = 0.1 end
    local deadline = fan.gettime() + timeout

    if type(opts.stdin) == "string" and opts.stdin ~= "" then
        local offset = 1
        while offset <= #opts.stdin do
            if type(opts.is_cancelled) == "function" then
                local ok, cancelled = pcall(opts.is_cancelled)
                if ok and cancelled then
                    close_process(state, "cancelled")
                    state.cancelled = true
                    break
                end
            end
            local written, write_err = state.proc:send(opts.stdin:sub(offset))
            if written == nil then
                close_process(state, "stdin_error")
                return nil, "stdin write failed: " .. tostring(write_err)
            end
            if written > 0 then
                offset = offset + written
            else
                if fan.gettime() >= deadline then
                    timeout_process(state, opts)
                    break
                end
                wait_poll.pause(deadline)
            end
        end
    end
    pcall(function() state.proc:close_stdin() end)
    while not state.done do
        if state.close_requested then
            close_process(state, state.close_requested)
            break
        end
        if type(opts.is_cancelled) == "function" then
            local ok, cancelled = pcall(opts.is_cancelled)
            if ok and cancelled then
                close_process(state, "cancelled")
                state.cancelled = true
                break
            end
        end
        if fan.gettime() >= deadline then
            timeout_process(state, opts)
            break
        end
        wait_poll.pause(deadline)
    end

    active[state.id] = nil
    return {
        stdout = table.concat(state.stdout),
        stderr = table.concat(state.stderr),
        exit_code = state.exit_code,
        timed_out = state.timed_out == true,
        cancelled = state.cancelled == true,
        -- Set when close_by_id / close_by_tool_call_id / close_all terminated
        -- this process (distinct from cancelled = cooperative is_cancelled()
        -- and timed_out = deadline elapsed). Tool handlers translate this into
        -- an explicit error so the AI sees "the operator killed this call".
        killed = state.killed == true,
        truncated = state.truncated == true,
        close_reason = state.close_reason,
        termination_source = state.termination_source or (state.timed_out and "timeout")
            or (state.cancelled and "cancelled") or state.close_reason,
        terminated_by_user_id = state.terminated_by_user_id,
        disconnect = state.disconnect,
        duration_ms = math.floor((fan.gettime() - state.started_at) * 1000 + 0.5),
    }
end

function M.list()
    local out = json.array()
    for id, state in pairs(active) do
        local pid = nil
        if state.proc and state.proc.getpid then
            local ok, value = pcall(function() return state.proc:getpid() end)
            if ok then pid = value end
        end
        out[#out + 1] = {
            id = id,
            owner = state.owner,
            pid = pid,
            started_at = state.started_at,
            done = state.done,
            status = "running", command = state.command, cwd = state.cwd,
            stdout_bytes = state.stdout_size, stderr_bytes = state.stderr_size,
            full_log_available = false,
        }
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

-- All three close_by_* helpers are admin-initiated terminations (root-only
-- HTTP endpoints or the tool-cell right-click menu), so they mark the process
-- as `killed` and run() reports it upstream. Internal terminations (timeout,
-- cancellation, close_on_truncate) go through close_process directly and stay
-- distinct.
function M.close_by_id(id, reason, termination)
    id = tonumber(id)
    if not id then return false end
    local state = active[id]
    if not state then return false end
    close_process(state, reason or "closed", { killed = true, termination = termination })
    return true
end

-- Terminate all active processes whose owner.tool_call_id matches the given id.
-- Multiple matches are possible in principle (retries / parallel), so we close
-- every one. Returns the count of processes terminated.
function M.close_by_tool_call_id(tool_call_id, reason, termination)
    if type(tool_call_id) ~= "string" or tool_call_id == "" then return 0 end
    local pending = {}
    for _, state in pairs(active) do
        local owner = state.owner
        if type(owner) == "table" and owner.tool_call_id == tool_call_id then
            pending[#pending + 1] = state
        end
    end
    for _, state in ipairs(pending) do
        close_process(state, reason or "tool_call_kill", { killed = true, termination = termination })
    end
    return #pending
end

function M.close_all(reason, termination)
    local pending = {}
    for _, state in pairs(active) do pending[#pending + 1] = state end
    for _, state in ipairs(pending) do
        close_process(state, reason or "shutdown", { killed = true, termination = termination })
    end
    return #pending
end

return M
