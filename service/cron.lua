name = "cron"
status = "n/a"

local json = require "fan.json"
local fan = require "fan"
local http = require "http_compat"
local lfs = require "lfs"
local process_manager = require "process_manager"

local ctxpool = require "ctxpool"

local function utf8_truncate(s, max_bytes)
    if not s or #s <= max_bytes then return s end
    local pos = max_bytes
    while pos > 0 and s:byte(pos) >= 0x80 and s:byte(pos) < 0xC0 do
        pos = pos - 1
    end
    if pos > 0 and s:byte(pos) >= 0xC0 then
        pos = pos - 1
    end
    return s:sub(1, pos)
end

local function md_cell(v)
    if type(v) == "table" then
        local ok, s = pcall(json.encode, v)
        v = ok and s or "[table]"
    elseif v == nil then
        return ""
    else
        v = tostring(v)
    end
    return (v:gsub("|", "\\|"):gsub("\r?\n", " "))
end

local function format_lua_result(value)
    if type(value) ~= "table" then return tostring(value) end
    if next(value) == nil then return "(empty)" end

    -- Array of records: render as markdown table
    local n = #value
    if n > 0 and type(value[1]) == "table" then
        local keys, seen = {}, {}
        for k in pairs(value[1]) do
            if not seen[k] then seen[k] = true; table.insert(keys, k) end
        end
        local lines = {
            "| " .. table.concat(keys, " | ") .. " |",
            "| " .. string.rep("--- | ", #keys):sub(1, -2),
        }
        for i = 1, n do
            local cells = {}
            for _, k in ipairs(keys) do table.insert(cells, md_cell(value[i][k])) end
            table.insert(lines, "| " .. table.concat(cells, " | ") .. " |")
        end
        return table.concat(lines, "\n")
    end

    -- Single record / map: just json.encode
    local ok, s = pcall(json.encode, value)
    return ok and s or tostring(value)
end

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local MAX_LOGS = 50
local MAX_ITERATIONS = 50
local running = false
local user_tz_cache = require("cache_manager").new("cron.timezones", {
    label = "Cron timezone lookups", default = 256, ttl = 300,
    description = "Rebuilt from user timezone settings; scheduled jobs are preserved.",
})

local function read_json_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    if not content or #content == 0 then return nil end
    local ok, data = pcall(json.decode, content)
    if not ok then return nil end
    return data
end

local function write_json_file(path, data)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(json.encode(data))
    f:close()
    return true
end

local function read_config()
    return read_json_file(WORKSPACES .. "/.config.json") or {}
end

local function compute_tz_offset(tz)
    if not tz or tz == "" or tz == "UTC" then return 0 end
    local safe_tz = tz:gsub("[^%w/_%+-]", "")
    local run = process_manager.run({
        command = {"/bin/sh", "-c", "TZ='" .. safe_tz .. "' date '+%z' 2>/dev/null"},
        timeout = 3,
        capture_limit = 128,
        process_group = true,
        owner = {kind = "cron-timezone"},
    })
    if not run or run.timed_out or run.exit_code ~= 0 then return 0 end
    local result = (run.stdout:match("[^\r\n]+") or "")
    if not result or #result < 5 then return 0 end
    local sign = result:sub(1, 1) == "-" and -1 or 1
    local hours = tonumber(result:sub(2, 3)) or 0
    local mins = tonumber(result:sub(4, 5)) or 0
    return sign * (hours * 3600 + mins * 60)
end

local function get_user_config(uid)
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", uid)
    end)
    if not db_user or not db_user.config or db_user.config == "" then return {} end
    local ok, uc = pcall(json.decode, db_user.config)
    if not ok or type(uc) ~= "table" then return {} end
    return uc
end

local function get_user_tz_offset(uid)
    local cached = user_tz_cache:get(uid)
    if cached ~= nil then return cached end
    local uc = get_user_config(uid)
    local offset = compute_tz_offset(uc.timezone)
    user_tz_cache:set(uid, offset, nil, 300)
    return offset
