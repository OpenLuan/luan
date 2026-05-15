-- mcp_client_ssh.lua: Built-in SSH MCP service (OpenSSH CLI via fan.popen).
--
-- Settings only enables transport=ssh (no fixed host). Agent opens a session
-- with host / user / port plus identity_file and/or password; later calls pass
-- the numeric session_id returned by the server. An authorized Service Connection
-- is selected with service_connection_id, which is distinct from session_id.
-- identity_file and local scp paths must stay inside the site sandbox (cwd).
-- Remote paths unrestricted.
--
-- Sessions:
--   - Per MCP client instance, which is pooled per site cwd (slug isolation).
--   - session_id is a per-client incrementing integer string ("1","2","3",…).
--   - Omit session_id => always open a NEW session (no auto host fingerprint).
--   - Pass session_id => reuse that ControlMaster; host/auth may be omitted.
--   - ssh_list shows sessions + last tool/command for agents that forgot the id.
--   - ControlPath under short mux root (see choose_mux_root), not deep cwd.
--
-- Auth:
--   - Public key: identity_file (sandbox-relative); optional tool arg
--     `passphrase` unlocks an encrypted private key.
--   - Server password: tool arg `password` (PasswordAuthentication via
--     SSH_ASKPASS; never on argv / MCP config). Not kbd-interactive.
--   - Both may be set (PreferredAuthentications=publickey,password).
-- Secrets are cached in-memory only after ControlMaster starts successfully,
-- until ssh_disconnect / client close (or auth-related master failure).
-- Non-interactive exec only (no PTY / vi / top).

local fan = require "fan"
local wait_poll = require "wait_poll"
local popen = require "fan.popen"
local process_manager = require "process_manager"
local json = require "fan.json"
local lfs = require "lfs"
local service_connections = require "service_connections"

local M = {}
local mt = {}
mt.__index = mt

local MAX_OUTPUT = 1024 * 1024  -- 1MB cap to prevent OOM; spill to tmp/ handles display
local DEFAULT_CONNECT_TIMEOUT = 15
local DEFAULT_EXEC_TIMEOUT = 60
local MAX_EXEC_TIMEOUT = 270 -- 4m30s hard cap for ssh_exec/ssh_attach waits
local DEFAULT_TRANSFER_TIMEOUT = MAX_EXEC_TIMEOUT
local MUX_DIR_NAME = ".ssh_mux"

local function clamp_wait_timeout(value, fallback)
    local timeout = tonumber(value) or (fallback or DEFAULT_EXEC_TIMEOUT)
    if timeout < 1 then timeout = 1 end
    if timeout > MAX_EXEC_TIMEOUT then timeout = MAX_EXEC_TIMEOUT end
    return timeout
end
local MAX_SESSIONS = 3
local MIN_CONFIGURED_SESSIONS = 1
local MAX_SECRET_LEN = 4096

-- JSON/browser numbers must round-trip exactly; this is not a resource quota.
function M.normalize_max_sessions(value)
    local n = tonumber(value)
    if n and n >= MIN_CONFIGURED_SESSIONS and n <= 9007199254740991 and n == math.floor(n) then
        return n
    end
    return MAX_SESSIONS
end

local function configured_max_sessions(client)
    return M.normalize_max_sessions(client._ssh_max_sessions)
end

local function shell_quote(s)
    if not s or s == "" then return "''" end
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function resolve_bin(name)
    local search = {}
    local seen = {}
    local function add(p)
        if p and p ~= "" and not seen[p] then
            seen[p] = true
            table.insert(search, p)
        end
    end
    local env_path = os.getenv("PATH") or ""
    for p in env_path:gmatch("[^:]+") do add(p) end
    add("/usr/local/bin")
    add("/opt/homebrew/bin")
    add("/usr/bin")
    add("/bin")
    add("/usr/sbin")
    add("/sbin")
    for _, dir in ipairs(search) do
        local full = dir .. "/" .. name
        local attr = lfs.attributes(full)
        if attr and attr.mode == "file" then
            return full
        end
    end
    return nil
end

local function mkdir_p(path)
    if not path or path == "" or path == "/" then return true end
    local attr = lfs.attributes(path)
    if attr and attr.mode == "directory" then return true end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= path then
        local ok, err = mkdir_p(parent)
        if not ok then return nil, err end
    end
    local ok, err = lfs.mkdir(path)
    if not ok then
        local a2 = lfs.attributes(path)
        if a2 and a2.mode == "directory" then return true end
        return nil, err or "mkdir failed"
    end
    return true
end

