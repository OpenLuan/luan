-- agent_tools_bash.lua: bash tool handler (split from agent_tools.execute_tool).
-- Root only. Full host access when SANDBOX_UNRESTRICTED=1; otherwise allowlisted
-- commands only. Restricted cwd is optional subdir under the slug workspace
-- (rejects ..; workspace symlinks allowed). absolute_cwd is unrestricted-only.

local agent_tools_fs_util = require "agent_tools_fs_util"
local background_process = require "background_process"
local fan = require "fan"

local M = {}

local function append_bash_history(workspace, command)
    local file = io.open(workspace .. "/.bash_history", "a")
    if not file then return end
    file:write(command)
    if command:sub(-1) ~= "\n" then file:write("\n") end
    file:close()
end

local function load_slug_env(workspace)
    local values = {}
    local file = io.open(workspace .. "/.env", "r")
    if not file then return values end
    for line in file:lines() do
        local text = line:match("^%s*(.-)%s*$") or ""
        if text ~= "" and not text:match("^#") then
            text = text:gsub("^export%s+", "")
            local key, value = text:match("^([A-Za-z_][A-Za-z0-9_]*)%s*=%s*(.*)$")
            if key then
                value = value:match("^'(.*)'$") or value:match('^"(.*)"$') or value
                values[key] = value
            end
        end
    end
    file:close()
    return values
end

-- Cap each captured stdout/stderr stream (bytes).
local MAX_BASH_CAPTURE = 64 * 1024

--- Shared ctx fields:
--   err, encode_and_maybe_spill
--   user_role_is_root, user_is_root_unrestricted
--   get_bash_command_allowlist, bash_command_allowed, get_bash_path
--   workspace_base (or base), slug, opts, base, inline_limit

