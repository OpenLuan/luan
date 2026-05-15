-- background_process.lua: bounded previews and private disk-spooled raw logs.
-- Jobs outlive the requesting turn, not the application process.
local fan = require "fan"
local wait_poll = require "wait_poll"
local json = require "fan.json"
local processes = require "process_manager"
local M = {}
local jobs = {}
local notify
local policy = require "background_process_config"

local function matches(job, user_id, slug)
    return tostring(job.owner.user_id) == tostring(user_id) and job.owner.slug == slug
end

local function expire(job)
    job.expired = true
    jobs[job.id] = nil
    require("process_completion").forget(job.id)
    if job.raw then
        for _, target in pairs(job.raw) do
            if target.file then pcall(target.file.close, target.file); target.file = nil end
        end
    end
end

local function prune()
    local limits = policy.get()
    local finished = {}
    local now = fan.gettime()
    for id, job in pairs(jobs) do
        if job.state.done and not job.finished_at then job.finished_at = job.state.finished_at or now end
        if job.finished_at then
            if now - job.finished_at >= limits.retain_seconds then expire(job)
            else finished[#finished + 1] = job end
        end
    end
    table.sort(finished, function(a, b) return a.finished_at < b.finished_at end)
    for i = 1, #finished - limits.max_finished do expire(finished[i]) end
end

local function row(job, output)
    local state = job.state
    local status = "running"
    if state.done then
        if state.killed then status = "killed"
        elseif state.timed_out then status = "timed_out"
        elseif state.exit_code == 0 then status = "completed"
        else status = "failed" end
    end
    local finished_at = job.finished_at or (state.done and (state.finished_at or fan.gettime()) or nil)
    local out = {
        id = job.id, status = status, owner = job.owner, command = job.command,
        cwd = job.cwd, started_at = state.started_at, finished_at = finished_at,
        timeout_ms = job.timeout_ms, timeout_enabled = job.timeout_ms > 0,
        deadline_at = job.deadline_at,
        exit_code = state.exit_code, timed_out = state.timed_out == true,
        killed = state.killed == true, truncated = state.truncated == true,
        cancelled = state.cancelled == true, close_reason = state.close_reason,
        termination_source = state.termination_source or (state.timed_out and "timeout")
            or (state.cancelled and "cancelled") or state.close_reason,
        terminated_by_user_id = state.terminated_by_user_id,
        full_log_available = job.raw ~= nil and job.raw.stdout.file ~= nil and job.raw.stderr.file ~= nil
            and not job.raw.stdout.error and not job.raw.stderr.error,
        duration_ms = math.floor(((finished_at or fan.gettime()) - state.started_at) * 1000),
    }
    if output then
        out.stdout = table.concat(state.stdout)
        out.stderr = table.concat(state.stderr)
    end
    return out
end

function M.list(user_id, slug, include_finished, limit)
    prune()
    local out = json.array()
    for _, job in pairs(jobs) do
        if matches(job, user_id, slug) and (include_finished or not job.state.done) then
            out[#out + 1] = row(job, false)
        end
    end
    local count = tonumber(limit)
    if count then
        table.sort(out, function(a, b)
            local a_running = a.status == "running"
            local b_running = b.status == "running"
            if a_running ~= b_running then return a_running end
            if a.started_at ~= b.started_at then return a.started_at > b.started_at end
            return a.id > b.id
        end)
        if count >= 0 and count < #out then
            for i = #out, count + 1, -1 do out[i] = nil end
        end
    else
        table.sort(out, function(a, b) return a.id < b.id end)
    end
    return out
end

local function publish(job)
    if job.state.done and not job.completion_notified and not job.foreground
        and job.owner.background == true then
        job.completion_notified = true
        require("process_completion").completed(row(job, false))
    end
    if notify then
        local ok, err = pcall(notify, job.owner.user_id, job.owner.slug, M.list(job.owner.user_id, job.owner.slug))
        if not ok then print("[background-process] update failed: " .. tostring(err)) end
    end
end

function M.set_notifier(fn)
    local previous = notify
    notify = fn
    return previous
end

-- Log listeners are connection-local, never part of chat history or the slug bus.
-- Byte offsets and Base64 preserve arbitrary output and split UTF-8 characters.
-- Do not scan an unbounded raw log to find a line tail: one huge line can
-- otherwise block the WebSocket handler before the first frame is sent.
local TAIL_SCAN_LIMIT = 8 * 1024 * 1024
local function tail_offset(target, line_limit)
    if line_limit == nil or line_limit <= 0 or target.size == 0 then return 0, false end
    local position = target.size
    local scan_start = math.max(0, target.size - TAIL_SCAN_LIMIT)
    local newline_count = 0
    while position > scan_start do
        local count = math.min(32768, position - scan_start)
        position = position - count
        if not target.file:seek("set", position) then return scan_start, true end
        local chunk = target.file:read(count)
        if not chunk or #chunk ~= count then return scan_start, true end
        local chunk_newlines = 0
        for _ in chunk:gmatch("\n") do chunk_newlines = chunk_newlines + 1 end
        local target_index = newline_count + chunk_newlines - line_limit
        if target_index > 0 then
            local seen = 0
            for index in chunk:gmatch("()\n") do
                seen = seen + 1
                if seen == target_index then return position + index, false end
            end
        end
        newline_count = newline_count + chunk_newlines
    end
    return scan_start, target.size > TAIL_SCAN_LIMIT
end

local function send_log(job, listener, reset)
    local function fail(code)
        pcall(listener.send, {type = "process_log_error", id = job.id,
            subscription_id = listener.subscription_id, error = code})
        return false
    end
    if job.expired then return fail("not_found") end
    local state = job.state
    if listener.full then
        local raw = job.raw
        if not raw or not raw.stdout.file or not raw.stderr.file or raw.stdout.error or raw.stderr.error then
            return fail("full_log_unavailable")
        end
        local out_offset = reset and (listener.tail and listener.stdout_offset or 0) or listener.stdout_offset
        local err_offset = reset and (listener.tail and listener.stderr_offset or 0) or listener.stderr_offset
        local function read(target, offset)
            local ok, data = pcall(function()
                if not target.file:seek("set", offset) then return nil end
                if offset >= target.size then return "" end
                local count = math.min(32768, target.size - offset)
                local data = target.file:read(count)
                if not data or #data ~= count then return nil end
                return data
            end)
            if not ok or not data then target.error = true; return nil end
            return data
        end
        local stdout, stderr = read(raw.stdout, out_offset), read(raw.stderr, err_offset)
        if not stdout or not stderr then return fail("full_log_unavailable") end
        local complete = state.done and out_offset + #stdout >= raw.stdout.size and err_offset + #stderr >= raw.stderr.size
        if not reset and #stdout == 0 and #stderr == 0 and complete == listener.done then return true end
        listener.stdout_offset, listener.stderr_offset = out_offset + #stdout, err_offset + #stderr
        listener.done = complete
        local ok, sent = pcall(listener.send, {
            type = "process_log", slug = job.owner.slug, id = job.id, subscription_id = listener.subscription_id,
            reset = reset == true, full = true, complete = complete, tail = listener.tail ~= nil,
            tail_limited = listener.tail_limited == true,
            stdout_offset = out_offset, stderr_offset = err_offset,
            stdout_b64 = require("base64").encode(stdout), stderr_b64 = require("base64").encode(stderr),
            process = row(job, false),
        })
        return ok and sent ~= false
    end
    local stdout_size, stderr_size = state.stdout_size, state.stderr_size
    if not reset and stdout_size == listener.stdout_offset and stderr_size == listener.stderr_offset
        and state.done == listener.done and state.truncated == listener.truncated then return true end
    local stdout, stderr = table.concat(state.stdout), table.concat(state.stderr)
    local stdout_offset = reset and 0 or listener.stdout_offset
    local stderr_offset = reset and 0 or listener.stderr_offset
    local event = {
        type = "process_log", slug = job.owner.slug, id = job.id,
        subscription_id = listener.subscription_id, reset = reset == true,
        stdout_offset = stdout_offset, stderr_offset = stderr_offset,
        stdout_b64 = require("base64").encode(stdout:sub(stdout_offset + 1)),
        stderr_b64 = require("base64").encode(stderr:sub(stderr_offset + 1)),
        process = row(job, false),
    }
    listener.stdout_offset, listener.stderr_offset = stdout_size, stderr_size
    listener.done, listener.truncated = state.done, state.truncated
    local ok, sent = pcall(listener.send, event)
    return ok and sent ~= false
end

function M.subscribe_log(user_id, slug, id, subscription_id, send, full)
    prune()
    local job = jobs[tonumber(id)]
    if not job or not matches(job, user_id, slug) then return nil, "not_found" end
    local listener = {subscription_id = subscription_id, send = send, stdout_offset = 0, stderr_offset = 0, full = full == true}
    if type(full) == "table" then
        listener.full = true
        listener.tail = math.min(300, math.max(1, math.floor(tonumber(full.tail) or 300)))
    end
    if listener.tail and job.raw then
        local stdout_limited, stderr_limited
        listener.stdout_offset, stdout_limited = tail_offset(job.raw.stdout, listener.tail)
        listener.stderr_offset, stderr_limited = tail_offset(job.raw.stderr, listener.tail)
        listener.tail_limited = stdout_limited or stderr_limited
    end
    if not send_log(job, listener, true) then return nil, "disconnected" end
    -- One writer per subscription. A slow socket must never delay timeout checks.
    -- Read bounded preview memory or small raw-file chunks; never queue a
    -- second full copy of the output for each connected viewer.
    if not listener.done then
        job.listeners[listener] = true
        coroutine.wrap(function()
            while job.listeners[listener] do
                wait_poll.pause()
                if not job.listeners[listener] then break end
                if not send_log(job, listener, false) or listener.done then
                    job.listeners[listener] = nil
                end
            end
        end)()
    end
    return function() job.listeners[listener] = nil end
end

function M.stream_log(user_id, slug, id, emit)
    prune()
    local job = jobs[tonumber(id)]
    if not job or not matches(job, user_id, slug) then return nil, "not_found" end
    local raw = job.raw
    if not raw or not raw.stdout.file or not raw.stderr.file or raw.stdout.error or raw.stderr.error then
        return nil, "full_log_unavailable"
    end
    local function stream(name, target)
        local ok = pcall(function()
            if not target.file:seek("set", 0) then error("seek failed") end
            local remaining = target.size
            while remaining > 0 do
                local chunk = target.file:read(math.min(32768, remaining))
                if not chunk or #chunk == 0 then error("read failed") end
                emit(name, chunk)
                remaining = remaining - #chunk
            end
        end)
        return ok
    end
    if not stream("stdout", raw.stdout) then return nil, "full_log_unavailable" end
    if not stream("stderr", raw.stderr) then return nil, "full_log_unavailable" end
    return true
end

function M.start(opts)
    prune()
    local owner = opts.owner
    if type(owner) ~= "table" or not owner.user_id or type(owner.slug) ~= "string" or owner.slug == "" then
        return nil, "background process requires user and slug"
    end
    local total, user, slug = 0, 0, 0
    for _, job in pairs(jobs) do
        if not job.state.done then
            total = total + 1
            if tostring(job.owner.user_id) == tostring(owner.user_id) then
                user = user + 1
                if job.owner.slug == owner.slug then slug = slug + 1 end
            end
        end
    end
    local limits = policy.get()
    if total >= limits.max_active or user >= limits.max_user_active or slug >= limits.max_slug_active then
        return nil, "background process limit reached"
    end
    -- Copy options so callers cannot bypass policy or mutate a running job.
    local spawn_opts = {}
    for key, value in pairs(opts) do spawn_opts[key] = value end
    local timeout_ms = opts.timeout_ms
    if timeout_ms == nil then timeout_ms = (opts.timeout == nil and 0 or tonumber(opts.timeout) or -1) * 1000 end
    if type(timeout_ms) ~= "number" or timeout_ms ~= timeout_ms or timeout_ms < 0 or timeout_ms == math.huge then
        return nil, "invalid timeout"
    end
    local timeout = timeout_ms / 1000
    if fan.gettime() + timeout == math.huge then return nil, "invalid timeout" end
    -- Zero means no deadline; caller-specified durations are never clamped.
    spawn_opts.timeout = timeout
    if opts.foreground == true then
        -- Foreground tool results must not inherit the background preview cap.
        -- The caller still supplies an explicit bounded capture_limit.
        spawn_opts.capture_limit = math.max(0, tonumber(opts.capture_limit) or limits.capture_limit_bytes)
    else
        spawn_opts.capture_limit = math.min(limits.capture_limit_bytes,
            math.max(0, tonumber(opts.capture_limit) or limits.capture_limit_bytes))
    end
    -- Full logs must capture stderr even when callers omit or disable preview capture.
    spawn_opts.capture_stderr = true
    spawn_opts.is_cancelled = opts.foreground == true and opts.is_cancelled or nil
    spawn_opts.process_group = true
    -- Observe the deadline on natural exit too: the event loop may deliver
    -- completion before a delayed timeout monitor gets another turn.
    local ondisconnected = spawn_opts.ondisconnected
    spawn_opts.ondisconnected = function(msg, code, state)
        state.finished_at = fan.gettime()
        if timeout > 0 and state.finished_at >= state.started_at + timeout and not state.killed then
            state.timed_out = true
        end
        if ondisconnected then ondisconnected(msg, code, state) end
    end
    -- Full raw output is spooled to anonymous files, never exposed by path.
    -- Capture callbacks still run after the bounded in-memory preview fills.
    local function raw_target()
        local ok, file = pcall(io.tmpfile)
        return {file = ok and file or nil, size = 0, error = not ok or not file}
    end
    local raw = {stdout = raw_target(), stderr = raw_target()}
    local function spool(stream, callback)
        return function(data, state)
            local target = raw[stream]
            if type(data) == "string" and #data > 0 and not target.error then
                local ok, written = pcall(function()
                    if not target.file:seek("set", target.size) then return false end
                    if not target.file:write(data) then return false end
                    return target.file:flush()
                end)
                if ok and written then target.size = target.size + #data else target.error = true end
            end
            if callback then callback(data, state) end
        end
    end
    spawn_opts.onread = spool("stdout", spawn_opts.onread)
    spawn_opts.onstderr = spool("stderr", spawn_opts.onstderr)
    opts = spawn_opts
    local state, err = processes.spawn(opts)
    if not state then
        for _, target in pairs(raw) do if target.file then pcall(target.file.close, target.file) end end
        return nil, err
    end
    local safe_owner = {
        kind = (owner.kind == "ssh" or owner.kind == "git") and owner.kind or "bash",
        user_id = owner.user_id, slug = owner.slug,
        background = owner.background == true,
    }
    local command = opts.display_command
    if type(command) ~= "string" then
        command = type(opts.command) == "table" and table.concat(opts.command, " ") or tostring(opts.command or "")
    end
    command = command:gsub("%s+", " ")
    if #command > 1024 then command = require("utf8_util").truncate(command, 1024) .. "…" end
    local job = {
        id = state.id, owner = safe_owner, internal_owner = owner, state = state, command = command, cwd = opts.cwd,
        listeners = {}, raw = raw,
        foreground = opts.foreground == true,
        is_cancelled = opts.foreground == true and opts.is_cancelled or nil,
        timeout_ms = timeout_ms,
        deadline_at = timeout > 0 and state.started_at + timeout or nil,
    }
    jobs[job.id] = job
    if not job.foreground and job.owner.background == true then
        require("process_completion").register({id = job.id, owner = job.internal_owner, foreground = false})
    end
    local deadline = job.deadline_at
    pcall(function() if state.proc then state.proc:close_stdin() end end)
    publish(job)
    coroutine.wrap(function()
        local ok_watch, watch_err = pcall(function()
            while not state.done do
                if job.is_cancelled then
                    local ok_cancelled, cancelled = pcall(job.is_cancelled)
                    if ok_cancelled and cancelled then
                        state.cancelled = true
                        processes.close(state, "cancelled")
                        break
                    end
                end
                local remaining = deadline and deadline - fan.gettime() or nil
                if remaining and remaining <= 0 then
                    state.timed_out = true
                    processes.close(state, "timeout")
                    break
                end
                if state.close_requested then
                    processes.close(state, state.close_requested)
                    break
                end
                wait_poll.pause(deadline)
            end
        end)
        if not ok_watch then
            processes.close(state, "monitor_error")
            print("[background-process] monitor failed: " .. tostring(watch_err))
        end
        if not job.finish_notified then
            job.finished_at = job.finished_at or state.finished_at or fan.gettime()
            job.finish_notified = true
            publish(job)
        end
        prune()
    end)()
    return row(job, false)
end

function M.wait(job)
    if type(job) ~= "table" then return nil, "invalid background process" end
    if type(job.state) ~= "table" and job.id ~= nil then
        job = jobs[tonumber(job.id)]
    end
    if type(job) ~= "table" or type(job.state) ~= "table" then return nil, "invalid background process" end
    local state = job.state
    while not state.done do wait_poll.pause() end
    local result = row(job, true)
    result.cancelled = state.cancelled == true
    result.disconnect = state.disconnect
    result.close_reason = state.close_reason
    result.duration_ms = math.floor(((job.finished_at or state.finished_at or fan.gettime()) - state.started_at) * 1000 + 0.5)
    return result
end

-- Existing callers keep output; status polling can skip assembling captured streams.
function M.get(user_id, slug, id, include_output)
    prune()
    local job = jobs[tonumber(id)]
    if not job or not matches(job, user_id, slug) then return nil, "background process not found" end
    return row(job, include_output ~= false)
end

-- Runtime-global administrative methods. Callers must enforce root/scopes.
local function global_row(job)
    local out = row(job, false)
    out.stdout_bytes = job.raw and job.raw.stdout.size or 0
    out.stderr_bytes = job.raw and job.raw.stderr.size or 0
    out.log_complete = job.state.done == true
    return out
end

function M.list_global()
    prune()
    local out = json.array()
    for _, job in pairs(jobs) do out[#out + 1] = global_row(job) end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

function M.get_global(id)
    prune()
    local job = jobs[tonumber(id)]
    if not job then return nil, "not_found" end
    return global_row(job)
end

function M.kill_global(id, termination)
    prune()
    local job = jobs[tonumber(id)]
    if not job then return nil, "not_found" end
    if job.state.done then return nil, "already_ended" end
    if not processes.close_by_id(job.id, "root_global_kill", termination) then return nil, "already_ended" end
    return global_row(job)
end

function M.read_global_log(id, stream, offset, limit)
    prune()
    local job = jobs[tonumber(id)]
    if not job then return nil, "not_found" end
    if stream ~= "stdout" and stream ~= "stderr" then return nil, "invalid_stream" end
    if type(offset) ~= "number" or offset < 0 or offset % 1 ~= 0
        or type(limit) ~= "number" or limit < 1 or limit > 65536 or limit % 1 ~= 0 then
        return nil, "invalid_range"
    end
    local target = job.raw and job.raw[stream]
    if not target or not target.file or target.error then return nil, "full_log_unavailable" end
    local size = target.size
    if offset > size then return nil, "offset_out_of_range" end
    local count = math.min(limit, size - offset)
    local ok, data = pcall(function()
        assert(target.file:seek("set", offset), "seek failed")
        if count == 0 then return "" end
        local chunk = target.file:read(count)
        assert(chunk and #chunk == count, "read failed")
        return chunk
    end)
    if not ok then return nil, "full_log_unavailable" end
    return {id = job.id, owner = job.owner, stream = stream, offset = offset,
        next_offset = offset + #data, total_bytes = size, bytes = #data,
        data_b64 = require("base64").encode(data), encoding = "base64",
        eof = offset + #data == size, log_complete = job.state.done == true}
end

-- Export immutable, workspace-readable snapshots without materializing full logs in RAM.
-- The caller supplies its authenticated workspace, never a tool argument path.
function M.export_logs(user_id, slug, id, base)
    prune()
    local job = jobs[tonumber(id)]
    if not job or not matches(job, user_id, slug) then return nil, "background process not found" end
    if not row(job, false).full_log_available then return nil, "full_log_unavailable" end
    if type(base) ~= "string" or base == "" then return nil, "log_export_failed" end
    local fs, lfs = require("fs_utils"), require("lfs")
    local tmp = fs.ensure_tmp_dir(base)
    if not tmp then return nil, "log_export_failed" end
    local relative, directory
    for _ = 1, 10 do
        relative = "tmp/process_" .. tostring(job.id) .. "_" .. tostring(os.time()) .. "_" .. tostring(math.random(999999999))
        directory = base .. "/" .. relative
        if lfs.mkdir(directory) then break end
        directory = nil
    end
    if not directory then return nil, "log_export_failed" end
    local out = row(job, false)
    local ok = true
    for _, stream in ipairs({"stdout", "stderr"}) do
        local target = job.raw[stream]
        local size = target.size
        -- Omit empty stderr so consumers do not spend a tool call reading it.
        if stream ~= "stderr" or size > 0 then
            local filename = directory .. "/" .. stream .. ".log"
            local opened, file = pcall(io.open, filename, "wb")
            if not opened then file = nil end
            local copied = file and pcall(function()
                assert(target.file:seek("set", 0))
                local offset = 0
                while offset < size do
                    local count = math.min(32768, size - offset)
                    local data = target.file:read(count)
                    assert(data and #data == count)
                    assert(file:write(data))
                    offset = offset + count
                end
                assert(file:flush())
            end)
            local close_ok, closed = pcall(function() return file and file:close() end)
            if not copied or not close_ok or not closed then ok = false; break end
            out[stream .. "_path"] = relative .. "/" .. stream .. ".log"
            out[stream .. "_bytes"] = size
        else
            out.stderr_note = "no stderr"
        end
    end
    if not ok then
        os.remove(directory .. "/stdout.log")
        os.remove(directory .. "/stderr.log")
        lfs.rmdir(directory)
        return nil, "log_export_failed"
    end
    out.log_snapshot = true
    out.log_complete = job.state.done == true
    out.hint = "Read the returned log paths with read_file (line ranges) or search with grep. Empty stderr is omitted. Logs are raw byte snapshots at get time; call process get again for newer output while running."
    return out
end

function M.kill(user_id, slug, id, termination)
    local job = jobs[tonumber(id)]
    if not job or not matches(job, user_id, slug) then return nil, "background process not found" end
    if job.state.done then return nil, "background process already ended" end
    if not processes.close_by_id(job.id, "background_kill", termination) then
        return nil, "background process already ended"
    end
    job.finished_at = job.finished_at or fan.gettime()
    job.finish_notified = true
    publish(job)
    return row(job, false)
end

return M