end


local jobs_cache = {}
-- Internal tracking: prevents re-dispatching a job that is already running
-- (tick dedup) and supports the wall-clock timeout cancel mechanism.
local running_jobs = {}  -- key: "user_id:slug:job_id", value: {task}
local stopped_cron_jobs = {}  -- key: same rk, value: true when wall-clock limit hit

function is_running(user_id, slug, job_id)
    return running_jobs[tostring(user_id) .. ":" .. slug .. ":" .. job_id] ~= nil
end

-- Force-cleanup a job that crashed (unhandled error left running_jobs stale)
function cleanup_job(user_id, slug, job_id)
    local key = tostring(user_id) .. ":" .. slug .. ":" .. job_id
    running_jobs[key] = nil
    stopped_cron_jobs[key] = nil
end

local function cron_key(user_id, slug)
    return tostring(user_id) .. ":" .. slug
end

local function cron_file(user_id, slug)
    return WORKSPACES .. "/" .. tostring(user_id) .. "/" .. slug .. "/.cron.json"
end

local function log_file(user_id, slug)
    return WORKSPACES .. "/" .. tostring(user_id) .. "/" .. slug .. "/.cron_log.json"
end

function read_jobs(user_id, slug)
    local ck = cron_key(user_id, slug)
    if jobs_cache[ck] then return jobs_cache[ck] end
    local jobs = read_json_file(cron_file(user_id, slug)) or {}
    jobs_cache[ck] = jobs
    return jobs
end

function write_jobs(user_id, slug, jobs)
    local ck = cron_key(user_id, slug)
    if #jobs == 0 then jobs = json.array() end
    jobs_cache[ck] = jobs
    return write_json_file(cron_file(user_id, slug), jobs)
end

function invalidate_jobs(user_id, slug)
    local ck = cron_key(user_id, slug)
    jobs_cache[ck] = nil
end

-- Reserve one scheduled execution. max_runs <= 0 (or absent) means unlimited.
-- Persist before automatic dispatch so the scheduler cannot exceed the budget.
-- Manual runs bypass this reservation and do not consume scheduled executions.
function reserve_run(user_id, slug, job)
    local jobs = read_jobs(user_id, slug)
    for _, current in ipairs(jobs) do
        if current.id == job.id then
            local max_runs = tonumber(current.max_runs) or 0
            local run_count = tonumber(current.run_count) or 0
            if max_runs > 0 and run_count >= max_runs then
                current.enabled = false
                write_jobs(user_id, slug, jobs)
                return false, "execution limit reached"
            end
            current.run_count = run_count + 1
            if max_runs > 0 and current.run_count >= max_runs then
                current.enabled = false
            end
            write_jobs(user_id, slug, jobs)
            return true
        end
    end
    return false, "job not found"
end

function read_logs(user_id, slug)
    return read_json_file(log_file(user_id, slug)) or {}
end

local function append_log(user_id, slug, entry)
    local logs = read_logs(user_id, slug)
    table.insert(logs, entry)
    while #logs > MAX_LOGS do
        table.remove(logs, 1)
    end
    write_json_file(log_file(user_id, slug), logs)
end

-- Cron schedule parser: "min hour dom month dow"
local function parse_field(field, min_val, max_val)
    if field == "*" then return nil end
    local values = {}
    for part in field:gmatch("[^,]+") do
        local step_base, step = part:match("^(.+)/(%d+)$")
        if step then
            step = tonumber(step)
            local range_start, range_end
            if step_base == "*" then
                range_start, range_end = min_val, max_val
            else
                range_start, range_end = step_base:match("^(%d+)-(%d+)$")
                range_start = tonumber(range_start)
                range_end = tonumber(range_end)
            end
            if range_start and range_end then
                for i = range_start, range_end, step do
                    values[i] = true
                end
            end
        else
            local range_start, range_end = part:match("^(%d+)-(%d+)$")
            if range_start then
                for i = tonumber(range_start), tonumber(range_end) do
                    values[i] = true
                end
            else
                local num = tonumber(part)
                if num then values[num] = true end
            end
        end
    end
    if not next(values) then return nil end
    return values
