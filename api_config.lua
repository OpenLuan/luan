-- api_config.lua: Configuration, admin, and token management handlers
-- extracted from handle.api to reduce local variable count.

local H = require "api_helpers"
local Auth = require "api_auth"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local openssl = require "openssl"
local lfs = require "lfs"
local providers_mod = require "providers"
local providers_helper = require "providers_helper"
local usage_mod = require "usage"
local webfile = require "webfile"
local auth_cache = require "auth_cache"
local agent_tools = require "agent_tools"
local config_utils = require "config_utils"
local model_pricing = require "model_pricing"

local preserve_fail_count = providers_helper.preserve_fail_count

local require_login = Auth.require_login
local require_admin = Auth.require_admin
local require_root = Auth.require_root

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"

local M = {}

local function add_estimated_cost(entry)
    local value, currency = model_pricing.cost(entry.provider, entry.model, entry)
    entry.estimated_cost = value
    entry.currency = currency or "USD"
    entry.pricing_configured = value ~= nil
    return entry
end

-- Injected from api.lua: access to in-memory token_usage_buf
-- M._get_token_usage_buf = function() return token_usage_buf end
-- M._set_token_usage_buf = function(v) token_usage_buf = v end

---------------------------------------------------------------------------
-- Config infrastructure
---------------------------------------------------------------------------

local CONFIG_FILE = WORKSPACES .. "/.config.json"
M.CONFIG_FILE = CONFIG_FILE

local function read_config()
    local f = io.open(CONFIG_FILE, "r")
    local data
    if not f then
        data = {}
    else
        local content = f:read("*a")
        f:close()
        if not content or #content == 0 then
            data = {}
        else
            local ok, decoded = pcall(json.decode, content)
            if not ok or type(decoded) ~= "table" then
                data = {}
            else
                data = decoded
            end
        end
    end
    -- Keep process-wide HTTP and child-process policy synchronized with the
    -- persisted global configuration whenever it is read.
    pcall(function() require("global_http_proxy").set(data.global_http_proxy, data.global_http_proxy_enabled) end)
    -- Backfill provider IDs + default builtin MCP (git/gh/ssh/chrome-devtools).
    local dirty = false
    if data.ai_providers and providers_helper.ensure_ids(data.ai_providers) then
        dirty = true
    end
    if config_utils.migrate_legacy_mcp_endpoints(data) then
        dirty = true
    end
    if config_utils.ensure_default_builtin_mcp_servers(data) then
        dirty = true
    end
    if dirty then
        local wf = io.open(CONFIG_FILE, "w")
        if wf then wf:write(json.encode(data)); wf:close() end
    end
    return data
end
M.read_config = read_config

local function write_config(data, filesystem)
    local fs = filesystem or {open = io.open, remove = os.remove, rename = os.rename}
    H.ensure_dir(WORKSPACES)
    local encoded = json.encode(data)
    local pending = CONFIG_FILE .. ".pending-" .. H.generate_uuid()
    local f = fs.open(pending, "w")
    if not f then return false end
    local written = f:write(encoded)
    local closed = f:close()
    if not written or not closed then
        fs.remove(pending)
        return false
    end
    if not fs.rename(pending, CONFIG_FILE) then
        fs.remove(pending)
        return false
    end
    return true
end
M.write_config = write_config

local USER_CONFIG_KEYS = {"agent_max_iterations", "ai_timeout", "ai_retries", "ai_retry_delay_ms", "tool_timeout", "timezone", "max_ephemeral_forks"}
M.USER_CONFIG_KEYS = USER_CONFIG_KEYS

local function get_user_config(user_or_id)
    if not user_or_id then return {} end
    local uid = type(user_or_id) == "table" and user_or_id.id or user_or_id
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", uid)
    end)
    if not db_user then return {} end
    local config_str = db_user.config
    if not config_str or config_str == "" then return {} end
    local ok, uc = pcall(json.decode, config_str)
    if not ok or type(uc) ~= "table" then return {} end
    return uc
end
M.get_user_config = get_user_config

-- Inject dependencies into Auth module (breaks circular require)
Auth._read_config = read_config
Auth._get_user_config = get_user_config

local function read_config_for_user(user_or_id)
    local global = read_config()
    local uc = get_user_config(user_or_id)
    local providers = {}
    for _, p in ipairs(global.ai_providers or {}) do
        if not p.disabled then
            local copy = {}; for k, v in pairs(p) do copy[k] = v end
            copy._scope = "global"
            table.insert(providers, copy)
        end
    end
    for _, p in ipairs(uc.ai_providers or {}) do
        if not p.disabled then
            local copy = {}; for k, v in pairs(p) do copy[k] = v end
            copy._scope = "user"
            table.insert(providers, copy)
        end
    end
    local config = {
        ai_providers = providers,
        timezone = uc.timezone or "",
        agent_max_iterations = uc.agent_max_iterations or 50,
        ai_timeout = uc.ai_timeout or 300,
        ai_retries = uc.ai_retries or 10,
        ai_retry_delay_ms = uc.ai_retry_delay_ms or 0,
        tool_timeout = uc.tool_timeout or 290,
        max_ephemeral_forks = tonumber(uc.max_ephemeral_forks) or 3,
    }
    return config
end
M.read_config_for_user = read_config_for_user

---------------------------------------------------------------------------
-- Copilot token merging (internal helper)
---------------------------------------------------------------------------

local merge_copilot_tokens = require("copilot_save").resolve

---------------------------------------------------------------------------
-- Route handlers
---------------------------------------------------------------------------

local function sanitize_mcp_servers(servers)
    local safe = json.array()
    for _, server in ipairs(servers or {}) do
        if type(server) == "table" then
            table.insert(safe, json.object({
                name = server.name,
                transport = server.transport,
                description = server.description,
                disabled = server.disabled == true,
                allowed_slugs = type(server.allowed_slugs) == "table" and server.allowed_slugs or json.array(),
            }))
        end
    end
    return safe
end

local function config_response_status(config)
    return json.object({
        ok = true,
        global_http_proxy_configured = type(config.global_http_proxy) == "string"
            and config.global_http_proxy ~= "",
        global_http_proxy_enabled = config.global_http_proxy_enabled ~= false,
        fan_http_backend = config.fan_http_backend == "lua" and "lua" or "c",
        ai_provider_count = type(config.ai_providers) == "table" and #config.ai_providers or 0,
        mcp_server_count = type(config.mcp_servers) == "table" and #config.mcp_servers or 0,
    })
end

