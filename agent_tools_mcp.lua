-- agent_tools_mcp.lua: MCP client pool + sandbox mcp namespace
-- (split from agent_tools.lua).

local lfs = require "lfs"
local mcp_client = require "mcp_client"
local mcp_client_http = require "mcp_client_http"
local mcp_client_site = require "mcp_client_site"
local mcp_client_git = require "mcp_client_git"
local mcp_client_gh = require "mcp_client_gh"
local mcp_client_ssh = require "mcp_client_ssh"
local mcp_client_cdt = require "mcp_client_chrome_devtools"
local mcp_client_root = require "mcp_client_root"
local ctxpool = require "ctxpool"
local config_utils = require "config_utils"
local slug_access = require "slug_access"
local read_global_config = config_utils.read_global_config

local M = {}

local function log_field(value)
    value = tostring(value or "-"):gsub("[\r\n]", " ")
    if #value > 300 then value = value:sub(1, 300) .. "..." end
    return value
end

function M.log_mcp_call(operation, server_name, tool_name, status, user_id, slug)
    status = status or "started"
    if status ~= "started" and status ~= "ok" and not tostring(status):match("^error=") then
        status = "error=" .. tostring(status)
    end
    print(string.format("[mcp] %s user_id=%s slug=%s server=%s tool=%s %s",
        log_field(operation), log_field(user_id), log_field(slug),
        log_field(server_name), log_field(tool_name), log_field(status)))
end

function M.log_mcp_result(operation, server_name, tool_name, result, user_id, slug)
    local status = "ok"
    if type(result) == "table" and result.isError == true then
        status = "error=tool result isError"
    end
    M.log_mcp_call(operation, server_name, tool_name, status, user_id, slug)
end

-- server_name -> {client, signature}; git/gh also use "name\0cwd\0mode" keys.
local mcp_clients = {}

local function _stable_serialize(v)
    local t = type(v)
    if t == "table" then
        local keys = {}
        for k in pairs(v) do table.insert(keys, tostring(k)) end
        table.sort(keys)
        local parts = {}
        for _, k in ipairs(keys) do
            table.insert(parts, k .. "=" .. _stable_serialize(v[k]))
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return tostring(v)
end

local function mcp_config_signature(command, args, env)
    return _stable_serialize({command = command, args = args or {}, env = env or {}})
end

local function normalize_server_name(name)
    return tostring(name or ""):lower()
end

local function cache_key(server_name)
    return normalize_server_name(server_name)
end

local function get_mcp_server_config(server_name)
    local cfg = read_global_config()
    if not cfg then return nil, "config not found" end
    local wanted = normalize_server_name(server_name)
    for _, srv in ipairs(cfg.mcp_servers or {}) do
        if normalize_server_name(srv.name) == wanted then return srv end
    end
    return nil
end

-- Short system-prompt block for root users listing configured MCP servers.
function M.mcp_servers_prompt_block(user_id, slug)
    if not user_id then return "" end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    if not db_user or db_user.role ~= "root" then return "" end

    local cfg = read_global_config()
    if not cfg or not cfg.mcp_servers then return "" end
    local lines = {}
    for _, srv in ipairs(cfg.mcp_servers) do
        if srv.name and not srv.disabled
            and (type(slug) == "string" and slug_access.server_allowed(srv, slug)) then
            local desc = srv.description
            if type(desc) == "string" and desc ~= "" then
                table.insert(lines, string.format("  - %s — %s", srv.name, desc))
            else
                table.insert(lines, string.format("  - %s", srv.name))
            end
        end
    end
    if #lines == 0 then return "" end
    return "\n\nConfigured MCP servers (use list_mcp_tools / call_mcp_tool, or `mcp.*` inside exec_lua / handlers):\n" ..
        table.concat(lines, "\n") ..
        "\n\nEvery MCP server, including builtin transports (root, git, gh, ssh, chrome-devtools), requires explicit access for the current slug. Root transport calls Luan Management API through its selected API token; the token scopes remain authoritative.\n" ..
        "\nSandbox `mcp` namespace (root sandbox only):\n" ..
        "  mcp.servers() -> array of {name, description, disabled}\n" ..
        "  mcp.list_tools(server) -> tools array, or nil, err\n" ..
        "  mcp.call(server, tool, arguments) -> result table (MCP envelope), or nil, err" ..
        "\n\nMCP usage rule (MANDATORY):\n" ..
        "  Before calling any MCP tool on a server for the first time in a session, you MUST\n" ..
        "  call list_mcp_tools (or mcp.list_tools inside sandbox) on that server to discover the\n" ..
        "  exact tool names and argument schemas. Do NOT guess tool names or arguments — MCP\n" ..
        "  servers vary widely (different auth models, pagination, field names). Cache the\n" ..
        "  schema for the rest of the session; re-list only if a call fails with unknown-tool\n" ..
        "  or unknown-argument errors."