end

local function matches_schedule(schedule, t, offset)
    local parts = {}
    for p in schedule:gmatch("%S+") do
        table.insert(parts, p)
    end
    if #parts ~= 5 then return false end

    local minute_set = parse_field(parts[1], 0, 59)
    local hour_set = parse_field(parts[2], 0, 23)
    local dom_set = parse_field(parts[3], 1, 31)
    local month_set = parse_field(parts[4], 1, 12)
    local dow_set = parse_field(parts[5], 0, 6)

    local time_info = os.date("!*t", t + offset)
    if minute_set and not minute_set[time_info.min] then return false end
    if hour_set and not hour_set[time_info.hour] then return false end
    if dom_set and not dom_set[time_info.day] then return false end
    if month_set and not month_set[time_info.month] then return false end
    if dow_set then
        local dow = time_info.wday - 1
        if dow == 7 then dow = 0 end
        if not dow_set[dow] then return false end
    end
    return true
end

local function calc_next_run(schedule, from_time, tz_off)
    for off = 60, 86400 * 400, 60 do
        local t = from_time + off
        if matches_schedule(schedule, t, tz_off) then
            return t - (t % 60)
        end
    end
    return from_time + 3600
end

-- Agent jobs run through the unified slug-agent runtime (agent_slug_turn.via_chat)
-- on a stable per-job fork thread ("cron_{job_id}"), the same model as IM forks.
-- This replaced the old standalone run_agent loop (compact / tool loop were a
-- parallel implementation that drifted from the unified site-agent runtime).
local slug_turn_mod = nil
local function get_slug_turn()
    if slug_turn_mod then return slug_turn_mod end
    local ok, mod = pcall(require, "agent_slug_turn")
    if ok and mod and type(mod.via_chat) == "function" then
        slug_turn_mod = mod
        return mod
    end
    print("[cron] agent_slug_turn unavailable: " .. tostring(mod))
    return nil
end

-- Run one agent job on its dedicated fork thread. via_chat persists the turn to
-- the site chat DB (thread "cron_{job_id}") and broadcasts events through the
-- default site bus. Returns (result, err).
local function run_agent_job(user_id, slug, job, config, task)
    local mod = get_slug_turn()
    if not mod then
        return nil, "agent runtime unavailable"
    end
    local result, err = mod.via_chat(user_id, slug, job.prompt or "", config, task, {
        thread_id = "cron_" .. job.id,
        skip_running_check = true,
        reopen_thread = true,
    })
    return result, err
end






local function get_internal_secret()
    local ok, service = pcall(require, "service")
    if not ok then return nil end
    local svc = service.get("site_routes")
    if not svc or not svc.get_internal_secret then return nil end
    return svc.get_internal_secret()
end

local function run_http_job(user_id, slug, job)
    local method = (job.method or "GET"):upper()
    local port = os.getenv("SERVICE_PORT") or "8080"
    local url = "http://127.0.0.1:" .. port .. "/" .. slug .. "/" .. (job.path or "")
    local methods = {GET = http.get, POST = http.post, PUT = http.put, DELETE = http.delete, HEAD = http.head}
    local fn = methods[method] or http.get
    local opts = {url = url, headers = {}, timeout = 30, cookiejar = "/dev/null"}
    local secret = get_internal_secret()
    if secret then
        opts.headers["X-Internal-Token"] = tostring(user_id) .. ":" .. secret
    end
    if job.headers and type(job.headers) == "table" then
        for k, v in pairs(job.headers) do
            if type(k) == "string" and type(v) == "string" then opts.headers[k] = v end
        end
    end
    if job.body and (method == "POST" or method == "PUT") then
        opts.body = job.body
        if not opts.headers["Content-Type"] then opts.headers["Content-Type"] = "application/json; charset=utf-8" end
    end
    local r = fn(opts)
    local resp_body = r.body or ""
    if #resp_body > 500 then resp_body = utf8_truncate(resp_body, 500) .. "..." end
    if r.error then
        return nil, "HTTP error: " .. r.error
    end
    return string.format("[%d] %s", r.responseCode or 0, resp_body)
