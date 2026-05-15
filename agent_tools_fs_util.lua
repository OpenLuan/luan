-- agent_tools_fs_util.lua: path resolution, file-change notify, bash allowlist helpers
-- (split from agent_tools.lua).

local lfs = require "lfs"
local fs = require "fs_utils"
local safe_path = fs.safe_path
local config_utils = require "config_utils"
local read_global_config = config_utils.read_global_config
local svc_utils = require "service_utils"
local get_site_routes_service = svc_utils.get_site_routes_service
local get_cron_service = svc_utils.get_cron_service

local M = {}

function M.normalize_bash_command_allowlist(list)
    local out = {}
    local seen = {}
    if type(list) ~= "table" then return out end
    for _, item in ipairs(list) do
        local s = type(item) == "string" and (item:match("^%s*(.-)%s*$") or "") or ""
        if s ~= "" and not seen[s]
            and not s:find("[%s;|&`$()<>'\"]")
            and not s:find("%.%.")
            and s ~= "." and s ~= ".." then
            seen[s] = true
            table.insert(out, s)
        end
    end
    return out
end

function M.get_bash_command_allowlist()
    local cfg = read_global_config()
    return M.normalize_bash_command_allowlist(cfg and cfg.bash_command_allowlist)
end

-- Default PATH for the bash tool when config is empty. Covers Apple Silicon /
-- Intel Homebrew and system dirs (GUI/CLI launches often lack Homebrew).
M.DEFAULT_BASH_PATH =
    "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

function M.normalize_bash_path(value)
    if value == nil then
        return M.DEFAULT_BASH_PATH
    end
    if type(value) ~= "string" then
        return nil, "bash_path must be a string"
    end
    local s = value:match("^%s*(.-)%s*$") or ""
    if s == "" then
        return M.DEFAULT_BASH_PATH
    end
    if #s > 4096 then
        return nil, "bash_path too long (max 4096)"
    end
    -- PATH is colon-separated dirs only; reject shell metacharacters / newlines.
    if s:find("[\r\n;|&`$()<>]")
        or s:find("'", 1, true)
        or s:find('"', 1, true)
        or s:find("\\", 1, true) then
        return nil, "bash_path contains invalid characters"
    end
    return s
end

function M.get_bash_path()
    local cfg = read_global_config()
    local path, err = M.normalize_bash_path(cfg and cfg.bash_path)
    if not path then
        return M.DEFAULT_BASH_PATH
    end
    return path
end

function M.bash_primary_command(command)
    local s = type(command) == "string" and (command:match("^%s*(.-)%s*$") or "") or ""
    if s == "" then return nil end
    while true do
        local rest = s:match("^[%w_]+=[^%s;|&`$()<>]+%s+(.*)$")
        if not rest then break end
        s = rest
    end
    local token = s:match("^['\"]([^'\"]+)['\"]") or s:match("^(%S+)")
    if not token or token == "" then return nil end
    return token
end

local BUILTIN_MCP_COMMANDS = {
    git = true,
    ssh = true,
}

function M.builtin_mcp_suggestion(command)
    local primary = M.bash_primary_command(command)
    if not primary then return nil end
    local family = primary:match("([^/]+)$") or primary
    if not BUILTIN_MCP_COMMANDS[family] then return nil end
    return "You can try the built-in MCP via the mcp tool for this operation."
end

function M.bash_command_allowed(command, allowlist)
    if type(allowlist) ~= "table" or #allowlist == 0 then
        return false, "bash command allowlist is empty (configure under System Settings → Sandbox)"
    end
    if type(command) ~= "string" or command == "" then
        return false, "command required"
    end
    if command:find("[\n\r;|&`$()<>]") or command:find("||", 1, true) then
        return false, "restricted bash rejects shell metacharacters (;|&`$()<> newlines)"
    end
    local primary = M.bash_primary_command(command)
    if not primary then
        return false, "cannot parse command"
    end
    local base = primary:match("([^/]+)$") or primary
    for _, entry in ipairs(allowlist) do
        local ebase = entry:match("([^/]+)$") or entry
        if primary == entry or base == entry or primary == ebase or base == ebase then
            return true
        end
    end
    return false, "command not in bash allowlist: " .. primary
end

-- Resolve tool path under workspace base (or absolute when unrestricted).

function M.resolve_tool_path(path, base, unrestricted)
    if unrestricted then
        if not path or path == "" or path == "/" then return base end
        if path:sub(1, 1) == "/" then return path end
        if path:find("%.%./") or path:find("/%.%.") or path == ".." then
            return nil, "invalid path"
        end
        return base .. "/" .. path
    end
    if not path or path == "" or path == "/" then return base end
    if path:sub(1, 1) == "/" then path = path:sub(2) end
    if not safe_path(path) then return nil, "invalid path" end
    return base .. "/" .. path