end

local function resolve_command(command)
    if command:find("/", 1, true) then return command end
    local search = {}
    local env_path = os.getenv("PATH") or ""
    for p in env_path:gmatch("[^:]+") do table.insert(search, p) end
    for _, p in ipairs({"/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"}) do
        local seen = false
        for _, s in ipairs(search) do if s == p then seen = true; break end end
        if not seen then table.insert(search, p) end
    end
    for _, dir in ipairs(search) do
        local full = dir .. "/" .. command
        local attr = lfs.attributes(full)
        if attr and attr.mode == "file" then return full end
    end
    return nil
end

function M.get_mcp_client(server_name, context)
    local requested_name = server_name
    server_name = cache_key(server_name)
    local srv, err = get_mcp_server_config(server_name)
    if not srv then return nil, "MCP server '" .. tostring(requested_name) .. "' not configured: " .. tostring(err) end
    if srv.disabled then return nil, "MCP server '" .. tostring(requested_name) .. "' is disabled" end
    local slug = context and context.slug
    if type(slug) ~= "string" or not slug_access.server_allowed(srv, slug) then
        return nil, "MCP server '" .. tostring(requested_name) .. "' is not authorized for this slug"
    end

    local transport = srv.transport or "stdio"
    local client, cerr

    -- Root API clients resolve the selected token on every call, so revocation
    -- and permission changes take effect without a stale secret in memory.
    if transport == "root" then
        return mcp_client_root.connect({
            user_id = context and context.user_id,
            token_id = srv.token_id,
        })
    end

    -- stdio/http/chrome-devtools may be cached under bare server_name. git/gh are
    -- per-call; ssh and site-streamable are user/cwd scoped and use scoped keys.
    if transport ~= "git" and transport ~= "gh" and transport ~= "ssh" and transport ~= "site-streamable" then
        local entry = mcp_clients[server_name]
        if entry and entry.client and not entry.client._disconnected then
            return entry.client
        end
    end

    if transport == "git" or transport == "gh" or transport == "ssh" then
        local cwd = (context and context.cwd) or ""
        if cwd == "" then return nil, transport .. " MCP requires cwd context" end
        local unrestricted = transport == "git" and context and context.unrestricted_git
        unrestricted = unrestricted and true or false
        local cache_key
        if transport == "ssh" then
            cache_key = server_name .. "\0" .. tostring(context and context.user_id or "")
                .. "\0" .. tostring(context and context.slug or "")
                .. "\0" .. cwd .. "\0" .. (unrestricted and "1" or "0")
            local cached = mcp_clients[cache_key]
            if cached and cached.client and not cached.client._disconnected then
                cached.client._ssh_max_sessions = mcp_client_ssh.normalize_max_sessions(srv.max_sessions)
                return cached.client
            end
        end
        local connect_fn
        if transport == "gh" then
            connect_fn = mcp_client_gh.connect
        elseif transport == "ssh" then
            connect_fn = mcp_client_ssh.connect
        else
            connect_fn = mcp_client_git.connect
        end
        client, cerr = connect_fn({
            cwd = cwd,
            unrestricted = unrestricted,
            user_id = context and context.user_id,
            slug = context and context.slug,
            config = srv,
            clientInfo = {name = "luan-agent", version = "1.0"},
        })
        if not client then return nil, "MCP " .. transport .. " connect failed: " .. tostring(cerr) end
        if cache_key then
            mcp_clients[cache_key] = {
                client = client,
                signature = transport .. ":" .. cwd .. (unrestricted and ":unrestricted" or ""),
            }
        end
        return client
    elseif transport == "http" or transport == "streamable-http" then
        local url = srv.url
        if type(url) ~= "string" or url == "" then
            return nil, "MCP server '" .. server_name .. "' has no url"
        end
        client, cerr = mcp_client_http.connect({
            url = url,
            headers = type(srv.headers) == "table" and srv.headers or nil,
            transport = transport,
            clientInfo = {name = "luan-agent", version = "1.0"},
        })
        if not client then return nil, "MCP HTTP connect failed: " .. tostring(cerr) end
        mcp_clients[server_name] = {
            client = client,
            signature = mcp_config_signature(url, nil, srv.headers),
        }
    elseif transport == "site-streamable" then
        local user_id = context and context.user_id
        if not user_id then return nil, "site-streamable MCP requires user_id context" end
        local cache_key = server_name .. "\0site\0" .. tostring(user_id)
        local cached = mcp_clients[cache_key]
        local sig = "site-streamable:" .. tostring(user_id) .. ":" .. tostring(srv.site_slug or "") .. ":" .. tostring(srv.path or "mcp")
        if cached and cached.client and not cached.client._disconnected and cached.signature == sig then
            return cached.client
        end
        client, cerr = mcp_client_site.connect({
            user_id = user_id,
            site_slug = srv.site_slug,
            path = srv.path or "mcp",
            clientInfo = {name = "luan-agent", version = "1.0"},
        })
        if not client then return nil, "MCP site connect failed: " .. tostring(cerr) end
        mcp_clients[cache_key] = {
            client = client,
            user_id = user_id,
            signature = sig,
        }
    elseif transport == "chrome-devtools" then
        -- Built-in Chrome DevTools: when the app's native Chrome MCP is
        -- enabled, the full 50-tool client talks to it through the generic
        -- passthrough backend (persistent, survives Lua restarts, single
        -- Chrome instance). If the running app build does not expose the
        -- passthrough tools yet, fall back to the direct CDP client so the
        -- tools keep working (no "unknown tool" errors on stale app builds).
        if os.getenv("NATIVE_CHROME_MCP_ENABLED") == "1" then
            local port = tonumber(os.getenv("NATIVE_CHROME_MCP_PORT")) or 9323
            local token = os.getenv("NATIVE_CHROME_MCP_TOKEN") or ""
            local url = "http://127.0.0.1:" .. port .. "/mcp"
            local headers
            if token ~= "" then
                headers = { ["Authorization"] = "Bearer " .. token }
            end
            local cache_key = server_name .. "\0native\0" .. port .. "\0" .. token
            local cached = mcp_clients[cache_key]
            if cached and cached.client and not cached.client._disconnected then
                return cached.client
            end
            client, cerr = mcp_client_cdt.connect({
                default_endpoint = srv.default_endpoint,
                native = { enabled = true, url = url, headers = headers },
                clientInfo = {name = "luan-agent", version = "1.0"},
            })
            if client then
                mcp_clients[cache_key] = {
                    client = client,
                    signature = "native-chrome-mcp:" .. port .. ":" .. token,
                }
                return client
            end
            print("[mcp] chrome-devtools native backend unavailable (" ..
                  tostring(cerr) .. "); falling back to direct CDP client")
            -- fall through to the direct client below
        end
        client, cerr = mcp_client_cdt.connect({
            default_endpoint = srv.default_endpoint,
            clientInfo = {name = "luan-agent", version = "1.0"},
        })
        if not client then
            return nil, "MCP chrome-devtools connect failed: " .. tostring(cerr)
                .. "；请调用 launch_chrome 启动 Chrome，然后重试。"
        end
        mcp_clients[server_name] = {
            client = client,
            signature = "chrome-devtools:" .. tostring(srv.default_endpoint or ""),
        }
    else
        local command = srv.command
        if type(command) ~= "string" or command == "" then
            return nil, "MCP server '" .. server_name .. "' has no command"
        end
        local resolved = resolve_command(command)
        if not resolved then return nil, "command not found in PATH: " .. command end

        local cmd = {resolved}
        if type(srv.args) == "table" then
            for _, a in ipairs(srv.args) do table.insert(cmd, tostring(a)) end
        end

        local env = (type(srv.env) == "table") and srv.env or nil

        client, cerr = mcp_client.connect({
            command = cmd,
            env = env,
            clientInfo = {name = "luan-agent", version = "1.0"},
        })
        if not client then return nil, "MCP connect failed: " .. tostring(cerr) end
        mcp_clients[server_name] = {
            client = client,
            signature = mcp_config_signature(command, srv.args, srv.env),
        }
    end
    return client