end

function execute_job(user_id, slug, job)
    local config = read_config()
    local started_at = os.time()
    local result, err

    if job.type == "http" then
        result, err = run_http_job(user_id, slug, job)
    elseif job.type == "lua" then
        local svc = (function()
            local ok, service = pcall(require, "service")
            if not ok then return nil end
            return service.get("site_routes")
        end)()
        if not svc or not svc.run_script then
            err = "site_routes service unavailable"
        else
            local script = job.script or ""
            if script == "" then
                err = "empty script"
            else
                local results, script_err = svc.run_script(user_id, slug, script, nil, {
                    notify_cron_creator = function(message)
                        local target_slug = job.creator_slug or slug
                        local target_thread = job.creator_thread_id
                        if type(target_thread) ~= "string" or target_thread == "" then
                            return nil, "cron job has no creator thread"
                        end
                        local sessions = require("chat_session")
                        local content = "[cron " .. tostring(job.name or job.id) .. "]\n" .. message
                        local queued, queue_err = sessions.append_slug_pending(user_id, target_slug, content, target_thread)
                        if not queued then return nil, queue_err or "failed to queue creator notification" end
                        return true
                    end,
                })
                if not results then
                    err = script_err
                else
                    if results[1] ~= nil then
                        result = format_lua_result(results[1])
                    else
                        result = "ok"
                    end
                end
            end
        end
    else
        local providers = {}
        for _, p in ipairs(config.ai_providers or {}) do
            if not p.disabled then
                local copy = {}; for k, v in pairs(p) do copy[k] = v end
                copy._scope = "global"
                table.insert(providers, copy)
            end
        end
        local uc = get_user_config(user_id)
        for _, p in ipairs(uc.ai_providers or {}) do
            if not p.disabled then
                local copy = {}; for k, v in pairs(p) do copy[k] = v end
                copy._scope = "user"
                table.insert(providers, copy)
            end
        end

        local provider = providers[1]
        local job_provider = type(job.provider) == "string" and job.provider ~= "" and job.provider or nil
        local user_cron_provider = type(uc.default_provider_cron) == "string"
            and uc.default_provider_cron ~= "" and uc.default_provider_cron or nil
        local prov_name = job_provider or user_cron_provider
        if prov_name then
            provider = nil
            for _, p in ipairs(providers) do
                if p.name == prov_name then provider = p; break end
            end
            if not provider then
                err = "AI provider not found: " .. tostring(prov_name)
            end
        end

        if err then
            -- Keep the provider-selection error and avoid dereferencing a nil provider.
        elseif not provider then
            err = "AI not configured"
        elseif provider.type == "provider_group" then
            if not provider.providers or #provider.providers == 0 then
                err = "Provider group has no members"
            end
        elseif provider.type == "sap_ai_core" and (not provider.client_id or provider.client_id == "") then
            err = "AI client_id not configured"
        elseif provider.type == "github-copilot" then
            -- Copilot authenticates with stored device-flow credentials, not api_key.
            if (not provider.copilot_token or provider.copilot_token == "")
                and (not provider.oauth_token or provider.oauth_token == "") then
                err = "GitHub Copilot not configured: sign in in Settings"
            end
        elseif provider.type ~= "sap_ai_core" and (not provider.api_key or provider.api_key == "") then
            err = "AI not configured"
        elseif not provider.base_url or provider.base_url == "" then
            err = "AI base URL not configured"
        end

        if not err then
            local cron_default_model = (uc.default_model_cron and uc.default_model_cron ~= "") and uc.default_model_cron or nil
            if provider.type == "provider_group" then
                config.ai_provider_type = "provider_group"
                config.ai_provider_name = provider.name or ""
                config._group_name = provider.name or ""
                config._group_members = provider.providers or {}
                config._all_providers = providers
                config._user_id = user_id
                config._context = "cron/" .. slug .. "/" .. (job.name or job.id)
                config._read_config_for_user = function(uid)
                    local g = read_config()
                    local u = get_user_config(uid)
                    local merged = {}
                    for _, p in ipairs(g.ai_providers or {}) do
                        if not p.disabled then
                            local c = {}; for k, v in pairs(p) do c[k] = v end
                            c._scope = "global"
                            table.insert(merged, c)
                        end
                    end
                    for _, p in ipairs(u.ai_providers or {}) do
                        if not p.disabled then
                            local c = {}; for k, v in pairs(p) do c[k] = v end
                            c._scope = "user"
                            table.insert(merged, c)
                        end
                    end
                    return {ai_providers = merged}
                end
                config.ai_model = cron_default_model
                config.ai_timeout = uc.ai_timeout or 300
                config.ai_retries = uc.ai_retries or 10
                config.ai_retry_delay_ms = uc.ai_retry_delay_ms or 0
            else
                config.provider = provider
                config.ai_model = cron_default_model
                config.ai_timeout = uc.ai_timeout or 300
                config.ai_retries = uc.ai_retries or 10
                config.ai_retry_delay_ms = uc.ai_retry_delay_ms or 0
            end
            if not err then
                config._context = "cron/" .. slug .. "/" .. (job.name or job.id)
                local rk = tostring(user_id) .. ":" .. slug .. ":" .. job.id
                local task = { cancelled = false }
                running_jobs[rk] = { task = task }

                -- Include the configured retry wait in the wall-clock budget.
                local retry_count = tonumber(config.ai_retries) or 10
                local retry_delay_ms = tonumber(config.ai_retry_delay_ms)
                if retry_delay_ms and retry_delay_ms > 0 then
                    retry_delay_ms = math.max(100, math.floor(retry_delay_ms))
                end
                local retry_wait = retry_delay_ms and retry_delay_ms > 0
                    and (retry_delay_ms / 1000 * retry_count) or (60 * retry_count)
                local max_runtime = (tonumber(config.ai_timeout) or 300) * (retry_count + 1) + retry_wait + 60
                local limit_hit = false
                coroutine.wrap(function()
                    local t0 = os.time()
                    while running_jobs[rk] and not stopped_cron_jobs[rk] and os.time() - t0 < max_runtime do
                        fan.sleep(1)
                    end
                    if running_jobs[rk] and not stopped_cron_jobs[rk] then
                        limit_hit = true
                        task.cancelled = true
                    end
                end)()

                -- via_chat broadcasts events through the default site bus (no custom
                -- send_event sink), so the cron_{job_id} thread shows up in the site
                -- chat like any other fork thread.
                config.agent_max_iterations = job.max_iterations and tonumber(job.max_iterations) or MAX_ITERATIONS
                local result2, err2 = run_agent_job(user_id, slug, job, config, task)
                stopped_cron_jobs[rk] = nil
                if limit_hit then
                    err2 = "runtime limit exceeded (" .. max_runtime .. "s)"
                end
                err = err2
                result = result2
                running_jobs[rk] = nil
            end
        end
    end

    local finished_at = os.time()
    local log_entry = {
        job_id = job.id,
        job_name = job.name,
        started_at = started_at,
        finished_at = finished_at,
        status = err and "error" or "ok",
        summary = err or (result and utf8_truncate(result, 500) or ""),
    }
    append_log(user_id, slug, log_entry)
    print("[cron] " .. slug .. "/" .. (job.name or job.id) .. ": " .. log_entry.status)
    -- 写入 site logs 以便 Logs popup 能看到
    local svc = (function()
        local ok, service = pcall(require, "service")
        if not ok then return nil end
        return service.get("site_routes")
    end)()
    if svc and svc.pub_append_site_log then
        local level = err and "error" or "print"
        local msg = "[cron] " .. (job.name or job.id) .. ": " .. (err or result or "ok")
        svc.pub_append_site_log(user_id, slug, level, utf8_truncate(msg, 500))
    end
    return result, err
