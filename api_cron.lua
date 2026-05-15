-- api_cron.lua: site cron job HTTP handlers (split from handle/api.lua).
-- Wire deps after load: M._get_cron_service (see handle/api.lua).

local H = require "api_helpers"
local Auth = require "api_auth"
local json = require "fan.json"

local M = {}
local require_login = Auth.require_login

local function get_cron_service()
    if type(M._get_cron_service) == "function" then
        return M._get_cron_service()
    end
    return nil
end

function M.list_jobs(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local cron = get_cron_service()
    if not cron then return H.error_resp(resp, 500, "cron service unavailable") end
    local jobs = cron.read_jobs(user.id, slug)
    H.json_resp(resp, json.array(jobs))
end

function M.create_job(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local cron = get_cron_service()
    if not cron then return H.error_resp(resp, 500, "cron service unavailable") end

    local jobs = cron.read_jobs(user.id, slug)
    local max_runs = tonumber(data.max_runs) or 0
    if max_runs < 0 then return H.error_resp(resp, 400, "max_runs must be zero or positive") end
    max_runs = math.floor(max_runs)
    local job = {
        id = "j_" .. tostring(os.time()) .. "_" .. tostring(math.random(9999)),
        name = data.name or "Untitled",
        type = data.type or "agent",
        schedule = data.schedule or "0 * * * *",
        prompt = data.prompt,
        script = data.script,
        method = data.method,
        path = data.path,
        headers = data.headers,
        body = data.body,
        provider = data.provider,
        creator_slug = slug,
        creator_thread_id = "main",
        max_iterations = data.max_iterations,
        max_runs = max_runs,
        run_count = 0,
        enabled = data.enabled ~= false,
        last_run = 0,
        next_run = 0,
    }
    table.insert(jobs, job)
    cron.write_jobs(user.id, slug, jobs)
    H.json_resp(resp, job, 201)
end

function M.update_job(req, resp, slug, job_id)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local cron = get_cron_service()
    if not cron then return H.error_resp(resp, 500, "cron service unavailable") end

    local jobs = cron.read_jobs(user.id, slug)
    local found = nil
    for _, job in ipairs(jobs) do
        if job.id == job_id then found = job; break end
    end
    if not found then return H.error_resp(resp, 404, "job not found") end

    if data.name ~= nil then found.name = data.name end
    if data.type ~= nil then found.type = data.type end
    if data.schedule ~= nil then found.schedule = data.schedule end
    if data.prompt ~= nil then found.prompt = data.prompt end
    if data.script ~= nil then found.script = data.script end
    if data.method ~= nil then found.method = data.method end
    if data.path ~= nil then found.path = data.path end
    if data.headers ~= nil then found.headers = data.headers end
    if data.body ~= nil then found.body = data.body end
    if data.provider ~= nil then found.provider = data.provider end
    if data.max_iterations ~= nil then found.max_iterations = data.max_iterations end
    if data.max_runs ~= nil then
        local max_runs = tonumber(data.max_runs)
        if not max_runs or max_runs < 0 then return H.error_resp(resp, 400, "max_runs must be zero or positive") end
        found.max_runs = math.floor(max_runs)
        if found.max_runs > 0 and (tonumber(found.run_count) or 0) >= found.max_runs then
            found.enabled = false
        end
    end
    if data.enabled ~= nil then
        if data.enabled and tonumber(found.max_runs) and tonumber(found.max_runs) > 0
            and (tonumber(found.run_count) or 0) >= tonumber(found.max_runs) then
            found.run_count = 0
        end
        found.enabled = data.enabled
    end

    cron.write_jobs(user.id, slug, jobs)
    H.json_resp(resp, found)
end

function M.delete_job(req, resp, slug, job_id)
    local user = require_login(req, resp)
    if not user then return end
    local cron = get_cron_service()
    if not cron then return H.error_resp(resp, 500, "cron service unavailable") end

    local jobs = cron.read_jobs(user.id, slug)
    local new_jobs = {}
    local found = false
    for _, job in ipairs(jobs) do
        if job.id == job_id then
            found = true
        else
            table.insert(new_jobs, job)
        end
    end
    if not found then return H.error_resp(resp, 404, "job not found") end

    cron.write_jobs(user.id, slug, new_jobs)
    H.json_resp(resp, {ok = true})
end

function M.get_logs(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local cron = get_cron_service()
    if not cron then return H.error_resp(resp, 500, "cron service unavailable") end
    local logs = cron.read_logs(user.id, slug)
    H.json_resp(resp, json.array(logs))
end

function M.get_site_logs(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local svc = H.get_site_routes_service()
    if not svc or not svc.get_site_logs then return H.error_resp(resp, 500, "service unavailable") end
    local count = tonumber(req.params and req.params.count) or 50
    local logs = svc.get_site_logs(user.id, slug, count)
    H.json_resp(resp, json.array(logs))
end

function M.run_job(req, resp, slug, job_id)
    local user = require_login(req, resp)
    if not user then return end
    local cron = get_cron_service()
    if not cron then return H.error_resp(resp, 500, "cron service unavailable") end

    local jobs = cron.read_jobs(user.id, slug)
    local found = nil
    for _, job in ipairs(jobs) do
        if job.id == job_id then found = job; break end
    end
    if not found then return H.error_resp(resp, 404, "job not found") end

    -- Manual runs bypass the scheduled execution budget without resetting it
    -- or re-enabling an exhausted/disabled schedule.
    found.last_run = os.time()
    cron.write_jobs(user.id, slug, jobs)

    -- Dispatch the job in a coroutine so the HTTP request returns immediately.
    -- Result/error will land in the cron logs and the UI can poll for it.
    local user_id = user.id
    coroutine.wrap(function()
        local ok, run_err = pcall(cron.execute_job, user_id, slug, found)
        if not ok then
            print("[cron] manual run failed for " .. slug .. "/" .. (found.name or found.id) .. ": " .. tostring(run_err))
            cron.cleanup_job(user_id, slug, found.id)
        end
    end)()

    H.json_resp(resp, {ok = true, status = "dispatched"})
end

return M