end

function M.get_existing_mcp_client(server_name, command, args, env)
    local key = cache_key(server_name)
    local entry = mcp_clients[key]
    if not entry or not entry.client then return nil end
    if entry.client._disconnected then return nil end
    if command then
        if entry.signature ~= mcp_config_signature(command, args, env) then return nil end
    end
    return entry.client
end

function M.drop_mcp_client(server_name)
    if type(server_name) ~= "string" or server_name == "" then return end
    local key = cache_key(server_name)
    local to_drop = {}
    if mcp_clients[key] then
        to_drop[#to_drop + 1] = key
    end
    local prefix = key .. "\0"
    for name in pairs(mcp_clients) do
        if type(name) == "string" and name:sub(1, #prefix) == prefix then
            to_drop[#to_drop + 1] = name
        end
    end
    for _, name in ipairs(to_drop) do
        local e = mcp_clients[name]
        if e then
            pcall(function() e.client:close() end)
            mcp_clients[name] = nil
        end
    end
end

function M.register_mcp_client(server_name, command, args, env, client)
    if not server_name or not client then return end
    local key = cache_key(server_name)
    local prev = mcp_clients[key]
    if prev and prev.client and prev.client ~= client then
        pcall(function() prev.client:close() end)
    end
    mcp_clients[key] = {
        client = client,
        signature = mcp_config_signature(command, args, env),
    }
end

function M.mcp_reload()
    for name, entry in pairs(mcp_clients) do
        pcall(function() entry.client:close() end)
    end
    mcp_clients = {}
end

function M.reconcile_mcp_clients(new_servers)
    local by_name = {}
    if type(new_servers) == "table" then
        for _, srv in ipairs(new_servers) do
            if type(srv) == "table" and srv.name then
                by_name[normalize_server_name(srv.name)] = srv
            end
        end
    end
    for name, entry in pairs(mcp_clients) do
        local srv_name = name:match("^([^%z]+)%z") or name
        local srv = by_name[normalize_server_name(srv_name)]
        local drop = false
        if not srv then
            drop = true
        elseif srv.disabled then
            drop = true
        elseif srv.transport == "ssh" then
            -- Apply quota changes without closing live ControlMaster sessions.
            entry.client._ssh_max_sessions = mcp_client_ssh.normalize_max_sessions(srv.max_sessions)
        elseif srv.transport == "git" or srv.transport == "gh" then
            -- git/gh are per-call, never pooled.
        elseif srv.transport == "http" or srv.transport == "streamable-http" then
            if entry.signature ~= mcp_config_signature(srv.url, nil, srv.headers) then
                drop = true
            end
        elseif srv.transport == "site-streamable" then
            local uid = entry.user_id or ""
            if entry.signature ~= ("site-streamable:" .. tostring(uid) .. ":" .. tostring(srv.site_slug or "") .. ":" .. tostring(srv.path or "mcp")) then
                drop = true
            end
        elseif srv.transport == "chrome-devtools" then
            if os.getenv("NATIVE_CHROME_MCP_ENABLED") == "1" then
                -- Pooled under "name\0native\0port\0token" when forwarding to
                -- the app's native Chrome MCP; drop when port/token changed.
                local port = tonumber(os.getenv("NATIVE_CHROME_MCP_PORT")) or 9323
                local token = os.getenv("NATIVE_CHROME_MCP_TOKEN") or ""
                if entry.signature ~= ("native-chrome-mcp:" .. port .. ":" .. token) then
                    drop = true
                end
            elseif entry.signature ~= ("chrome-devtools:" .. tostring(srv.default_endpoint or "")) then
                drop = true
            end
        else
            if entry.signature ~= mcp_config_signature(srv.command, srv.args, srv.env) then
                drop = true
            end
        end
        if drop then
            pcall(function() entry.client:close() end)
            mcp_clients[name] = nil
        end
    end
end

-- Sandbox `mcp` namespace. workspace_base_fn(user_id, slug) + Git scope callback.
function M.build_mcp_namespace(user_id, slug, workspace_base_fn, user_is_root_unrestricted_fn)
    local cwd = workspace_base_fn(user_id, slug)
    local unrestricted_git = user_is_root_unrestricted_fn(user_id, slug, "git")
    local mcp_ctx = {
        cwd = cwd,
        unrestricted_git = unrestricted_git,
        user_id = user_id,
        slug = slug,
    }
    return {
        servers = function()
            local cfg = read_global_config()
            if not cfg or not cfg.mcp_servers then return {} end
            local out = {}
            for _, srv in ipairs(cfg.mcp_servers) do
                if srv.name and slug_access.server_allowed(srv, slug) then
                    table.insert(out, {
                        name = srv.name,
                        description = srv.description,
                        disabled = srv.disabled and true or false,
                    })
                end
            end
            return out
        end,
        list_tools = function(server_name)
            local function log(status)
                M.log_mcp_call("list_tools", server_name, nil, status, user_id, slug)
            end
            if type(server_name) ~= "string" or server_name == "" then
                log("server name required")
                return nil, "server name required"
            end
            local client, cerr = M.get_mcp_client(server_name, mcp_ctx)
            if not client then
                log(cerr)
                return nil, tostring(cerr)
            end
            log()
            local tools, terr = client:list_tools()
            if not tools then
                log("error=" .. tostring(terr))
                return nil, "tools/list failed: " .. tostring(terr)
            end
            log("ok")
            return tools
        end,
        call = function(server_name, tool_name, arguments)
            local function log(status)
                M.log_mcp_call("call_tool", server_name, tool_name, status, user_id, slug)
            end
            if type(server_name) ~= "string" or server_name == "" then
                log("server name required")
                return nil, "server name required"
            end
            if type(tool_name) ~= "string" or tool_name == "" then
                log("tool name required")
                return nil, "tool name required"
            end
            local client, cerr = M.get_mcp_client(server_name, mcp_ctx)
            if not client then
                log(cerr)
                return nil, tostring(cerr)
            end
            if type(arguments) ~= "table" then
                local json = require "fan.json"
                arguments = json.object()
            end
            log()
            local result, rerr = client:call_tool(tool_name, arguments)
            if rerr then
                log("error=" .. tostring(rerr))
                return nil, tostring(rerr)
            end
            M.log_mcp_result("call_tool", server_name, tool_name, result, user_id, slug)
            return result
        end,
    }
end

return M
