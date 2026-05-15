-- agent_tools.lua: facade — helpers, TOOL_HANDLERS dispatch, re-exports.
-- Schemas: agent_tool_schemas.lua; batch: agent_tools_batch.lua; domains: agent_tools_*.

local json = require "fan.json"
local json_err = require "json_err_util"
local ctxpool = require "ctxpool"
local slug_access = require "slug_access"
local agent_memory = require "agent_memory"
local agent_todo = require "agent_todo"
local edit_file_plan = require "edit_file_plan"

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"

local utf8u = require "utf8_util"
local sanitize_utf8 = utf8u.sanitize_utf8
local sanitize_binary_field = utf8u.sanitize_binary_field

local fs = require "fs_utils"
local ensure_dir = fs.ensure_dir
local manifest = require "manifest"
local ai_skills = require "ai_skills"

local svc_utils = require "service_utils"
local get_site_routes_service = svc_utils.get_site_routes_service
local get_cron_service = svc_utils.get_cron_service

local short_err = json_err.short_err

local json_object_mt = getmetatable(json.object())
local json_array_mt = getmetatable(json.array())
local function reject_bare_empty(value, seen)
    -- JSON null is a valid scalar sentinel, even when represented by a table.
    if value == json.null then return end
    if type(value) ~= "table" then return end
    if seen[value] then return end
    seen[value] = true
    local mt = getmetatable(value)
    if next(value) == nil and mt ~= json_object_mt and mt ~= json_array_mt then
        error("ambiguous empty table", 0)
    end
    for _, child in pairs(value) do reject_bare_empty(child, seen) end
end

local function escape_json_str(s)
    return tostring(s):gsub('[\\"]', {['\\'] = '\\\\', ['"'] = '\\"'}):gsub("\n", " "):gsub("\t", " "):gsub("[\0-\31]", "")
end

local function err(msg) return json.encode({error = short_err(msg)}) end

local function ok(extra, ctx)
    if not extra then return '{"ok":true}' end
    extra.ok = true
    local ok2, r = pcall(function()
        reject_bare_empty(extra, {})
        return json.encode(extra)
    end)
    if ok2 then return r end
    -- Host-side encode of tool results; attach exec unit via shared formatter.
    return '{"ok":false,"error":"json.encode failed: '
        .. escape_json_str(json_err.format_encode_failure(r, ctx)) .. '"}'
end

-- Inline budget for tool JSON returned into the AI context. Larger payloads are
-- written under workspace tmp/; the model only sees {type:"path", path, size}
-- and can read_file the path if needed. Same budget for list_files/exec_*/bash/
-- mcp/http_request/etc. Prefer provider context_length/3; fall back to 4KB.
local DEFAULT_TOOL_RESULT_INLINE = 4096
local MAX_LOG_MESSAGE_CHARS = 2000

local function tool_result_inline_limit(opts)
    local ctx = opts and (opts.context_length or opts.ai_context_length)
    ctx = tonumber(ctx)
    if ctx and ctx > 0 then
        local limit = math.floor(ctx / 3)
        if limit < 1 then limit = 1 end
        return limit
    end
    return DEFAULT_TOOL_RESULT_INLINE
end

-- Write large encoded tool output to tmp/<prefix>_.... Returns path pointer JSON
-- or the original encoded string when small / spill fails.
-- spill_extra: optional fields merged into the path pointer (e.g. http status) so the
-- model sees them without opening tmp/. Does not override type/path/size.
local function safe_spill_prefix(prefix)
    local value = tostring(prefix or "tool")
    return value:gsub("[^A-Za-z0-9_.%-]", "_")
end