end

-- Collapse // . and .. so prefix checks match resolved paths.
local function normalize_abs_path(p)
    if type(p) ~= "string" or p == "" then return p end
    local abs = p:sub(1, 1) == "/"
    local parts = {}
    for part in p:gmatch("[^/]+") do
        if part == ".." then
            if #parts > 0 then parts[#parts] = nil end
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    local out = table.concat(parts, "/")
    if abs then
        return "/" .. out
    end
    return out
end

-- Protect the recycle-bin root after lexical path normalization. Reads remain
-- unrestricted by this policy; callers apply it only to ordinary mutations.
function M.is_trash_path(path, base)
    if type(path) ~= "string" then return false end
    local rel = normalize_abs_path(path:gsub("^/+", ""))
    if rel == ".trash" or rel:match("^%.trash/") then return true end
    if type(base) == "string" and path:sub(1, 1) == "/" then
        local full = normalize_abs_path(path)
        local root = normalize_abs_path(base) .. "/.trash"
        return full == root or full:sub(1, #root + 1) == root .. "/"
    end
    return false
end

local function under_base(base, full)
    if type(base) ~= "string" or type(full) ~= "string" then return false end
    base = normalize_abs_path(base)
    full = normalize_abs_path(full)
    if full == base then return true end
    local prefix = base:sub(-1) == "/" and base or (base .. "/")
    return full:sub(1, #prefix) == prefix
end


--- Resolve bash tool cwd.
-- By default, even unrestricted bash treats a leading / as workspace-root
-- notation. absolute_cwd=true is required for unrestricted host absolute paths.
-- Restricted mode never permits absolute_cwd and always stays under workspace.
-- Returns abs_path or nil, err.
function M.resolve_bash_cwd(workspace, cwd_arg, unrestricted, absolute_cwd)
    if type(workspace) ~= "string" or workspace == "" then
        return nil, "workspace required"
    end
    local ws = normalize_abs_path(workspace)
    if absolute_cwd and not unrestricted then
        return nil, "absolute_cwd requires unrestricted bash"
    end

    local function resolve_workspace_cwd(value)
        if value == nil or value == "" or value == "/" then
            return ws
        end
        if type(value) ~= "string" then
            return nil, "invalid cwd"
        end
        local rel = value
        if rel:sub(1, 1) == "/" then rel = rel:sub(2) end
        if rel == "" then return ws end
        if not safe_path(rel) then
            return nil, "invalid cwd: path escapes workspace"
        end
        local full = normalize_abs_path(ws .. "/" .. rel)
        if not under_base(ws, full) then
            return nil, "invalid cwd: path escapes workspace"
        end
        local attr = lfs.attributes(full)
        if not attr then
            return nil, "invalid cwd: not found"
        end
        if attr.mode ~= "directory" then
            return nil, "invalid cwd: not a directory"
        end
        return full
    end

    if unrestricted and absolute_cwd and type(cwd_arg) == "string"
        and cwd_arg ~= "" and cwd_arg:sub(1, 1) == "/"
    then
        local full = normalize_abs_path(cwd_arg)
        local attr = lfs.attributes(full)
        if not attr then return nil, "invalid cwd: not found" end
        if attr.mode ~= "directory" then return nil, "invalid cwd: not a directory" end
        return full
    end
    return resolve_workspace_cwd(cwd_arg)
end

function M.notify_file_change(user_id, slug, path, reload)
    if path == ".cron.json" then
        local cron = get_cron_service()
        if cron and cron.invalidate_jobs then cron.invalidate_jobs(user_id, slug) end
    end
    if reload and (path:match("^handle/") or path:match("^module/")) and path:match("%.lua$") then
        local svc = get_site_routes_service()
        if svc and svc.reload_site then svc.reload_site(user_id, slug) end
    end
end

function M.workspace_base(workspaces_root, user_id, slug)
    if slug == "__workspace_agent__" then
        if user_id and user_id ~= 0 then
            return workspaces_root .. "/" .. tostring(user_id)
        end
        return workspaces_root
    end
    if user_id and user_id ~= 0 then
        return workspaces_root .. "/" .. tostring(user_id) .. "/" .. slug
    end
    return workspaces_root .. "/" .. slug
end

function M.edit_stale_key(user_id, slug, path)
    return tostring(user_id or "") .. ":" .. tostring(slug) .. ":" .. tostring(path)
end

return M
