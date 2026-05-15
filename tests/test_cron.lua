local http = require "fan.http"
local json = require "fan.json"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
local token
local slug = "lua_cron_" .. tostring(os.time())

local function check(name, condition, detail)
    if condition then passed = passed + 1; print("PASS  " .. name)
    else failed = failed + 1; print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or "")) end
end
local function req(method, path, body)
    local headers = {}
    if token then headers.Cookie = "luan_token=" .. token end
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    local o = {url = base_url .. path, timeout = 30, headers = headers}
    if body ~= nil then o.body = json.encode(body) end
    local ok, r = pcall(http[string.lower(method)], o)
    return ok and r or nil
end
local function data(r)
    if not r or not r.body then return nil end
    local ok, v = pcall(json.decode, r.body)
    return ok and v or nil
end
local function list_jobs()
    local r = req("GET", "/_api/sites/" .. slug .. "/cron")
    return r, data(r)
end

return function()
    local user = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
    local pass = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
    local login = req("POST", "/_api/auth/login", {username = user, password = pass})
    local ld = data(login)
    token = ld and ld.token
    check("cron login", login and login.responseCode == 200 and token ~= nil, login and login.body)

    local site = req("POST", "/_api/sites", {name = "Lua Cron", slug = slug})
    check("create cron site", site and (site.responseCode == 201 or site.responseCode == 409), site and site.body)
    local empty, jobs = list_jobs()
    check("cron list responds", empty and empty.responseCode == 200, empty and empty.body)
    check("new cron site starts empty", type(jobs) == "table" and #jobs == 0, empty and empty.body)

    local created = req("POST", "/_api/sites/" .. slug .. "/cron", {
        name = "hourly-lua", schedule = "0 * * * *", type = "lua",
        script = 'notify_cron_creator("cron notification probe"); return 1',
        max_iterations = 7, max_runs = 1, enabled = false,
    })
    local cd = data(created)
    check("create cron job", created and (created.responseCode == 200 or created.responseCode == 201), created and created.body)
    local listed, rows = list_jobs()
    check("cron list has job", listed and listed.responseCode == 200 and type(rows) == "table" and #rows == 1, listed and listed.body)
    local row = rows and rows[1]
    check("cron creator slug persists", row and row.creator_slug == slug, listed and listed.body)
    check("cron creator thread defaults to main", row and row.creator_thread_id == "main", listed and listed.body)
    check("cron max_iterations persists", row and tonumber(row.max_iterations) == 7, listed and listed.body)
    check("cron max_runs persists", row and tonumber(row.max_runs) == 1 and tonumber(row.run_count) == 0, listed and listed.body)
    local run = req("POST", "/_api/sites/" .. slug .. "/cron/" .. tostring(row and row.id) .. "/run")
    check("manual cron run dispatches while disabled", run and run.responseCode == 200, run and run.body)
    local notify_pending
    for _ = 1, 30 do
        local pending = req("POST", "/_api/sites/" .. slug .. "/chat", {cancel_pending = true})
        local pending_data = data(pending)
        if pending_data and type(pending_data.text) == "string" and pending_data.text ~= "" then
            notify_pending = pending_data.text
            break
        end
        require("fan").sleep(0.1)
    end
    check("Lua cron notifies creator thread", notify_pending and notify_pending:find("cron notification probe", 1, true) ~= nil, notify_pending)
    check("Lua cron notification identifies job", notify_pending and notify_pending:find("hourly%-lua", 1) ~= nil, notify_pending)
    local after_run, after_rows = list_jobs()
    local after = after_rows and after_rows[1]
    check("manual cron run does not consume scheduled budget or enable job",
        after and tonumber(after.run_count) == 0 and after.enabled == false and tonumber(after.last_run) > 0,
        after_run and after_run.body)

    -- Enable the disposable Lua job and observe the real HTTP service scheduler.
    -- This works with both the CLI runner and the in-process HTTP unit runner.
    local enabled = req("PUT", "/_api/sites/" .. slug .. "/cron/" .. tostring(row and row.id), {enabled = true})
    check("enable automatic cron dispatch", enabled and enabled.responseCode == 200, enabled and enabled.body)
    local exhausted_list, exhausted
    local fan = require "fan"
    for _ = 1, 50 do
        local scheduled_rows
        exhausted_list, scheduled_rows = list_jobs()
        exhausted = scheduled_rows and scheduled_rows[1]
        if exhausted and tonumber(exhausted.run_count) == 1 and exhausted.enabled == false then break end
        fan.sleep(0.1)
    end
    check("automatic cron dispatch consumes final budget and disables job",
        exhausted and tonumber(exhausted.run_count) == 1 and exhausted.enabled == false,
        exhausted_list and exhausted_list.body)
    -- Cross another scheduler tick: an exhausted job must not dispatch again.
    fan.sleep(1.2)
    local limit_list, limit_rows = list_jobs()
    check("automatic cron dispatch stops at max_runs", limit_rows and limit_rows[1]
        and tonumber(limit_rows[1].run_count) == 1 and limit_rows[1].enabled == false,
        limit_list and limit_list.body)
    for attempt = 1, 2 do
        local manual = req("POST", "/_api/sites/" .. slug .. "/cron/" .. tostring(row and row.id) .. "/run")
        check("manual exhausted cron run dispatches " .. attempt, manual and manual.responseCode == 200, manual and manual.body)
    end
    local manual_list, manual_rows = list_jobs()
    local manual_row = manual_rows and manual_rows[1]
    check("manual exhausted runs preserve scheduled count and disabled state",
        manual_row and tonumber(manual_row.run_count) == 1 and manual_row.enabled == false,
        manual_list and manual_list.body)
    local reset = req("PUT", "/_api/sites/" .. slug .. "/cron/" .. tostring(row and row.id), {enabled = true})
    local reset_data = data(reset)
    check("cron re-enable resets count", reset and reset.responseCode == 200 and reset_data and reset_data.enabled == true and tonumber(reset_data.run_count) == 0, reset and reset.body)
    -- Exhaustion set next_run in the future, so disabling again cannot race a tick.
    local disabled = req("PUT", "/_api/sites/" .. slug .. "/cron/" .. tostring(row and row.id), {enabled = false})
    check("disable automatic cron dispatch", disabled and disabled.responseCode == 200, disabled and disabled.body)
    local third_run = req("POST", "/_api/sites/" .. slug .. "/cron/" .. tostring(row and row.id) .. "/run")
    check("cron runs again after reset", third_run and third_run.responseCode == 200, third_run and third_run.body)

    local updated = req("PUT", "/_api/sites/" .. slug .. "/cron/" .. tostring(cd and (cd.id or cd.job_id) or row and row.id), {name = "hourly-updated", schedule = "*/15 * * * *"})
    check("update cron job", updated and (updated.responseCode == 200 or updated.responseCode == 204), updated and updated.body)
    local id = (row and row.id) or (cd and (cd.id or cd.job_id))
    local deleted = req("DELETE", "/_api/sites/" .. slug .. "/cron/" .. tostring(id))
    check("delete cron job", deleted and (deleted.responseCode == 200 or deleted.responseCode == 204), deleted and deleted.body)
    req("DELETE", "/_api/sites/" .. slug)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