end

local function tick()
    local now = os.time()
    -- Resolve offsets only for dispatched jobs, once per user in this tick.
    local offsets = {}
    for ck, jobs in pairs(jobs_cache) do
        local modified = false
        local uid, sl = ck:match("^(%d+):(.+)$")
        if uid and sl then
            uid = tonumber(uid)
            for _, job in ipairs(jobs) do
                if job.enabled and job.schedule and job.schedule ~= "" then
                    local rk = tostring(uid) .. ":" .. sl .. ":" .. job.id
                    if not running_jobs[rk] and (not job.next_run or now >= job.next_run) then
                        local reserved, reserve_err = reserve_run(uid, sl, job)
                        if reserved then
                            local tz_off = offsets[uid]
                            if tz_off == nil then
                                tz_off = get_user_tz_offset(uid)
                                offsets[uid] = tz_off
                            end
                            local u, s, j = uid, sl, job
                            coroutine.wrap(function()
                                local rk2 = tostring(u) .. ":" .. s .. ":" .. j.id
                                local ok, err = pcall(execute_job, u, s, j)
                                if not ok then
                                    print("[cron] execute_job failed for " .. s .. "/" .. j.name .. ": " .. tostring(err))
                                    running_jobs[rk2] = nil
                                    stopped_cron_jobs[rk2] = nil
                                end
                            end)()
                            job.last_run = now
                            job.next_run = calc_next_run(job.schedule, now, tz_off)
                            modified = true
                        elseif reserve_err ~= "execution limit reached" then
                            print("[cron] cannot reserve " .. sl .. "/" .. (job.name or job.id) .. ": " .. tostring(reserve_err))
                        end
                    end
                end
            end
            if modified then
                write_jobs(uid, sl, jobs)
            end
        end
    end