local function spill_or_return_encoded(encoded, base, prefix, ctx, inline_limit, spill_extra)
    if type(encoded) ~= "string" then return encoded end
    local limit = tonumber(inline_limit) or DEFAULT_TOOL_RESULT_INLINE
    if limit < 1 then limit = DEFAULT_TOOL_RESULT_INLINE end
    if #encoded <= limit then return encoded end
    if type(base) == "string" and base ~= "" then
        local tmp_dir = fs.ensure_tmp_dir(base) or (base .. "/tmp")
        local safe_prefix = safe_spill_prefix(prefix)
        local filename = safe_prefix .. "_" .. tostring(os.time()) .. "_"
            .. tostring(math.random(99999)) .. ".json"
        local tmp_path = tmp_dir .. "/" .. filename
        local f = io.open(tmp_path, "wb")
        if f then
            f:write(encoded)
            f:close()
            local pointer = {
                type = "path",
                path = "tmp/" .. filename,
                size = #encoded,
            }
            if type(spill_extra) == "table" then
                for k, v in pairs(spill_extra) do
                    if pointer[k] == nil and v ~= nil then
                        pointer[k] = v
                    end
                end
            end
            return ok(pointer, ctx)
        end
    end
    return encoded
end

-- Spill large plain-text output without JSON quoting so read_file returns it verbatim.
local function spill_text_or_return(text, base, prefix, ctx, inline_limit)
    if type(text) ~= "string" then return text end
    local limit = tonumber(inline_limit) or DEFAULT_TOOL_RESULT_INLINE
    if limit < 1 then limit = DEFAULT_TOOL_RESULT_INLINE end
    if #text <= limit or type(base) ~= "string" or base == "" then return text end
    local tmp_dir = fs.ensure_tmp_dir(base) or (base .. "/tmp")
    local safe_prefix = safe_spill_prefix(prefix)
    local filename = safe_prefix .. "_" .. tostring(os.time()) .. "_"
        .. tostring(math.random(99999)) .. ".txt"
    local f = io.open(tmp_dir .. "/" .. filename, "wb")
    if not f then return text end
    f:write(text)
    f:close()
    return ok({
        type = "path",
        path = "tmp/" .. filename,
        size = #text,
        hint = "Large text result saved to path. Use read_file to view content.",
    }, ctx)
end

local function encode_and_maybe_spill(payload, base, prefix, ctx, inline_limit, spill_extra)
    local ok_enc, encoded = pcall(function()
        reject_bare_empty(payload, {})
        return json.encode(payload)
    end)
    if not ok_enc then
        return '{"ok":false,"error":"json.encode failed: '
            .. escape_json_str(json_err.format_encode_failure(encoded, ctx)) .. '"}'
    end
    return spill_or_return_encoded(encoded, base, prefix, ctx, inline_limit, spill_extra)
end