function M.get_config(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local config = read_config()
    local uc = get_user_config(user)
    local merged = json.array()
    for _, p in ipairs(H.sanitize_providers(config.ai_providers, true)) do if not p.disabled then table.insert(merged, p) end end
    for _, p in ipairs(H.sanitize_providers(uc.ai_providers)) do if not p.disabled then table.insert(merged, p) end end
    local result = {
        timezone = uc.timezone or "",
        ai_providers = merged,
        agent_max_iterations = uc.agent_max_iterations or 50,
        ai_timeout = uc.ai_timeout or 300,
        ai_retries = uc.ai_retries or 10,
        ai_retry_delay_ms = uc.ai_retry_delay_ms or 0,
        tool_timeout = uc.tool_timeout or 290,
        max_ephemeral_forks = tonumber(uc.max_ephemeral_forks) or 3,
        exec_js_mode = uc.exec_js_mode or "auto_deny",
        language = uc.language or "",
        registration_open = config.registration_open ~= false,
        llm_trace_enabled = config.llm_trace_enabled == true,
        llm_trace_retention = math.max(1, math.min(10000, math.floor(tonumber(config.llm_trace_retention) or 100))),
        max_instructions = config.max_instructions or 1000000000,
        file_manager = {
            show_dotfiles = config.file_manager and config.file_manager.show_dotfiles == true or false,
            confirm_unsupported_files = not (config.file_manager and config.file_manager.confirm_unsupported_files == false),
            text_filename_patterns = require("file_manager_patterns").get(config.file_manager),
            default_text_filename_patterns = require("file_manager_patterns").defaults(),
            theme = config.file_manager and config.file_manager.theme or "github-light",
        },
        default_provider_slug_agent = uc.default_provider_slug_agent or "",
        default_provider_ws_agent = uc.default_provider_ws_agent or "",
        default_provider_fork = uc.default_provider_fork or "",
    }
    if user.role == "root" then
        result.background_process = require("background_process_config").get()
        result.fan_http_backend = config.fan_http_backend == "lua" and "lua" or "c"
        result.global_http_proxy_configured = type(config.global_http_proxy) == "string" and config.global_http_proxy ~= ""
        result.global_http_proxy_enabled = config.global_http_proxy_enabled ~= false
        -- Root-only: full proxy URL (including credentials) for the admin editor.
        result.global_http_proxy = type(config.global_http_proxy) == "string" and config.global_http_proxy or ""
        result.mcp_servers = sanitize_mcp_servers(config.mcp_servers)
        result.anonymous_user_id = tonumber(config.anonymous_user_id) or 0
        result.bash_command_allowlist = json.array(
            agent_tools.normalize_bash_command_allowlist
                and agent_tools.normalize_bash_command_allowlist(config.bash_command_allowlist)
                or (config.bash_command_allowlist or {})
        )
        if agent_tools.get_bash_path then
            result.bash_path = agent_tools.get_bash_path()
        elseif agent_tools.normalize_bash_path then
            result.bash_path = select(1, agent_tools.normalize_bash_path(config.bash_path))
                or agent_tools.DEFAULT_BASH_PATH
                or ""
        else
            result.bash_path = type(config.bash_path) == "string" and config.bash_path ~= ""
                and config.bash_path
                or "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        end
        result.bash_path_default = agent_tools.DEFAULT_BASH_PATH
            or "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    end
    H.json_resp(resp, result)
end

function M.get_config_providers(req, resp)
    if not require_root(req, resp) then return end
    local config = read_config()
    -- The admin provider editor must receive the complete global records so
    -- editing one provider cannot overwrite credentials or base URLs on save.
    H.json_resp(resp, config.ai_providers or json.array())
end

function M.get_mcp_servers(req, resp)
    if not require_root(req, resp) then return end
    local config = read_config()
    -- The root-only MCP editor replaces full server records on save.
    H.json_resp(resp, config.mcp_servers or json.array())
end

function M.put_config(req, resp)
    local user = require_root(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local current = read_config()
    local commit_copilot
    if data.ai_providers ~= nil then
        if type(data.ai_providers) == "table" then
            local seen_names = {}
            for _, p in ipairs(data.ai_providers) do
                if not p.name or p.name == "" then
                    return H.error_resp(resp, 400, "provider name is required")
                end
                if seen_names[p.name] then
                    return H.error_resp(resp, 400, "duplicate provider name: " .. p.name)
                end
                seen_names[p.name] = true
                if p.type ~= "provider_group" then
                    if p.type ~= "github-copilot" and (not p.base_url or p.base_url == "") then
                        return H.error_resp(resp, 400, "base_url is required for provider: " .. p.name)
                    end
                    if not p.max_tokens or tonumber(p.max_tokens) == nil then
                        return H.error_resp(resp, 400, "max_tokens is required for provider: " .. p.name)
                    end
                    if p.type == "sap_ai_core" and (not p.client_id or p.client_id == "") then
                        return H.error_resp(resp, 400, "client_id is required for SAP AI Core provider: " .. p.name)
                    end
                else
                    if not p.providers or type(p.providers) ~= "table" or #p.providers == 0 then
                        return H.error_resp(resp, 400, "provider_group requires at least one member: " .. p.name)
                    end
                end
            end
        end
        -- Preserve runtime fail_count across config saves (UI doesn't manage it)
        preserve_fail_count(current.ai_providers or {}, data.ai_providers)
        -- Backfill IDs for newly-added providers
        providers_helper.ensure_ids(data.ai_providers)
        -- Normalize modalities / models.* slots (legacy model → text)
        for _, p in ipairs(data.ai_providers or {}) do
            providers_helper.normalize_modality_fields(p)
        end
        -- Attach freshly-authorized github-copilot tokens / back-fill existing tokens
        commit_copilot = merge_copilot_tokens("global", current.ai_providers, data.ai_providers, user.id)
        current.ai_providers = data.ai_providers
    end
    if data.registration_open ~= nil then
        current.registration_open = data.registration_open
    end
    if data.llm_trace_enabled ~= nil then
        current.llm_trace_enabled = data.llm_trace_enabled == true
    end
    if data.llm_trace_retention ~= nil then
        local retention = tonumber(data.llm_trace_retention)
        if not retention or retention % 1 ~= 0 or retention < 1 or retention > 10000 then
            return H.error_resp(resp, 400, "llm_trace_retention must be an integer between 1 and 10000")
        end
        current.llm_trace_retention = retention
        local trace_db = require("llm_trace_db")
        local ok, trim_err = trace_db.trim(retention)
        if not ok then return H.error_resp(resp, 500, trim_err or "failed to apply LLM trace retention") end
    end
    if data.file_manager ~= nil then
        if type(data.file_manager) ~= "table" then
            return H.error_resp(resp, 400, "file_manager must be an object")
        end
        local fm = data.file_manager
        local current_fm = current.file_manager or {}
        if fm.show_dotfiles ~= nil then
            if type(fm.show_dotfiles) ~= "boolean" then
                return H.error_resp(resp, 400, "file_manager.show_dotfiles must be boolean")
            end
            current_fm.show_dotfiles = fm.show_dotfiles
        end
        if fm.confirm_unsupported_files ~= nil then
            if type(fm.confirm_unsupported_files) ~= "boolean" then
                return H.error_resp(resp, 400, "file_manager.confirm_unsupported_files must be boolean")
            end
            current_fm.confirm_unsupported_files = fm.confirm_unsupported_files
        end
        if fm.text_filename_patterns ~= nil then
            local patterns, pattern_err = require("file_manager_patterns").validate(fm.text_filename_patterns)
            if not patterns then return H.error_resp(resp, 400, pattern_err) end
            current_fm.text_filename_patterns = patterns
        end
        if fm.theme ~= nil then
            local allowed = { ["github-light"] = true, ["github-dark"] = true, ["atom-one-dark"] = true, ["monokai"] = true, ["nord"] = true }
            if not allowed[fm.theme] then return H.error_resp(resp, 400, "unsupported file_manager theme") end
            current_fm.theme = fm.theme
        end
        current.file_manager = current_fm
    end
    if data.global_http_proxy ~= nil then
        local proxy_mod = require("global_http_proxy")
        if type(data.global_http_proxy) ~= "string" then
            return H.error_resp(resp, 400, "global_http_proxy must be a string")
        end
        local submitted = data.global_http_proxy
        local normalized, proxy_err = proxy_mod.validate(submitted)
        if submitted ~= "" and not normalized then
            return H.error_resp(resp, 400, proxy_err or "invalid global_http_proxy")
        end
        current.global_http_proxy = normalized
    end
    if data.global_http_proxy_enabled ~= nil then
        if type(data.global_http_proxy_enabled) ~= "boolean" then
            return H.error_resp(resp, 400, "global_http_proxy_enabled must be boolean")
        end
        current.global_http_proxy_enabled = data.global_http_proxy_enabled
    end
    if data.ssl_ca_mode ~= nil or data.ssl_ca_pem ~= nil then
        return H.error_resp(resp, 400, "Use /_api/config/ssl-ca to update SSL CA settings")
    end
    if data.fan_http_backend ~= nil then
        if data.fan_http_backend ~= "c" and data.fan_http_backend ~= "lua" then
            return H.error_resp(resp, 400, "fan_http_backend must be c or lua")
        end
        current.fan_http_backend = data.fan_http_backend == "lua" and "lua" or nil
    end
    if data.max_instructions ~= nil then
        current.max_instructions = tonumber(data.max_instructions) or 1000000000
    end
    if data.background_process ~= nil then
        local limits, limit_err = require("background_process_config").validate(data.background_process, current.background_process)
        if not limits then return H.error_resp(resp, 400, limit_err) end
        current.background_process = limits
    end
    if data.bash_command_allowlist ~= nil then
        if type(data.bash_command_allowlist) ~= "table" then
            return H.error_resp(resp, 400, "bash_command_allowlist must be an array of command names/paths")
        end
        local cleaned
        if agent_tools.normalize_bash_command_allowlist then
            cleaned = agent_tools.normalize_bash_command_allowlist(data.bash_command_allowlist)
        else
            cleaned = {}
            for _, item in ipairs(data.bash_command_allowlist) do
                if type(item) == "string" then
                    local s = item:match("^%s*(.-)%s*$") or ""
                    if s ~= "" then table.insert(cleaned, s) end
                end
            end
        end
        current.bash_command_allowlist = json.array(cleaned)
    end
    if data.bash_path ~= nil then
        if type(data.bash_path) ~= "string" then
            return H.error_resp(resp, 400, "bash_path must be a string")
        end
        local cleaned, perr
        if agent_tools.normalize_bash_path then
            cleaned, perr = agent_tools.normalize_bash_path(data.bash_path)
        else
            cleaned = data.bash_path:match("^%s*(.-)%s*$") or ""
            if cleaned == "" then
                cleaned = agent_tools.DEFAULT_BASH_PATH
                    or "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            end
        end
        if not cleaned then
            return H.error_resp(resp, 400, perr or "invalid bash_path")
        end
        -- Store empty when equal to default so config stays small; GET still returns default.
        local default_path = agent_tools.DEFAULT_BASH_PATH
            or "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if cleaned == default_path then
            current.bash_path = nil
        else
            current.bash_path = cleaned
        end
    end
    if data.anonymous_user_id ~= nil then
        local aid = tonumber(data.anonymous_user_id) or 0
        if aid <= 0 then
            current.anonymous_user_id = nil
        else
            local db_user = ctxpool:safe(function(ctx)
                return ctx.user("one", "where id=?", aid)
            end)
            if not db_user then
                return H.error_resp(resp, 400, "anonymous_user_id: user not found")
            end
            -- tinyint 0 is truthy in Lua; only non-zero means disabled
            if db_user.disabled and db_user.disabled ~= 0 then
                return H.error_resp(resp, 400, "anonymous_user_id: user is disabled")
            end
            current.anonymous_user_id = aid
        end
    end
    if data.mcp_servers ~= nil then
        if type(data.mcp_servers) == "table" then
            local old_mcp_by_name = {}
            for _, old_server in ipairs(current.mcp_servers or {}) do
                if type(old_server) == "table" and type(old_server.name) == "string" then
                    old_mcp_by_name[old_server.name:lower()] = old_server
                end
            end
            local seen = {}
            for _, s in ipairs(data.mcp_servers) do
                if not s.name or s.name == "" then
                    return H.error_resp(resp, 400, "mcp server name is required")
                end
                local name_key = tostring(s.name):lower()
                if seen[name_key] then
                    return H.error_resp(resp, 400, "duplicate mcp server name (case-insensitive): " .. s.name)
                end
                seen[name_key] = true
                local transport = s.transport or "stdio"
                local builtin_transport = transport == "git" or transport == "gh"
                    or transport == "ssh" or transport == "chrome-devtools"
                    or transport == "curl-impersonate" or transport == "root"
                local old_server = old_mcp_by_name[name_key]
                if s.allowed_slugs == nil and old_server then
                    s.allowed_slugs = old_server.allowed_slugs
                end
                if s.allowed_slugs == nil then s.allowed_slugs = json.array() end
                if type(s.allowed_slugs) ~= "table" then
                    return H.error_resp(resp, 400, "allowed_slugs must be an array for mcp server: " .. s.name)
                end
                local allowed_seen = {}
                for _, allowed_slug in ipairs(s.allowed_slugs) do
                    if type(allowed_slug) ~= "string"
                        or (allowed_slug ~= "*" and not H.valid_slug(allowed_slug)) then
                        return H.error_resp(resp, 400, "invalid allowed slug for mcp server: " .. s.name)
                    end
                    if allowed_seen[allowed_slug] then
                        return H.error_resp(resp, 400, "duplicate allowed slug for mcp server: " .. s.name)
                    end
                    allowed_seen[allowed_slug] = true
                end
                if transport == "http" or transport == "streamable-http" then
                    if not s.url or s.url == "" then
                        return H.error_resp(resp, 400, "url is required for mcp server: " .. s.name)
                    end
                elseif transport == "site-streamable" then
                    if type(s.site_slug) ~= "string" or not H.valid_slug(s.site_slug) then
                        return H.error_resp(resp, 400, "valid site_slug is required for mcp server: " .. s.name)
                    end
                    local path = type(s.path) == "string" and s.path or "mcp"
                    path = path:gsub("^/+", ""):gsub("/+$", "")
                    if path == "" then path = "mcp" end
                    if path:find("..", 1, true) or path:find("//", 1, true) or not path:match("^[%w_%-/%.]+$") then
                        return H.error_resp(resp, 400, "invalid site MCP path for mcp server: " .. s.name)
                    end
                    local site = ctxpool:safe(function(ctx)
                        return ctx.site("one", "where user_id=? and slug=?", user.id, s.site_slug)
                    end)
                    if not site then
                        return H.error_resp(resp, 400, "site not found for mcp server: " .. s.name)
                    end
                    local kind = type(site.kind) == "string" and site.kind or "local"
                    if kind == "proxy" or kind == "remote_hands" then
                        return H.error_resp(resp, 400, "site-streamable requires a local site: " .. s.name)
                    end
                    s.path = path
                elseif builtin_transport then
                    if transport == "ssh" then
                        local limit = s.max_sessions
                        if limit == nil and old_server then limit = old_server.max_sessions end
                        if limit == nil then limit = 3 end
                        limit = tonumber(limit)
                        if not limit or limit < 1 or limit > 9007199254740991 or limit ~= math.floor(limit) then
                            return H.error_resp(resp, 400, "max_sessions must be a positive safe integer for SSH MCP")
                        end
                        s.max_sessions = limit
                    end
                    if transport == "root" then
                        local token_id = tonumber(s.token_id)
                        if not token_id or token_id < 1 or token_id ~= math.floor(token_id) then
                            return H.error_resp(resp, 400, "token_id is required for root MCP server: " .. s.name)
                        end
                        local token_row = ctxpool:safe(function(ctx)
                            return ctx.api_token("one", "where user_id=? and id=?", user.id, token_id)
                        end)
                        if not token_row then
                            return H.error_resp(resp, 400, "root MCP token not found: " .. s.name)
                        end
                        local ok_token, token_permissions = pcall(json.decode, token_row.permissions or "")
                        if not ok_token or type(token_permissions) ~= "table" or token_permissions.api ~= true then
                            return H.error_resp(resp, 400, "root MCP token must allow the Management API: " .. s.name)
                        end
                    elseif transport == "chrome-devtools" and s.default_endpoint ~= nil and s.default_endpoint ~= "" then
                        if type(s.default_endpoint) ~= "string" or not s.default_endpoint:match("^https?://") then
                            return H.error_resp(resp, 400,
                                "default_endpoint must start with http:// or https:// for mcp server: " .. s.name)
                        end
                    end
                    -- Builtin transports use the same explicit per-slug ACL as other MCP servers.
                else
                    if not s.command or s.command == "" then
                        return H.error_resp(resp, 400, "command is required for mcp server: " .. s.name)
                    end
                end
            end
        end
        current.mcp_servers = data.mcp_servers
        config_utils.migrate_legacy_mcp_endpoints(current)
    end

    if not write_config(current) then
        return H.error_resp(resp, 500, "cannot write config")
    end
    if commit_copilot then commit_copilot() end
    pcall(function() require("global_http_proxy").set(current.global_http_proxy, current.global_http_proxy_enabled) end)

    if data.mcp_servers ~= nil and agent_tools.reconcile_mcp_clients then
        agent_tools.reconcile_mcp_clients(current.mcp_servers)
    end

    local svc = H.get_site_routes_service()
    if svc and svc.reload_config then
        svc.reload_config()
    end

    -- Global providers change: only push to root's own SSE (avoid cross-user
    -- broadcast storm). Other users pick up new global providers on next
    -- natural chat SSE reconnect.
    if data.ai_providers ~= nil then
        local ok_ps, ps = pcall(require, "providers_snapshot")
        if ok_ps and type(ps.broadcast) == "function" then
            pcall(ps.broadcast, user.id)
        end
    end

    H.json_resp(resp, config_response_status(current))
end

function M.test_global_http_proxy(req, resp)
    if not require_root(req, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    if type(data.global_http_proxy) ~= "string" or data.global_http_proxy == "" then
        return H.error_resp(resp, 400, "global_http_proxy is required")
    end
    local proxy_mod = require("global_http_proxy")
    local normalized, proxy_err = proxy_mod.validate(data.global_http_proxy)
    if not normalized then
        return H.error_resp(resp, 400, proxy_err or "invalid global_http_proxy")
    end
    local result, _, status = require("global_http_proxy").test_http_proxy(normalized)
    if not result then
        return H.json_resp(resp, {ok = false, status = tonumber(status) or 0}, 200)
    end
    return H.json_resp(resp, result)
end

function M.get_ssl_ca(req, resp)
    if not require_root(req, resp) then return end
    local ssl_ca = require("ssl_ca")
    return H.json_resp(resp, ssl_ca.get_status(true))
end

function M.put_ssl_ca(req, resp)
    local cur = Auth.get_current_user(req, resp)
    if cur and cur._api_token then
        return H.error_resp(resp, 403, "SSL CA settings require a browser login")
    end
    local user = require_root(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local ssl_ca = require("ssl_ca")
    local status, err = ssl_ca.save(data.mode, data.pem)
    if not status then
        return H.error_resp(resp, 400, err or "invalid SSL CA configuration")
    end
    return H.json_resp(resp, status)
end

function M.delete_ssl_ca(req, resp)
    local cur = Auth.get_current_user(req, resp)
    if cur and cur._api_token then
        return H.error_resp(resp, 403, "SSL CA settings require a browser login")
    end
    local user = require_root(req, resp)
    if not user then return end
    local ssl_ca = require("ssl_ca")
    local status, err = ssl_ca.clear()
    if not status then
        return H.error_resp(resp, 500, err or "failed to reset SSL CA configuration")
    end
    return H.json_resp(resp, status)
end

function M.run_benchmark(req, resp)
    if not require_root(req, resp) then return end
    local utils = require "fan.utils"
    local duration = 0.1
    local count = 0
    local start = utils.gettime()
    local target = start + duration
    local function count_hook()
        count = count + 1
    end
    debug.sethook(count_hook, "", 100000)
    while utils.gettime() < target do
        local x = 0
        for i = 1, 1000 do x = x + i end
    end
    debug.sethook()
    local elapsed = utils.gettime() - start
    local instructions_per_sec = math.floor((count * 100000) / elapsed)
    H.json_resp(resp, {instructions_per_sec = instructions_per_sec})
end

function M.get_token_usage(req, resp)
    if not require_root(req, resp) then return end
    local rows = ctxpool:safe(function(ctx)
        return ctx.token_usage("select", "order by user_id")
    end) or {}
    local users = ctxpool:safe(function(ctx)
        return ctx.user("select", "order by id")
    end) or {}
    local user_map = {}
    for _, u in ipairs(users) do
        user_map[u.id] = u.username
    end
    local token_usage_buf = M._get_token_usage_buf()
    local buffers = {token_usage_buf}
    if get_pending_token_usage then
        table.insert(buffers, get_pending_token_usage())
    end
    -- Buffer shape: [user_id][provider][model] = counters (nested, not "provider:model").
    local merged = {}
    local function add_counters(dst, src)
        dst.prompt_tokens = dst.prompt_tokens + (src.prompt_tokens or 0)
        dst.completion_tokens = dst.completion_tokens + (src.completion_tokens or 0)
        dst.cached_tokens = dst.cached_tokens + (src.cached_tokens or 0)
        dst.cache_creation_tokens = dst.cache_creation_tokens + (src.cache_creation_tokens or 0)
        dst.call_count = dst.call_count + (src.call_count or 0)
        dst.cost = dst.cost + (tonumber(src.cost) or 0)
    end
    local function empty_counters()
        return {
            prompt_tokens = 0, completion_tokens = 0,
            cached_tokens = 0, cache_creation_tokens = 0, call_count = 0, cost = 0,
        }
    end
    local function merge_buf(buf)
        if type(buf) ~= "table" then return end
        for uid, providers in pairs(buf) do
            if type(providers) == "table" then
                if not merged[uid] then merged[uid] = {} end
                for provider, models in pairs(providers) do
                    if type(models) == "table" then
                        if not merged[uid][provider] then merged[uid][provider] = {} end
                        for model, b in pairs(models) do
                            if type(b) == "table" then
                                if not merged[uid][provider][model] then
                                    merged[uid][provider][model] = empty_counters()
                                end
                                add_counters(merged[uid][provider][model], b)
                            end
                        end
                    end
                end
            end
        end
    end
    for _, buf in ipairs(buffers) do
        merge_buf(buf)
    end
    local result = json.array()
    local seen = {}
    for _, row in ipairs(rows) do
        local key = tostring(row.user_id) .. ":" .. row.provider .. ":" .. row.model
        seen[key] = true
        local entry = {
            user_id = row.user_id,
            username = user_map[row.user_id] or "unknown",
            provider = row.provider,
            model = row.model,
            prompt_tokens = row.prompt_tokens or 0,
            completion_tokens = row.completion_tokens or 0,
            cached_tokens = row.cached_tokens or 0,
            cache_creation_tokens = row.cache_creation_tokens or 0,
            call_count = tonumber(row.call_count) or 0,
            cost = tonumber(row.cost) or 0,
        }
        local m = merged[row.user_id]
            and merged[row.user_id][row.provider]
            and merged[row.user_id][row.provider][row.model]
        if m then
            add_counters(entry, m)
        end
        table.insert(result, entry)
    end
    for uid, providers in pairs(merged) do
        for provider, models in pairs(providers) do
            for model, b in pairs(models) do
                local key = tostring(uid) .. ":" .. provider .. ":" .. model
                if not seen[key] then
                    table.insert(result, {
                        user_id = uid,
                        username = user_map[uid] or "unknown",
                        provider = provider or "",
                        model = model or "",
                        prompt_tokens = b.prompt_tokens,
                        completion_tokens = b.completion_tokens,
                        cached_tokens = b.cached_tokens,
                        cache_creation_tokens = b.cache_creation_tokens,
                        call_count = b.call_count or 0,
                        cost = tonumber(b.cost) or 0,
                    })
                end
            end
        end
    end
    for _, entry in ipairs(result) do add_estimated_cost(entry) end
    H.json_resp(resp, result)
end

function M.get_my_token_usage(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id
    local rows = ctxpool:safe(function(ctx)
        return ctx.token_usage("select", "where user_id=? order by provider, model", user_id)
    end) or {}
    local token_usage_buf = M._get_token_usage_buf()
    -- Nested: [provider][model] = counters
    local buf = token_usage_buf[user_id] or {}
    local result = json.array()
    local seen = {}
    for _, row in ipairs(rows) do
        local key = row.provider .. ":" .. row.model
        seen[key] = true
        local entry = {
            provider = row.provider,
            model = row.model,
            prompt_tokens = row.prompt_tokens or 0,
            completion_tokens = row.completion_tokens or 0,
            cached_tokens = row.cached_tokens or 0,
            cache_creation_tokens = row.cache_creation_tokens or 0,
            call_count = tonumber(row.call_count) or 0,
            cost = tonumber(row.cost) or 0,
        }
        local m = buf[row.provider] and buf[row.provider][row.model]
        if m then
            entry.prompt_tokens = entry.prompt_tokens + (m.prompt_tokens or 0)
            entry.completion_tokens = entry.completion_tokens + (m.completion_tokens or 0)
            entry.cached_tokens = entry.cached_tokens + (m.cached_tokens or 0)
            entry.cache_creation_tokens = entry.cache_creation_tokens + (m.cache_creation_tokens or 0)
            entry.call_count = entry.call_count + (m.call_count or 0)
            entry.cost = entry.cost + (tonumber(m.cost) or 0)
        end
        table.insert(result, entry)
    end
    for provider, models in pairs(buf) do
        if type(models) == "table" then
            for model, b in pairs(models) do
                if type(b) == "table" then
                    local key = provider .. ":" .. model
                    if not seen[key] then
                        table.insert(result, {
                            provider = provider or "",
                            model = model or "",
                            prompt_tokens = b.prompt_tokens or 0,
                            completion_tokens = b.completion_tokens or 0,
                            cached_tokens = b.cached_tokens or 0,
                            cache_creation_tokens = b.cache_creation_tokens or 0,
                            call_count = b.call_count or 0,
                            cost = tonumber(b.cost) or 0,
                        })
                    end
                end
            end
        end
    end
    for _, entry in ipairs(result) do add_estimated_cost(entry) end
    H.json_resp(resp, result)
end

function M.delete_my_token_usage(req, resp)
    local body = req.body
    local provider, model
    local user
    if body and body ~= "" then
        local ok, data = pcall(json.decode, body)
        if not ok or not H.is_json_object(data)
            or type(data.provider) ~= "string" or data.provider == ""
            or type(data.model) ~= "string" or data.model == "" then
            return H.error_resp(resp, 400, "provider and model required")
        end
        user = require_root(req, resp)
        if not user then return end
        provider, model = data.provider, data.model
    else
        user = require_login(req, resp)
        if not user then return end
    end

    if provider then
        ctxpool:safe(function(ctx)
            ctx.token_usage("delete", "where user_id=? and provider=? and model=?", user.id, provider, model)
        end)
        local token_usage_buf = M._get_token_usage_buf()
        local user_buf = token_usage_buf[user.id]
        if user_buf and user_buf[provider] then
            user_buf[provider][model] = nil
            if next(user_buf[provider]) == nil then user_buf[provider] = nil end
            if next(user_buf) == nil then token_usage_buf[user.id] = nil end
        end
    else
        ctxpool:safe(function(ctx)
            ctx.token_usage("delete", "where user_id=?", user.id)
        end)
        local token_usage_buf = M._get_token_usage_buf()
        token_usage_buf[user.id] = nil
    end
    H.json_resp(resp, {ok = true})
end

function M.delete_all_token_usage(req, resp)
    if not require_root(req, resp) then return end
    ctxpool:safe(function(ctx)
        ctx.token_usage("delete", "where 1=1")
    end)
    M._set_token_usage_buf({})
    H.json_resp(resp, {ok = true})
end

function M.get_slug_usage(req, resp, target_user_id)
    if not require_root(req, resp) then return end
    local uid = tonumber(target_user_id)
    if not uid then return H.error_resp(resp, 400, "invalid user_id") end
    local rows = ctxpool:safe(function(ctx)
        return ctx.slug_instruction_usage("select", "where user_id=? order by instruction_count desc", uid)
    end)
    if type(rows) ~= "table" or next(rows) == nil then
        rows = json.array()
    end
    H.json_resp(resp, rows)
end

function M.clear_instruction_usage(req, resp)
    if not require_root(req, resp) then return end
    ctxpool:safe(function(ctx)
        ctx:update("UPDATE user SET instruction_count = 0 WHERE instruction_count > 0")
        ctx:delete("DELETE FROM slug_instruction_usage WHERE 1=1")
    end)
    H.json_resp(resp, {ok = true})
end

function M.get_func_tracker(req, resp)
    if not require_root(req, resp) then return end
    local svc = H.get_site_routes_service()
    if not svc or not svc.get_loaded_func_stats then
        return H.json_resp(resp, {entries = json.array(), total_alive = 0, total_tracked = 0})
    end
    local stats = svc.get_loaded_func_stats()
    local users = ctxpool:safe(function(ctx) return ctx.user("select", "order by id") end) or {}
    local user_map = {}
    for _, u in ipairs(users) do user_map[tostring(u.id)] = u.username end
    local entries = json.array()
    for _, key in ipairs(stats.entries) do
        local user_id, slug, path, hash = key:match("^([^/]+)/([^/]+)/(.+)/([^/]+)$")
        table.insert(entries, {user_id = tonumber(user_id), username = user_map[user_id or ""] or "?", slug = slug, path = path, hash = hash})
    end
    H.json_resp(resp, {entries = entries, total_alive = stats.total_alive, total_tracked = stats.total_tracked})
end

function M.func_tracker_gc(req, resp)
    if not require_root(req, resp) then return end
    collectgarbage("collect")
    collectgarbage("collect")
    return M.get_func_tracker(req, resp)
end

function M.get_lua_memory(req, resp)
    if not require_root(req, resp) then return end

    -- Memory before GC
    local before_kb = collectgarbage("count")

    -- Count loaded modules by type
    local mod_tables, mod_functions, mod_others = 0, 0, 0
    local modules = json.array()
    for name, mod in pairs(package.loaded) do
        if type(name) == "string" then
            local kind = type(mod)
            if kind == "table" then mod_tables = mod_tables + 1
            elseif kind == "function" then mod_functions = mod_functions + 1
            else mod_others = mod_others + 1 end
            table.insert(modules, name)
        end
    end
    table.sort(modules)

    -- Count registry entries
    local reg = debug.getregistry()
    local reg_count = 0
    for _ in pairs(reg) do reg_count = reg_count + 1 end

    -- Count global table entries
    local g_count = 0
    for _ in pairs(_G) do g_count = g_count + 1 end

    -- Two full GC cycles for stable measurement
    collectgarbage("collect")
    collectgarbage("collect")
    local after_kb = collectgarbage("count")

    -- Flatten actual in-memory cache stats (webfile has sub-caches).
    local cache_stats = json.object()
    local wf = webfile.stats()
    for cache_name, cache_stat in pairs(wf) do
        cache_stats["webfile." .. cache_name] = cache_stat
    end

    H.json_resp(resp, {
        total_memory_kb = math.floor(before_kb),
        after_gc_kb = math.floor(after_kb),
        gc_reclaimable_kb = math.floor(before_kb - after_kb),
        loaded_module_count = #modules,
        loaded_module_types = {table = mod_tables, ["function"] = mod_functions, other = mod_others},
        loaded_modules = modules,
        registry_entries = reg_count,
        global_entries = g_count,
        cache_stats = cache_stats,
    })
end

function M.get_user_prefs(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user.id)
    end)
    local config_str = (db_user and db_user.config) or "{}"
    local ok, config = pcall(json.decode, config_str)
    if not ok or type(config) ~= "table" then config = json.object() end
    local slug = req.params and req.params.slug
    if slug ~= nil then
        if type(slug) ~= "string" or not H.valid_slug(slug) then
            return H.error_resp(resp, 400, "invalid slug")
        end
        local site = ctxpool:safe(function(ctx)
            return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
        end)
        if not site then return H.error_resp(resp, 404, "site not found") end
    end
    -- Backfill provider IDs lazily; persist if anything was added.
    if config.ai_providers and providers_helper.ensure_ids(config.ai_providers) then
        ctxpool:safe(function(ctx)
            local u = ctx.user("one", "where id=?", user.id)
            if u then u.config = json.encode(config); u:update() end
        end)
    end
    config.max_ephemeral_forks = tonumber(config.max_ephemeral_forks) or 3
    local selected = config.auto_hook_by_slug
    if slug ~= nil then
        local scoped = json.object()
        if type(selected) == "table" and type(selected[slug]) == "table" then
            scoped[slug] = selected[slug]
        end
        config.auto_hook_by_slug = scoped
    else
        config.auto_hook_by_slug = nil
    end
    H.json_resp(resp, config)
end

function M.put_user_prefs(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user.id)
    end)
    local config_str = (db_user and db_user.config) or "{}"
    local cok, current = pcall(json.decode, config_str)
    if not cok or type(current) ~= "table" then current = json.object() end

    local slug = req.params and req.params.slug
    if data.auto_hook_by_slug ~= nil then
        if type(slug) ~= "string" or not H.valid_slug(slug) then
            return H.error_resp(resp, 400, "slug is required for auto_hook_by_slug")
        end
        local site = ctxpool:safe(function(ctx)
            return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
        end)
        if not site then return H.error_resp(resp, 404, "site not found") end
        if type(data.auto_hook_by_slug) ~= "table"
            or type(data.auto_hook_by_slug[slug]) ~= "table" then
            return H.error_resp(resp, 400, "auto_hook_by_slug must contain the current slug")
        end
        local by_slug = type(current.auto_hook_by_slug) == "table"
            and current.auto_hook_by_slug or json.object()
        by_slug[slug] = data.auto_hook_by_slug[slug]
        current.auto_hook_by_slug = by_slug
        data.auto_hook_by_slug = nil
    end

    local commit_copilot
    if data.ai_providers ~= nil and type(data.ai_providers) == "table" then
        local seen_names = {}
        for _, p in ipairs(data.ai_providers) do
            if not p.name or p.name == "" then
                return H.error_resp(resp, 400, "provider name is required")
            end
            if seen_names[p.name] then
                return H.error_resp(resp, 400, "duplicate provider name: " .. p.name)
            end
            seen_names[p.name] = true
            if p.type ~= "provider_group" then
                if p.type ~= "github-copilot" and (not p.base_url or p.base_url == "") then
                    return H.error_resp(resp, 400, "base_url is required for provider: " .. p.name)
                end
                if not p.max_tokens or tonumber(p.max_tokens) == nil then
                    return H.error_resp(resp, 400, "max_tokens is required for provider: " .. p.name)
                end
                if p.type == "sap_ai_core" and (not p.client_id or p.client_id == "") then
                    return H.error_resp(resp, 400, "client_id is required for SAP AI Core provider: " .. p.name)
                end
            else
                if not p.providers or type(p.providers) ~= "table" or #p.providers == 0 then
                    return H.error_resp(resp, 400, "provider_group requires at least one member: " .. p.name)
                end
            end
        end
        -- Preserve runtime fail_count across config saves (UI doesn't manage it)
        preserve_fail_count(current.ai_providers or {}, data.ai_providers)
        -- Backfill IDs for newly-added providers
        providers_helper.ensure_ids(data.ai_providers)
        for _, p in ipairs(data.ai_providers or {}) do
            providers_helper.normalize_modality_fields(p)
        end
        -- Attach freshly-authorized github-copilot tokens / back-fill existing tokens
        commit_copilot = merge_copilot_tokens("user", current.ai_providers, data.ai_providers, user.id)
    end

    if data.ai_retry_delay_ms ~= nil then
        local delay_ms = tonumber(data.ai_retry_delay_ms)
        if not delay_ms or delay_ms < 0 or delay_ms ~= math.floor(delay_ms) then
            return H.error_resp(resp, 400, "ai_retry_delay_ms must be a non-negative integer")
        end
        current.ai_retry_delay_ms = delay_ms
    end

    if data.tool_timeout ~= nil then
        local timeout = data.tool_timeout
        if type(timeout) ~= "number" or timeout ~= timeout or timeout < 1
            or timeout > 9007199254740 or timeout % 1 ~= 0 then
            return H.error_resp(resp, 400, "tool_timeout must be a finite positive integer in seconds")
        end
        current.tool_timeout = timeout
    end

    if data.max_ephemeral_forks ~= nil then
        local max_forks = tonumber(data.max_ephemeral_forks)
        if not max_forks or max_forks < 0 or max_forks > 100 or max_forks ~= math.floor(max_forks) then
            return H.error_resp(resp, 400, "max_ephemeral_forks must be an integer from 0 to 100")
        end
        current.max_ephemeral_forks = max_forks
    end

    for k, v in pairs(data) do
        if k ~= "ai_retry_delay_ms" and k ~= "max_ephemeral_forks" and k ~= "tool_timeout" then current[k] = v end
    end

    local new_config = json.encode(current)
    local saved = ctxpool:safe(function(ctx)
        local u = ctx.user("one", "where id=?", user.id)
        if not u then return false end
        u.config = new_config
        local updated = u:update()
        if updated == nil or updated == false then return false end
        return true
    end)
    if not saved then return H.error_resp(resp, 500, "cannot save user preferences") end
    if commit_copilot then commit_copilot() end

    -- Push providers_snapshot to this user's open chat SSE when relevant
    -- fields change (per-user, no cross-user broadcast).
    if data.ai_providers ~= nil
        or data.chat_provider_per_slug ~= nil
        or data.allow_custom_model ~= nil
        or data.default_provider_ws_agent ~= nil
        or data.default_provider_slug_agent ~= nil
        or data.default_provider_fork ~= nil
        or data.default_model_ws_agent ~= nil
        or data.default_model_slug_agent ~= nil then
        local ok_ps, ps = pcall(require, "providers_snapshot")
        if ok_ps and type(ps.broadcast) == "function" then
            pcall(ps.broadcast, user.id)
        end
    end

    H.json_resp(resp, json.object({
        ok = true,
        ai_provider_count = type(current.ai_providers) == "table" and #current.ai_providers or 0,
        timezone = current.timezone or "",
        ai_retry_delay_ms = tonumber(current.ai_retry_delay_ms) or 0,
    }))
end

-- PUT /_api/user/chat-provider  body: {slug, provider, model?}
-- Per-chat provider/model memory, keyed by scope then thread:
--   user.config.chat_provider_by_slug[scope][thread_id] = { provider, model }
-- scope = slug when chat_provider_per_slug is on, else the shared "*" slot.
-- Each thread (main + every fork) remembers its own choice; a thread with no
-- entry falls back to the profile default on the client.

-- Internal: read-modify-write one thread's choice. Returns nothing.
-- Scope key is derived from the user's own chat_provider_per_slug flag
-- (slug when on, shared "*" when off). thread_id must be a non-empty string.
function M.set_thread_provider(user_id, slug, thread_id, provider, model)
    if type(thread_id) ~= "string" or thread_id == "" then return end
    ctxpool:safe(function(ctx)
        local u = ctx.user("one", "where id=?", user_id)
        if not u then return end
        local cok, cfg = pcall(json.decode, u.config or "{}")
        if not cok or type(cfg) ~= "table" then cfg = json.object() end
        local scope = (cfg.chat_provider_per_slug == true) and slug or "*"
        local by = type(cfg.chat_provider_by_slug) == "table" and cfg.chat_provider_by_slug or json.object()
        local bucket = type(by[scope]) == "table" and by[scope] or json.object()
        bucket[thread_id] = { provider = provider or "", model = model or "" }
        by[scope] = bucket
        cfg.chat_provider_by_slug = by
        u.config = json.encode(cfg)
        u:update()
    end)
end

-- Internal: drop a thread's choice from both scopes (used on thread delete).
function M.clear_thread_provider(user_id, slug, thread_id)
    if type(thread_id) ~= "string" or thread_id == "" then return end
    ctxpool:safe(function(ctx)
        local u = ctx.user("one", "where id=?", user_id)
        if not u then return end
        local cok, cfg = pcall(json.decode, u.config or "{}")
        if not cok or type(cfg) ~= "table" then return end
        local by = cfg.chat_provider_by_slug
        if type(by) ~= "table" then return end
        local changed = false
        for _, scope in ipairs({ slug, "*" }) do
            local bucket = by[scope]
            if type(bucket) == "table" and bucket[thread_id] ~= nil then
                bucket[thread_id] = nil
                changed = true
            end
        end
        if changed then
            cfg.chat_provider_by_slug = by
            u.config = json.encode(cfg)
            u:update()
        end
    end)
end

function M.put_chat_provider(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local slug = data.slug
    if type(slug) ~= "string" or slug == "" then
        return H.error_resp(resp, 400, "slug is required")
    end
    local thread_id = data.thread_id
    if type(thread_id) ~= "string" or thread_id == "" then
        return H.error_resp(resp, 400, "thread_id is required")
    end
    local provider = type(data.provider) == "string" and data.provider or ""
    local model = type(data.model) == "string" and data.model or ""

    M.set_thread_provider(user.id, slug, thread_id, provider, model)

    -- Refresh this user's open chat SSE so other tabs converge.
    local ok_ps, ps = pcall(require, "providers_snapshot")
    if ok_ps and type(ps.broadcast) == "function" then
        pcall(ps.broadcast, user.id)
    end

    H.json_resp(resp, { ok = true })
end

---------------------------------------------------------------------------
-- Quick replies (dedicated endpoint; stored in user.config.quick_replies)
---------------------------------------------------------------------------

local QUICK_REPLIES_MAX = 50
local QUICK_REPLY_MAX_LEN = 500

local function normalize_quick_replies(list)
    local out = json.array()
    if type(list) ~= "table" then return out end
    local seen = {}
    for _, item in ipairs(list) do
        local text
        local provider = ""
        local model = ""
        local compact = false
        local is_object = type(item) == "table"
        if type(item) == "string" then
            text = item
        elseif is_object and type(item.text) == "string" then
            text = item.text
            if type(item.provider) == "string" then provider = item.provider end
            if type(item.model) == "string" then model = item.model end
            compact = item.compact == true
        end
        if type(text) == "string" then
            text = text:match("^%s*(.-)%s*$") or ""
            provider = provider:match("^%s*(.-)%s*$") or ""
            model = model:match("^%s*(.-)%s*$") or ""
            if #provider > 200 then provider = "" end
            if #model > 200 then model = "" end
            if text ~= "" and #text <= QUICK_REPLY_MAX_LEN and not seen[text] then
                seen[text] = true
                if is_object and (provider ~= "" or model ~= "" or compact) then
                    table.insert(out, {text = text, provider = provider, model = model, compact = compact})
                else
                    table.insert(out, text)
                end
                if #out >= QUICK_REPLIES_MAX then break end
            end
        end
    end
    return out
end

function M.get_quick_replies(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local uc = get_user_config(user)
    H.json_resp(resp, { quick_replies = normalize_quick_replies(uc.quick_replies) })
end

function M.put_quick_replies(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local list = data.quick_replies
    if list == nil then list = data end
    if type(list) ~= "table" then
        return H.error_resp(resp, 400, "quick_replies must be an array")
    end
    local clean = normalize_quick_replies(list)

    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user.id)
    end)
    local config_str = (db_user and db_user.config) or "{}"
    local cok, current = pcall(json.decode, config_str)
    if not cok or type(current) ~= "table" then current = json.object() end
    current.quick_replies = clean
    local new_config = json.encode(current)
    ctxpool:safe(function(ctx)
        local u = ctx.user("one", "where id=?", user.id)
        if u then
            u.config = new_config
            u:update()
        end
    end)
    H.json_resp(resp, { ok = true, quick_replies = clean })
end

function M.get_api_tokens(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local tokens = ctxpool:safe(function(ctx)
        return ctx.api_token("list", "where user_id=? order by created_at desc", user.id)
    end) or {}
    local result = json.array()
    for _, t in ipairs(tokens) do
        local perms = nil
        if t.permissions and t.permissions ~= "" then
            local ok, p = pcall(json.decode, t.permissions)
            if ok and type(p) == "table" then perms = p end
        end
        table.insert(result, {
            id = t.id,
            name = t.name,
            prefix = t.token:sub(1, 8),
            token = t.token,
            permissions = perms,
            legacy_full_api = perms == nil or perms.scopes == nil,
            created_at = t.created_at,
        })
    end
    H.json_resp(resp, result)
end

function M.create_api_token(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    local name = ""
    local permissions_str = ""
    local custom_token = nil
    if body and #body > 0 then
        local ok, data = pcall(json.decode, body)
        if ok and type(data) == "table" then
            name = tostring(data.name or ""):sub(1, 128)
            if data.permissions ~= nil then
                local permissions, perr = Auth.validate_api_permissions(user, data.permissions)
                if not permissions then return H.error_resp(resp, 400, perr) end
                permissions_str = json.encode(permissions)
            end
            if type(data.token) == "string" then
                local v = data.token:gsub("^%s+", ""):gsub("%s+$", "")
                if v ~= "" then custom_token = v end
            end
        end
    end
    local token = custom_token
    if token then
        if #token < 8 or #token > 64 then
            return H.error_resp(resp, 400, "token must be 8-64 characters")
        end
        if token:find("[%s%c]") then
            return H.error_resp(resp, 400, "token must not contain whitespace or control characters")
        end
        local exists = ctxpool:safe(function(ctx)
            return ctx.api_token("one", "where token=?", token)
        end)
        if exists then
            return H.error_resp(resp, 409, "token already exists")
        end
    else
        token = openssl.hex(openssl.random(32))
    end
    local created = ctxpool:safe(function(ctx)
        ctx.api_token("insert", {
            user_id = user.id,
            token = token,
            name = name,
            permissions = permissions_str,
            created_at = os.time(),
        })
        return ctx.api_token("one", "where user_id=? and token=?", user.id, token)
    end)
    H.json_resp(resp, {id = created and created.id, token = token, name = name, prefix = token:sub(1, 8)})
end

function M.delete_api_token(req, resp, token_id)
    local user = require_login(req, resp)
    if not user then return end
    local id = tonumber(token_id)
    if not id or id < 1 or id % 1 ~= 0 then
        return H.error_resp(resp, 400, "invalid token id")
    end
    local deleted = ctxpool:safe(function(ctx)
        local t = ctx.api_token("one", "where user_id=? and id=?", user.id, id)
        if t then
            auth_cache.del("api_token:" .. t.token)
            ctx.api_token("delete", "where id=?", t.id)
            return true
        end
        return false
    end)
    if not deleted then return H.error_resp(resp, 404, "token not found") end
    H.json_resp(resp, {ok = true})
end

function M.update_api_token(req, resp, token_id)
    local user = require_login(req, resp)
    if not user then return end
    local id = tonumber(token_id)
    if not id or id < 1 or id % 1 ~= 0 then
        return H.error_resp(resp, 400, "invalid token id")
    end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local permissions_str = nil
    if data.permissions ~= nil then
        local permissions, perr = Auth.validate_api_permissions(user, data.permissions)
        if not permissions then return H.error_resp(resp, 400, perr) end
        permissions_str = json.encode(permissions)
    end
    local updated = ctxpool:safe(function(ctx)
        local t = ctx.api_token("one", "where user_id=? and id=?", user.id, id)
        if not t then return false end
        if permissions_str then t.permissions = permissions_str end
        t:update()
        return true
    end)
    if not updated then return H.error_resp(resp, 404, "token not found") end
    H.json_resp(resp, {ok = true})
end

function M.get_model_prices(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    H.json_resp(resp, model_pricing.list())
end

function M.export_model_prices(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:addheader("Content-Disposition", "attachment; filename=luan-model-prices.json")
    resp:reply(200, "OK", json.encode(model_pricing.export_data()))
end

function M.import_model_prices(req, resp)
    if not require_root(req, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local result, err = model_pricing.import_data(data)
    if not result then return H.error_resp(resp, 400, err or "invalid model pricing export") end
    H.json_resp(resp, result)
end

function M.create_model_price(req, resp)
    if not require_root(req, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    if type(data.model) ~= "string" or data.model == "" then
        return H.error_resp(resp, 400, "model required")
    end
    data.provider = ""
    local row = model_pricing.upsert(data)
    if not row then return H.error_resp(resp, 500, "failed to save model price") end
    H.json_resp(resp, row, 201)
end

function M.update_model_price(req, resp, id)
    if not require_root(req, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local existing = ctxpool:safe(function(ctx) return ctx.model_price("one", "where id=?", tonumber(id)) end)
    if not existing then return H.error_resp(resp, 404, "model price not found") end
    data.provider = ""
    data.model = data.model or existing.model
    local row = model_pricing.upsert(data)
    if not row then return H.error_resp(resp, 500, "failed to update model price") end
    H.json_resp(resp, row)
end

function M.delete_model_price(req, resp, id)
    if not require_root(req, resp) then return end
    local deleted = model_pricing.delete(id)
    if not deleted then return H.error_resp(resp, 404, "model price not found") end
    H.json_resp(resp, {ok = true})
end

function M.reset_model_prices(req, resp)
    if not require_root(req, resp) then return end
    H.json_resp(resp, model_pricing.reset())
end

-- Restore the persisted process-wide proxy before request handlers begin.
pcall(read_config)

return M