end

function onStart()
    running = true
    status = "running"
    local attr = lfs.attributes(WORKSPACES)
    if attr and attr.mode == "directory" then
        for user_dir in lfs.dir(WORKSPACES) do
            if user_dir ~= "." and user_dir ~= ".." and user_dir:match("^%d+$") then
                local user_path = WORKSPACES .. "/" .. user_dir
                local user_attr = lfs.attributes(user_path)
                if user_attr and user_attr.mode == "directory" then
                    local uid = tonumber(user_dir)
                    for slug_dir in lfs.dir(user_path) do
                        if slug_dir ~= "." and slug_dir ~= ".." and not slug_dir:match("^%.") then
                            local slug_path = user_path .. "/" .. slug_dir
                            local slug_attr = lfs.attributes(slug_path)
                            if slug_attr and slug_attr.mode == "directory" then
                                read_jobs(uid, slug_dir)
                            end
                        end
                    end
                end
            end
        end
    end
    print("[cron] started, cached " .. (function() local n=0; for _ in pairs(jobs_cache) do n=n+1 end; return n end)() .. " sites")
    coroutine.wrap(function()
        while running do
            fan.sleep(1)
            if not running then break end
            local ok, err = pcall(tick)
            if not ok then
                print("[cron] tick error: " .. tostring(err))
            end
        end
    end)()
end

function onStop()
    running = false
    status = "stopped"
end

function getStatus()
    return status
end