function M.bash(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local slug = ctx.slug

    if not ctx.user_role_is_root(opts.user_id) then
        return err("bash requires root role")
    end
    local unrestricted = ctx.user_is_root_unrestricted(opts.user_id, slug, "bash")
    local allowlist = nil
    if not unrestricted then
        allowlist = ctx.get_bash_command_allowlist()
        if #allowlist == 0 then
            return err("bash requires SANDBOX_UNRESTRICTED=1 or a non-empty bash_command_allowlist")
        end
    end
    local command = args.command
    if type(command) ~= "string" or command == "" then
        return err("command required")
    end
    if not unrestricted then
        local ok_cmd, aerr = ctx.bash_command_allowed(command, allowlist)
        if not ok_cmd then
            local suggestion = agent_tools_fs_util.builtin_mcp_suggestion(command)
            if suggestion then aerr = aerr .. ". " .. suggestion end
            return err(aerr)
        end
    end
    local ws = ctx.base
    if type(ctx.workspace_base) == "function" then
        ws = ctx.workspace_base(opts.user_id, slug)
    end
    local absolute_cwd = args.absolute_cwd == true
    local cwd, cwd_err = agent_tools_fs_util.resolve_bash_cwd(
        ws, args.cwd, unrestricted, absolute_cwd)
    if not cwd then
        return err(cwd_err or "invalid cwd")
    end
    if args.background ~= nil and type(args.background) ~= "boolean" then return err("background must be boolean") end
    local timeout_ms
    local capture_limit = MAX_BASH_CAPTURE
    if args.background == true then
        capture_limit = require("background_process_config").get().capture_limit_bytes
        timeout_ms = args.timeout_ms == nil and 0 or args.timeout_ms
        if type(timeout_ms) ~= "number" or timeout_ms ~= timeout_ms or timeout_ms == math.huge
            or timeout_ms < 0 or timeout_ms % 1 ~= 0 then
            return err("background timeout_ms must be a finite non-negative integer; 0 means no timeout")
        end
    else
        local max_timeout_ms = (tonumber(ctx.tool_timeout) or 290) * 1000
        timeout_ms = tonumber(args.timeout_ms) or 30000
        if timeout_ms ~= timeout_ms then return err("invalid timeout_ms") end
        if timeout_ms < 100 then timeout_ms = 100 end
        if timeout_ms > max_timeout_ms then timeout_ms = max_timeout_ms end
    end

    -- PATH for child: config bash_path (default includes Homebrew). The
    -- explicit clear_env boundary prevents Luan service credentials from
    -- entering user-controlled Bash commands.
    local bash_path = nil
    if type(ctx.get_bash_path) == "function" then
        local ok_p, p = pcall(ctx.get_bash_path)
        if ok_p and type(p) == "string" and p ~= "" then bash_path = p end
    end
    if not bash_path then
        bash_path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    end

    -- sh -c wrapper; unrestricted allows pipes/redirect, restricted already bans metacharacters.
    -- Use `cd && ...` for cwd — more reliable than a child cwd option.
    -- Keep stdout and stderr as separate streams so the tool result preserves both.
    local sh_cmd = string.format("cd %q && %s", cwd, command)
    local child_env = load_slug_env(ws)
    child_env.PATH = bash_path
    local proxy_env = require("global_http_proxy").bash_env()
    if proxy_env then
        for key, value in pairs(proxy_env) do child_env[key] = value end
    end
    local ok_ca, ssl_ca = pcall(require, "ssl_ca")
    if ok_ca and type(ssl_ca) == "table" and type(ssl_ca.bash_env) == "function" then
        local ca_env = ssl_ca.bash_env()
        if ca_env then
            for key, value in pairs(ca_env) do child_env[key] = value end
        end
    end
    local process_opts = {
        command = {"/bin/sh", "-c", sh_cmd},
        cwd = cwd,
        env = child_env,
        clear_env = true,
        timeout = timeout_ms / 1000,
        capture_limit = capture_limit,
        capture_stderr = true,
        is_cancelled = opts.is_stopped,
        foreground = args.background ~= true,
        process_group = true,
        owner = {
            kind = "bash",
            user_id = opts.user_id,
            slug = slug,
            thread_id = opts.thread_id,
            session_id = opts.session_id,
            -- Set by agent_slug_turn so the process panel can find this job
            -- from the waiting Bash tool cell and allow log viewing/killing.
            tool_call_id = opts.tool_call_id,
            background = args.background == true,
        },
    }
    process_opts.display_command = command
    process_opts.timeout_ms = timeout_ms
    process_opts.owner.background = args.background == true
    local job, start_err = background_process.start(process_opts)
    if not job then return err(start_err or "spawn failed") end
    append_bash_history(ws, command)
    if args.background == true then
        -- Model-facing guidance only; direct calls have no completion notification.
        local next_step = opts.tool_call_id
            and "Do not wait or repeatedly poll process. Continue other work, or end the turn if nothing else is ready. When this job finishes, an automatic process get (View process) notification will deliver its status and log paths to this thread."
            or "This direct call has no automatic completion notification. Use process get to inspect status and log paths when needed."
        return ctx.encode_and_maybe_spill({
            ok = true, background = true, process = job,
            next_step = next_step,
            timeout_ms = job.timeout_ms, timeout_enabled = job.timeout_enabled,
            deadline_at = job.deadline_at,
        }, ctx.base, "process", nil, ctx.inline_limit)
    end
    local result, wait_err = background_process.wait(job)
    if not result then return err(wait_err or "process wait failed") end

    local payload = {
        stdout = result.stdout,
        stderr = result.stderr,
        exit_code = result.exit_code,
        process_id = result.id,
        timed_out = result.timed_out,
        cancelled = result.cancelled or nil,
        killed = result.killed or nil,
        close_reason = result.close_reason,
        termination_source = result.termination_source,
        terminated_by_user_id = result.terminated_by_user_id,
        truncated = result.truncated,
        disconnect = result.disconnect,
    }
    -- Explicit termination takes precedence; source distinguishes UI from tools/API.
    if result.killed then
        local errors = {user_ui = "killed by user", agent_tool = "killed by agent tool", api = "killed by API"}
        payload.error = errors[result.termination_source] or "killed (source unknown)"
    elseif result.cancelled then
        payload.error = "cancelled"
    end
    -- Large stdout spills to tmp/ so the chat context stays small.
    return ctx.encode_and_maybe_spill(payload, ctx.base, "bash", nil, ctx.inline_limit)
end

-- Background job management is scoped to the current user and slug.
function M.process(ctx, args)
    if not ctx.user_role_is_root(ctx.opts.user_id) then return ctx.err("process requires root role") end
    local manager = require "background_process"
    local action = args.action or "list"
    if action == "list" then
        local limit = args.limit
        if limit == nil then limit = 5 end
        if type(limit) ~= "number" or limit ~= limit or limit % 1 ~= 0
            or limit < 1 or limit > 100 then
            return ctx.err("process list limit must be an integer from 1 to 100")
        end
        return ctx.encode_and_maybe_spill({ok = true,
            processes = manager.list(ctx.opts.user_id, ctx.slug, true, limit),
            limit = limit}, ctx.base, "process", nil, ctx.inline_limit)
    end
    local result, err
    if action == "get" then
        local wait_seconds = args.wait_seconds
        if wait_seconds == nil then wait_seconds = 0 end
        if type(wait_seconds) ~= "number" or wait_seconds ~= wait_seconds
            or wait_seconds < 0 or wait_seconds > 270 then
            return ctx.err("process get wait_seconds must be a finite number from 0 to 270")
        end
        local completion = require "process_completion"
        local claimed = not ctx.opts.internal_completion and completion.begin_get(args.id,
            ctx.opts.user_id, ctx.slug, ctx.opts.thread_id or "main")
        local encoded
        local call_ok, call_error = pcall(function()
            if wait_seconds > 0 then
                local deadline = fan.gettime() + wait_seconds
                local wait_poll = require "wait_poll"
                while true do
                    -- Poll metadata only; export the log snapshot once below.
                    local snapshot, get_error = manager.get(ctx.opts.user_id, ctx.slug, args.id, false)
                    if not snapshot then err = get_error; return end
                    if snapshot.status ~= "running" or not wait_poll.pause(deadline) then break end
                end
            end
            result, err = manager.export_logs(ctx.opts.user_id, ctx.slug, args.id, ctx.base)
            if result then
                result.current_system_time = os.time()
                encoded = ctx.encode_and_maybe_spill(result, ctx.base, "process", nil, ctx.inline_limit)
            end
        end)
        if claimed then completion.end_get(args.id, call_ok and encoded ~= nil
            and result and result.log_complete == true) end
        if not call_ok then return ctx.err(tostring(call_error)) end
        if not result then return ctx.err(err) end
        return encoded
    elseif action == "kill" then
        result, err = manager.kill(ctx.opts.user_id, ctx.slug, args.id,
            {source = "agent_tool", user_id = ctx.opts.user_id})
    else return ctx.err("process action must be list, get, or kill") end
    if not result then return ctx.err(err) end
    return ctx.encode_and_maybe_spill(result, ctx.base, "process", nil, ctx.inline_limit)
end

M.MAX_BASH_CAPTURE = MAX_BASH_CAPTURE

return M
