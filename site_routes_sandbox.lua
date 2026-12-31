-- site_routes_sandbox.lua: build_sandbox + build_ai_client for site_routes service.
-- Split from service/site_routes.lua (P3). Loaded as normal module (amalgamate _MODULES).
-- Call install(D) once from service/site_routes with host deps; returns {build_ai_client, build_sandbox}.

local json = require "fan.json"
local lfs = require "lfs"
local fan = require "fan"
local lru = require "lru"
local sqlite3 = require "sqlite_compat"
local ph = require "providers_helper"
local ai_stream = require "ai_streaming"
local usage_mod = require "usage"
local ctxpool = require "ctxpool"
local slug_access = require "slug_access"
local utils = require "fan.utils"
local ok_curlimp, curlimp = pcall(require, "curlimp")
if not ok_curlimp then curlimp = nil end
local local_http_guard = require "local_http_guard"
local global_http_proxy = require "global_http_proxy"

local M = {}

function M.install(D)
    if type(D) ~= "table" then
        error("site_routes_sandbox.install: deps table required")
    end

    local site_key = D.site_key
    local site_dir_path = D.site_dir_path
    local normalize_abs_path = D.normalize_abs_path
    local site_envs = D.site_envs
    local site_sandboxes = D.site_sandboxes
    local append_site_log = D.append_site_log
    local track_loaded_func = D.track_loaded_func
    local sandboxed_pcall_ctx = D.sandboxed_pcall_ctx
    local current_deadline = D.current_deadline
    local check_deadline = D.check_deadline
    local remaining_deadline_sec = D.remaining_deadline_sec
    local SLEEP_MAX_SEC = D.SLEEP_MAX_SEC or 5
    local INTERNAL_SECRET = D.INTERNAL_SECRET
    local sandbox_json = D.sandbox_json
    local convert_body_to_utf8 = D.convert_body_to_utf8
    local get_providers_for_user = D.get_providers_for_user
    local get_user_config = D.get_user_config
    local get_default_provider_name = D.get_default_provider_name
    local get_default_model = D.get_default_model
    local track_token_usage = D.track_token_usage
    local read_config_table = D.read_config_table
    local write_config_table = D.write_config_table

    local function get_fan_http_backend()
        local cfg = read_config_table()
        return cfg and cfg.fan_http_backend == "lua" and "lua" or "c"
    end

    local function build_ai_client(user_id)
        return function(provider_name)
            if provider_name ~= nil and (type(provider_name) ~= "string" or provider_name == "") then
                error("ai_client: provider name must be a non-empty string or nil")
            end
            local client = {}
            client.provider_name = provider_name

            local function resolve_config(self, opts)
                local providers = get_providers_for_user(user_id)
                if #providers == 0 then
                    return nil, nil, "no AI providers configured. Use provider action=list_models to check available providers."
                end

                local resolved_name = self.provider_name or get_default_provider_name(user_id)
                local provider
                if resolved_name then
                    for _, p in ipairs(providers) do
                        if p.name == resolved_name then
                            provider = p
                            break
                        end
                    end
                end
                if not provider then
                    provider = providers[1]
                end

                local resolved_model = opts.model or get_default_model(user_id) or provider.model

                -- Provider group: the adapter handles failover internally via ai_stream.call.
                -- which will iterate group members with failover.
                if provider.type == "provider_group" then
                    local config = {
                        ai_provider_type = "provider_group",
                        ai_provider_name = provider.name,
                        ai_model = resolved_model,
                        user_id = user_id,
                        _group_name = provider.name,
                        _group_members = provider.providers or {},
                        _all_providers = providers,
                        _user_id = user_id,
                        _read_config_for_user = function(uid)
                            return {ai_providers = get_providers_for_user(uid)}
                        end,
                    }
                    return config, nil, nil
                end

                if not resolved_model or resolved_model == "" then
                    return nil, "model not configured"
                end
                local config = {
                    provider = provider,
                    ai_model = resolved_model,
                    ai_provider_type = provider.type or "openai",
                    ai_provider_name = provider.name,
                    user_id = user_id,
                    ai_context_length = tonumber(provider.context_length) or nil,
                    ai_opts = type(provider.opts) == "table" and provider.opts or {},
                }

                return config, nil, nil
            end

            -- ai_streaming uses the host HTTP compatibility adapter, while sandbox fan.http is isolated.
            -- wall-clock deadlines would not apply unless we cap timeout + is_stopped here.
            local function exec_deadline_is_stopped()
                local left = remaining_deadline_sec()
                return require("lua_exec_control").stopped() or (left ~= nil and left <= 0)
            end

            local function call_via_ai_stream(config, messages, opts, on_chunk, on_thinking, on_start)
                check_deadline()
                local uc = get_user_config(user_id)
                local req_timeout = tonumber(opts.timeout) or tonumber(uc.ai_timeout) or 60
                if req_timeout < 1 then req_timeout = 1 end
                -- Cap AI HTTP timeout by remaining exec_module/exec_lua wall-clock budget.
                local left = remaining_deadline_sec()
                if left then
                    if left <= 0 then
                        return nil, "execution timeout: wall-clock limit exceeded"
                    end
                    if req_timeout > left then
                        req_timeout = left
                    end
                end
                config.ai_timeout = req_timeout
                -- Under a wall-clock budget, avoid multi-minute retry storms (each retry
                -- sleeps up to 60s and can exceed the outer tool timeout).
                local retries = tonumber(opts.retries)
                if retries == nil then
                    retries = tonumber(uc.ai_retries)
                end
                if retries == nil then
                    retries = left and 0 or 3
                end
                if left and retries > 1 then
                    retries = 1
                end
                if retries < 0 then retries = 0 end
                config.ai_retries = retries
                config.ai_retry_delay_ms = tonumber(opts.retry_delay_ms) or tonumber(uc.ai_retry_delay_ms) or 0
                if config.ai_retry_delay_ms < 0 then config.ai_retry_delay_ms = 0 end
                config.ai_retry_delay_ms = math.floor(config.ai_retry_delay_ms)
                if opts.temperature then config.ai_temperature = opts.temperature end
                if opts.top_p then config.ai_top_p = opts.top_p end
                local started = false
                local send_event = function(evt)
                    if not evt or type(evt) ~= "table" then return end
                    if evt.type == "chunk" then
                        if not started and on_start then started = true; on_start() end
                        if on_chunk and evt.content then on_chunk(evt.content) end
                    elseif evt.type == "thinking_content" then
                        if not started and on_start then started = true; on_start() end
                        if on_thinking and evt.content then on_thinking(evt.content) end
                    end
                end
                local is_stopped = nil
                if left then
                    is_stopped = exec_deadline_is_stopped
                end
                local msg, err, finish, usage = ai_stream.call(config, messages, opts.tools, send_event, is_stopped)
                check_deadline()
                if not msg then
                    local reason = err or "AI request failed"
                    if reason == "stopped" and left then
                        reason = "execution timeout: wall-clock limit exceeded"
                    end
                    print(string.format("[ai_client] %s/%s error: %s", tostring(config.ai_provider_name or ""), tostring(config.ai_model or ""), reason))
                    return nil, reason
                end
                track_token_usage(user_id, config.ai_provider_name, config.ai_model, usage)
                local norm_usage = usage and usage_mod.extract(usage) or nil
                local result = {content = msg.content, usage = norm_usage, model = msg.model}
                if msg.tool_calls and #msg.tool_calls > 0 then
                    result.tool_calls = msg.tool_calls
                    result.finish_reason = "tool_calls"
                else
                    result.finish_reason = finish or "stop"
                end
                if not started and on_start and (msg.content or result.tool_calls) then
                    started = true
                    on_start()
                end
                return result
            end

            function client:chat(messages, opts)
                if type(messages) ~= "table" then
                    return nil, "messages must be a table"
                end
                opts = opts or {}
                local config, adapter, err = resolve_config(self, opts)
                if not config then return nil, err end
                return call_via_ai_stream(config, messages, opts, nil, nil, nil)
            end

            function client:chat_stream(messages, opts)
                if type(messages) ~= "table" then
                    return nil, "messages must be a table"
                end
                opts = opts or {}
                local config, adapter, err = resolve_config(self, opts)
                if not config then return nil, err end
                return call_via_ai_stream(config, messages, opts, opts.on_chunk, opts.on_thinking, opts.on_start)
            end

            function client:chat_passthrough(raw_body, opts)
                opts = opts or {}
                local config, _, err = resolve_config(self, opts)
                if not config then return nil, err end
                local uc = get_user_config(user_id)
                config.ai_timeout = tonumber(opts.timeout) or tonumber(uc.ai_timeout) or 60
                config.ai_retry_delay_ms = tonumber(opts.retry_delay_ms) or tonumber(uc.ai_retry_delay_ms) or 0
                if config.ai_retry_delay_ms < 0 then config.ai_retry_delay_ms = 0 end
                config.ai_retry_delay_ms = math.floor(config.ai_retry_delay_ms)
                return ai_stream.call_passthrough(config, raw_body, opts.on_raw_chunk, opts.is_stopped, {path = opts.path})
            end

            return client
        end
    end

    local SANDBOX_UNRESTRICTED = os.getenv("SANDBOX_UNRESTRICTED") == "1"

    local function build_sandbox(user_id, slug, injected_chat_db, notify_cron_creator)
        local sk = site_key(user_id, slug)
        -- Normalize so // from TMPDIR trailing slash does not break prefix checks.
        local workspace_root = normalize_abs_path(site_dir_path(user_id, slug))
        local db_dir = workspace_root .. "/db"

        -- Lua runtime unrestricted requires root plus the global switch or this slug's lua scope.
        local user_is_root = false
        local mcp_allowed = false
        do
            local db_user = ctxpool:safe(function(ctx)
                return ctx.user("one", "where id=?", user_id)
            end)
            local is_root = db_user and db_user.role == "root" or false
            mcp_allowed = is_root
            if is_root then
                if SANDBOX_UNRESTRICTED then
                    user_is_root = true
                else
                    local site = ctxpool:safe(function(ctx)
                        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
                    end)
                    user_is_root = site and slug_access.unrestricted_scope_enabled(site, "lua") or false
                end
            end
        end

        local function resolve_sandbox_path(path)
            if type(path) ~= "string" or path == "" then
                return nil, "invalid path"
            end
            if path:sub(1, 1) == "/" then
                path = path:sub(2)
            end
            -- Same collapse as workspace_root (// . ..); always absolute under root.
            local resolved = normalize_abs_path(workspace_root .. "/" .. path)
            local prefix = workspace_root .. "/"
            if resolved ~= workspace_root and resolved:sub(1, #prefix) ~= prefix then
                print(string.format("[sandbox] path escapes sandbox: user=%s slug=%s path=%q resolved=%q root=%q", tostring(user_id), tostring(slug), tostring(path), resolved, workspace_root))
                return nil, "path escapes sandbox"
            end
            return resolved
        end

        -- Safe subset only: do NOT stub os.execute / io.popen as functions.
        -- Tests and docs treat "not accessible" as field missing (if os.execute then …).
        -- A deny-stub would still make `if os.execute` truthy and look "accessible".
        local sandbox_io = {
            open = function(path, mode)
                local resolved, err = resolve_sandbox_path(path)
                if not resolved then return nil, err end
                return io.open(resolved, mode)
            end,
            lines = function(path)
                local resolved, err = resolve_sandbox_path(path)
                if not resolved then error(err) end
                return io.lines(resolved)
            end,
        }

        local sandbox_lfs = {
            attributes = function(path, ...)
                local resolved, err = resolve_sandbox_path(path)
                if not resolved then return nil, err end
                return lfs.attributes(resolved, ...)
            end,
            mkdir = function(path)
                local resolved, err = resolve_sandbox_path(path)
                if not resolved then return nil, err end
                return lfs.mkdir(resolved)
            end,
            rmdir = function(path)
                local resolved, err = resolve_sandbox_path(path)
                if not resolved then return nil, err end
                return lfs.rmdir(resolved)
            end,
            dir = function(path)
                local resolved, err = resolve_sandbox_path(path)
                if not resolved then error(err) end
                return lfs.dir(resolved)
            end,
        }

        local sandbox_os = {
            time = os.time,
            date = os.date,
            clock = function()
                error("os.clock is disabled in sandbox; use utils.gettime() for precise wall-clock time")
            end,
            difftime = os.difftime,
            remove = function(path)
                local resolved, err = resolve_sandbox_path(path)
                if not resolved then return nil, err end
                return os.remove(resolved)
            end,
            rename = function(oldpath, newpath)
                local resolved_old, err = resolve_sandbox_path(oldpath)
                if not resolved_old then return nil, err end
                local resolved_new, err2 = resolve_sandbox_path(newpath)
                if not resolved_new then return nil, err2 end
                return os.rename(resolved_old, resolved_new)
            end,
        }

        local db_safe_methods = {
            "execute", "exec", "query", "prepare", "nrows", "urows", "rows",
            "close", "isopen", "last_insert_rowid", "changes", "total_changes",
            "errmsg", "errcode", "error_code", "error_message",
            "busy_timeout", "busy_handler", "interrupt", "close_vm",
        }
        local function wrap_chat_db(db)
            -- The injected handle is chat_history's existing sqlite_compat wrapper.
            -- Do not inspect or unwrap it: that would mix compat methods with native userdata.
            local proxy = {}
            local function forward(method)
                return function(_, ...)
                    return db[method](db, ...)
                end
            end
            for _, method in ipairs({
                "execute", "exec", "query", "nrows", "urows", "rows",
                "isopen", "last_insert_rowid", "changes", "total_changes",
                "errmsg", "errcode", "busy_timeout", "interrupt",
            }) do
                proxy[method] = forward(method)
            end
            proxy.prepare = function(_, sql)
                local stmt, err = db:prepare(sql)
                if not stmt then return nil, err end
                local out = {}
                for _, method in ipairs({
                    "bind", "bind_values", "bind_all", "step", "reset",
                    "finalize", "columns", "get_value", "get_names",
                    "get_types", "nrows", "urows", "rows",
                }) do
                    if type(stmt[method]) == "function" then
                        out[method] = function(_, ...)
                            return stmt[method](stmt, ...)
                        end
                    end
                end
                return out
            end
            return proxy
        end

        local function wrap_native_db(db)
            local proxy = {}
            local db_safe_methods = {
                "execute", "exec", "query", "prepare", "nrows", "urows", "rows",
                "close", "isopen", "last_insert_rowid", "changes", "total_changes",
                "errmsg", "errcode", "error_code", "error_message",
                "busy_timeout", "busy_handler", "interrupt", "close_vm",
            }
            for _, method in ipairs(db_safe_methods) do
                if method ~= "query" and method ~= "prepare" and method ~= "exec" then
                    proxy[method] = function(_, ...) return db[method](db, ...) end
                end
            end
            proxy.exec = function(_, sql) return db:execute(sql) end
            proxy.prepare = function(_, sql)
                local raw, err = db:prepare(sql)
                if not raw then return nil, err end
                local stmt = {}
                for _, method in ipairs({"bind_values", "step", "nrows", "urows", "rows", "reset", "finalize", "columns", "get_value", "get_names", "get_types"}) do
                    if raw[method] then
                        stmt[method] = function(_, ...) return raw[method](raw, ...) end
                    end
                end
                stmt.bind_all = stmt.bind_values
                return stmt
            end
            proxy.query = function(_, sql, ...)
                local stmt, err = proxy.prepare(proxy, sql)
                if not stmt then return nil, err end
                local args = {...}
                if #args > 0 then
                    local ok, bind_err = stmt:bind_values(table.unpack(args))
                    if not ok then stmt:finalize(); return nil, bind_err end
                end
                local rows = {}
                for row in stmt:nrows() do rows[#rows + 1] = row end
                stmt:finalize()
                return rows
            end
            return proxy
        end

        local function sandbox_sqlite3_open(name)
            if type(name) ~= "string" or name == "" then
                return nil, "invalid db name"
            end
            if name:find("%.%./") or name:find("/%.%.") or name:find("^%.%.$") or name:find("/") then
                return nil, "invalid db name"
            end
            local attr = lfs.attributes(db_dir)
            if not attr then
                lfs.mkdir(db_dir)
            end
            local db, err = sqlite3.open(db_dir .. "/" .. name)
            if not db then return nil, err end
            return wrap_native_db(db)
        end

        local function sandbox_print(...)
            local parts = {}
            for i = 1, select("#", ...) do
                parts[i] = tostring(select(i, ...))
            end
            local msg = table.concat(parts, "\t")
            print("[" .. slug .. "]", msg)
            append_site_log(sk, "print", msg)
        end

        local sandbox_pcall, sandbox_xpcall, sandbox_coroutine =
            require("lua_exec_control").sandbox_api(check_deadline)
        local env = {
            tonumber = tonumber,
            tostring = tostring,
            pairs = pairs,
            ipairs = ipairs,
            next = next,
            pcall = sandbox_pcall,
            xpcall = sandbox_xpcall,
            error = error,
            assert = assert,
            rawget = rawget,
            rawset = rawset,
            rawequal = rawequal,
            rawlen = rawlen,
            print = sandbox_print,
            type = type,
            select = select,
            unpack = table.unpack or unpack,
            coroutine = sandbox_coroutine,
            setmetatable = setmetatable,
            getmetatable = getmetatable,
            load = function(chunk, chunkname, _, custom_env)
                return load(chunk, chunkname or "=(load)", "t", custom_env or env)
            end,

            string = string,
            math = math,
            table = table,
            -- Root + global unrestricted or the slug's lua scope gets host os/io/lfs
            -- (including os.execute, os.getenv, io.popen, and host paths).
            -- Otherwise safe subsets are exposed and dangerous fields are omitted.
            os = user_is_root and os or sandbox_os,
            utf8 = utf8,
            io = user_is_root and io or sandbox_io,
            lfs = user_is_root and lfs or sandbox_lfs,
            debug = setmetatable({
                traceback = debug.traceback,
                getinfo = debug.getinfo,
            }, {__index = function(_, k)
                error("debug." .. tostring(k) .. " is not allowed in sandbox")
            end}),

            base64 = require "base64",
            md5 = require "md5",
            openssl = require "openssl",
            zlib = require "zlib",
            iconv = require "iconv",
            curlimp = curlimp and setmetatable({
                request = function(args)
                    if type(args) == "table" and args.cainfo == nil then
                        local ok_ca, ssl_ca = pcall(require, "ssl_ca")
                        local effective = ok_ca and type(ssl_ca) == "table" and ssl_ca.get_effective_cainfo
                            and ssl_ca.get_effective_cainfo() or nil
                        if effective and effective ~= "" then
                            local copy = {}
                            for k, v in pairs(args) do copy[k] = v end
                            copy.cainfo = effective
                            args = copy
                        end
                    end
                    return curlimp.request(args)
                end,
            }, {__index = curlimp}) or nil,  -- nil when native module unavailable (non-Xcode/Docker builds)
            -- AES-GCM + AAD. Backed by luafan2's fan.crypto.gcm; the v1 webase
            -- gcm.so native module was retired when luafan2 absorbed webase.
            gcm = (function()
                local ok, f = pcall(require, "fan")
                return ok and f.crypto and f.crypto.gcm or nil
            end)(),
            utils = {
                gettime = utils.gettime,
            },
            json = sandbox_json,
            lru = lru,

            fan = {
                json = sandbox_json,
                sleep = function(sec)
                    if type(sec) ~= "number" then
                        error("fan.sleep: seconds number required", 2)
                    end
                    if sec > 60 then
                        error("fan.sleep: argument is in seconds (e.g. 1.0), got " .. tostring(sec) .. " — did you pass milliseconds?", 2)
                    end
                    -- Under wall-clock deadline (exec_lua/exec_module), single sleep max 5s.
                    if current_deadline() then
                        if sec > SLEEP_MAX_SEC then
                            error("fan.sleep: max " .. SLEEP_MAX_SEC .. "s per call under exec timeout (got " .. tostring(sec) .. ")", 2)
                        end
                        local left = check_deadline()
                        if left and sec > left then
                            error("fan.sleep: " .. tostring(sec) .. "s exceeds remaining exec budget " .. string.format("%.3f", left) .. "s", 2)
                        end
                    end
                    check_deadline()
                    local r = fan.sleep(sec)
                    check_deadline()
                    return r
                end,
                log = {
                    error = function(...) sandbox_print("[ERROR]", ...) end,
                    warn = function(...) sandbox_print("[WARN]", ...) end,
                    info = function(...) sandbox_print("[INFO]", ...) end,
                    debug = function(...) sandbox_print("[DEBUG]", ...) end,
                    trace = function(...) end,
                },
                http = (function()
                    local core = require "http_compat"
                    local dispatcher = require "fan.http"
                    local default_cookiejar = resolve_sandbox_path("cookies.txt")
                    local port = os.getenv("SERVICE_PORT") or "8080"
                    local local_prefix = "http://127.0.0.1:" .. port .. "/" .. slug .. "/"
                    local internal_token = tostring(user_id) .. ":" .. INTERNAL_SECRET
                    local SSL_SKIP_VERIFY = os.getenv("SSL_SKIP_VERIFY") == "1" and 0 or nil
                    local function wrap(fn, method)
                        return function(arg)
                            local left = check_deadline()
                            if type(arg) == "string" then
                                arg = {url = arg}
                            end
                            if type(arg) == "table" then
                                if arg.cookiejar then
                                    local resolved, err = resolve_sandbox_path(arg.cookiejar)
                                    if not resolved then return nil, err end
                                    arg.cookiejar = resolved
                                else
                                    arg.cookiejar = default_cookiejar
                                end
                                if type(arg.url) == "string" and arg.url:sub(1, 1) == "/" then
                                    arg.url = local_prefix .. arg.url:sub(2)
                                    if not arg.headers then arg.headers = {} end
                                    arg.headers["X-Internal-Token"] = internal_token
                                end
                                if type(arg.url) == "string" and local_http_guard.is_loopback_url(arg.url) then
                                    arg.headers = local_http_guard.child_headers(arg.headers)
                                end
                                if SSL_SKIP_VERIFY and arg.ssl_verifypeer == nil then
                                    arg.ssl_verifypeer = SSL_SKIP_VERIFY
                                end
                                -- Cap request + connect timeouts by remaining wall-clock budget.
                                if left then
                                    if left <= 0 then
                                        error("execution timeout: wall-clock limit exceeded", 2)
                                    end
                                    local req_timeout = tonumber(arg.timeout)
                                    if not req_timeout or req_timeout > left then
                                        arg.timeout = left
                                    end
                                    local conn_timeout = tonumber(arg.conntimeout)
                                    -- Always set connect budget under wall-clock deadline
                                    -- (timeout alone is low-speed and will not cut blackhole connects).
                                    if not conn_timeout or conn_timeout > left then
                                        arg.conntimeout = left
                                    end
                                end
                            end
                            -- Extract sandbox-only opt before calling the selected backend.
                            local no_charset_convert = nil
                            if type(arg) == "table" then
                                no_charset_convert = arg.no_charset_convert
                                arg.no_charset_convert = nil
                            end
                            local backend = get_fan_http_backend()
                            if backend == "lua" then arg.backend = "lua" end
                            local proxy_opts, proxy_err = global_http_proxy.apply_http_options(arg)
                            if not proxy_opts then
                                return {error = tostring(proxy_err or "HTTP proxy request failed")}
                            end
                            arg = proxy_opts
                            local r
                            if backend == "lua" then
                                arg.backend = "lua"
                                local request_err
                                r, request_err = dispatcher[method](arg)
                                if not r then r = {error = tostring(request_err or "HTTP request failed")} end
                            else
                                r = fn(arg)
                            end
                            check_deadline()
                            if r then convert_body_to_utf8(r, {no_charset_convert = no_charset_convert}) end
                            return r
                        end
                    end
                    return {
                        get = wrap(core.get, "get"), post = wrap(core.post, "post"),
                        put = wrap(core.put, "put"), patch = wrap(core.patch, "patch"),
                        delete = wrap(core.delete, "delete"), head = wrap(core.head, "head"),
                        escape = core.escape, unescape = core.unescape,
                    }
                end)(),
                tcpd = (function()
                    local core = require "fan.tcpd"
                    local config = require "config"
                    local function resolve_cainfo(configured)
                        local candidates = {}
                        if type(configured) == "string" and configured ~= "" then
                            table.insert(candidates, configured)
                        end
                        local ok_ca, ssl_ca = pcall(require, "ssl_ca")
                        if ok_ca and type(ssl_ca) == "table" and type(ssl_ca.get_effective_cainfo) == "function" then
                            local effective = ssl_ca.get_effective_cainfo()
                            if type(effective) == "string" and effective ~= "" then
                                table.insert(candidates, effective)
                            end
                        end
                        table.insert(candidates, "/etc/ssl/certs/ca-certificates.crt")
                        table.insert(candidates, "/etc/ssl/cert.pem")
                        table.insert(candidates, "/etc/pki/tls/certs/ca-bundle.crt")
                        table.insert(candidates, (WORKDIR or "") .. "cacert.pem")
                        for _, path in ipairs(candidates) do
                            if lfs.attributes(path, "mode") == "file" then
                                return path
                            end
                        end
                        return nil
                    end
                    local function apply_ssl_defaults(params)
                        if type(params) == "table" and params.ssl then
                            if not params.cainfo then
                                params.cainfo = resolve_cainfo(config.cainfo)
                            else
                                params.cainfo = resolve_cainfo(params.cainfo)
                            end
                            if not params.capath then
                                params.capath = config.capath
                            end
                        end
                        return params
                    end
                    return setmetatable({}, {
                        __index = function(_, k)
                            if k == "connect" then
                                return function(params)
                                    return core.connect(apply_ssl_defaults(params))
                                end
                            end
                            return core[k]
                        end,
                    })
                end)(),
                -- Preferred native coroutine and callback network APIs.
                -- fan.udp and fan.tcp are C-level sub-tables of the built-in fan module.
                udp = fan.udp,
                tcp = fan.tcp,
                -- Deprecated v1 compatibility shim; prefer fan.udp / fan.tcp.
                udpd = require "fan.udpd",
                popen = user_is_root and require "fan.popen" or nil,
                -- HTTP server. Sandbox exposes it at the same trust level as
                -- fan.tcpd.bind: the site is free to open a listener on any
                -- host/port it can reach; the port is unauthenticated by
                -- luan and reachable from anything that can talk to the bind
                -- host. Pin to the C core so behaviour does not silently
                -- change with the HTTPD_USING_CORE env flag.
                httpd = require "fan.httpd",
                stream = require "fan.stream",
                -- Binary table codec (encode/decode/symbol/sample). Pure data; no I/O.
                objectbuf = require "fan.objectbuf",
                data2hex = fan.data2hex,
                hex2data = fan.hex2data,
            },

            sqlite3_open = sandbox_sqlite3_open,
            sqlite3 = (function()
                local proxy_lib = {}
                for k, v in pairs(sqlite3) do
                    if type(v) == "number" or type(v) == "string" then
                        proxy_lib[k] = v
                    end
                end
                proxy_lib.version = sqlite3.version
                proxy_lib.lversion = sqlite3.lversion
                proxy_lib.complete = sqlite3.complete
                proxy_lib.open = sandbox_sqlite3_open
                proxy_lib.open_memory = function()
                    local db, err = sqlite3.open_memory()
                    if not db then return nil, err end
                    return wrap_native_db(db)
                end
                return proxy_lib
            end)(),
            chat_db = injected_chat_db and injected_chat_db.db and wrap_chat_db(injected_chat_db.db) or nil,
            orm = require "orm_compat",
            ENV = site_envs[sk] or {},
            ai_client = build_ai_client(user_id),
            list_providers = function()
                local result = {}
                for _, p in ipairs(get_providers_for_user(user_id)) do
                    local entry = {
                        name = p.name,
                        type = p.type or "openai",
                        model = p.model,
                        models = p.models,
                        max_tokens = p.max_tokens,
                        context_length = p.context_length,
                    }
                    table.insert(result, entry)
                end
                return result
            end,
            get_user_prefs = function()
                local uc = get_user_config(user_id)
                return {
                    ai_timeout = tonumber(uc.ai_timeout) or 60,
                    ai_retries = tonumber(uc.ai_retries) or 3,
                    ai_retry_delay_ms = tonumber(uc.ai_retry_delay_ms) or 0,
                    timezone = uc.timezone or "UTC",
                    language = uc.language,
                }
            end,
            get_user_providers = function()
                local db_user = ctxpool:safe(function(ctx)
                    return ctx.user("one", "where id=?", user_id)
                end)
                local config_str = (db_user and db_user.config) or "{}"
                local cok, cfg = pcall(json.decode, config_str)
                if not cok or type(cfg) ~= "table" then cfg = {} end
                return ph.sanitize_list(cfg.ai_providers or {})
            end,
            set_user_providers = function(new_providers)
                if type(new_providers) ~= "table" then return nil, "providers must be an array" end
                -- Accept both set_user_providers(array) and set_user_providers({providers=array})
                if new_providers.providers and type(new_providers.providers) == "table" then
                    new_providers = new_providers.providers
                end
                local ok2, err2 = ctxpool:safe(function(ctx)
                    local u = ctx.user("one", "where id=?", user_id)
                    if not u then return nil, "user not found" end
                    local cok, cfg = pcall(json.decode, u.config or "{}")
                    if not cok or type(cfg) ~= "table" then cfg = {} end
                    local old = cfg.ai_providers or {}
                    local merged, merr = ph.merge_providers(old, new_providers)
                    if not merged then return nil, merr end
                    ph.preserve_fail_count(old, merged)
                    cfg.ai_providers = merged
                    u.config = json.encode(cfg)
                    u:update()
                    return true
                end)
                if not ok2 then return nil, err2 or "save failed" end
                return true
            end,
        }
        if mcp_allowed then
            env.get_global_providers = function()
                local cfg = read_config_table()
                return ph.sanitize_list(cfg.ai_providers or {})
            end
            env.set_global_providers = function(new_providers)
                if type(new_providers) ~= "table" then return nil, "providers must be an array" end
                if new_providers.providers and type(new_providers.providers) == "table" then
                    new_providers = new_providers.providers
                end
                local cfg = read_config_table()
                local old = cfg.ai_providers or {}
                local merged, merr = ph.merge_providers(old, new_providers)
                if not merged then return nil, merr end
                ph.preserve_fail_count(old, merged)
                cfg.ai_providers = merged
                if not write_config_table(cfg) then return nil, "cannot write config" end
                return true
            end
        end
        env._G = env
        env.loadstring = env.load

        -- Root users get an `mcp` namespace that uses the same scoped MCP/Git
        -- policy as the Agent tools. Non-root users don't see it.
        if mcp_allowed then
            local ok, agent_tools = pcall(require, "agent_tools")
            if ok and agent_tools.build_mcp_namespace then
                env.mcp = agent_tools.build_mcp_namespace(
                    user_id,
                    slug,
                    function(uid, target_slug)
                        return site_dir_path(uid, target_slug)
                    end,
                    agent_tools.user_is_root_unrestricted
                )
            end
        end

        if not site_sandboxes[sk] then
            site_sandboxes[sk] = {module_cache = {}, shared_state = {}}
        end
        local shared = site_sandboxes[sk]
        env._S = shared.shared_state

        env.require = function(name)
            if shared.module_cache[name] then return shared.module_cache[name] end
            if type(name) == "string" and name:match("^[%w_]+$") then
                if not (shared.module_loading and shared.module_loading[name]) then
                    local module_path = workspace_root .. "/module/" .. name .. ".lua"
                    local f = io.open(module_path, "r")
                    if f then
                        local content = f:read("*a")
                        f:close()
                        if not shared.module_loading then shared.module_loading = {} end
                        shared.module_loading[name] = true
                        local mod_env = build_sandbox(user_id, slug)
                        local func, err = load(content, "=module/" .. name, "t", mod_env)
                        if func then track_loaded_func(user_id, slug, "module/" .. name .. ".lua", content, func) end
                        if not func then
                            shared.module_loading[name] = nil
                            error("module '" .. name .. "' compile error: " .. tostring(err))
                        end
                        local ok, ret = sandboxed_pcall_ctx({
                            user_id = user_id, slug = slug, kind = "module", name = "module/" .. name,
                        }, func)
                        shared.module_loading[name] = nil
                        if not ok then
                            error("module '" .. name .. "' load error: " .. tostring(ret))
                        end
                        local mod = ret or true
                        shared.module_cache[name] = mod
                        return mod
                    end
                end
            end
                if env[name] then return env[name] end
            if name == "json" then return sandbox_json end
            local dotted = env
            for part in name:gmatch("[^%.]+") do
                if type(dotted) ~= "table" then dotted = nil; break end
                dotted = dotted[part]
            end
            if dotted then return dotted end
            error("module '" .. name .. "' not available in sandbox")
        end

        env.invoke = function(target_slug, module_name, method_name, ...)
            if type(target_slug) ~= "string" or not target_slug:match("^[%w_%-]+$") then
                return nil, "invalid slug"
            end
            if target_slug == slug then
                return nil, "cannot invoke current slug"
            end
            if type(module_name) ~= "string" or not module_name:match("^[%w_]+$") then
                return nil, "invalid module name"
            end
            if type(method_name) ~= "string" or not method_name:match("^[%w_]+$") then
                return nil, "invalid method name"
            end
            local em = D.exec_module
            if type(em) ~= "function" then
                return nil, "exec_module unavailable"
            end
            local results, err = em(user_id, target_slug, module_name, method_name, {...})
            if not results then
                return nil, err
            end
            return table.unpack(results)
        end

        if type(notify_cron_creator) == "function" then
            env.notify_cron_creator = function(message)
                if type(message) ~= "string" or message == "" then
                    return nil, "message required"
                end
                return notify_cron_creator(message)
            end
        end

        return env
    end
    return {
        build_ai_client = build_ai_client,
        build_sandbox = build_sandbox,
    }
end

return M