-- Normalize relative path under sandbox root. Rejects .. and absolute escape.
local function resolve_under_sandbox(root, rel, what)
    what = what or "path"
    if type(root) ~= "string" or root == "" then
        return nil, "sandbox cwd required"
    end
    if type(rel) ~= "string" or rel == "" then
        return nil, what .. " required"
    end
    if rel:match("[\n\r\0]") then
        return nil, "invalid " .. what
    end
    if rel:match("%.%.") then
        return nil, what .. " must not contain .."
    end
    rel = rel:gsub("^%./", "")
    if rel:match("^/") then
        return nil, what .. " must be relative to site sandbox"
    end
    local full = root .. "/" .. rel
    local norm_root = root:gsub("/+$", "")
    if full:sub(1, #norm_root) ~= norm_root then
        return nil, what .. " escapes sandbox"
    end
    local sep = full:sub(#norm_root + 1, #norm_root + 1)
    if sep ~= "" and sep ~= "/" then
        return nil, what .. " escapes sandbox"
    end
    return full, rel
end

local function safe_host(s)
    if type(s) ~= "string" or s == "" then return nil end
    -- Reject shell metacharacters, whitespace, quotes. ':' rejected too:
    -- IPv6 literals are not supported (target = user@host would be ambiguous).
    if s:match("[\n\r;|&`$(){}%s\"':]") then return nil end
    if s:match("^%-") then return nil end
    return s
end

local function safe_user(s)
    if s == nil or s == "" then return nil end
    if type(s) ~= "string" then return nil end
    if not s:match("^[%w._%-]+$") then return nil end
    return s
end

local function safe_port(n)
    local p = tonumber(n)
    if not p or p < 1 or p > 65535 then return nil end
    return math.floor(p)
end

-- Numeric session tickets only ("1","2",…); server assigns on open.
local function safe_session_id(s)
    if s == nil or s == "" then return nil end
    if type(s) == "number" then
        if s ~= s or s < 1 or s > 1000000 or s ~= math.floor(s) then
            return nil
        end
        return tostring(math.floor(s))
    end
    if type(s) ~= "string" then return nil end
    if not s:match("^%d+$") then return nil end
    local n = tonumber(s)
    if not n or n < 1 or n > 1000000 then return nil end
    return tostring(n)
end

local function allocate_session_id(client)
    local n = (client._next_session_id or 0) + 1
    client._next_session_id = n
    return tostring(n)
end

local function count_sessions(client)
    local n = 0
    for _ in pairs(client._sessions or {}) do n = n + 1 end
    return n
end

local function truncate_cmd(s, max_len)
    max_len = max_len or 200
    if type(s) ~= "string" then return "" end
    s = s:gsub("[\r\n]+", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #s > max_len then
        return s:sub(1, max_len) .. "…"
    end
    return s
end

local function note_session_activity(sess, tool, command)
    if not sess then return end
    sess.last_tool = tool
    if command ~= nil then
        sess.last_command = truncate_cmd(command, 200)
    end
    sess.last_used = os.time()
end

local function format_session_banner(session_id)
    return "session_id=" .. tostring(session_id)
end

local function safe_remote_path(p)
    if type(p) ~= "string" or p == "" then return nil, "remote path required" end
    if p:match("[\n\r\0]") then return nil, "invalid remote path" end
    return p
end

-- One-line secrets for SSH_ASKPASS (key passphrase or server password).
local function normalize_secret(v, what)
    what = what or "secret"
    if v == nil then return nil end
    if type(v) ~= "string" then return nil, what .. " must be a string" end
    if v == "" then return nil end
    if #v > MAX_SECRET_LEN then
        return nil, what .. " too long"
    end
    if v:find("\0", 1, true) then
        return nil, what .. " must not contain NUL"
    end
    -- askpass helper returns one line via head -n 1
    if v:find("[\r\n]") then
        return nil, what .. " must be a single line"
    end
    return v
end


local function fingerprint(s)
    local h = 2166136261
    for i = 1, #s do
        h = (h ~ s:byte(i)) * 16777619
        h = h % 4294967296
    end
    return string.format("%08x", h)
end

-- ControlPath (and secret) directory. Must stay SHORT: Unix domain sockets
-- cap the path at ~104 bytes (macOS) and OpenSSH appends a random suffix when
-- starting a master. The site sandbox cwd is often deep, so we use a short
-- base (/tmp or a short $TMPDIR) namespaced by a cwd fingerprint for per-site
-- isolation — never the deep sandbox path itself.
local function choose_mux_root(cwd)
    local bases = {}
    local tmp = os.getenv("TMPDIR")
    -- Only trust TMPDIR if it is actually short; macOS /var/folders/... is long.
    if type(tmp) == "string" and tmp ~= "" and #tmp <= 20 then
        bases[#bases + 1] = tmp:gsub("/+$", "")
    end
    bases[#bases + 1] = "/tmp"
    local base = bases[1]
    return base .. "/luan_ssh/" .. fingerprint(cwd)
end

-- Redact secrets from command output (best-effort; never log secrets ourselves).
local MIN_SECRET_SCRUB_LEN = 8  -- skip scrubbing short secrets to avoid false positives

local function scrub_output(s, secrets)
    if type(s) ~= "string" or s == "" then return s end
    if type(secrets) ~= "table" then
        if type(secrets) == "string" and secrets ~= "" then
            secrets = {secrets}
        else
            return s
        end
    end
    for _, secret in ipairs(secrets) do
        if type(secret) == "string" and #secret >= MIN_SECRET_SCRUB_LEN then
            s = s:gsub(secret:gsub("(%W)", "%%%1"), "***")
        end
    end
    return s
end

local function conn_secrets(conn, client)
    local list = {}
    if conn then
        if type(conn.passphrase) == "string" and conn.passphrase ~= "" then
            list[#list + 1] = conn.passphrase
        end
        if type(conn.password) == "string" and conn.password ~= "" then
            list[#list + 1] = conn.password
        end
    end
    -- Also redact the sandbox cwd (absolute host path) so scp / command output
    -- never leaks the host filesystem layout (e.g. /Users/.../workspaces/…).
    if type(client) == "table" and type(client._cwd) == "string"
        and client._cwd ~= "" then
        list[#list + 1] = client._cwd
    end
    return list
end

-- Stream redaction before capture/spooling; retain only possible secret prefixes.
local function stream_scrubber(secrets)
    local pending = {stdout = "", stderr = ""}
    local patterns = {}
    for _, secret in ipairs(secrets) do
        if type(secret) == "string" and secret ~= "" then patterns[#patterns + 1] = secret end
    end
    table.sort(patterns, function(a, b) return #a > #b end)
    return function(stream, data, final)
        local text = pending[stream] .. data
        local output, position = {}, 1
        while position <= #text do
            local matched, partial = nil, false
            for _, secret in ipairs(patterns) do
                if text:sub(position, position + #secret - 1) == secret then matched = secret; break end
                local rest_length = #text - position + 1
                if not final and rest_length < #secret and secret:sub(1, rest_length) == text:sub(position) then partial = true end
            end
            if matched then output[#output + 1] = "***"; position = position + #matched
            elseif partial then break
            else output[#output + 1] = text:sub(position, position); position = position + 1 end
        end
        pending[stream] = text:sub(position)
        return table.concat(output)
    end
end

-- opts.env: extra env for child; opts.secrets for scrubbing errors
local function run_argv(argv, wait_cap, opts)
    opts = opts or {}
    wait_cap = tonumber(wait_cap) or DEFAULT_EXEC_TIMEOUT
    if wait_cap < 1 then wait_cap = 1 end
    if wait_cap > MAX_EXEC_TIMEOUT then wait_cap = MAX_EXEC_TIMEOUT end

    local parts = {}
    for _, a in ipairs(argv) do
        table.insert(parts, shell_quote(tostring(a)))
    end
    -- exec makes the owned leader rsync itself, not an intermediate shell.
    local cmd = (opts.resume_transfer and "exec " or "") .. table.concat(parts, " ") .. " 2>&1"
    local result, spawn_err = process_manager.run({
        command = {"/bin/sh", "-c", cmd},
        env = opts.env,
        timeout = wait_cap,
        capture_limit = MAX_OUTPUT,
        close_on_truncate = opts and opts.close_on_truncate == true,
        allow_truncated = opts and opts.allow_truncated == true,
        process_group = true,
        owner = {kind = "ssh-control"},
        timeout_grace = opts.resume_transfer and 2 or nil,
        on_timeout = opts.resume_transfer and function(proc)
            local pid = proc:getpid()
            if not pid or pid <= 1 then return false end
            -- Leave ssh alive long enough for receiver-side partial cleanup.
            return fan.posix.kill(pid, fan.posix.signals.SIGINT)
        end or nil,
    })
    if not result then
        return nil, "spawn failed: " .. tostring(spawn_err)
    end
    local out = result.stdout
    if result.truncated then out = out .. "\n... [truncated at 1MB]" end
    out = scrub_output(out, opts.secrets)
    if result.timed_out then
        return out, string.format("timeout after %ss (killed)", tostring(wait_cap))
    end
    if result.truncated and not opts.allow_truncated then
        return out, "output exceeded 1MB (killed)"
    end
    if result.exit_code and result.exit_code ~= 0 then
        return out, "exit code " .. tostring(result.exit_code)
    end
    return out, nil
end

-- Write askpass helper under sandbox mux dir.
-- Supports key passphrase and/or server password (prompt text discriminates).
-- Returns env table for ssh child, and cleanup function (always call).
local function make_askpass_env(client, session_key, passphrase, password)
    local has_pp = type(passphrase) == "string" and passphrase ~= ""
    local has_pw = type(password) == "string" and password ~= ""
    if not has_pp and not has_pw then
        return nil, nil
    end
    local mux_dir = client._mux_root or (client._cwd .. "/" .. MUX_DIR_NAME)
    local ok_m, merr = mkdir_p(mux_dir)
    if not ok_m then return nil, nil, "cannot create mux dir: " .. tostring(merr) end

    local pp_path = has_pp and (mux_dir .. "/.pp_" .. session_key) or nil
    local pw_path = has_pw and (mux_dir .. "/.pw_" .. session_key) or nil
    local ask_path = mux_dir .. "/askpass_" .. session_key .. ".sh"

    if has_pp then
        local pf, perr = io.open(pp_path, "w")
        if not pf then
            return nil, nil, "cannot write passphrase file: " .. tostring(perr)
        end
        pf:write(passphrase)
        pf:close()
        pcall(os.execute, "chmod 600 " .. shell_quote(pp_path))
    end
    if has_pw then
        local wf, werr = io.open(pw_path, "w")
        if not wf then
            if pp_path then pcall(os.remove, pp_path) end
            return nil, nil, "cannot write password file: " .. tostring(werr)
        end
        wf:write(password)
        wf:close()
        pcall(os.execute, "chmod 600 " .. shell_quote(pw_path))
    end

    local af, aerr = io.open(ask_path, "w")
    if not af then
        if pp_path then pcall(os.remove, pp_path) end
        if pw_path then pcall(os.remove, pw_path) end
        return nil, nil, "cannot write askpass: " .. tostring(aerr)
    end
    -- No secret in the script body — only paths via env. OpenSSH passes the
    -- prompt as $1; only a prompt mentioning "passphrase" gets the key passphrase.
    -- Never fall back to the passphrase for a server-password prompt (that would
    -- send the private-key passphrase to the remote host).
    af:write("#!/bin/sh\n")
    af:write("# LUAN SSH askpass (auto-generated; do not edit)\n")
    af:write("prompt=\"$1\"\n")
    af:write("case \"$prompt\" in\n")
    af:write("  *[Pp]assphrase*)\n")
    af:write("    if [ -n \"$LUAN_SSH_PP_FILE\" ] && [ -f \"$LUAN_SSH_PP_FILE\" ]; then\n")
    af:write("      exec head -n 1 \"$LUAN_SSH_PP_FILE\"\n")
    af:write("    fi\n")
    af:write("    exit 1\n")
    af:write("    ;;\n")
    af:write("esac\n")
    af:write("if [ -n \"$LUAN_SSH_PW_FILE\" ] && [ -f \"$LUAN_SSH_PW_FILE\" ]; then\n")
    af:write("  exec head -n 1 \"$LUAN_SSH_PW_FILE\"\n")
    af:write("fi\n")
    af:write("exit 1\n")
    af:close()
    pcall(os.execute, "chmod 700 " .. shell_quote(ask_path))

    local env = {
        SSH_ASKPASS = ask_path,
        -- OpenSSH 8.4+: use askpass even without TTY/DISPLAY
        SSH_ASKPASS_REQUIRE = "force",
        -- Some builds still want DISPLAY set when using askpass
        DISPLAY = os.getenv("DISPLAY") or ":0",
    }
    if pp_path then env.LUAN_SSH_PP_FILE = pp_path end
    if pw_path then env.LUAN_SSH_PW_FILE = pw_path end

    local function cleanup()
        if pp_path then pcall(os.remove, pp_path) end
        if pw_path then pcall(os.remove, pw_path) end
        pcall(os.remove, ask_path)
    end

    return env, cleanup
end

local function child_env_with(ask_env)
    local env = {}
    -- Preserve PATH for ssh binary resolution inside child if needed
    local path = os.getenv("PATH")
    if path then env.PATH = path end
    if type(ask_env) == "table" then
        for k, v in pairs(ask_env) do
            env[k] = v
        end
    end
    return env
end

local function resolve_system_identity(path)
    if type(path) ~= "string" or path == "" then return nil, nil, nil end
    if path:sub(1, 1) ~= "/" or path:find("[%z\r\n]") then
        return nil, nil, "identity_file must be an absolute system path"
    end
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then
        return nil, nil, "identity_file not found on server"
    end
    return path, path, nil
end

local function resolve_identity(client, id_rel)
    if type(id_rel) == "string" and id_rel == "" then id_rel = nil end
    if type(id_rel) ~= "string" then return nil, nil, nil end
    local abs, id_norm_or_err = resolve_under_sandbox(client._cwd, id_rel, "identity_file")
    if not abs then
        return nil, nil, id_norm_or_err
    end
    local id_attr = lfs.attributes(abs)
    if not id_attr or id_attr.mode ~= "file" then
        return nil, nil, "identity_file not found in sandbox: " .. tostring(id_rel)
    end
    return abs, id_rel, nil
end

-- Parse connection args. With session_id: reuse tracked session (host/auth optional).
-- Without session_id: always allocate a NEW numeric id (no host-fingerprint auto key).
-- service_connection_id selects an authorized Service Connection; the legacy
-- connection_id alias remains accepted for compatibility but is not advertised.
local function parse_conn(client, args, opts)
    args = args or {}
    local defaults = client._defaults or {}
    local configured = nil
    local service_id = args.service_connection_id
    if service_id == nil or service_id == "" then service_id = args.connection_id end
    if service_id ~= nil and service_id ~= "" then
        local resolved, cerr = service_connections.resolve_for_slug(service_id, client._slug)
        if not resolved then return nil, cerr or "service connection unavailable" end
        configured = resolved
    end

    local raw_sid = args.session_id
    local session_id = nil
    if raw_sid ~= nil and raw_sid ~= "" then
        session_id = safe_session_id(raw_sid)
        if not session_id then
            return nil, "session_id must be a positive integer (use ssh_list if forgotten)"
        end
    end

    -- ---- Reuse existing session by id ----
    if session_id then
        local tracked = client._sessions and client._sessions[session_id]
        if not tracked then
            return nil, "unknown session_id=" .. session_id
                .. " (use ssh_list, or omit session_id to open a new session with host+auth)"
        end
        if tracked.connection_id and not configured then
            local resolved, cerr = service_connections.resolve_for_slug(tracked.connection_id, client._slug)
            if not resolved then return nil, cerr or "service connection unavailable" end
            configured = resolved
        end
        if configured and tostring(tracked.connection_id or "") ~= tostring(configured.id) then
            return nil, "service_connection_id does not match session_id=" .. session_id
        end

        local host = configured and safe_host(configured.host) or safe_host(args.host)
        if host and host ~= tracked.host then
            return nil, "host does not match session_id=" .. session_id
                .. " (session target=" .. tostring(tracked.target) .. ")"
        end
        host = tracked.host

        local user = configured and safe_user(configured.user) or safe_user(args.user)
        if args.user ~= nil and args.user ~= "" then
            if (user or "") ~= (tracked.user or "") then
                return nil, "user does not match session_id=" .. session_id
            end
        else
            user = tracked.user
        end

        local port = safe_port(args.port)
        if args.port ~= nil and tostring(args.port) ~= "" then
            if not port then return nil, "invalid port" end
            if port ~= tracked.port then
                return nil, "port does not match session_id=" .. session_id
            end
        else
            port = tracked.port or 22
        end

        local lenient = opts and opts.lenient
        local id_rel = nil
        local id_abs = nil
        if configured then
            local abs, rel, ierr = resolve_system_identity(configured.identity_file)
            if ierr then
                if not lenient then return nil, ierr end
            else
                id_abs, id_rel = abs, rel
            end
        else
            id_rel = args.identity_file
            if type(id_rel) == "string" and id_rel ~= "" then
                local abs, rel, ierr = resolve_identity(client, id_rel)
                if ierr then
                    if not lenient then return nil, ierr end
                    rel = id_rel
                end
                if not ierr and (tracked.identity_rel or "") ~= (rel or "") then
                    return nil, "identity_file does not match session_id=" .. session_id
                end
                id_abs, id_rel = abs, rel
            else
                id_rel = tracked.identity_rel
                if id_rel then
                    local abs, rel, ierr = resolve_identity(client, id_rel)
                    if ierr then
                        if not lenient then return nil, ierr end
                    else
                        id_abs, id_rel = abs, rel
                    end
                end
            end
        end

        local connect_timeout = tonumber(args.connect_timeout or tracked.connect_timeout
            or defaults.connect_timeout) or DEFAULT_CONNECT_TIMEOUT
        if connect_timeout < 1 then connect_timeout = 1 end
        if connect_timeout > 120 then connect_timeout = 120 end

        local strict = configured and configured.strict_host_key_checking
            or args.strict_host_key_checking or tracked.strict or defaults.strict_host_key_checking
        if type(strict) ~= "string" or strict == "" then
            strict = "accept-new"
        end
        strict = strict:lower()
        if strict ~= "yes" and strict ~= "no" and strict ~= "accept-new" then
            return nil, "strict_host_key_checking must be yes|no|accept-new"
        end

        local kh_abs = tracked.known_hosts_abs
        local kh_rel = configured and configured.known_hosts
            or args.known_hosts or tracked.known_hosts_rel or defaults.known_hosts
        if configured then
            if type(kh_rel) == "string" and kh_rel ~= "" then kh_abs = kh_rel end
        elseif not configured and type(args.known_hosts) == "string" and args.known_hosts ~= "" then
            local abs, err = resolve_under_sandbox(client._cwd, args.known_hosts, "known_hosts")
            if not abs then return nil, err end
            kh_abs = abs
            kh_rel = args.known_hosts
        elseif type(kh_rel) == "string" and kh_rel ~= "" then
            local abs = resolve_under_sandbox(client._cwd, kh_rel, "known_hosts")
            if abs then kh_abs = abs end
        end

        local passphrase, pperr = normalize_secret(configured and configured.passphrase or args.passphrase, "passphrase")
        if pperr then return nil, pperr end
        if not passphrase and client._passphrases then
            passphrase = client._passphrases[session_id]
        end

        local password, pwerr = normalize_secret(configured and configured.password
            or args.password, "password")
        if pwerr then return nil, pwerr end
        if not password and client._passwords then
            password = client._passwords[session_id]
        end

        if not lenient then
            if not id_abs and not password then
                return nil, "session_id=" .. session_id
                    .. " has no cached auth; pass password or identity_file, or open a new session"
            end
            if passphrase and not id_abs then
                return nil, "passphrase requires identity_file (it unlocks the private key, not the server)"
            end
        end

        local target = host
        if user then target = user .. "@" .. host end

        return {
            host = host,
            user = user,
            port = port,
            identity_abs = id_abs,
            identity_rel = id_rel,
            known_hosts_abs = kh_abs,
            known_hosts_rel = kh_rel,
            strict = strict,
            connect_timeout = connect_timeout,
            session_key = session_id,
            target = target,
            passphrase = passphrase,
            password = password,
            legacy_ssh_algorithms = configured and configured.legacy_ssh_algorithms
                or tracked.legacy_ssh_algorithms or "default",
            connection_id = configured and configured.id or tracked.connection_id,
        }
    end

    -- ---- Open NEW session (no session_id) ----
    local host = safe_host(configured and configured.host or args.host or defaults.host)
    if not host then
        return nil, "host required to open a new session (or pass service_connection_id/session_id)"
    end
    local user = safe_user(configured and configured.user or args.user or defaults.user)
    local port = safe_port(configured and configured.port or args.port or defaults.port) or 22

    local id_abs, id_rel, iderr
    if configured or client._system_paths then
        id_abs, id_rel, iderr = resolve_system_identity(
            configured and configured.identity_file or args.identity_file)
    else
        id_abs, id_rel, iderr = resolve_identity(client, args.identity_file or defaults.identity_file)
    end
    if iderr then return nil, iderr end

    local connect_timeout = tonumber(args.connect_timeout or defaults.connect_timeout)
        or DEFAULT_CONNECT_TIMEOUT
    if connect_timeout < 1 then connect_timeout = 1 end
    if connect_timeout > 120 then connect_timeout = 120 end

    local strict = configured and configured.strict_host_key_checking
        or args.strict_host_key_checking or defaults.strict_host_key_checking
    if type(strict) ~= "string" or strict == "" then
        strict = "accept-new"
    end
    strict = strict:lower()
    if strict ~= "yes" and strict ~= "no" and strict ~= "accept-new" then
        return nil, "strict_host_key_checking must be yes|no|accept-new"
    end

    local kh_abs = nil
    local kh_rel = configured and configured.known_hosts
        or args.known_hosts or defaults.known_hosts
    if configured or client._system_paths then
        if type(kh_rel) == "string" and kh_rel ~= "" then
            if kh_rel:sub(1, 1) ~= "/" or kh_rel:find("[%z\r\n]") then
                return nil, "known_hosts must be an absolute system path"
            end
            kh_abs = kh_rel
        else
            kh_rel = nil
        end
    elseif type(kh_rel) == "string" and kh_rel ~= "" then
        local abs, err = resolve_under_sandbox(client._cwd, kh_rel, "known_hosts")
        if not abs then return nil, err end
        kh_abs = abs
    else
        kh_rel = nil
    end

    local passphrase, pperr = normalize_secret(configured and configured.passphrase or args.passphrase, "passphrase")
    if pperr then return nil, pperr end

    local password, pwerr = normalize_secret(configured and configured.password or args.password, "password")
    if pwerr then return nil, pwerr end

    if not id_abs and not password then
        return nil, "identity_file or password required to open a new session"
    end
    if passphrase and not id_abs then
        return nil, "passphrase requires identity_file (it unlocks the private key, not the server)"
    end

    -- Cap concurrent sessions per site; agent must ssh_disconnect one first.
    local max_sessions = configured_max_sessions(client)
    if count_sessions(client) >= max_sessions then
        return nil, string.format(
            "session limit reached (%.0f max per site); use ssh_list then ssh_disconnect a session before opening a new one",
            max_sessions
        )
    end

    local session_key = allocate_session_id(client)

    local target = host
    if user then target = user .. "@" .. host end

    return {
        host = host,
        user = user,
        port = port,
        identity_abs = id_abs,
        identity_rel = id_rel,
        known_hosts_abs = kh_abs,
        known_hosts_rel = kh_rel,
        strict = strict,
        connect_timeout = connect_timeout,
        session_key = session_key,
        target = target,
        passphrase = passphrase,
        password = password,
        legacy_ssh_algorithms = configured and configured.legacy_ssh_algorithms or "default",
        connection_id = configured and configured.id or nil,
    }
end

local function mux_paths(client, session_key)
    local mux_dir = client._mux_root or (client._cwd .. "/" .. MUX_DIR_NAME)
    local sock = mux_dir .. "/" .. session_key .. ".sock"
    return mux_dir, sock
end

local function needs_askpass(conn)
    return conn and (
        (type(conn.passphrase) == "string" and conn.passphrase ~= "")
        or (type(conn.password) == "string" and conn.password ~= "")
    )
end

-- need_askpass: master start when key passphrase and/or server password required.
-- ControlMaster=auto reuse does not re-auth — BatchMode ok.
local function ssh_common_opts(conn, control_path, master_mode, need_askpass)
    local ssh_bin = resolve_bin("ssh")
    if not ssh_bin then return nil, "ssh executable not found on PATH" end
    local use_ask = need_askpass and needs_askpass(conn)
    local has_key = type(conn.identity_abs) == "string" and conn.identity_abs ~= ""
    local has_pw = type(conn.password) == "string" and conn.password ~= ""

    local preferred
    if has_key and has_pw then
        preferred = "publickey,password"
    elseif has_pw then
        preferred = "password"
    else
        preferred = "publickey"
    end

    local argv = {
        ssh_bin,
        "-o", "BatchMode=" .. (use_ask and "no" or "yes"),
        "-o", "ConnectTimeout=" .. tostring(math.floor(conn.connect_timeout)),
        "-o", "StrictHostKeyChecking=" .. conn.strict,
        -- PasswordAuthentication only when tool supplied password (never kbd-interactive).
        "-o", "PasswordAuthentication=" .. (has_pw and "yes" or "no"),
        "-o", "KbdInteractiveAuthentication=no",
        "-o", "ChallengeResponseAuthentication=no",
        "-o", "PubkeyAuthentication=" .. (has_key and "yes" or "no"),
        "-o", "PreferredAuthentications=" .. preferred,
    }
    if conn.legacy_ssh_algorithms == "rsa" then
        table.insert(argv, "-o")
        table.insert(argv, "HostKeyAlgorithms=+ssh-rsa")
        table.insert(argv, "-o")
        table.insert(argv, "PubkeyAcceptedAlgorithms=+ssh-rsa")
    elseif conn.legacy_ssh_algorithms == "rsa_dss" then
        table.insert(argv, "-o")
        table.insert(argv, "HostKeyAlgorithms=+ssh-rsa,ssh-dss")
        table.insert(argv, "-o")
        table.insert(argv, "PubkeyAcceptedAlgorithms=+ssh-rsa,ssh-dss")
    end
    if has_key then
        table.insert(argv, "-o")
        table.insert(argv, "IdentitiesOnly=yes")
        table.insert(argv, "-i")
        table.insert(argv, conn.identity_abs)
    end
    if use_ask and has_pw then
        -- Server-password attempts only (key passphrase unlock is local via
        -- askpass and is NOT counted here). One shot: wrong password fails fast.
        table.insert(argv, "-o")
        table.insert(argv, "NumberOfPasswordPrompts=1")
    end
    if conn.known_hosts_abs then
        table.insert(argv, "-o")
        table.insert(argv, "UserKnownHostsFile=" .. conn.known_hosts_abs)
    end
    if conn.port ~= 22 then
        table.insert(argv, "-p")
        table.insert(argv, tostring(conn.port))
    end
    if control_path and master_mode then
        table.insert(argv, "-o")
        table.insert(argv, "ControlMaster=" .. master_mode)
        table.insert(argv, "-o")
        table.insert(argv, "ControlPath=" .. control_path)
        if master_mode == "yes" or master_mode == "auto" then
            table.insert(argv, "-o")
            table.insert(argv, "ControlPersist=300")
        end
    end
    return argv
end

local function scp_common_opts(conn, control_path, need_askpass)
    local scp_bin = resolve_bin("scp")
    if not scp_bin then return nil, "scp executable not found on PATH" end
    local use_ask = need_askpass and needs_askpass(conn)
    local has_key = type(conn.identity_abs) == "string" and conn.identity_abs ~= ""
    local has_pw = type(conn.password) == "string" and conn.password ~= ""

    local preferred
    if has_key and has_pw then
        preferred = "publickey,password"
    elseif has_pw then
        preferred = "password"
    else
        preferred = "publickey"
    end

    local argv = {
        scp_bin,
        "-o", "BatchMode=" .. (use_ask and "no" or "yes"),
        "-o", "ConnectTimeout=" .. tostring(math.floor(conn.connect_timeout)),
        "-o", "StrictHostKeyChecking=" .. conn.strict,
        "-o", "PasswordAuthentication=" .. (has_pw and "yes" or "no"),
        "-o", "KbdInteractiveAuthentication=no",
        "-o", "ChallengeResponseAuthentication=no",
        "-o", "PubkeyAuthentication=" .. (has_key and "yes" or "no"),
        "-o", "PreferredAuthentications=" .. preferred,
    }
    if conn.legacy_ssh_algorithms == "rsa" then
        table.insert(argv, "-o")
        table.insert(argv, "HostKeyAlgorithms=+ssh-rsa")
        table.insert(argv, "-o")
        table.insert(argv, "PubkeyAcceptedAlgorithms=+ssh-rsa")
    elseif conn.legacy_ssh_algorithms == "rsa_dss" then
        table.insert(argv, "-o")
        table.insert(argv, "HostKeyAlgorithms=+ssh-rsa,ssh-dss")
        table.insert(argv, "-o")
        table.insert(argv, "PubkeyAcceptedAlgorithms=+ssh-rsa,ssh-dss")
    end
    if has_key then
        table.insert(argv, "-o")
        table.insert(argv, "IdentitiesOnly=yes")
        table.insert(argv, "-i")
        table.insert(argv, conn.identity_abs)
    end
    if conn.known_hosts_abs then
        table.insert(argv, "-o")
        table.insert(argv, "UserKnownHostsFile=" .. conn.known_hosts_abs)
    end
    if conn.port ~= 22 then
        table.insert(argv, "-P")
        table.insert(argv, tostring(conn.port))
    end
    if control_path then
        table.insert(argv, "-o")
        table.insert(argv, "ControlMaster=auto")
        table.insert(argv, "-o")
        table.insert(argv, "ControlPath=" .. control_path)
        table.insert(argv, "-o")
        table.insert(argv, "ControlPersist=300")
    end
    return argv
end

local function run_ssh(conn, argv, wait_cap, need_askpass, client)
    local ask_env, cleanup, aerr
    if need_askpass and needs_askpass(conn) then
        ask_env, cleanup, aerr = make_askpass_env(
            client, conn.session_key, conn.passphrase, conn.password
        )
        if aerr then return nil, aerr end
    end
    local ok, out, err = pcall(function()
        return run_argv(argv, wait_cap, {
            env = child_env_with(ask_env),
            secrets = conn_secrets(conn, client),
        })
    end)
    if cleanup then cleanup() end
    if not ok then
        return nil, tostring(out)
    end
    return out, err
end

local function session_alive(client, conn)
    local sess = client._sessions[conn.session_key]
    if not sess or not sess.control_path then return false end
    -- -O check does not need key unlock
    local argv, err = ssh_common_opts(conn, sess.control_path, "no", false)
    if not argv then return false, err end
    table.insert(argv, "-O")
    table.insert(argv, "check")
    table.insert(argv, conn.target)
    local out, e = run_ssh(conn, argv, conn.connect_timeout + 5, false, client)
    if e then return false, out or e end
    return true, out
end

local function ensure_master(client, conn)
    local mux_dir, control_path = mux_paths(client, conn.session_key)
    local ok_m, merr = mkdir_p(mux_dir)
    if not ok_m then return nil, "cannot create mux dir: " .. tostring(merr) end

    local existing = client._sessions[conn.session_key]
    if existing and existing.control_path then
        local alive = session_alive(client, conn)
        if alive then
            existing.last_used = os.time()
            return existing
        end
        client._sessions[conn.session_key] = nil
    end

    -- Start master: key unlock and/or server password via askpass if set
    local argv, err = ssh_common_opts(conn, control_path, "yes", true)
    if not argv then return nil, err end
    table.insert(argv, "-f")
    table.insert(argv, "-N")
    table.insert(argv, conn.target)

    local out, e = run_ssh(conn, argv, conn.connect_timeout + 20, true, client)
    if e then
        local msg = "ControlMaster start failed: " .. tostring(e)
        if out and out ~= "" then
            msg = msg .. "\n" .. out
        end
        local pp_related = out and (
            out:find("[Pp]assphrase", 1, false)
            or out:find("Wrong passphrase", 1, true)
            or out:find("incorrect passphrase", 1, true)
            or out:find("Bad passphrase", 1, true)
        )
        local pw_related = out and (
            out:find("[Pp]ermission denied", 1, false)
            or out:find("password", 1, true)
            or out:find("Password", 1, true)
            or out:find("Authentication failed", 1, true)
        )
        -- password false-positives often include "passphrase"; prefer pp first
        if pp_related then pw_related = false end
        if pp_related and client._passphrases then
            client._passphrases[conn.session_key] = nil
        end
        if pw_related and client._passwords then
            client._passwords[conn.session_key] = nil
        end
        if conn.passphrase and pp_related then
            msg = msg .. "\n(hint: check passphrase for identity_file)"
        elseif not conn.passphrase and pp_related then
            msg = msg .. "\n(hint: key may need passphrase= on the tool call)"
        end
        if conn.password and pw_related then
            msg = msg .. "\n(hint: check password for server login)"
        elseif not conn.password and pw_related and not conn.identity_abs then
            msg = msg .. "\n(hint: server may need password= on the tool call)"
        end
        return nil, msg
    end

    local sess = {
        session_key = conn.session_key,
        control_path = control_path,
        target = conn.target,
        host = conn.host,
        user = conn.user,
        port = conn.port,
        connection_id = conn.connection_id,
        identity_rel = conn.identity_rel,
        known_hosts_rel = conn.known_hosts_rel,
        strict = conn.strict,
        connect_timeout = conn.connect_timeout,
        auth = conn.identity_abs and (conn.password and "key+password" or "key") or "password",
        started_at = os.time(),
        last_used = os.time(),
        last_tool = nil,
        last_command = nil,
    }
    client._sessions[conn.session_key] = sess
    -- Cache only after master is up (wrong secrets must not stick).
    if conn.passphrase then
        client._passphrases = client._passphrases or {}
        client._passphrases[conn.session_key] = conn.passphrase
    end
    if conn.password then
        client._passwords = client._passwords or {}
        client._passwords[conn.session_key] = conn.password
    end
    return sess
end

local function drop_master(client, conn)
    local sess = client._sessions[conn.session_key]
    if sess and sess.disconnecting then return true end
    if sess then sess.disconnecting = true end
    -- Kill any running background process on this session.
    if sess and sess.running_proc and sess.running_proc.proc then
        pcall(function() sess.running_proc.proc:close() end)
        sess.running_proc = nil
    end
    local control_path = sess and sess.control_path
    if not control_path then
        local _, cp = mux_paths(client, conn.session_key)
        control_path = cp
    end
    local argv, err = ssh_common_opts(conn, control_path, "no", false)
    if argv then
        table.insert(argv, "-O")
        table.insert(argv, "exit")
        table.insert(argv, conn.target)
        run_ssh(conn, argv, 10, false, client)
    end
    client._sessions[conn.session_key] = nil
    if client._passphrases then
        client._passphrases[conn.session_key] = nil
    end
    if client._passwords then
        client._passwords[conn.session_key] = nil
    end
    pcall(os.remove, control_path)
    -- leftover askpass / secret files from crashed run
    local mroot = client._mux_root or (client._cwd .. "/" .. MUX_DIR_NAME)
    pcall(os.remove, mroot .. "/.pp_" .. conn.session_key)
    pcall(os.remove, mroot .. "/.pw_" .. conn.session_key)
    pcall(os.remove, mroot .. "/askpass_" .. conn.session_key .. ".sh")
    return true, err
end

local CONN_PROPS = {
    service_connection_id = {type = "integer", description = "authorized Service Connection ID from ssh_list_connections; distinct from session_id"},
    host = {type = "string", description = "remote hostname or IP (required unless service_connection_id/defaulted)"},
    user = {type = "string", description = "SSH user"},
    port = {type = "integer", description = "SSH port (default 22)"},
    identity_file = {
        type = "string",
        description = "private key path relative to site sandbox (required unless password is set)",
    },
    passphrase = {
        type = "string",
        description = "optional passphrase for the private key only (not server password). Cached in-memory after successful master until ssh_disconnect. Never logged.",
    },
    password = {
        type = "string",
        description = "optional server login password (PasswordAuthentication via SSH_ASKPASS; not kbd-interactive). Required when identity_file is omitted. Cached after successful master until disconnect. Never stored in MCP config.",
    },
    session_id = {
        type = "string",
        description = "reuse an existing session (integer id from a prior open / ssh_list). Omit to open a NEW session (needs host + identity_file and/or password). With a session_id, host/auth may be omitted.",
    },
    known_hosts = {type = "string", description = "optional known_hosts path relative to sandbox"},
    strict_host_key_checking = {type = "string", description = "yes|no|accept-new (default accept-new)"},
    connect_timeout = {type = "number", description = "TCP connect timeout seconds"},
}

local function props_with(extra)
    local p = {}
    for k, v in pairs(CONN_PROPS) do p[k] = v end
    if extra then
        for k, v in pairs(extra) do p[k] = v end
    end
    return p
end

local TOOLS = {
    {
        name = "ssh_test",
        description = "Open or reuse an SSH ControlMaster session and run a remote echo probe. New session: pass host plus identity_file and/or password (optional passphrase for encrypted keys, user, port, known_hosts, strict_host_key_checking, connect_timeout). Reuse: pass session_id (host/auth optional). Returns the numeric session_id — reuse it on later calls.",
        inputSchema = {
            type = "object",
            properties = props_with(nil),
            required = json.array({}),
        },
    },
    {
        name = "ssh_exec",
        description = "Run a non-interactive remote command over a session. The result includes process_id for the shared Process Log viewer, live stdout/stderr, Copy and download. If the command does not finish within timeout, the local SSH process keeps running — use ssh_attach later or view its process log. Only one command can run per session. Output previews are bounded; complete filtered logs remain available under process retention. Kill actively disconnects the associated SSH session like ssh_disconnect; detached remote tasks may continue.",
        inputSchema = {
            type = "object",
            properties = props_with({
                command = {type = "string", description = "remote command (required)"},
                timeout = {type = "number", description = "max wait seconds (default 60, max 270 / 4m30s); on timeout the remote process keeps running"},
            }),
            required = json.array({"command"}),
        },
    },
    {
        name = "ssh_attach",
        description = "Re-attach to a session command started by ssh_exec that exceeded its wait timeout. Returns bounded output and the same process_id for Process Log. If finished, clears session occupancy; retained filtered logs remain available. Requires session_id.",
        inputSchema = {
            type = "object",
            properties = props_with({
                timeout = {type = "number", description = "max wait seconds (default 60, max 270 / 4m30s)"},
            }),
            required = json.array({}),
        },
    },
    {
        name = "ssh_upload",
        description = "Fallback transfer API: prefer ssh_sync direction=push; use ssh_upload only when sync cannot be used (e.g. rsync unavailable or required scp semantics). scp local sandbox file or directory to remote. local_path is relative to site sandbox; remote_path is on the remote host. Pass recursive=true for directories. Transfer waits up to timeout seconds (default/max 270). Pass session_id to reuse, or host + auth to open.",
        inputSchema = {
            type = "object",
            properties = props_with({
                local_path = {type = "string", description = "source path under site sandbox (file or directory)"},
                remote_path = {type = "string", description = "destination path on remote"},
                recursive = {type = "boolean", description = "recursive copy for directories (default false)"},
                timeout = {type = "number", description = "max transfer wait seconds (default 270 / 4m30s, max 270)"},
            }),
            required = json.array({"local_path", "remote_path"}),
        },
    },
    {
        name = "ssh_download",
        description = "Fallback transfer API: prefer ssh_sync direction=pull; use ssh_download only when sync cannot be used (e.g. rsync unavailable or required scp semantics). scp remote file or directory into site sandbox. local_path is relative to site sandbox. Pass recursive=true for directories. Transfer waits up to timeout seconds (default/max 270). Pass session_id to reuse, or host + auth to open.",
        inputSchema = {
            type = "object",
            properties = props_with({
                remote_path = {type = "string", description = "remote path (file or directory)"},
                local_path = {type = "string", description = "destination under site sandbox"},
                recursive = {type = "boolean", description = "recursive copy for directories (default false)"},
                timeout = {type = "number", description = "max transfer wait seconds (default 270 / 4m30s, max 270)"},
            }),
            required = json.array({"remote_path", "local_path"}),
        },
    },
    {
        name = "ssh_sync",
        description = "Preferred file/directory transfer API: use ssh_sync first for push or pull; use ssh_upload/ssh_download only when sync cannot be used (e.g. rsync unavailable or required scp semantics). Reuses the session's SSH ControlMaster. Local and remote rsync are required. Default resumable transfer retains unfinished files in receiver-side .luan-rsync-partial; retry with the same paths/options to reuse verified partial data. Does not use inplace or blind append; partial data is not the final file. The reserved partial directory is excluded from sync/delete. contents=true copies source directory contents; contents=false copies the source itself with rsync nesting, not scp semantics. Timeout defaults/caps at 270 seconds, then allows up to 2 seconds for partial cleanup before forced termination. Hard kills/crashes or removed partial data cannot guarantee resume; ssh_attach does not resume transfers. delete=true is destructive and requires the slug's ssh Unrestricted scope. Pass session_id to reuse, or host + auth to open.",
        inputSchema = {
            type = "object",
            properties = props_with({
                direction = {type = "string", description = "'push' (local → remote) or 'pull' (remote → local)"},
                local_path = {type = "string", description = "sandbox-relative path (file or directory); push=source, pull=destination"},
                remote_path = {type = "string", description = "remote path (file or directory); push=destination, pull=source"},
                contents = {type = "boolean", description = "if true, copy a source directory's contents without basename nesting. Default false uses rsync source-basename nesting, not scp destination-dependent nesting."},
                delete = {type = "boolean", description = "delete files on the destination side that are not present in the source. Destructive — requires slug `ssh` Unrestricted scope. Default false."},
                dry_run = {type = "boolean", description = "pass rsync -n: show what would change without transferring. Default false."},
                preserve = {type = "boolean", description = "preserve times/perms/symlinks/devices (rsync -a). Default true. Set false to use -rltD (skip perms/owner/group; retain times/symlinks/devices/special files)."},
                timeout = {type = "number", description = "max transfer wait seconds (default 270 / 4m30s, max 270)"},
            }),
            required = json.array({"direction", "local_path", "remote_path"}),
        },
    },
    {
        name = "ssh_list",
        description = "List active SSH sessions for this site (slug-isolated): session_id, target, started/last-used age, running process status (RUNNING/FINISHED), and last tool + command. Use this to recover a session_id or check background process status.",
        inputSchema = {
            type = "object",
            properties = json.object(),
            required = json.array({}),
        },
    },
    {
        name = "ssh_list_connections",
        description = "List SSH service connections authorized for the current slug. Secrets and other slugs are never returned.",
        inputSchema = {
            type = "object",
            properties = json.object(),
            required = json.array({}),
        },
    },
    {
        name = "ssh_status",
        description = "Check whether a session's ControlMaster is alive. Pass session_id (preferred), or host + auth.",
        inputSchema = {
            type = "object",
            properties = props_with(nil),
            required = json.array({}),
        },
    },
    {
        name = "ssh_disconnect",
        description = "Tear down a session's ControlMaster (ssh -O exit) and drop its cached passphrase/password. Pass session_id (preferred), or host + auth.",
        inputSchema = {
            type = "object",
            properties = props_with(nil),
            required = json.array({}),
        },
    },
}

local tool_handlers = {}

function tool_handlers.ssh_test(client, args)
    local conn, err = parse_conn(client, args)
    if not conn then return nil, err end
    local sess, e2 = ensure_master(client, conn)
    if not sess then return nil, e2 end
    local argv, e3 = ssh_common_opts(conn, sess.control_path, "auto", false)
    if not argv then return nil, e3 end
    table.insert(argv, conn.target)
    table.insert(argv, "echo")
    table.insert(argv, "LUAN_SSH_OK")
    local out, e4 = run_ssh(conn, argv, conn.connect_timeout + 15, false, client)
    note_session_activity(sess, "ssh_test", "echo LUAN_SSH_OK")
    if e4 then return out, e4 end
    if not out or not out:find("LUAN_SSH_OK", 1, true) then
        return out, "unexpected response (missing LUAN_SSH_OK)"
    end
    return string.format(
        "ok %s target=%s\n%s",
        format_session_banner(conn.session_key), conn.target, (out or ""):gsub("%s+$", "")
    ), nil
end

local function ssh_process_result(client, conn, sess, tool, timeout)
    local manager = require "background_process"
    local state = sess.running_proc
    local deadline = fan.gettime() + timeout
    local snapshot, err
    repeat
        snapshot, err = manager.get(client._user_id, client._slug, state.id, false)
        if not snapshot then sess.running_proc = nil; return nil, err end
        state.done = snapshot.status ~= "running"
        if state.done or not wait_poll.pause(deadline) then break end
    until false
    local metadata = {process_id = state.id, process = snapshot}
    snapshot, err = manager.get(client._user_id, client._slug, state.id)
    if not snapshot then sess.running_proc = nil; return nil, err, metadata end
    state.done = snapshot.status ~= "running"
    note_session_activity(sess, tool, state.command)
    local output = (snapshot.stdout or "") .. (snapshot.stderr or "")
    if snapshot.truncated then output = output .. "\n... [preview truncated; view process log]" end
    local header = format_session_banner(conn.session_key)
    if not state.done then
        return header .. " [running]\n" .. output,
            string.format("timeout after %ss (still running — use ssh_attach to read more)", tostring(timeout)), metadata
    end
    sess.running_proc = nil
    if snapshot.killed then return header .. " [done]\n" .. output, "SSH session disconnected; detached remote tasks may continue", metadata end
    if snapshot.exit_code and snapshot.exit_code ~= 0 then return header .. " [done]\n" .. output, "exit code " .. tostring(snapshot.exit_code), metadata end
    if snapshot.status == "failed" or snapshot.close_reason == "output_filter_error" then
        return header .. " [done]\n" .. output, "local SSH process failed: " .. tostring(snapshot.close_reason or "unknown"), metadata
    end
    return header .. " [done]\n" .. output, nil, metadata
end

function tool_handlers.ssh_exec(client, args, context)
    local conn, err = parse_conn(client, args)
    if not conn then return nil, err end
    local command = args.command
    if type(command) ~= "string" or command == "" then return nil, "command required" end
    local sess, master_err = ensure_master(client, conn)
    if not sess then return nil, master_err end
    local manager = require "background_process"
    if sess.running_proc then
        local previous = manager.get(client._user_id, client._slug, sess.running_proc.id, false)
        if previous and previous.status == "running" then
            return nil, "session has a running command (use ssh_attach to read output, or ssh_disconnect to abort)"
        end
    end
    sess.running_proc = nil
    local argv, argv_err = ssh_common_opts(conn, sess.control_path, "auto", false)
    if not argv then return nil, argv_err end
    table.insert(argv, conn.target)
    table.insert(argv, command)
    local parts = {}
    for _, value in ipairs(argv) do parts[#parts + 1] = shell_quote(tostring(value)) end
    local job, spawn_err = manager.start({
        command = {"/bin/sh", "-c", "exec " .. table.concat(parts, " ")},
        display_command = "SSH " .. conn.target .. ": " .. stream_scrubber(conn_secrets(conn, client))("stdout", command, true),
        timeout_ms = 0, capture_limit = MAX_OUTPUT, foreground = true,
        output_filter = stream_scrubber(conn_secrets(conn, client)),
        on_kill = function() drop_master(client, conn) end,
        owner = {kind = "ssh", user_id = client._user_id, slug = client._slug,
            tool_call_id = context and context.tool_call_id, thread_id = context and context.thread_id},
    })
    if not job then return nil, "spawn failed: " .. tostring(spawn_err) end
    local state = {id = job.id, command = command, done = false}
    state.proc = {close = function()
        manager.kill(client._user_id, client._slug, job.id, {source = "api", user_id = client._user_id})
    end}
    sess.running_proc = state
    return ssh_process_result(client, conn, sess, "ssh_exec", clamp_wait_timeout(args.timeout))
end

function tool_handlers.ssh_attach(client, args)
    local conn, err = parse_conn(client, args, {lenient = true})
    if not conn then return nil, err end
    local sess = client._sessions[conn.session_key]
    if not sess then return nil, "session not found" end
    if not sess.running_proc then return nil, "no running process on this session" end
    return ssh_process_result(client, conn, sess, "ssh_attach", clamp_wait_timeout(args.timeout))
end

function tool_handlers.ssh_upload(client, args)
    local conn, err = parse_conn(client, args)
    if not conn then return nil, err end
    local local_abs, lerr = resolve_under_sandbox(client._cwd, args.local_path, "local_path")
    if not local_abs then return nil, lerr end
    local remote_path, rerr = safe_remote_path(args.remote_path)
    if not remote_path then return nil, rerr end
    local attr = lfs.attributes(local_abs)
    if not attr then
        return nil, "local path not found in sandbox: " .. tostring(args.local_path)
    end
    local is_dir = attr.mode == "directory"
    if is_dir and not args.recursive then
        return nil, "local_path is a directory; set recursive=true to copy recursively"
    end
    if not is_dir and attr.mode ~= "file" then
        return nil, "local_path is not a file or directory: " .. tostring(args.local_path)
    end
    local sess, e2 = ensure_master(client, conn)
    if not sess then return nil, e2 end
    local argv, e3 = scp_common_opts(conn, sess.control_path, false)
    if not argv then return nil, e3 end
    if is_dir or args.recursive then
        table.insert(argv, "-r")
    end
    table.insert(argv, local_abs)
    table.insert(argv, conn.target .. ":" .. remote_path)
    local timeout = clamp_wait_timeout(args.timeout, DEFAULT_TRANSFER_TIMEOUT)
    local out, e4 = run_ssh(conn, argv, timeout, false, client)
    note_session_activity(sess, "ssh_upload",
        "upload " .. tostring(args.local_path) .. " -> " .. remote_path)
    local header = format_session_banner(conn.session_key)
    return header .. "\n" .. (out or ""), e4
end

function tool_handlers.ssh_download(client, args)
    local conn, err = parse_conn(client, args)
    if not conn then return nil, err end
    local remote_path, rerr = safe_remote_path(args.remote_path)
    if not remote_path then return nil, rerr end
    local local_abs, lerr = resolve_under_sandbox(client._cwd, args.local_path, "local_path")
    if not local_abs then return nil, lerr end
    local parent = local_abs:match("^(.*)/[^/]+$")
    if parent then
        local ok_p, perr = mkdir_p(parent)
        if not ok_p then return nil, "cannot create local parent: " .. tostring(perr) end
    end
    local sess, e2 = ensure_master(client, conn)
    if not sess then return nil, e2 end
    local argv, e3 = scp_common_opts(conn, sess.control_path, false)
    if not argv then return nil, e3 end
    if args.recursive then
        table.insert(argv, "-r")
    end
    table.insert(argv, conn.target .. ":" .. remote_path)
    table.insert(argv, local_abs)
    local timeout = clamp_wait_timeout(args.timeout, DEFAULT_TRANSFER_TIMEOUT)
    local out, e4 = run_ssh(conn, argv, timeout, false, client)
    note_session_activity(sess, "ssh_download",
        "download " .. remote_path .. " -> " .. tostring(args.local_path))
    local header = format_session_banner(conn.session_key)
    return header .. "\n" .. (out or ""), e4
end

-- ssh_sync: rsync over the session's SSH ControlMaster.
--
-- We launch `rsync -e "<ssh-string>" ...` and let rsync spawn its own ssh
-- as a child. The ssh child is given ControlPath pointing at the already-
-- established master socket, so it reuses the authenticated connection and
-- bypasses auth entirely (BatchMode=yes, no askpass).
--
-- Remote rsync availability is probed once per session (ssh_exec `rsync
-- --version`) and cached on sess.rsync_probed.
local function probe_remote_rsync(client, conn, sess)
    if sess.rsync_probed == true then return true end
    if sess.rsync_probed == "missing" then
        return false, "remote rsync not found; install rsync on remote or use ssh_upload/ssh_download (scp semantics)"
    end
    -- Build a minimal ssh exec invocation that reuses the master.
    local argv, oerr = ssh_common_opts(conn, sess.control_path, "no", false)
    if not argv then return false, oerr end
    table.insert(argv, conn.target)
    table.insert(argv, "command -v rsync >/dev/null 2>&1 && rsync --version | head -n 1 || echo __NO_RSYNC__")
    local out, err = run_ssh(conn, argv, 10, false, client)
    if err then
        return false, "rsync probe failed: " .. tostring(err) .. (out and ("\n" .. out) or "")
    end
    if type(out) == "string" and out:find("__NO_RSYNC__", 1, true) then
        sess.rsync_probed = "missing"
        return false, "remote rsync not found; install rsync on remote or use ssh_upload/ssh_download (scp semantics)"
    end
    sess.rsync_probed = true
    return true
end

-- Build the shell string handed to `rsync -e`. rsync will split on whitespace,
-- so every token must be whitespace-free (our control_path lives under
-- /tmp/luan_ssh/<hex>/<key>.sock — all shell-safe).
local function rsync_ssh_cmd(conn, control_path)
    local ssh_bin = resolve_bin("ssh") or "ssh"
    local parts = {
        ssh_bin,
        "-o", "BatchMode=yes",
        "-o", "ControlMaster=no",
        "-S", control_path,
        "-o", "StrictHostKeyChecking=" .. (conn.strict or "accept-new"),
    }
    if conn.port and conn.port ~= 22 then
        table.insert(parts, "-p")
        table.insert(parts, tostring(conn.port))
    end
    return table.concat(parts, " ")
end

function tool_handlers.ssh_sync(client, args)
    args = args or {}

    -- 1. Early argument validation (before touching any session) so that bad
    --    arguments produce a clear error regardless of connection state.
    local direction = args.direction
    if direction ~= "push" and direction ~= "pull" then
        return nil, "direction must be 'push' or 'pull'"
    end

    -- 2. Delete requires slug 'ssh' Unrestricted scope. Checked up-front so a
    --    missing scope rejects without opening any network connection.
    local want_delete = args.delete == true
    if want_delete then
        local slug_access = require "slug_access"
        local allowed = slug_access.unrestricted_scope_enabled_for_slug(
            client._user_id, client._slug, "ssh")
        if not allowed then
            return nil, "delete=true requires the slug's `ssh` Unrestricted scope. "
                .. "Open the shield 'Permission and status' beside the site title → "
                .. "Unrestricted scopes → enable SSH --delete → Save, then retry."
        end
    end

    local conn, err = parse_conn(client, args)
    if not conn then return nil, err end

    -- 3. Resolve paths with existing safety helpers.
    local local_abs, lerr = resolve_under_sandbox(client._cwd, args.local_path, "local_path")
    if not local_abs then return nil, lerr end
    local remote_path, rerr = safe_remote_path(args.remote_path)
    if not remote_path then return nil, rerr end

    -- 4. For push, verify local source exists; for pull, ensure local parent dir.
    if direction == "push" then
        local attr = lfs.attributes(local_abs)
        if not attr then
            return nil, "local path not found in sandbox: " .. tostring(args.local_path)
        end
        if attr.mode ~= "file" and attr.mode ~= "directory" then
            return nil, "local path is not a file or directory: " .. tostring(args.local_path)
        end
    else
        local parent = local_abs:match("^(.*)/[^/]+$")
        if parent then
            local ok_p, perr = mkdir_p(parent)
            if not ok_p then return nil, "cannot create local parent: " .. tostring(perr) end
        end
    end

    -- 5. Establish master (same as ssh_upload) and probe remote rsync.
    local sess, e2 = ensure_master(client, conn)
    if not sess then return nil, e2 end
    local ok_probe, perr = probe_remote_rsync(client, conn, sess)
    if not ok_probe then return nil, perr end

    -- 6. Resolve rsync binary (local side).
    local rsync_bin = resolve_bin("rsync")
    if not rsync_bin then return nil, "local rsync executable not found on PATH" end

    -- 7. Build argv. -a preserves perms/times/symlinks/devices; -rltD drops
    --    perms/owner/group, while retaining times/symlinks/devices/special files.
    local argv = {rsync_bin}
    if args.preserve == false then
        table.insert(argv, "-rltD")
    else
        table.insert(argv, "-a")
    end
    -- --stats works on both rsync 2.6 (ancient macOS) and rsync 3.x.
    -- Keep output summary-only: large syncs must not hit the 1MB capture cap.
    table.insert(argv, "-h")  -- human-readable sizes
    table.insert(argv, "--stats")
    -- Relative partial dirs retain a checked delta basis without modifying the
    -- final target in place. Reserve the name on both sides, including --delete.
    table.insert(argv, "--partial-dir=.luan-rsync-partial")
    table.insert(argv, "--exclude=.luan-rsync-partial/")
    if args.dry_run == true then
        table.insert(argv, "-n")
    end
    if want_delete then
        table.insert(argv, "--delete")
    end
    table.insert(argv, "-e")
    table.insert(argv, rsync_ssh_cmd(conn, sess.control_path))

    -- 8. Decide source / destination with contents semantics.
    --    contents=true + directory source → append "/" to make rsync copy the
    --    directory's contents into the destination (classic rsync src/ idiom).
    local function with_slash_if_dir(path)
        if path:sub(-1) == "/" then return path end
        return path .. "/"
    end
    local src, dst
    if direction == "push" then
        local src_path = local_abs
        if args.contents == true then
            local attr = lfs.attributes(local_abs)
            if attr and attr.mode == "directory" then
                src_path = with_slash_if_dir(local_abs)
            end
        end
        src = src_path
        dst = conn.target .. ":" .. remote_path
    else
        local src_path = remote_path
        if args.contents == true then
            -- We cannot cheaply stat remote; trust user intent and append "/".
            -- rsync treats "host:path/" as "contents of path".
            src_path = with_slash_if_dir(remote_path)
        end
        src = conn.target .. ":" .. src_path
        dst = local_abs
    end
    table.insert(argv, src)
    table.insert(argv, dst)

    -- 9. Execute, honoring the same timeout cap as scp transfers.
    local timeout = clamp_wait_timeout(args.timeout, DEFAULT_TRANSFER_TIMEOUT)
    local out, e4 = run_argv(argv, timeout, {
        secrets = conn_secrets(conn, client),
        close_on_truncate = false,
        allow_truncated = true,
        resume_transfer = true,
    })

    note_session_activity(sess, "ssh_sync",
        string.format("sync %s local=%s remote=%s contents=%s delete=%s dry_run=%s",
            direction, tostring(args.local_path), remote_path,
            tostring(args.contents == true), tostring(want_delete),
            tostring(args.dry_run == true)))

    local header_lines = {
        format_session_banner(conn.session_key),
        string.format("sync: %s local=%s remote=%s",
            direction, tostring(args.local_path), remote_path),
        string.format("mode: contents=%s delete=%s dry_run=%s preserve=%s",
            tostring(args.contents == true), tostring(want_delete),
            tostring(args.dry_run == true), tostring(args.preserve ~= false)),
        "resume=true partial_dir=.luan-rsync-partial",
    }
    return table.concat(header_lines, "\n") .. "\n" .. (out or ""), e4
end

local function fmt_age(ts)
    if type(ts) ~= "number" then return "?" end
    local d = os.time() - ts
    if d < 0 then d = 0 end
    if d < 60 then return d .. "s" end
    if d < 3600 then return math.floor(d / 60) .. "m" end
    if d < 86400 then return math.floor(d / 3600) .. "h" end
    return math.floor(d / 86400) .. "d"
end

function tool_handlers.ssh_list_connections(client, args)
    local rows = service_connections.list_for_slug(client._slug)
    local summary = service_connections.access_summary_for_slug(client._slug)
    local lines = {string.format("%d authorized SSH connection(s):", #rows)}
    for _, row in ipairs(rows) do
        local target = row.username ~= "" and (row.username .. "@" .. row.host) or row.host
        table.insert(lines, string.format("- service_connection_id=%s name=%s target=%s port=%s auth=%s",
            tostring(row.id), tostring(row.name), target, tostring(row.port), tostring(row.auth_type)))
    end
    local enabled = tonumber(summary.enabled_ssh) or 0
    local authorized = tonumber(summary.authorized_ssh) or #rows
    local pending = summary.pending
    if type(pending) ~= "table" then pending = json.array() end
    if #pending > 0 then
        table.insert(lines, string.format(
            "NOTICE: %d enabled SSH connection(s) are not granted to this slug. Open the shield `Permission and status` button beside the current site's title → `Service Connections`, check the requested connection, and click `Save` before using it:",
            #pending))
        for _, row in ipairs(pending) do
            local target = row.username ~= "" and (row.username .. "@" .. row.host) or row.host
            table.insert(lines, string.format("- pending grant: service_connection_id=%s name=%s target=%s",
                tostring(row.id), tostring(row.name), tostring(target)))
        end
    elseif enabled == 0 then
        table.insert(lines, "No enabled SSH service connections are configured.")
    end
    return table.concat(lines, "\n"), nil
end

function tool_handlers.ssh_list(client, args)
    local ids = {}
    for id in pairs(client._sessions or {}) do
        ids[#ids + 1] = id
    end
    table.sort(ids, function(a, b)
        return (tonumber(a) or 0) < (tonumber(b) or 0)
    end)
    if #ids == 0 then
        return "no active sessions (omit session_id to open one)", nil
    end
    local lines = {string.format("%d/%.0f session(s):", #ids, configured_max_sessions(client))}
    for _, id in ipairs(ids) do
        local s = client._sessions[id]
        local parts = {
            "session_id=" .. id,
            "target=" .. tostring(s.target),
            "started=" .. fmt_age(s.started_at) .. " ago",
            "last_used=" .. fmt_age(s.last_used) .. " ago",
        }
        if s.running_proc and not s.running_proc.done then
            parts[#parts + 1] = "RUNNING"
            if s.running_proc.command then
                parts[#parts + 1] = "cmd=" .. truncate_cmd(s.running_proc.command, 80)
            end
        elseif s.running_proc and s.running_proc.done then
            parts[#parts + 1] = "FINISHED(unread)"
        end
        if s.last_tool then
            parts[#parts + 1] = "last_tool=" .. tostring(s.last_tool)
        end
        table.insert(lines, "- " .. table.concat(parts, " "))
        if s.last_command and s.last_command ~= "" then
            table.insert(lines, "    last_command: " .. s.last_command)
        end
    end
    return table.concat(lines, "\n"), nil
end

function tool_handlers.ssh_status(client, args)
    local conn, err = parse_conn(client, args, {lenient = true})
    if not conn then return nil, err end
    local sess = client._sessions[conn.session_key]
    local alive, detail = session_alive(client, conn)
    local lines = {
        "session_id=" .. conn.session_key,
        "target=" .. conn.target,
        "alive=" .. tostring(alive and true or false),
        "tracked=" .. tostring(sess ~= nil),
        "auth=" .. (sess and sess.auth
            or (conn.identity_rel and (conn.password and "key+password" or "key") or "password")),
        "passphrase_cached=" .. tostring(
            client._passphrases and client._passphrases[conn.session_key] ~= nil
        ),
        "password_cached=" .. tostring(
            client._passwords and client._passwords[conn.session_key] ~= nil
        ),
    }
    if sess then
        table.insert(lines, "control_path=" .. tostring(sess.control_path))
        table.insert(lines, "started_at=" .. tostring(sess.started_at))
        table.insert(lines, "last_used=" .. tostring(sess.last_used))
        if sess.last_tool then
            table.insert(lines, "last_tool=" .. tostring(sess.last_tool))
        end
        if sess.last_command and sess.last_command ~= "" then
            table.insert(lines, "last_command=" .. sess.last_command)
        end
    end
    if detail and detail ~= "" then
        table.insert(lines, "detail=" .. tostring(detail):gsub("%s+$", ""))
    end
    -- Note: `alive and nil or msg` always yields msg (nil is falsy) — use explicit if.
    if alive then
        return table.concat(lines, "\n"), nil
    end
    return table.concat(lines, "\n"), "master not running"
end

function tool_handlers.ssh_disconnect(client, args)
    local conn, err = parse_conn(client, args, {lenient = true})
    if not conn then return nil, err end
    drop_master(client, conn)
    return "disconnected session_id=" .. conn.session_key, nil
end

function M.connect(opts)
    opts = opts or {}
    local cwd = opts.cwd
    if type(cwd) ~= "string" or cwd == "" then
        return nil, "cwd (site sandbox) required for ssh MCP"
    end
    local defaults = {}
    local max_sessions = M.normalize_max_sessions(type(opts.config) == "table" and opts.config.max_sessions)
    if type(opts.config) == "table" then
        local c = opts.config
        if type(c.strict_host_key_checking) == "string" then
            defaults.strict_host_key_checking = c.strict_host_key_checking
        end
        if c.connect_timeout ~= nil then
            defaults.connect_timeout = tonumber(c.connect_timeout)
        end
        if type(c.identity_file) == "string" and c.identity_file ~= "" then
            defaults.identity_file = c.identity_file
        end
        if type(c.known_hosts) == "string" and c.known_hosts ~= "" then
            defaults.known_hosts = c.known_hosts
        end
        if type(c.user) == "string" and c.user ~= "" then
            defaults.user = c.user
        end
        if c.port ~= nil then
            defaults.port = tonumber(c.port)
        end
        if type(c.host) == "string" and c.host ~= "" then
            defaults.host = c.host
        end
        -- Never load passphrase/password from global MCP config (avoid durable secret store).
    end

    if not resolve_bin("ssh") then
        return nil, "ssh executable not found on PATH"
    end

    local client = setmetatable({
        _cwd = cwd,
        _slug = opts.slug,
        _user_id = opts.user_id,
        _mux_root = choose_mux_root(cwd),
        _defaults = defaults,
        _ssh_max_sessions = max_sessions,
        _sessions = {},
        _next_session_id = 0,
        _passphrases = {},
        _passwords = {},
        _unrestricted = opts.unrestricted and true or false,
        _system_paths = opts.system_paths and true or false,
        _initialized = true,
        _disconnected = false,
        _tools = nil,
        _server_info = {name = "builtin-ssh"},
    }, mt)
    return client
end

function M.test_connection(opts)
    opts = opts or {}
    local cwd = opts.cwd or ((documentRoot or "/root/") .. "workspaces")
    local client, err = M.connect({cwd = cwd, system_paths = true,
        config = {strict_host_key_checking = opts.strict_host_key_checking,
            known_hosts = opts.known_hosts},
        clientInfo = {name = "service-connection-test", version = "1.0"}})
    if not client then return false, err end
    local result, call_err = client:call_tool("ssh_test", {
        host = opts.host,
        user = opts.user,
        port = opts.port,
        password = opts.password,
        identity_file = opts.identity_file,
        passphrase = opts.passphrase,
        legacy_ssh_algorithms = opts.legacy_ssh_algorithms,
        known_hosts = opts.known_hosts,
        strict_host_key_checking = opts.strict_host_key_checking,
    })
    pcall(function() client:close() end)
    if call_err then return false, call_err end
    if type(result) ~= "table" or type(result.content) ~= "table" then
        return false, "SSH connection test returned no result"
    end
    for _, item in ipairs(result.content) do
        if type(item) == "table" and type(item.text) == "string"
            and item.text:find("[error]", 1, true) then
            return false, item.text:gsub("^%[error%]%s*", "")
        end
    end
    return true
end

function mt:list_tools()
    if not self._initialized then return nil, "not initialized" end
    self._tools = TOOLS
    return TOOLS
end

function mt:call_tool(name, arguments, context)
    if not self._initialized then return nil, "not initialized" end
    arguments = arguments or {}
    local handler = tool_handlers[name]
    if not handler then
        return nil, "unknown ssh tool: " .. tostring(name)
    end
    local output, exec_err, metadata = handler(self, arguments, context)
    local content = json.array()
    if output and output ~= "" then
        table.insert(content, {type = "text", text = output})
    end
    if exec_err then
        table.insert(content, {type = "text", text = "[error] " .. tostring(exec_err)})
    end
    if #content == 0 then
        table.insert(content, {type = "text", text = "(no output)"})
    end
    return {content = content, process_id = metadata and metadata.process_id, process = metadata and metadata.process}
end

function mt:call(method, params, timeout)
    return {result = json.object()}, nil
end

function mt:notify(method, params)
end

function mt:diagnostic()
    if not self._initialized then return " [not initialized]" end
    return string.format(" [ssh: sessions=%d cwd=%s]", count_sessions(self), tostring(self._cwd))
end

function mt:close()
    if type(self._sessions) == "table" then
        local keys = {}
        for k, sess in pairs(self._sessions) do
            keys[#keys + 1] = {k = k, sess = sess}
        end
        for _, item in ipairs(keys) do
            local sess = item.sess
            if sess and sess.running_proc and sess.running_proc.proc then
                pcall(function() sess.running_proc.proc:close() end)
                sess.running_proc = nil
            end
            if sess and sess.control_path and sess.target then
                local ssh_bin = resolve_bin("ssh")
                if ssh_bin then
                    run_argv({
                        ssh_bin,
                        "-o", "ControlPath=" .. sess.control_path,
                        "-O", "exit",
                        sess.target,
                    }, 5)
                end
                pcall(os.remove, sess.control_path)
            end
            self._sessions[item.k] = nil
        end
    end
    self._passphrases = {}
    self._passwords = {}
    self._initialized = false
end

M._clamp_wait_timeout = clamp_wait_timeout
M._default_transfer_timeout = DEFAULT_TRANSFER_TIMEOUT

return M
