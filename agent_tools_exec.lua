-- agent_tools_exec.lua: manage_cron / reload_lua / exec_lua / exec_module
-- (split from agent_tools.execute_tool).

local json = require "fan.json"

local M = {}

--- Shared ctx fields:
--   err, ok, encode_and_maybe_spill, format_script_results, truncate_log_entries
--   sanitize_binary_field, get_cron_service, get_site_routes_service
--   slug, opts, base, inline_limit

function M.manage_cron(ctx, args)
    local err, ok = ctx.err, ctx.ok
    local cron = ctx.get_cron_service()
    if not cron then return err("cron service unavailable") end
    local action = args.action
    local user_id = ctx.opts.user_id
    local slug = ctx.slug

    if action == "list" then
        local jobs = cron.read_jobs(user_id, slug)
        return json.encode(json.array(jobs))

    elseif action == "create" then
        local jobs = cron.read_jobs(user_id, slug)
        local max_runs = tonumber(args.max_runs) or 0
        if max_runs < 0 then return err("max_runs must be zero or positive") end
        local job = {
            id = "j_" .. tostring(os.time()) .. "_" .. tostring(math.random(9999)),
            name = args.name or "Untitled",
            type = args.type or "agent",
            schedule = args.schedule or "0 * * * *",
            prompt = args.prompt,
            script = args.script,
            method = args.method,
            path = args.url_path,
            body = args.http_body,
            provider = args.provider or ctx.opts.provider_name,
            creator_slug = slug,
            creator_thread_id = ctx.opts.thread_id or "main",
            max_iterations = args.max_iterations,
            max_runs = math.floor(max_runs),
            run_count = 0,
            enabled = args.enabled ~= false,
            last_run = 0,
            next_run = 0,
        }
        table.insert(jobs, job)
        cron.write_jobs(user_id, slug, jobs)
        return json.encode(job)

    elseif action == "update" then
        if not args.id then return err("id required") end
        local jobs = cron.read_jobs(user_id, slug)
        local found = nil
        for _, job in ipairs(jobs) do
            if job.id == args.id then found = job; break end
        end
        if not found then return err("job not found") end
        if args.name ~= nil then found.name = args.name end
        if args.type ~= nil then found.type = args.type end
        if args.schedule ~= nil then found.schedule = args.schedule end
        if args.prompt ~= nil then found.prompt = args.prompt end
        if args.script ~= nil then found.script = args.script end
        if args.method ~= nil then found.method = args.method end
        if args.url_path ~= nil then found.path = args.url_path end
        if args.http_body ~= nil then found.body = args.http_body end
        if args.provider ~= nil then found.provider = args.provider end
        if args.max_iterations ~= nil then found.max_iterations = args.max_iterations end
        if args.max_runs ~= nil then
            local max_runs = tonumber(args.max_runs)
            if not max_runs or max_runs < 0 then return err("max_runs must be zero or positive") end
            found.max_runs = math.floor(max_runs)
            if found.max_runs > 0 and (tonumber(found.run_count) or 0) >= found.max_runs then
                found.enabled = false
            end
        end
        if args.enabled ~= nil then
            if args.enabled and tonumber(found.max_runs) and tonumber(found.max_runs) > 0
                and (tonumber(found.run_count) or 0) >= tonumber(found.max_runs) then
                found.run_count = 0
            end
            found.enabled = args.enabled
        end
        cron.write_jobs(user_id, slug, jobs)
        return json.encode(found)

    elseif action == "delete" then
        if not args.id then return err("id required") end
        local jobs = cron.read_jobs(user_id, slug)
        local new_jobs = {}
        local found = false
        for _, job in ipairs(jobs) do
            if job.id == args.id then found = true
            else table.insert(new_jobs, job) end
        end
        if not found then return err("job not found") end
        cron.write_jobs(user_id, slug, new_jobs)
        return ok()
    end

    return err("invalid action, use: list, create, update, delete")
end

function M.reload_lua(ctx, args)
    local err = ctx.err
    local svc = ctx.get_site_routes_service()
    if not svc then return err("service unavailable") end
    local slug, opts, base, inline_limit = ctx.slug, ctx.opts, ctx.base, ctx.inline_limit
    if svc.pub_append_site_log then svc.pub_append_site_log(opts.user_id, slug, "info", "reload_lua start") end
    if svc.reload_site then svc.reload_site(opts.user_id, slug) end
    if svc.pub_append_site_log then svc.pub_append_site_log(opts.user_id, slug, "info", "reload_lua end") end
    local logs = json.array()
    if svc.get_site_logs then logs = svc.get_site_logs(opts.user_id, slug, 50) end
    ctx.truncate_log_entries(logs)
    return ctx.encode_and_maybe_spill(logs, base, "reload_logs", nil, inline_limit)
end

function M.exec_lua(ctx, args)
    local err = ctx.err
    local script = args.script
    if not script or script == "" then return err("script required") end
    local svc = ctx.get_site_routes_service()
    if not svc or not svc.run_script then return err("service unavailable") end
    local max_timeout = tonumber(ctx.tool_timeout) or 290
    local timeout = tonumber(args.timeout) or 60
    if timeout < 1 then timeout = 1 end
    if timeout > max_timeout then timeout = max_timeout end
    local results, e = svc.run_script(ctx.opts.user_id, ctx.slug, script, timeout,
        {user_id = ctx.opts.user_id, session_id = ctx.opts.session_id, is_stopped = ctx.opts.is_stopped})
    if not results then
        if tostring(e):find("execution cancelled", 1, true) then return json.encode({ok = false, cancelled = true, error = "execution_cancelled"}) end
        return err(e)
    end
    return ctx.format_script_results(results, ctx.sanitize_binary_field, ctx.base, {
        user_id = ctx.opts.user_id, slug = ctx.slug, kind = "script", name = "cron_script",
    }, ctx.inline_limit)
end

function M.exec_module(ctx, args)
    local err = ctx.err
    local module_name = args.module_name
    local method_name = args.method_name
    if not module_name or module_name == "" then return err("module_name required") end
    if not method_name or method_name == "" then return err("method_name required") end
    if not module_name:match("^[%w_]+$") then return err("invalid module_name") end
    if not method_name:match("^[%w_]+$") then return err("invalid method_name") end
    local svc = ctx.get_site_routes_service()
    if not svc or not svc.exec_module then return err("service unavailable") end
    local call_args = args.args or {}
    local max_timeout = tonumber(ctx.tool_timeout) or 290
    local timeout = tonumber(args.timeout) or 60
    if timeout < 1 then timeout = 1 end
    if timeout > max_timeout then timeout = max_timeout end
    local results, e = svc.exec_module(
        ctx.opts.user_id, ctx.slug, module_name, method_name, call_args, timeout,
        {user_id = ctx.opts.user_id, session_id = ctx.opts.session_id, is_stopped = ctx.opts.is_stopped})
    if not results then
        if tostring(e):find("execution cancelled", 1, true) then return json.encode({ok = false, cancelled = true, error = "execution_cancelled"}) end
        return err(e)
    end
    return ctx.format_script_results(results, ctx.sanitize_binary_field, ctx.base, {
        user_id = ctx.opts.user_id, slug = ctx.slug, kind = "module",
        name = "module/" .. module_name .. "." .. method_name,
    }, ctx.inline_limit)
end

return M