-- Cap each log message for get_logs / reload_lua (in-place).
local function truncate_log_entries(logs)
    for _, entry in ipairs(logs) do
        local msg = sanitize_binary_field(entry.message, "log message")
        if type(msg) == "string" and #msg > MAX_LOG_MESSAGE_CHARS then
            entry.message = utf8u.truncate(msg, MAX_LOG_MESSAGE_CHARS)
                .. string.format("\n[!] log message truncated (%d chars total)", #msg)
        else
            entry.message = msg
        end
    end
    return logs
end

-- Format results from exec_lua / exec_module into a JSON response.
-- base: workspace root (for tmp/ spill). ctx: encode-failure attribution.
local function format_script_results(results, sanitize_fn, base, ctx, inline_limit)
    if #results == 0 then return '{"ok":true}' end
    for i, v in ipairs(results) do
        results[i] = sanitize_fn(v, "result")
    end
    local payload
    if #results == 1 then
        payload = { result = results[1] }
    else
        payload = { results = results }
    end
    payload.ok = true
    return encode_and_maybe_spill(payload, base, "exec", ctx, inline_limit)
end

local SANDBOX_UNRESTRICTED = os.getenv("SANDBOX_UNRESTRICTED") == "1"

-- root-role 用户 + SANDBOX_UNRESTRICTED=1 时, agent tool 的 read_file / list_files / edit_file /
-- write_file / delete_file / grep 等绕开 workspace 沙箱, 允许访问任意路径. 行为与
-- site_routes.lua 里 lua sandbox 的 user_is_root 一致, 维持开关语义统一.
local _root_cache = require("cache_manager").new("roles.tools", {
    label = "Tool role lookups", default = 256, ttl = 30,
    description = "Rebuilt from user records; roles and accounts are not changed.",
})
local function user_role_is_root(user_id)
    if not user_id or user_id == 0 then return false end
    local cached = _root_cache:get(user_id)
    if cached ~= nil then return cached end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    local is_root = db_user and db_user.role == "root" or false
    _root_cache:set(user_id, is_root, nil, 30)
    return is_root
end

local function user_is_root_unrestricted(user_id, slug, scope)
    if not user_role_is_root(user_id) then return false end
    if SANDBOX_UNRESTRICTED then return true end
    if type(slug) ~= "string" or slug == "" then return false end
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    return site and slug_access.unrestricted_scope_enabled(site, scope or "files") or false
end

-- Path / bash allowlist helpers (agent_tools_fs_util.lua).
local agent_tools_fs_util = require "agent_tools_fs_util"
local normalize_bash_command_allowlist = agent_tools_fs_util.normalize_bash_command_allowlist
local get_bash_command_allowlist = agent_tools_fs_util.get_bash_command_allowlist
local bash_command_allowed = agent_tools_fs_util.bash_command_allowed
local normalize_bash_path = agent_tools_fs_util.normalize_bash_path
local get_bash_path = agent_tools_fs_util.get_bash_path
local DEFAULT_BASH_PATH = agent_tools_fs_util.DEFAULT_BASH_PATH

-- MCP client pool (agent_tools_mcp.lua).
local agent_tools_mcp = require "agent_tools_mcp"
local mcp_servers_prompt_block = agent_tools_mcp.mcp_servers_prompt_block
local get_mcp_client = agent_tools_mcp.get_mcp_client
local get_existing_mcp_client = agent_tools_mcp.get_existing_mcp_client
local drop_mcp_client = agent_tools_mcp.drop_mcp_client
local register_mcp_client = agent_tools_mcp.register_mcp_client
local reconcile_mcp_clients = agent_tools_mcp.reconcile_mcp_clients
function mcp_reload()
    return agent_tools_mcp.mcp_reload()
end

-- Tool schemas + visibility filter (agent_tool_schemas.lua).
local agent_tool_schemas = require "agent_tool_schemas"
local TOOLS = agent_tool_schemas.TOOLS
local BACKGROUND_TOOLS = agent_tool_schemas.BACKGROUND_TOOLS
local MAIN_ONLY_TOOLS = agent_tool_schemas.MAIN_ONLY_TOOLS
local DEFAULT_THREAD_ID = agent_tool_schemas.DEFAULT_THREAD_ID
local MAX_EPHEMERAL_FORKS = agent_tool_schemas.MAX_EPHEMERAL_FORKS

local function tools_for(user_id, opts)
    opts = opts or {}
    opts.unrestricted_for = function(scope)
        return user_is_root_unrestricted(user_id, opts.slug, scope)
    end
    return agent_tool_schemas.tools_for(user_id, opts, user_role_is_root)
end

local function workspace_base(user_id, slug)
    return agent_tools_fs_util.workspace_base(WORKSPACES, user_id, slug)
end

local function build_mcp_namespace(user_id, slug)
    return agent_tools_mcp.build_mcp_namespace(
        user_id, slug, workspace_base, user_is_root_unrestricted)
end

-- Domain handlers (P2): table dispatch for all server tools.
local agent_tools_docs = require "agent_tools_docs"
local agent_tools_exec = require "agent_tools_exec"
local agent_tools_http = require "agent_tools_http"
local agent_tools_providers = require "agent_tools_providers"
local agent_tools_widgets = require "agent_tools_widgets"
local agent_tools_images = require "agent_tools_images"
local agent_tools_fork = require "agent_tools_fork"
local agent_tools_mcp_ops = require "agent_tools_mcp_ops"
local agent_tools_bash = require "agent_tools_bash"
local agent_tools_files = require "agent_tools_files"
local TOOL_HANDLERS = {
    list_files = agent_tools_files.list_files,
    find = agent_tools_files.find,
    read_file = agent_tools_files.read_file,
    edit_file = agent_tools_files.edit_file,
    create_file = agent_tools_files.create_file,
    create_dir = agent_tools_files.create_dir,
    delete_file = agent_tools_files.delete_file,
    file_history = function(ctx,args) return require("file_operation_history").tool(ctx,args) end,
    get_logs = agent_tools_files.get_logs,
    grep = agent_tools_files.grep,
    recognize_image = agent_tools_images.recognize_image,
    get_lua_api_docs = agent_tools_docs.get_lua_api_docs,
    manage_cron = agent_tools_exec.manage_cron,
    reload_lua = agent_tools_exec.reload_lua,
    exec_lua = agent_tools_exec.exec_lua,
    exec_module = agent_tools_exec.exec_module,
    http_request = agent_tools_http.http_request,
    provider = agent_tools_providers.provider,
    notify_workspace_agent = agent_tools_providers.notify_workspace_agent,
    memory = agent_tools_providers.memory,
    todo = agent_tools_providers.todo,
    luan_generate_image = agent_tools_providers.luan_generate_image,
    luan_generate_video = agent_tools_providers.luan_generate_video,
    widget = agent_tools_widgets.widget,
    fork = agent_tools_fork.fork,
    list_mcp_tools = agent_tools_mcp_ops.list_mcp_tools,
    call_mcp_tool = agent_tools_mcp_ops.call_mcp_tool,
    bash = agent_tools_bash.bash,
    process = agent_tools_bash.process,
    read_ai_skill = function(ctx, args)
        local name = args and args.name
        local path = args and args.path
        local user_id = ctx.opts and ctx.opts.user_id
        if not user_id or user_id == 0 then return err("user required") end
        if not ai_skills.valid_skill_path(name) then return err("invalid skill name") end
        local base = WORKSPACES .. "/" .. tostring(user_id)
        local slug = tostring(ctx.slug or "__workspace_agent__")
        local content, read_err = ai_skills.read(base, slug, name, path)
        if not content then return err(read_err) end
        return spill_text_or_return(content, base .. "/" .. tostring(ctx.slug or "__workspace_agent__"), "skill_" .. name, ctx, tool_result_inline_limit(ctx.opts))
    end,
}

-- Per-user tool call timeout (seconds). Lazy-require api_config to avoid
-- circular dependency (api_config loads agent_tools). Falls back to 290s
-- (default set in api_config.read_config_for_user) if the pref is unset.
local _api_config_mod = nil
local function get_user_tool_timeout(user_id)
    if not user_id then return 290 end
    if _api_config_mod == nil then
        local ok_mod, m = pcall(require, "api_config")
        _api_config_mod = (ok_mod and m) or false
    end
    if not _api_config_mod or not _api_config_mod.get_user_config then return 290 end
    local uc = _api_config_mod.get_user_config(user_id)
    return tonumber(uc and uc.tool_timeout) or 290
end

local function execute_tool(slug, name, args, opts)
    opts = opts or {}
    args = args or {}
    local base = workspace_base(opts.user_id, slug)
    local scope = (name == "bash" and "bash")
        or ((name == "list_mcp_tools" or name == "call_mcp_tool") and "mcp")
        or "files"
    local unrestricted = user_is_root_unrestricted(opts.user_id, slug, scope)
    local unrestricted_git = user_is_root_unrestricted(opts.user_id, slug, "git")
    local inline_limit = tool_result_inline_limit(opts)
    local tool_timeout = get_user_tool_timeout(opts.user_id)

    local registered = TOOL_HANDLERS[name]
    if registered then
        return registered({
            err = err,
            ok = ok,
            encode_and_maybe_spill = encode_and_maybe_spill,
            spill_text_or_return = spill_text_or_return,
            format_script_results = format_script_results,
            truncate_log_entries = truncate_log_entries,
            sanitize_binary_field = sanitize_binary_field,
            get_cron_service = get_cron_service,
            get_site_routes_service = get_site_routes_service,
            slug = slug,
            opts = opts,
            base = base,
            inline_limit = inline_limit,
            unrestricted = unrestricted,
            unrestricted_git = unrestricted_git,
            tool_timeout = tool_timeout,
            WORKSPACES = WORKSPACES,
            DEFAULT_THREAD_ID = DEFAULT_THREAD_ID,
            user_role_is_root = user_role_is_root,
            user_is_root_unrestricted = user_is_root_unrestricted,
            get_mcp_client = get_mcp_client,
            get_bash_command_allowlist = get_bash_command_allowlist,
            bash_command_allowed = bash_command_allowed,
            get_bash_path = get_bash_path,
            workspace_base = workspace_base,
        }, args)
    end

    return err("unsupported tool: " .. tostring(name))
end

-- Cross-site manifest read (slug agent + WA). Same-owner only; path under manifest/.
local function valid_manifest_site_slug(slug)
    if type(slug) ~= "string" or #slug == 0 or #slug > 128 then return false end
    return slug:match("^[a-zA-Z0-9][a-zA-Z0-9_%-]*$") ~= nil
end

TOOL_HANDLERS.read_site_manifest = function(ctx, args)
    local target = args and args.slug
    if not valid_manifest_site_slug(target) then
        return err("invalid slug")
    end
    local path = args.path or "MANIFEST.md"
    if type(path) ~= "string" or path == "" then path = "MANIFEST.md" end
    if path:find("..", 1, true) or path:sub(1, 1) == "/" then
        return err("invalid path")
    end
    local user_id = ctx.opts and ctx.opts.user_id
    if not user_id or user_id == 0 then
        return err("user required")
    end
    local agent_target = require "agent_target"
    local content, read_err = agent_target.read_manifest(user_id, target, path)
    if not content then return err(read_err or "manifest unavailable") end
    return json.encode({path = "manifest/" .. path, content = content, size = #content})
end

local function safe_execute_tool(slug, name, args, opts)
    local audit = require "file_operation_history"
    if not audit.tools[name] then return sanitize_utf8(execute_tool(slug,name,args,opts)) end
    opts = opts or {}
    args = args or json.object()
    local base = workspace_base(opts.user_id,slug)
    local started, id = pcall(audit.begin,base,opts.user_id,slug,name,args,opts)
    if not started then return err("file operation audit unavailable; operation not executed") end
    local success, result = pcall(function()
        return sanitize_utf8(execute_tool(slug,name,args,opts))
    end)
    local stored_result = success and result or err(tostring(result))
    local saved = pcall(audit.finish,base,opts.user_id,slug,id,stored_result,not success)
    if not saved then
        return err("file operation ran but audit result could not be saved; pending history id=" .. tostring(id))
    end
    if not success then error(result,0) end
    return result
end

-- Batch helpers: same-path edit_file order + result flush (agent_tools_batch.lua).
local agent_tools_batch = require "agent_tools_batch"
local order_tool_calls = agent_tools_batch.order_tool_calls
local annotate_edit_file_batch_results = agent_tools_batch.annotate_edit_file_batch_results
local new_tool_result_batch = agent_tools_batch.new_tool_result_batch
local store_tool_result = agent_tools_batch.store_tool_result
local flush_tool_result_batch = agent_tools_batch.flush_tool_result_batch

return {
    TOOLS = TOOLS,
    BACKGROUND_TOOLS = BACKGROUND_TOOLS,
    MAIN_ONLY_TOOLS = MAIN_ONLY_TOOLS,
    DEFAULT_THREAD_ID = DEFAULT_THREAD_ID,
    MAX_EPHEMERAL_FORKS = MAX_EPHEMERAL_FORKS,
    tools_for = tools_for,
    execute_tool = safe_execute_tool,
    order_tool_calls = order_tool_calls,
    annotate_edit_file_batch_results = annotate_edit_file_batch_results,
    new_tool_result_batch = new_tool_result_batch,
    store_tool_result = store_tool_result,
    flush_tool_result_batch = flush_tool_result_batch,
    workspace_base = workspace_base,
    user_role_is_root = user_role_is_root,
    -- Shared root + global-or-slug scope policy used by file, bash, MCP, and Git tools.
    user_is_root_unrestricted = user_is_root_unrestricted,
    get_existing_mcp_client = get_existing_mcp_client,
    drop_mcp_client = drop_mcp_client,
    register_mcp_client = register_mcp_client,
    log_mcp_call = agent_tools_mcp.log_mcp_call,
    mcp_servers_prompt_block = mcp_servers_prompt_block,
    build_mcp_namespace = build_mcp_namespace,
    reconcile_mcp_clients = reconcile_mcp_clients,
    normalize_bash_command_allowlist = normalize_bash_command_allowlist,
    normalize_bash_path = normalize_bash_path,
    get_bash_path = get_bash_path,
    DEFAULT_BASH_PATH = DEFAULT_BASH_PATH,
    agent_memory = agent_memory,
    agent_todo = agent_todo,
    edit_file_plan = edit_file_plan,
}
