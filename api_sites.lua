-- api_sites.lua: Site CRUD and file operation handlers
-- extracted from handle.api to reduce local variable count.

local H = require "api_helpers"
local Auth = require "api_auth"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local utils = require "fan.utils"
local lfs = require "lfs"
local fs = require "fs_utils"
local manifest = require "manifest"
local agent_tools = require "agent_tools"
local ai_skills = require "ai_skills"
local archive = require "archive"
local model_pricing = require "model_pricing"
local config_utils = require "config_utils"

local require_login = Auth.require_login
local require_admin = Auth.require_admin

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local TMP_DIR = (documentRoot or "/root/") .. "tmp"

local M = {}
local process_manager = require "process_manager"
local clone_tasks = {}
local clone_seq = 0
local next_sort_order

local function grant_default_git_access(slug)
    local config = config_utils.read_global_config()
    local changed = false
    for _, server in ipairs(config.mcp_servers or json.array()) do
        if type(server) == "table"
            and server.transport == "git"
            and server.disabled ~= true
        then
            local allowed = type(server.allowed_slugs) == "table" and server.allowed_slugs or json.array()
            local found = false
            for _, allowed_slug in ipairs(allowed) do
                if allowed_slug == slug or allowed_slug == "*" then
                    found = true
                    break
                end
            end
            if not found then
                table.insert(allowed, slug)
                server.allowed_slugs = allowed
                changed = true
            end
        end
    end
    if changed then config_utils.write_global_config(config) end
end


local function clone_error_message(err)
    local s = tostring(err or "clone failed")
    s = s:gsub("https?://[^%s]+", "repository")
    s = s:gsub("[\r\n]+", " ")
    if #s > 240 then s = s:sub(1, 240) .. "…" end
    return s
end

local function clone_cleanup(path)
    if path and path ~= "" then pcall(H.rmdir_recursive, path) end
end

local function clone_state_path(task)
    return task.ubase .. "/.site-clone-stage/" .. task.operation_id .. ".json"
end

local function clone_cancel_path(task)
    return task.ubase .. "/.site-clone-stage/" .. task.operation_id .. ".cancel"
end

local function clone_cancel_requested(task)
    return lfs.attributes(clone_cancel_path(task)) ~= nil
end

local function clone_save_state(task)
    local f = io.open(clone_state_path(task), "w")
    if not f then return end
    f:write(json.encode({operation_id = task.operation_id, user_id = task.user_id,
        status = task.status, error = task.error, logs = task.logs, site = task.site}))
    f:close()
end

local function clone_append_log(task, data)
    if type(data) ~= "string" or data == "" then return end
    task.logs = (task.logs or "") .. data
    clone_save_state(task)
end

local function clone_read_state(user_id, operation_id)
    local path = WORKSPACES .. "/" .. tostring(user_id) .. "/.site-clone-stage/" .. operation_id .. ".json"
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    local ok, state = pcall(json.decode, content)
    if ok and type(state) == "table" and tonumber(state.user_id) == tonumber(user_id) then return state end
    return nil
end

local function clone_finish(task, status, err)
    task.status = status
    task.error = err and clone_error_message(err) or nil
    task.finished_at = math.floor(utils.gettime())
    clone_save_state(task)
    if task.stage_root then clone_cleanup(task.stage_root) end
    pcall(os.remove, clone_cancel_path(task))
    -- The durable state file is the fallback for later status/cancel requests;
    -- finished tasks must not remain strongly referenced for the process lifetime.
    clone_tasks[task.operation_id] = nil
end

local function shell_quote(value)
    local s = tostring(value or "")
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function clone_install(task, exit_code)
    if task.cancelled or clone_cancel_requested(task) then
        clone_finish(task, "cancelled", "clone cancelled")
        return
    end
    if exit_code ~= 0 then
        clone_finish(task, "failed", (task.logs or "") ~= "" and task.logs or ("git exited with code " .. tostring(exit_code)))
        return
    end
    local repo = task.stage_root .. "/repo"
    if not lfs.attributes(repo, "mode") then
        clone_finish(task, "failed", "clone produced no repository")
        return
    end
    task.status = "installing"
    clone_append_log(task, "Installing cloned site…\n")
    if lfs.attributes(task.final_path) then
        clone_finish(task, "failed", "workspace already exists")
        return
    end
    local renamed = os.rename(repo, task.final_path)
    if not renamed then
        clone_finish(task, "failed", "failed to install cloned site")
        return
    end
    local ok, site_or_err = pcall(function()
        H.ensure_shared(task.ubase, task.slug)
        local now = math.floor(utils.gettime())
        local site = ctxpool:safe(function(ctx)
            return ctx.site("new", {
                name = task.name, slug = task.slug, user_id = task.user_id,
                sort_order = next_sort_order(ctx, task.user_id),
                created_at = now, updated_at = now,
            })
        end)
        if not site then error("failed to create site record") end
        grant_default_git_access(task.slug)
        local svc = H.get_site_routes_service()
        if svc and svc.reload_site then svc.reload_site(task.user_id, task.slug) end
        local cron = M._get_cron_service and M._get_cron_service()
        if cron and cron.invalidate_jobs then cron.invalidate_jobs(task.user_id, task.slug) end
        return site
    end)
    if not ok then
        clone_cleanup(task.final_path)
        clone_finish(task, "failed", site_or_err)
        return
    end
    task.site = {id = site_or_err.id, name = site_or_err.name, slug = site_or_err.slug}
    clone_finish(task, "completed")
end

local function clone_start(task)
    task.status = "cloning"
    clone_save_state(task)
    local args = "clone"
    if task.branch then args = args .. " --branch " .. shell_quote(task.branch) end
    args = args .. " --depth " .. tostring(task.depth)
        .. " " .. shell_quote(task.url) .. " " .. shell_quote("repo")
    local command = "git -C " .. shell_quote(task.stage_root) .. " " .. args
    local state, spawn_err = process_manager.spawn({
        command = {"/bin/sh", "-c", command},
        capture_stderr = true,
        capture_limit = 50000,
        process_group = true,
        owner = {kind = "site_clone", operation_id = task.operation_id},
        onread = function(data)
            clone_append_log(task, data)
        end,
        onstderr = function(data)
            clone_append_log(task, data)
        end,
        ondisconnected = function(_, code, process_state)
            task.process = nil
            clone_install(task, code)
        end,
    })
    if not state then clone_finish(task, "failed", spawn_err or "failed to start git") else task.process = state end
end

function M.clone_site(req, resp)
    local user = require_admin(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local url = type(data.url) == "string" and data.url:match("^%s*(.-)%s*$") or ""
    local slug = type(data.slug) == "string" and data.slug:match("^%s*(.-)%s*$") or ""
    local name = type(data.name) == "string" and data.name:match("^%s*(.-)%s*$") or ""
    if url == "" or not url:match("^https?://") and not url:match("^git@") and not url:match("^ssh://") then
        return H.error_resp(resp, 400, "invalid repository URL")
    end
    if slug == "" or not H.valid_slug(slug) then return H.error_resp(resp, 400, "invalid slug format") end
    if slug == "__workspace_agent__" or slug:match("^__.*__$") then return H.error_resp(resp, 400, "reserved slug") end
    if name == "" then name = slug end
    local branch = type(data.branch) == "string" and data.branch:match("^%s*(.-)%s*$") or nil
    if branch == "" then branch = nil end
    if branch and (branch:match("%.%.") or branch:match("[;&|`$(){}]")) then return H.error_resp(resp, 400, "invalid branch name") end
    local depth = tonumber(data.depth or 1)
    if not depth or depth < 1 or depth > 1000 or depth % 1 ~= 0 then return H.error_resp(resp, 400, "invalid depth") end
    local existing = ctxpool:safe(function(ctx) return ctx.site("one", "where user_id=? and slug=?", user.id, slug) end)
    if existing then return H.error_resp(resp, 409, "slug already exists") end
    local ubase = WORKSPACES .. "/" .. tostring(user.id)
    H.ensure_dir(WORKSPACES); H.ensure_dir(ubase)
    local final_path = ubase .. "/" .. slug
    if lfs.attributes(final_path) then return H.error_resp(resp, 409, "workspace already exists") end
    clone_seq = clone_seq + 1
    local operation_id = tostring(user.id) .. "-" .. tostring(math.floor(utils.gettime() * 1000)) .. "-" .. tostring(clone_seq)
    local stage_root = ubase .. "/.site-clone-stage/" .. operation_id
    H.ensure_dir(ubase .. "/.site-clone-stage"); H.ensure_dir(stage_root)
    local task = {operation_id = operation_id, user_id = user.id, url = url, name = name, slug = slug,
        branch = branch, depth = depth, status = "queued", stage_root = stage_root,
        final_path = final_path, ubase = ubase, created_at = math.floor(utils.gettime())}
    clone_tasks[operation_id] = task
    clone_save_state(task)
    clone_start(task)
    H.json_resp(resp, {operation_id = operation_id, status = task.status}, 202)
end

function M.clone_status(req, resp, operation_id)
    local user = require_login(req, resp)
    if not user then return end
    local task = clone_tasks[operation_id]
    if not task or task.user_id ~= user.id then
        local state = clone_read_state(user.id, operation_id)
        if not state then return H.error_resp(resp, 404, "clone operation not found") end
        return H.json_resp(resp, {operation_id = operation_id, status = state.status,
            error = state.error, logs = state.logs, site = state.site})
    end
    H.json_resp(resp, {operation_id = task.operation_id, status = task.status,
        error = task.error, logs = task.logs, site = task.site})
end

function M.clone_cancel(req, resp, operation_id)
    local user = require_login(req, resp)
    if not user then return end
    local task = clone_tasks[operation_id]
    local state = task and nil or clone_read_state(user.id, operation_id)
    if (not task or task.user_id ~= user.id) and not state then
        return H.error_resp(resp, 404, "clone operation not found")
    end
    local current_status = task and task.status or state.status
    if current_status == "completed" or current_status == "failed" or current_status == "cancelled" then
        return H.json_resp(resp, {operation_id = operation_id, status = current_status})
    end
    local ubase = WORKSPACES .. "/" .. tostring(user.id)
    local cancel_file = ubase .. "/.site-clone-stage/" .. operation_id .. ".cancel"
    local f = io.open(cancel_file, "w")
    if f then f:write("cancelled\n"); f:close() end
    if task then
        task.cancelled = true
        if task.process then
            process_manager.close(task.process, "site clone cancelled")
            task.process = nil
        else
            clone_finish(task, "cancelled", "clone cancelled")
        end
    else
        state.status = "cancelled"
        state.error = "clone cancelled"
        local sf = io.open(ubase .. "/.site-clone-stage/" .. operation_id .. ".json", "w")
        if sf then sf:write(json.encode(state)); sf:close() end
    end
    H.json_resp(resp, {operation_id = operation_id, status = "cancelled"})
end

-- Injectable callbacks (set by api.lua after forward-declared functions are defined)
M._get_cron_service = nil       -- function() return cron end
M._notify_site_deleted = nil    -- function(user_id, slug) end
M._notify_site_renamed = nil    -- function(user_id, old_slug, new_slug) end
M._notify_ws_history_restored = nil -- function(user_id) end
M._read_config = nil            -- function() return config_table end
M._stop_chat_session = nil      -- function(user_id, slug) end  -- stops chat session for a slug
M._get_agent_token_usage_buf = nil -- function() return pending agent_token_usage rows end

---------------------------------------------------------------------------
-- Site CRUD
---------------------------------------------------------------------------

next_sort_order = function(ctx, user_id)
    local max_so = 0
    local rows = ctx.site("list", "where user_id=?", user_id) or {}
    for _, s in ipairs(rows) do
        local so = tonumber(s.sort_order) or 0
        if so > max_so then max_so = so end
    end
    return max_so + 1
end

-- Older rows may all have sort_order=0 after column add; assign 1..n by id once.
local function ensure_site_sort_orders(ctx, _user_id, rows)
    if not rows or #rows == 0 then return rows end
    local all_zero = true
    for _, s in ipairs(rows) do
        if (tonumber(s.sort_order) or 0) ~= 0 then
            all_zero = false
            break
        end
    end
    if not all_zero then return rows end
    table.sort(rows, function(a, b) return (a.id or 0) < (b.id or 0) end)
    local now = math.floor(utils.gettime())
    for i, s in ipairs(rows) do
        s.sort_order = i
        s.updated_at = now
        s:update()
    end
    return rows
end

function M.list_sites(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local RemoteHands = require "remote_hands"
    -- `permissions.sites` controls site Web Service/API access. It must not
    -- filter this Management API catalog: Root MCP list_sites needs the full
    -- set of sites owned by the authenticated user.
    local sites = ctxpool:safe(function(ctx)
        local rows = ctx.site("list", "where user_id=? order by sort_order, id", user.id) or {}
        ensure_site_sort_orders(ctx, user.id, rows)
        return ctx.site("list", "where user_id=? order by sort_order, id", user.id)
    end)
    local result = json.array()
    if sites then
        for _, s in ipairs(sites) do
            local kind = s.kind
            if type(kind) ~= "string" or kind == "" then kind = "local" end
            local item = {
                id = s.id,
                name = s.name,
                slug = s.slug,
                kind = kind,
                sort_order = tonumber(s.sort_order) or 0,
                created_at = s.created_at,
            }
            if RemoteHands.is_proxy_kind(kind) then
                local b = RemoteHands.get_binding_for_remote(user.id, s.slug)
                item.online = RemoteHands.is_online_for_remote(user.id, s.slug) and true or false
                if b then
                    item.binding_status = b.status or "active"
                    item.local_slug = b.local_slug
                    item.bound = b.status == "active"
                else
                    item.binding_status = "none"
                    item.bound = false
                end
            end
            table.insert(result, item)
        end
    end
    H.json_resp(resp, result)
end

-- Normalize site_sidebar payload from the admin UI.
-- Shape:
--   {
--     folders = { {id, name, collapsed?}, ... },
--     root = [ {type="folder", id} | {type="site", slug}, ... ],
--     children = { [folderId] = [slug, ...] }
--   }
local function sanitize_site_sidebar(sidebar, valid_slugs)
    if type(sidebar) ~= "table" then return nil end
    local valid = {}
    if type(valid_slugs) == "table" then
        for _, s in ipairs(valid_slugs) do valid[s] = true end
    end

    local folders = json.array()
    local folder_ids = {}
    if type(sidebar.folders) == "table" then
        for _, f in ipairs(sidebar.folders) do
            if type(f) == "table" and type(f.id) == "string" and f.id ~= ""
                and type(f.name) == "string" and f.name ~= ""
                and not folder_ids[f.id] then
                folder_ids[f.id] = true
                table.insert(folders, {
                    id = f.id,
                    name = f.name:sub(1, 64),
                    collapsed = f.collapsed and true or false,
                })
            end
        end
    end

    local used_slugs = {}
    local children = json.object()
    if type(sidebar.children) == "table" then
        for fid, list in pairs(sidebar.children) do
            if folder_ids[fid] and type(list) == "table" then
                local arr = json.array()
                for _, slug in ipairs(list) do
                    if type(slug) == "string" and valid[slug] and not used_slugs[slug] then
                        used_slugs[slug] = true
                        table.insert(arr, slug)
                    end
                end
                children[fid] = arr
            end
        end
    end
    for _, f in ipairs(folders) do
        if not children[f.id] then children[f.id] = json.array() end
    end

    local root = json.array()
    local seen_folder = {}
    if type(sidebar.root) == "table" then
        for _, item in ipairs(sidebar.root) do
            if type(item) == "table" then
                if item.type == "folder" and type(item.id) == "string"
                    and folder_ids[item.id] and not seen_folder[item.id] then
                    seen_folder[item.id] = true
                    table.insert(root, {type = "folder", id = item.id})
                elseif item.type == "site" and type(item.slug) == "string"
                    and valid[item.slug] and not used_slugs[item.slug] then
                    used_slugs[item.slug] = true
                    table.insert(root, {type = "site", slug = item.slug})
                end
            end
        end
    end
    -- Append any folders omitted from root (preserve creation order of folders list)
    for _, f in ipairs(folders) do
        if not seen_folder[f.id] then
            table.insert(root, {type = "folder", id = f.id})
        end
    end
    -- Append any valid slugs not placed yet (keep relative order of valid_slugs)
    if type(valid_slugs) == "table" then
        for _, slug in ipairs(valid_slugs) do
            if not used_slugs[slug] then
                table.insert(root, {type = "site", slug = slug})
            end
        end
    end

    return {
        folders = folders,
        root = root,
        children = children,
    }
end

local function save_user_site_sidebar(user_id, sidebar)
    if not sidebar then return true end
    return ctxpool:safe(function(ctx)
        local u = ctx.user("one", "where id=?", user_id)
        if not u then return nil, "user not found" end
        local config_str = u.config or "{}"
        local ok, current = pcall(json.decode, config_str)
        if not ok or type(current) ~= "table" then current = json.object() end
        current.site_sidebar = sidebar
        u.config = json.encode(current)
        u:update()
        return true
    end)
end

-- Body: { slugs: ["a","b","c"], sidebar?: {...} }
-- slugs = full ordered list of this user's site slugs (DFS order with folders).
-- sidebar = optional folder layout stored in user.config.site_sidebar.
function M.reorder_sites(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local slugs = data.slugs
    if type(slugs) ~= "table" then
        return H.error_resp(resp, 400, "slugs array required")
    end
    local user_id = user.id
    -- Empty slugs is allowed when only the sidebar layout is being saved
    -- (e.g. creating a folder before any sites exist).
    local ok_all, err = ctxpool:safe(function(ctx)
        local by_slug = {}
        local rows = ctx.site("list", "where user_id=?", user_id) or {}
        for _, s in ipairs(rows) do
            by_slug[s.slug] = s
        end
        local seen = {}
        for i, slug in ipairs(slugs) do
            if type(slug) ~= "string" or slug == "" then
                return nil, "invalid slug at index " .. i
            end
            if seen[slug] then
                return nil, "duplicate slug: " .. slug
            end
            seen[slug] = true
            local s = by_slug[slug]
            if not s then
                return nil, "site not found: " .. slug
            end
            s.sort_order = i
            s.updated_at = math.floor(utils.gettime())
            s:update()
        end
        -- Any sites omitted from the payload keep relative order after the listed ones.
        local tail = {}
        for _, s in ipairs(rows) do
            if not seen[s.slug] then
                table.insert(tail, s)
            end
        end
        table.sort(tail, function(a, b)
            local ao, bo = tonumber(a.sort_order) or 0, tonumber(b.sort_order) or 0
            if ao ~= bo then return ao < bo end
            return (a.id or 0) < (b.id or 0)
        end)
        local n = #slugs
        for i, s in ipairs(tail) do
            s.sort_order = n + i
            s.updated_at = math.floor(utils.gettime())
            s:update()
        end
        return true
    end)
    if not ok_all then
        return H.error_resp(resp, 400, err or "reorder failed")
    end

    if data.sidebar ~= nil then
        local clean = sanitize_site_sidebar(data.sidebar, slugs)
        if clean then
            local ok_sb, sb_err = save_user_site_sidebar(user_id, clean)
            if not ok_sb then
                return H.error_resp(resp, 500, sb_err or "failed to save sidebar")
            end
        end
    end

    H.json_resp(resp, {ok = true})
end

function M.create_site(req, resp)
    local user = require_admin(req, resp)
    if not user then return end
    local user_id = user.id
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local name = data.name
    local slug = data.slug

    if not name or #name == 0 then
        return H.error_resp(resp, 400, "name is required")
    end

    if not slug or #slug == 0 then
        slug = string.format("%08x", math.floor(utils.gettime() * 1000) % 0xFFFFFFFF)
    end

    if not H.valid_slug(slug) then
        return H.error_resp(resp, 400, "invalid slug format")
    end
    -- Reserved workspace-agent slug (not a real site).
    if slug == "__workspace_agent__" or (type(slug) == "string" and slug:match("^__") and slug:match("__$")) then
        return H.error_resp(resp, 400, "reserved slug")
    end

    local existing = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if existing then
        return H.error_resp(resp, 409, "slug already exists")
    end

    H.ensure_dir(WORKSPACES)
    local ubase = WORKSPACES .. "/" .. tostring(user_id)
    H.ensure_dir(ubase)
    local workspace_path = ubase .. "/" .. slug
    local workspace_exists = lfs.attributes(workspace_path) ~= nil

    if workspace_exists and not data.reuse then
        return H.json_resp(resp, {conflict = "workspace_exists", slug = slug}, 409)
    end

    local now = math.floor(utils.gettime())
    local site = ctxpool:safe(function(ctx)
        return ctx.site("new", {
            name = name,
            slug = slug,
            user_id = user_id,
            sort_order = next_sort_order(ctx, user_id),
            created_at = now,
            updated_at = now,
        })
    end)
    grant_default_git_access(slug)

    if workspace_exists and data.reset then
        H.rmdir_recursive(workspace_path)
    end

    H.ensure_dir(workspace_path)
    H.ensure_dir(workspace_path .. "/handle")
    H.ensure_dir(workspace_path .. "/static")
    H.ensure_dir(workspace_path .. "/module")
    local agents_path = workspace_path .. "/AGENTS.md"
    if not lfs.attributes(agents_path, "mode") then
        local agents_file = io.open(agents_path, "w")
        if agents_file then agents_file:close() end
    end
    manifest.ensure(workspace_path)
    fs.ensure_tmp_dir(workspace_path)
    H.ensure_shared(ubase, slug)

    if not workspace_exists or data.reset then
        local env_file = workspace_path .. "/.env"
        local f = io.open(env_file, "w")
        if f then
            f:write("INDEX_PAGE=index.html\nCACHE_STATIC=0\n")
            f:close()
        end
        local manifest_file = workspace_path .. "/manifest/MANIFEST.md"
        local mf = io.open(manifest_file, "w")
        if mf then
            mf:write("# " .. name .. "\n\nNo manifest documented yet. You must maintain this file — update it whenever features are added, modified, or removed.\n")
            mf:close()
        end
    end

    if not workspace_exists or data.reset then
        local cron = M._get_cron_service and M._get_cron_service()
        if cron and cron.write_jobs then cron.write_jobs(user_id, slug, json.array()) end
    end

    H.json_resp(resp, {id = site.id, name = site.name, slug = site.slug}, 201)
end

function M.get_site(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
    end)
    if not site then
        return H.error_resp(resp, 404, "site not found")
    end
    local kind = site.kind
    if type(kind) ~= "string" or kind == "" then kind = "local" end
    H.json_resp(resp, {
        id = site.id,
        name = site.name,
        slug = site.slug,
        kind = kind,
        created_at = site.created_at,
        updated_at = site.updated_at,
    })
end

function M.update_site(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local user_id = user.id
    local existing = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if not existing then
        return H.error_resp(resp, 404, "site not found")
    end
    local RemoteHands = require "remote_hands"
    local is_proxy = RemoteHands.is_proxy_kind(existing.kind)

    local new_slug = data.slug
    local rename = nil
    if new_slug and new_slug ~= slug then
        if is_proxy then
            return H.error_resp(resp, 400, "proxy site slug cannot be renamed (display name only)")
        end
        if not H.valid_slug(new_slug) then
            return H.error_resp(resp, 400, "invalid slug")
        end
        rename = new_slug
    end

    if rename then
        local ubase = WORKSPACES .. "/" .. tostring(user_id)
        local old_path = ubase .. "/" .. slug
        local new_path = ubase .. "/" .. rename
        if lfs.attributes(new_path) then
            return H.error_resp(resp, 409, "destination workspace already exists")
        end

        local existing_other = ctxpool:safe(function(ctx)
            return ctx.site("one", "where user_id=? and slug=?", user_id, rename)
        end)
        if existing_other then
            return H.error_resp(resp, 409, "slug already in use")
        end

        -- Stop any active chat session for this slug
        if M._stop_chat_session then M._stop_chat_session(user_id, slug) end

        local svc = H.get_site_routes_service()
        if svc and svc.unregister_all then svc.unregister_all(user_id, slug) end
        local cron = M._get_cron_service and M._get_cron_service()
        if cron and cron.invalidate_jobs then cron.invalidate_jobs(user_id, slug) end

        if lfs.attributes(old_path) then
            local moved, mv_err = os.rename(old_path, new_path)
            if not moved then
                return H.error_resp(resp, 500, "rename failed: " .. tostring(mv_err))
            end
        end

        local site, db_err = ctxpool:safe(function(ctx)
            local s = ctx.site("one", "where user_id=? and slug=?", user_id, slug)
            if not s then return nil, "site not found" end
            s.slug = rename
            if data.name then s.name = data.name end
            s.updated_at = math.floor(utils.gettime())
            s:update()
            return s
        end)

        if not site then
            -- Roll filesystem back if DB update failed.
            if lfs.attributes(new_path) then os.rename(new_path, old_path) end
            return H.error_resp(resp, db_err == "site not found" and 404 or 500, db_err or "db update failed")
        end

        if M._notify_site_renamed then M._notify_site_renamed(user_id, slug, rename) end
        return H.json_resp(resp, {id = site.id, name = site.name, slug = site.slug})
    end

    local site = ctxpool:safe(function(ctx)
        local s = ctx.site("one", "where user_id=? and slug=?", user_id, slug)
        if not s then return nil end
        if data.name then s.name = data.name end
        s.updated_at = math.floor(utils.gettime())
        s:update()
        return s
    end)

    if not site then
        return H.error_resp(resp, 404, "site not found")
    end
    H.json_resp(resp, {id = site.id, name = site.name, slug = site.slug})
end

---------------------------------------------------------------------------
-- Backup / Restore / Download / Upload
---------------------------------------------------------------------------

function M.backup_workspace(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id
    local ubase = WORKSPACES .. "/" .. tostring(user_id)

    if not lfs.attributes(ubase) then return H.error_resp(resp, 400, "no workspace found") end

    local sites = ctxpool:safe(function(ctx)
        return ctx.site("list", "where user_id=? order by sort_order, id", user_id)
    end) or {}

    local meta = {}
    for _, s in ipairs(sites) do
        table.insert(meta, {
            name = s.name,
            slug = s.slug,
            sort_order = tonumber(s.sort_order) or 0,
            created_at = s.created_at,
            updated_at = s.updated_at,
        })
    end
    local meta_path = ubase .. "/_meta.json"
    local mf = io.open(meta_path, "w")
    if not mf then return H.error_resp(resp, 500, "cannot write meta") end
    mf:write(json.encode(meta))
    mf:close()

    -- COPYFILE_DISABLE avoids macOS AppleDouble (._*) members that break re-import.
    -- Select top-level members explicitly: tar exclude patterns can also match
    -- nested .trash directories, which belong in each site's backup.
    local members = {}
    for name in lfs.dir(ubase) do
        if name ~= "." and name ~= ".." and name ~= ".trash" then
            members[#members + 1] = "'" .. name:gsub("'", "'\\''") .. "'"
        end
    end
    table.sort(members)
    local cmd = "COPYFILE_DISABLE=1 tar czf - --exclude=tmp --exclude='._*' --exclude=.DS_Store --exclude='*/._*' -C " .. ubase .. " -- " .. table.concat(members, " ")

    local tar_data, terr = H.run_shell(cmd, {timeout = 300})
    os.remove(meta_path)
    if not tar_data or tar_data == "" then
        return H.error_resp(resp, 500, terr and ("tar failed: " .. terr) or "tar failed")
    end

    local filename = "luan-backup-" .. os.date("%Y%m%d-%H%M%S") .. ".tar.gz"
    resp:addheader("Content-Type", "application/gzip")
    resp:addheader("Content-Disposition", "attachment; filename=" .. filename)
    resp:reply(200, "OK", tar_data)
end

function M.restore_workspace(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id
    local body = req.body
    if not body or #body == 0 then return H.error_resp(resp, 400, "empty body") end

    local tmp_path = TMP_DIR .. "/luan_restore_" .. tostring(user_id) .. ".tar.gz"
    H.ensure_dir(TMP_DIR)
    local f = io.open(tmp_path, "wb")
    if not f then return H.error_resp(resp, 500, "cannot write temp file") end
    f:write(body)
    f:close()

    local listing = H.run_shell("tar tzf " .. tmp_path .. " 2>/dev/null", {timeout = 120})
    if not listing or #listing == 0 then
        os.remove(tmp_path)
        return H.error_resp(resp, 400, "empty or invalid archive")
    end

    if not listing:find("_meta%.json") then
        os.remove(tmp_path)
        return H.error_resp(resp, 400, "invalid backup: _meta.json not found")
    end

    local ubase = WORKSPACES .. "/" .. tostring(user_id)
    H.ensure_dir(WORKSPACES)
    H.ensure_dir(ubase)

    local slugs_set = {}
    for line in listing:gmatch("[^\n]+") do
        local clean = line:gsub("^%./", "")
        local top = clean:match("^([^/]+)/")
        if top and H.valid_slug(top) then slugs_set[top] = true end
    end

    local existing_sites = ctxpool:safe(function(ctx)
        return ctx.site("list", "where user_id=?", user_id)
    end) or {}

    local svc = H.get_site_routes_service()
    local cron = M._get_cron_service and M._get_cron_service()

    for _, s in ipairs(existing_sites) do
        if not slugs_set[s.slug] then
            local site_path = ubase .. "/" .. s.slug
            if lfs.attributes(site_path) then
                os.execute("rm -rf " .. site_path)
            end
            ctxpool:safe(function(ctx)
                ctx.site("delete", "where user_id=? and slug=?", user_id, s.slug)
            end)
            if svc and svc.reload_site then svc.reload_site(user_id, s.slug) end
            if cron and cron.invalidate_jobs then cron.invalidate_jobs(user_id, s.slug) end
        end
    end

    for slug in pairs(slugs_set) do
        local site_path = ubase .. "/" .. slug
        if lfs.attributes(site_path) then
            os.execute("rm -rf " .. site_path)
        end
    end

    os.execute("COPYFILE_DISABLE=1 tar xzf " .. tmp_path .. " -C " .. ubase .. " 2>/dev/null")
    os.remove(tmp_path)
    -- Drop macOS AppleDouble / Finder junk that may have been in the archive.
    os.execute("rm -rf " .. ubase .. "/__MACOSX " .. ubase .. "/._* " .. ubase .. "/.DS_Store 2>/dev/null")
    os.execute("find " .. ubase .. " -name '._*' -delete 2>/dev/null")
    os.execute("find " .. ubase .. " -name .DS_Store -delete 2>/dev/null")

    local meta_path = ubase .. "/_meta.json"
    local mf = io.open(meta_path, "r")
    local meta = {}
    if mf then
        local content = mf:read("*a")
        mf:close()
        local ok2, parsed = pcall(json.decode, content)
        if ok2 and type(parsed) == "table" then meta = parsed end
        os.remove(meta_path)
    end

    local meta_by_slug = {}
    for _, m in ipairs(meta) do
        if m.slug then meta_by_slug[m.slug] = m end
    end

    for slug in pairs(slugs_set) do
        local site_path = ubase .. "/" .. slug
        if lfs.attributes(site_path) then
            local existing = ctxpool:safe(function(ctx)
                return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
            end)
            local m = meta_by_slug[slug]
            if existing then
                ctxpool:safe(function(ctx)
                    local s = ctx.site("one", "where user_id=? and slug=?", user_id, slug)
                    if s then
                        s.name = m and m.name or slug
                        s.updated_at = math.floor(utils.gettime())
                        s:update()
                    end
                end)
            else
                local now = math.floor(utils.gettime())
                ctxpool:safe(function(ctx)
                    ctx.site("new", {
                        name = m and m.name or slug,
                        slug = slug,
                        user_id = user_id,
                        sort_order = (m and tonumber(m.sort_order)) or next_sort_order(ctx, user_id),
                        created_at = m and m.created_at or now,
                        updated_at = now,
                    })
                end)
                grant_default_git_access(slug)
            end
            H.ensure_shared(ubase, slug)
            if svc and svc.reload_site then svc.reload_site(user_id, slug) end
            if cron and cron.invalidate_jobs then cron.invalidate_jobs(user_id, slug) end
        end
    end

    local restored = json.array()
    for slug in pairs(slugs_set) do table.insert(restored, slug) end
    table.sort(restored)

    if M._notify_ws_history_restored then M._notify_ws_history_restored(user_id) end

    H.json_resp(resp, {ok = true, restored = restored})
end

function M.download_site(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    if not slug or slug == "" or not H.valid_slug(slug) then
        return H.error_resp(resp, 400, "invalid slug")
    end
    local user_id = user.id
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if not site then return H.error_resp(resp, 404, "site not found") end

    local ubase = WORKSPACES .. "/" .. tostring(user_id)
    local site_path = ubase .. "/" .. slug
    if not lfs.attributes(site_path) then
        return H.error_resp(resp, 404, "site workspace not found")
    end

    local meta = {name = site.name, slug = site.slug, created_at = site.created_at, updated_at = site.updated_at, exported_at = math.floor(utils.gettime())}
    local meta_path = site_path .. "/_site.json"
    local mf = io.open(meta_path, "w")
    if not mf then return H.error_resp(resp, 500, "cannot write meta") end
    mf:write(json.encode(meta))
    mf:close()

    -- COPYFILE_DISABLE avoids macOS AppleDouble (._*) members that break re-import.
    local cmd = "COPYFILE_DISABLE=1 tar czf - --exclude=tmp --exclude='._*' --exclude=.DS_Store --exclude='*/._*' -C " .. ubase .. " " .. slug
    local tar_data, terr = H.run_shell(cmd, {timeout = 300})
    os.remove(meta_path)
    if not tar_data or tar_data == "" then
        return H.error_resp(resp, 500, terr and ("tar failed: " .. terr) or "tar failed")
    end

    local filename = slug .. "-" .. os.date("%Y%m%d-%H%M%S") .. ".luansite.tar.gz"
    resp:addheader("Content-Type", "application/gzip")
    resp:addheader("Content-Disposition", "attachment; filename=" .. filename)
    resp:reply(200, "OK", tar_data)
end

function M.upload_site(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id

    local body = req.body
    if not body or #body == 0 then return H.error_resp(resp, 400, "empty body") end

    local params = req.params or {}
    local override_slug = params.slug
    local override_name = params.name

    local tmp_path = TMP_DIR .. "/luan_site_upload_" .. tostring(user_id) .. "_" .. tostring(math.floor(utils.gettime() * 1000)) .. ".tar.gz"
    H.ensure_dir(TMP_DIR)
    local f = io.open(tmp_path, "wb")
    if not f then return H.error_resp(resp, 500, "cannot write temp file") end
    f:write(body)
    f:close()

    local listing = H.run_shell("tar tzf " .. tmp_path .. " 2>/dev/null", {timeout = 120})
    if not listing or #listing == 0 then
        os.remove(tmp_path)
        return H.error_resp(resp, 400, "empty or invalid archive")
    end

    -- Detect top-level dir (single slug expected). Ignore macOS junk:
    -- AppleDouble (._name), __MACOSX, and .DS_Store.
    local function is_mac_junk(name)
        if not name or name == "" then return true end
        if name == "__MACOSX" or name == ".DS_Store" then return true end
        if name:sub(1, 2) == "._" then return true end
        return false
    end
    local top_dirs = {}
    for line in listing:gmatch("[^\n]+") do
        local clean = line:gsub("^%./", "")
        local top = clean:match("^([^/]+)")
        if top and not is_mac_junk(top) then top_dirs[top] = true end
    end
    local top_count = 0
    local archive_slug
    for d, _ in pairs(top_dirs) do
        top_count = top_count + 1
        archive_slug = d
    end
    if top_count == 0 then
        os.remove(tmp_path)
        return H.error_resp(resp, 400, "archive has no entries")
    end
    if top_count > 1 then
        os.remove(tmp_path)
        return H.error_resp(resp, 400, "archive must contain a single site directory")
    end

    -- Extract to a temp staging dir so we can read _site.json and validate slug.
    local stage_dir = "/tmp/luan_site_stage_" .. tostring(user_id) .. "_" .. tostring(math.floor(utils.gettime() * 1000))
    H.ensure_dir(stage_dir)
    local extract_ok = os.execute("COPYFILE_DISABLE=1 tar xzf " .. tmp_path .. " -C " .. stage_dir .. " 2>/dev/null")
    os.remove(tmp_path)
    if not extract_ok then
        os.execute("rm -rf " .. stage_dir)
        return H.error_resp(resp, 400, "extract failed")
    end

    -- Drop any AppleDouble / mac junk that may have been extracted alongside the site.
    os.execute("rm -rf " .. stage_dir .. "/__MACOSX " .. stage_dir .. "/._* " .. stage_dir .. "/.DS_Store 2>/dev/null")
    os.execute("find " .. stage_dir .. " -name '._*' -delete 2>/dev/null")
    os.execute("find " .. stage_dir .. " -name .DS_Store -delete 2>/dev/null")

    local stage_site = stage_dir .. "/" .. archive_slug
    local meta = {}
    local meta_file = stage_site .. "/_site.json"
    local mf = io.open(meta_file, "r")
    if mf then
        local content = mf:read("*a")
        mf:close()
        local ok2, parsed = pcall(json.decode, content)
        if ok2 and type(parsed) == "table" then meta = parsed end
        os.remove(meta_file)
    end

    local target_slug = override_slug
    if not target_slug or target_slug == "" then target_slug = meta.slug or archive_slug end
    if not H.valid_slug(target_slug) then
        os.execute("rm -rf " .. stage_dir)
        return H.error_resp(resp, 400, "invalid slug")
    end

    local target_name = override_name
    if not target_name or target_name == "" then target_name = meta.name or target_slug end

    local existing = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, target_slug)
    end)
    if existing then
        os.execute("rm -rf " .. stage_dir)
        return H.error_resp(resp, 409, "slug already exists")
    end

    H.ensure_dir(WORKSPACES)
    local ubase = WORKSPACES .. "/" .. tostring(user_id)
    H.ensure_dir(ubase)
    local final_path = ubase .. "/" .. target_slug
    if lfs.attributes(final_path) then
        os.execute("rm -rf " .. stage_dir)
        return H.error_resp(resp, 409, "workspace already exists")
    end

    -- Move the staged dir into place (rename across same fs is atomic).
    local rename_ok = os.rename(stage_site, final_path)
    if not rename_ok then
        -- Fallback: copy then delete (e.g. if /tmp is on a different fs).
        os.execute("cp -r " .. stage_site .. " " .. final_path)
        os.execute("rm -rf " .. stage_site)
    end
    os.execute("rm -rf " .. stage_dir)

    if not lfs.attributes(final_path) then
        return H.error_resp(resp, 500, "failed to install site")
    end

    H.ensure_shared(ubase, target_slug)

    local now = math.floor(utils.gettime())
    local site = ctxpool:safe(function(ctx)
        return ctx.site("new", {
            name = target_name,
            slug = target_slug,
            user_id = user_id,
            sort_order = next_sort_order(ctx, user_id),
            created_at = now,
            updated_at = now,
        })
    end)
    grant_default_git_access(target_slug)

    local svc = H.get_site_routes_service()
    if svc and svc.reload_site then svc.reload_site(user_id, target_slug) end
    local cron = M._get_cron_service and M._get_cron_service()
    if cron and cron.invalidate_jobs then cron.invalidate_jobs(user_id, target_slug) end

    H.json_resp(resp, {id = site.id, name = site.name, slug = site.slug}, 201)
end

---------------------------------------------------------------------------
-- Trash management
---------------------------------------------------------------------------

function M.trash_site(user_id, site)
    local slug = site.slug
    local ubase = WORKSPACES .. "/" .. tostring(user_id)
    local trash_dir = ubase .. "/.trash"
    H.ensure_dir(trash_dir)

    local target_name = slug
    if lfs.attributes(trash_dir .. "/" .. target_name) then
        local i = 1
        while lfs.attributes(trash_dir .. "/" .. slug .. "_" .. i) do
            i = i + 1
        end
        target_name = slug .. "_" .. i
    end

    -- Release chat DB handle/session before moving files, so an open SQLite
    -- fd does not keep serving the trashed conversation for this slug key.
    if M._stop_chat_session then M._stop_chat_session(user_id, slug) end

    local src = ubase .. "/" .. slug
    local dst = trash_dir .. "/" .. target_name
    if lfs.attributes(src) then
        os.rename(src, dst)
    else
        lfs.mkdir(dst)
    end

    local meta = {slug = slug, name = site.name, deleted_at = os.time()}
    local mf = io.open(dst .. "/.trash_meta.json", "w")
    if mf then mf:write(json.encode(meta)); mf:close() end

    local svc = H.get_site_routes_service()
    if svc and svc.unregister_all then svc.unregister_all(user_id, slug) end
    local cron = M._get_cron_service and M._get_cron_service()
    if cron and cron.invalidate_jobs then cron.invalidate_jobs(user_id, slug) end
    ctxpool:safe(function(ctx)
        ctx:delete("delete from site where id=?", site.id)
        -- Drop lifetime usage for this site (slug reuse should start clean).
        pcall(function()
            ctx.agent_token_usage("delete", "where user_id=? and slug=?", user_id, slug)
            ctx.agent_usage_summary("delete", "where user_id=? and slug=?", user_id, slug)
        end)
    end)

    if M._notify_site_deleted then M._notify_site_deleted(user_id, slug) end

    return target_name
end

function M.delete_site(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if not site then
        return H.error_resp(resp, 404, "site not found")
    end

    -- Proxy sites: no DOCROOT — hard delete site row + revoke binding.
    local RemoteHands = require "remote_hands"
    local kind = site.kind
    if type(kind) ~= "string" or kind == "" then kind = "local" end
    if RemoteHands.is_proxy_kind(kind) then
        local ok_del, err_del = RemoteHands.hard_delete_proxy_site(user_id, slug)
        if not ok_del then
            return H.error_resp(resp, 400, err_del or "delete proxy failed")
        end
        pcall(function()
            ctxpool:safe(function(ctx)
                ctx.agent_token_usage("delete", "where user_id=? and slug=?", user_id, slug)
                ctx.agent_usage_summary("delete", "where user_id=? and slug=?", user_id, slug)
            end)
        end)
        if M._notify_site_deleted then M._notify_site_deleted(user_id, slug) end
        if M._stop_chat_session then M._stop_chat_session(user_id, slug) end
        return H.json_resp(resp, {ok = true, hard_deleted = true, kind = "proxy"})
    end

    local target_name = M.trash_site(user_id, site)
    H.json_resp(resp, {ok = true, trash_name = target_name})
end

function M.list_trash(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local trash_dir = WORKSPACES .. "/" .. tostring(user.id) .. "/.trash"
    local items = {}
    local attr = lfs.attributes(trash_dir)
    if attr and attr.mode == "directory" then
        for entry in lfs.dir(trash_dir) do
            if entry ~= "." and entry ~= ".." then
                local meta_path = trash_dir .. "/" .. entry .. "/.trash_meta.json"
                local mf = io.open(meta_path, "r")
                if mf then
                    local content = mf:read("*a")
                    mf:close()
                    local ok, meta = pcall(json.decode, content)
                    if ok and meta then
                        meta.trash_name = entry
                        table.insert(items, meta)
                    end
                end
            end
        end
    end
    table.sort(items, function(a, b) return (a.deleted_at or 0) > (b.deleted_at or 0) end)
    H.json_resp(resp, {items = json.array(items)})
end

function M.restore_from_trash(req, resp, trash_name)
    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id
    local body = req.body
    local force = false
    if body and body ~= "" then
        local ok, data = pcall(json.decode, body)
        if not ok or not H.is_json_object(data) then
            return H.error_resp(resp, 400, "invalid json")
        end
        force = data.force == true
    end

    local trash_dir = WORKSPACES .. "/" .. tostring(user_id) .. "/.trash"
    local src = trash_dir .. "/" .. trash_name
    if not lfs.attributes(src) then
        return H.error_resp(resp, 404, "trash item not found")
    end

    local meta_path = src .. "/.trash_meta.json"
    local mf = io.open(meta_path, "r")
    if not mf then return H.error_resp(resp, 400, "missing trash metadata") end
    local content = mf:read("*a"); mf:close()
    local ok, meta = pcall(json.decode, content)
    if not ok or not meta or not meta.slug then
        return H.error_resp(resp, 400, "invalid trash metadata")
    end

    local slug = meta.slug
    local existing = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if existing then
        if not force then
            return H.error_resp(resp, 409, "slug '" .. slug .. "' already exists, use force=true to overwrite")
        end
        -- Drop in-memory chat handle/session before wiping the live workspace.
        if M._stop_chat_session then M._stop_chat_session(user_id, slug) end
        local svc = H.get_site_routes_service()
        if svc and svc.unregister_all then svc.unregister_all(user_id, slug) end
        local cron_svc = M._get_cron_service and M._get_cron_service()
        if cron_svc and cron_svc.invalidate_jobs then cron_svc.invalidate_jobs(user_id, slug) end
        ctxpool:safe(function(ctx)
            ctx:delete("delete from site where id=?", existing.id)
        end)
        local existing_dir = WORKSPACES .. "/" .. tostring(user_id) .. "/" .. slug
        if lfs.attributes(existing_dir) then H.rmdir_recursive(existing_dir) end
    end

    os.remove(meta_path)
    local ubase = WORKSPACES .. "/" .. tostring(user_id)
    local dst = ubase .. "/" .. slug
    os.rename(src, dst)

    local now = os.time()
    local site = ctxpool:safe(function(ctx)
        return ctx.site("new", {
            name = meta.name or slug,
            slug = slug,
            user_id = user_id,
            sort_order = next_sort_order(ctx, user_id),
            created_at = now,
            updated_at = now,
        })
    end)

    local svc = H.get_site_routes_service()
    if svc and svc.reload_site then svc.reload_site(user_id, slug) end

    H.json_resp(resp, {ok = true, slug = slug, site_id = site.id})
end

function M.purge_trash(req, resp, trash_name)
    local user = require_login(req, resp)
    if not user then return end
    local trash_dir = WORKSPACES .. "/" .. tostring(user.id) .. "/.trash"
    local target = trash_dir .. "/" .. trash_name
    if not lfs.attributes(target) then
        return H.error_resp(resp, 404, "trash item not found")
    end
    H.rmdir_recursive(target)
    H.json_resp(resp, {ok = true})
end

---------------------------------------------------------------------------
-- File operations
---------------------------------------------------------------------------

function M.list_files(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local sub_path = (req.params and req.params.path) or ""
    if sub_path ~= "" and not H.safe_path(sub_path) then
        return H.error_resp(resp, 400, "invalid path")
    end

    local ubase = WORKSPACES .. "/" .. tostring(user.id)
    H.ensure_shared(ubase, slug)
    local base = agent_tools.workspace_base(user.id, slug)
    manifest.ensure(base)
    local dir_path = sub_path == "" and base or (base .. "/" .. sub_path)

    local attr = lfs.attributes(dir_path)
    if not attr or attr.mode ~= "directory" then
        return H.error_resp(resp, 404, "directory not found")
    end

    local global_config = config_utils.read_global_config()
    local file_manager = global_config.file_manager or {}
    local show_dotfiles = file_manager.show_dotfiles == true
    local under_link = fs.path_under_symlink(base, dir_path)

    local entries = json.array()
    for name in lfs.dir(dir_path) do
        if name ~= "." and name ~= ".." then
            local full = dir_path .. "/" .. name
            local sattr = lfs.symlinkattributes(full)
            local is_link = sattr and sattr.mode == "link"
            if fs.list_entry_visible(name, {
                show_dotfiles = show_dotfiles,
                under_link = under_link,
                is_link = is_link,
            }) then
                local fattr = lfs.attributes(full)
                if fattr then
                    table.insert(entries, {
                        name = name,
                        is_dir = fattr.mode == "directory",
                        is_link = is_link and true or false,
                        size = fattr.size or 0,
                        modified = fattr.modification or 0,
                    })
                elseif is_link then
                    -- dangling symlink: still show it
                    table.insert(entries, {
                        name = name,
                        is_dir = false,
                        is_link = true,
                        size = 0,
                        modified = (sattr and sattr.modification) or 0,
                    })
                end
            end
        end
    end

    table.sort(entries, function(a, b)
        if a.is_dir ~= b.is_dir then return a.is_dir end
        return a.name < b.name
    end)

    H.json_resp(resp, entries)
end

-- GET /sites/:slug/files/:path/realpath
-- Returns the file's absolute on-disk path. For symlinks, also returns the
-- link's raw target so the UI can offer "copy original link path".
function M.get_file_realpath(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then
        return H.error_resp(resp, 400, "invalid path")
    end
    local full_path = agent_tools.workspace_base(user.id, slug) .. "/" .. file_path
    local sattr = lfs.symlinkattributes(full_path)
    if not sattr and not lfs.attributes(full_path) then
        return H.error_resp(resp, 404, "file not found")
    end
    local result = { path = full_path }
    if sattr and sattr.mode == "link" and type(sattr.target) == "string" and sattr.target ~= "" then
        result.link_target = sattr.target
    end
    H.json_resp(resp, result)
end

-- POST /sites/:slug/files/:path/reveal
-- Reveal a retained workspace file or directory in the macOS Finder.
function M.reveal_file(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then
        return H.error_resp(resp, 400, "invalid path")
    end
    local full_path = agent_tools.workspace_base(user.id, slug) .. "/" .. file_path
    if not lfs.symlinkattributes(full_path) and not lfs.attributes(full_path) then
        return H.error_resp(resp, 404, "file not found")
    end
    local process_manager = require "process_manager"
    local result, run_err = process_manager.run({
        command = {"/usr/bin/open", "-R", full_path},
        timeout = 10,
        capture_limit = 4096,
        capture_stderr = true,
    })
    if not result then
        return H.error_resp(resp, 500, run_err or "failed to reveal file")
    end
    if result.exit_code ~= 0 then
        return H.error_resp(resp, 500, result.stderr ~= "" and result.stderr or "Finder reveal failed")
    end
    H.json_resp(resp, {ok = true})
end

function M.create_file(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    if not body or #body == 0 then
        return H.error_resp(resp, 400, "empty body")
    end

    local path, file_content, is_dir, is_link, link_target, no_overwrite
    local ct = H.get_content_type(req)
    if ct:find("multipart/form%-data") then
        local mp = H.parse_multipart(req)
        if not mp or not mp.file_data then return H.error_resp(resp, 400, "no file in upload") end
        path = mp.fields.path or mp.filename
        file_content = mp.file_data
        no_overwrite = mp.fields.no_overwrite == "1"
    else
        local ok, data = pcall(json.decode, body)
        if not ok or not H.is_json_object(data) then
            return H.error_resp(resp, 400, "invalid json")
        end
        path = data.path
        file_content = data.content or ""
        is_dir = data.is_dir
        is_link = data.is_link
        link_target = data.target
        no_overwrite = data.no_overwrite
    end

    if not H.safe_path(path) then
        return H.error_resp(resp, 400, "invalid path")
    end

    -- Root-only: symlink a host file or directory into the workspace (bypasses sandbox for that path).
    if is_link then
        if not user or user.role ~= "root" then
            return H.error_resp(resp, 403, "root required")
        end
        if type(link_target) ~= "string" or link_target == "" then
            return H.error_resp(resp, 400, "target required")
        end
        if link_target:sub(1, 1) ~= "/" then
            return H.error_resp(resp, 400, "target must be an absolute path")
        end
        if link_target:find("%.%./") or link_target:find("/%.%.") or link_target:match("%.%.$") then
            return H.error_resp(resp, 400, "invalid target path")
        end
        local tattr = lfs.attributes(link_target)
        if not tattr then
            return H.error_resp(resp, 400, "target does not exist")
        end
        if tattr.mode ~= "directory" and tattr.mode ~= "file" then
            return H.error_resp(resp, 400, "target must be a file or directory")
        end

        local ws_base = agent_tools.workspace_base(user.id, slug)
        local full_path = ws_base .. "/" .. path
        if lfs.attributes(full_path) or lfs.symlinkattributes(full_path) then
            return H.error_resp(resp, 409, "path already exists")
        end
        H.ensure_parent_dirs(full_path)
        local ok_link, err_link = lfs.link(link_target, full_path, true)
        if not ok_link then
            return H.error_resp(resp, 500, "cannot create link: " .. tostring(err_link or "unknown"))
        end
        ai_skills.invalidate(ws_base, full_path)
        return H.json_resp(resp, {ok = true, path = path, is_link = true, target = link_target}, 201)
    end

    local ws_base = agent_tools.workspace_base(user.id, slug)
    local full_path = ws_base .. "/" .. path

    if no_overwrite and not is_dir then
        if lfs.attributes(full_path, "mode") then
            local dir = path:match("^(.*/)") or ""
            local name = path:match("([^/]+)$")
            local base, ext = name:match("^(.+)(%.[^.]+)$")
            if not base then base, ext = name, "" end
            local i = 1
            while lfs.attributes(full_path, "mode") do
                path = dir .. base .. "_" .. i .. ext
                full_path = ws_base .. "/" .. path
                i = i + 1
            end
        end
    end

    H.ensure_parent_dirs(full_path)

    if is_dir then
        H.ensure_dir(full_path)
    else
        local f = io.open(full_path, "wb")
        if not f then
            return H.error_resp(resp, 500, "cannot create file")
        end
        f:write(file_content)
        f:close()

        if path:match("^handle/.*%.lua$") then
            local svc = H.get_site_routes_service()
            if svc and svc.register_handler then
                svc.register_handler(user.id, slug, path, file_content)
            end
        elseif path == ".env" then
            local svc = H.get_site_routes_service()
            if svc and svc.reload_site then
                svc.reload_site(user.id, slug)
            end
        elseif path == ".cron.json" then
            local cron = M._get_cron_service and M._get_cron_service()
            if cron and cron.invalidate_jobs then cron.invalidate_jobs(user.id, slug) end
        end
        local mod_name = path:match("^module/([%w_]+)%.lua$")
        if mod_name then
            local svc = H.get_site_routes_service()
            if svc and svc.invalidate_module then svc.invalidate_module(user.id, slug, mod_name) end
        end
    end

    ai_skills.invalidate(ws_base, full_path)
    H.json_resp(resp, {ok = true, path = path}, 201)
end

function M.read_file(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then
        return H.error_resp(resp, 400, "invalid path")
    end

    local full_path = agent_tools.workspace_base(user.id, slug) .. "/" .. file_path
    local attr = lfs.attributes(full_path)
    if not attr or attr.mode == "directory" then
        return H.error_resp(resp, 404, "file not found")
    end

    local raw = req.params and req.params.raw == "1"
    if raw then
        local f = io.open(full_path, "rb")
        if not f then return H.error_resp(resp, 404, "file not found") end
        local filename = file_path:match("([^/]+)$") or file_path
        local ext = (filename:match("%.([^%.]+)$") or ""):lower()
        -- Correct Content-Type so <img src="...?raw=1"> can render; keep attachment for downloads.
        local mime_map = {
            png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg",
            gif = "image/gif", webp = "image/webp", bmp = "image/bmp",
            ico = "image/x-icon", avif = "image/avif", svg = "image/svg+xml",
        }
        resp:addheader("Content-Type", mime_map[ext] or "application/octet-stream")
        resp:addheader("Content-Disposition", 'attachment; filename="' .. filename .. '"')
        resp:addheader("Content-Length", tostring(attr.size or 0))
        resp:reply_start(200, "OK")
        local ok = true
        while ok do
            local chunk = f:read(65536)
            if not chunk then break end
            ok = pcall(resp.reply_chunk, resp, chunk)
        end
        f:close()
        pcall(resp.reply_end, resp)
        return
    end

    local f = io.open(full_path, "rb")
    if not f then
        return H.error_resp(resp, 404, "file not found")
    end
    local content = f:read("*a")
    f:close()

    H.json_resp(resp, {path = file_path, content = content, size = #content})
end

function M.update_file(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then
        return H.error_resp(resp, 400, "invalid path")
    end

    local full_path = agent_tools.workspace_base(user.id, slug) .. "/" .. file_path
    local attr = lfs.attributes(full_path)
    if not attr then
        return H.error_resp(resp, 404, "file not found")
    end

    local body = req.body
    if not body then
        return H.error_resp(resp, 400, "empty body")
    end

    local content
    local ok, data = pcall(json.decode, body)
    if ok and type(data) == "table" and data.content ~= nil then
        content = data.content
    else
        content = body
    end

    local f = io.open(full_path, "wb")
    if not f then
        return H.error_resp(resp, 500, "cannot write file")
    end
    f:write(content)
    f:close()

    if file_path:match("^handle/.*%.lua$") then
        local svc = H.get_site_routes_service()
        if svc and svc.register_handler then
            svc.register_handler(user.id, slug, file_path, content)
        end
    elseif file_path == ".env" then
        local svc = H.get_site_routes_service()
        if svc and svc.reload_site then
            svc.reload_site(user.id, slug)
        end
    elseif file_path == ".cron.json" then
        local cron = M._get_cron_service and M._get_cron_service()
        if cron and cron.invalidate_jobs then cron.invalidate_jobs(user.id, slug) end
    end
    local mod_name = file_path:match("^module/([%w_]+)%.lua$")
    if mod_name then
        local svc = H.get_site_routes_service()
        if svc and svc.invalidate_module then svc.invalidate_module(user.id, slug, mod_name) end
    end

    ai_skills.invalidate(agent_tools.workspace_base(user.id, slug), full_path)
    H.json_resp(resp, {ok = true})
end

function M.clear_file_history(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    if not H.valid_slug(slug) then return H.error_resp(resp, 400, "invalid slug") end
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
    end)
    if not site then return H.error_resp(resp, 404, "site not found") end
    local base = agent_tools.workspace_base(user.id, slug)
    local ok, cleared = pcall(require("file_operation_history").clear, base)
    if not ok then return H.error_resp(resp, 500, "cannot clear file operation history") end
    return H.json_resp(resp, {ok=true, cleared=cleared})
end

function M.compact_database(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    if not H.valid_slug(slug) then return H.error_resp(resp, 400, "invalid slug") end
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
    end)
    if not site then return H.error_resp(resp, 404, "site not found") end
    local ch = require("chat_history").open_slug(agent_tools.workspace_base(user.id, slug))
    -- User-requested maintenance only; never vacuum the database on normal opens.
    local ok = pcall(function()
        assert(ch.db:exec("VACUUM") == require("sqlite_compat").OK)
        assert(require("sqlite_compat").wal_checkpoint(ch.db, "TRUNCATE") == require("sqlite_compat").OK)
    end)
    ch:close()
    if not ok then return H.error_resp(resp, 500, "cannot compact database") end
    return H.json_resp(resp, {ok=true})
end

function M.clear_trash(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local base = agent_tools.workspace_base(user.id, slug)
    local trash_dir = base .. "/.trash"
    local attr = lfs.attributes(trash_dir)
    if not attr then
        return H.json_resp(resp, {ok = true, cleared = 0})
    end
    if attr.mode ~= "directory" then
        return H.error_resp(resp, 500, "recycle bin is not a directory")
    end
    local cleared = 0
    for item in lfs.dir(trash_dir) do
        if item ~= "." and item ~= ".." then
            local target = trash_dir .. "/" .. item
            local sattr = lfs.symlinkattributes(target)
            local child = lfs.attributes(target)
            if sattr and sattr.mode == "link" then
                local ok_rm, err_rm = os.remove(target)
                if not ok_rm then return H.error_resp(resp, 500, "cannot clear recycle bin: " .. tostring(err_rm)) end
            elseif child and child.mode == "directory" then
                H.rmdir_recursive(target)
            else
                local ok_rm, err_rm = os.remove(target)
                if not ok_rm then return H.error_resp(resp, 500, "cannot clear recycle bin: " .. tostring(err_rm)) end
            end
            cleared = cleared + 1
        end
    end
    H.json_resp(resp, {ok = true, cleared = cleared})
end

function M.delete_file(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then
        return H.error_resp(resp, 400, "invalid path")
    end
    if file_path == ".trash" or file_path:match("^%.trash/") then
        return H.error_resp(resp, 400, "cannot delete files inside .trash; use Empty Recycle Bin")
    end

    local base = agent_tools.workspace_base(user.id, slug)
    local full_path = base .. "/" .. file_path
    local sattr = lfs.symlinkattributes(full_path)
    local attr = lfs.attributes(full_path)
    if not sattr and not attr then
        return H.error_resp(resp, 404, "file not found")
    end

    local trash_dir = base .. "/.trash"
    H.ensure_dir(trash_dir)
    local name = file_path:match("([^/]+)$") or "item"
    local stem, ext = name:match("^(.+)(%.[^.]+)$")
    if not stem then stem, ext = name, "" end
    local recycle_name = stem .. ext
    local index = 1
    while lfs.attributes(trash_dir .. "/" .. recycle_name)
        or lfs.symlinkattributes(trash_dir .. "/" .. recycle_name) do
        recycle_name = stem .. "_" .. index .. ext
        index = index + 1
    end
    local destination = trash_dir .. "/" .. recycle_name

    if file_path:match("^handle/.*%.lua$") then
        local svc = H.get_site_routes_service()
        if svc and svc.unregister_handler then
            svc.unregister_handler(user.id, slug, file_path)
        end
    end

    local ok_move, err_move = os.rename(full_path, destination)
    if not ok_move then
        return H.error_resp(resp, 500, "cannot move to recycle bin: " .. tostring(err_move or "unknown"))
    end

    local svc = H.get_site_routes_service()
    if file_path == ".env" and svc and svc.reload_site then svc.reload_site(user.id, slug) end
    if file_path == ".cron.json" then
        local cron = M._get_cron_service and M._get_cron_service()
        if cron and cron.invalidate_jobs then cron.invalidate_jobs(user.id, slug) end
    end

    ai_skills.invalidate(base, full_path)
    H.json_resp(resp, {ok = true, recycled = true, path = file_path,
        recycle_path = ".trash/" .. recycle_name,
        message = "moved to recycle bin: .trash/" .. recycle_name})
end

function M.preview_extract_file(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then return H.error_resp(resp, 400, "invalid path") end
    local target = "current"
    if req.body and #req.body > 0 then
        local ok_json, data = pcall(json.decode, req.body)
        if not ok_json or not H.is_json_object(data) then return H.error_resp(resp, 400, "invalid json") end
        target = data.target or "current"
        if target ~= "current" and target ~= "subdir" then return H.error_resp(resp, 400, "invalid extract target") end
    end
    local base = agent_tools.workspace_base(user.id, slug)
    local full_path = base .. "/" .. file_path
    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then return H.error_resp(resp, 404, "file not found") end
    local dir, name = file_path:match("^(.+)/([^/]+)$")
    if not dir then name = file_path end
    local target_dir = dir and (base .. "/" .. dir) or base
    if target == "subdir" then
        local stem = name:gsub("%.[^%.]+$", "")
        if name:lower():match("%.tar%.gz$") then stem = name:sub(1, #name - #".tar.gz")
        elseif name:lower():match("%.tgz$") then stem = name:sub(1, #name - #".tgz") end
        if stem == "" or not H.safe_path(stem) then return H.error_resp(resp, 400, "invalid extract directory") end
        local candidate, i = stem, 1
        while lfs.attributes(target_dir .. "/" .. candidate, "mode") or lfs.symlinkattributes(target_dir .. "/" .. candidate) do
            candidate, i = stem .. "_" .. tostring(i), i + 1
        end
        target_dir = target_dir .. "/" .. candidate
    end
    local entries, list_err = archive.list(file_path, full_path)
    if not entries then return H.error_resp(resp, 400, "cannot inspect archive: " .. tostring(list_err)) end
    local conflicts = json.array()
    for _, entry in ipairs(entries) do
        local path = target_dir .. "/" .. entry.path
        if lfs.attributes(path, "mode") or lfs.symlinkattributes(path) then
            conflicts[#conflicts + 1] = entry.path
        end
    end
    H.json_resp(resp, {ok = true, target = target, directory = target == "subdir" and target_dir or nil, conflicts = conflicts, has_conflicts = #conflicts > 0})
end

function M.extract_file(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then
        return H.error_resp(resp, 400, "invalid path")
    end
    local target, overwrite = "current", false
    if req.body and #req.body > 0 then
        local ok_json, data = pcall(json.decode, req.body)
        if not ok_json or not H.is_json_object(data) then
            return H.error_resp(resp, 400, "invalid json")
        end
        target = data.target or "current"
        overwrite = data.overwrite == true
        if target ~= "current" and target ~= "subdir" then
            return H.error_resp(resp, 400, "invalid extract target")
        end
    end
    local base = agent_tools.workspace_base(user.id, slug)
    local full_path = base .. "/" .. file_path
    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then
        return H.error_resp(resp, 404, "file not found")
    end
    local dir, name = file_path:match("^(.+)/([^/]+)$")
    if not dir then name = file_path end
    local target_dir = dir and (base .. "/" .. dir) or base
    if target == "subdir" then
        local stem = name:gsub("%.[^%.]+$", "")
        if name:lower():match("%.tar%.gz$") then
            stem = name:sub(1, #name - #".tar.gz")
        elseif name:lower():match("%.tgz$") then
            stem = name:sub(1, #name - #".tgz")
        end
        if stem == "" or not H.safe_path(stem) then
            return H.error_resp(resp, 400, "invalid extract directory")
        end
        local candidate = stem
        local i = 1
        while lfs.attributes(target_dir .. "/" .. candidate, "mode") or lfs.symlinkattributes(target_dir .. "/" .. candidate) do
            candidate = stem .. "_" .. tostring(i)
            i = i + 1
        end
        target_dir = target_dir .. "/" .. candidate
        H.ensure_dir(target_dir)
    elseif not overwrite then
        local entries, list_err = archive.list(file_path, full_path)
        if not entries then return H.error_resp(resp, 400, "cannot inspect archive: " .. tostring(list_err)) end
        local conflicts = json.array()
        for _, entry in ipairs(entries) do
            local candidate_path = target_dir .. "/" .. entry.path
            if lfs.attributes(candidate_path, "mode") or lfs.symlinkattributes(candidate_path) then
                conflicts[#conflicts + 1] = entry.path
            end
        end
        if #conflicts > 0 then
            H.json_resp(resp, {error = "archive conflicts", conflicts = conflicts}, 409)
            return
        end
    end
    local ok2, res, err3 = pcall(archive.extract, file_path, full_path, target_dir)
    if not ok2 then
        return H.error_resp(resp, 500, "extract failed: " .. tostring(res):sub(1, 500))
    end
    if res == nil then
        return H.error_resp(resp, 500, "extract failed: " .. tostring(err3 or "unknown error"):sub(1, 500))
    end
    H.json_resp(resp, {ok = true, target = target, directory = target == "subdir" and target_dir or nil})
end

function M.rename_file(req, resp, slug, file_path)
    local user = require_login(req, resp)
    if not user then return end
    if not H.safe_path(file_path) then
        return H.error_resp(resp, 400, "invalid path")
    end
    local body = req.body
    if not body or #body == 0 then
        return H.error_resp(resp, 400, "empty body")
    end
    local ok, data = pcall(json.decode, body)
    if not ok or not H.is_json_object(data) then
        return H.error_resp(resp, 400, "invalid json")
    end
    local new_path = data.new_path
    if not new_path or new_path == "" then
        return H.error_resp(resp, 400, "new_path required")
    end
    if not H.safe_path(new_path) then
        return H.error_resp(resp, 400, "invalid new_path")
    end
    local base = agent_tools.workspace_base(user.id, slug)
    local old_full = base .. "/" .. file_path
    local new_full = base .. "/" .. new_path
    local attr = lfs.attributes(old_full)
    if not attr then
        return H.error_resp(resp, 404, "file not found")
    end
    if lfs.attributes(new_full) then
        return H.error_resp(resp, 409, "destination already exists")
    end
    H.ensure_parent_dirs(new_full)
    local ok2, err2 = os.rename(old_full, new_full)
    if not ok2 then
        return H.error_resp(resp, 500, "rename failed: " .. tostring(err2))
    end
    -- Handle side effects for handler/module/env/cron files
    local svc = H.get_site_routes_service()
    if file_path:match("^handle/.*%.lua$") then
        if svc and svc.unregister_handler then
            svc.unregister_handler(user.id, slug, file_path)
        end
    end
    if new_path:match("^handle/.*%.lua$") then
        if svc and svc.register_handler then
            local f = io.open(new_full, "r")
            if f then
                local content = f:read("*a")
                f:close()
                svc.register_handler(user.id, slug, new_path, content)
            end
        end
    end
    if file_path == ".env" or new_path == ".env" then
        if svc and svc.reload_site then svc.reload_site(user.id, slug) end
    end
    if file_path == ".cron.json" or new_path == ".cron.json" then
        local cron = M._get_cron_service and M._get_cron_service()
        if cron and cron.invalidate_jobs then cron.invalidate_jobs(user.id, slug) end
    end
    local old_mod = file_path:match("^module/([%w_]+)%.lua$")
    local new_mod = new_path:match("^module/([%w_]+)%.lua$")
    if old_mod or new_mod then
        if svc and svc.invalidate_module then
            svc.invalidate_module(user.id, slug, old_mod or new_mod)
        end
    end
    ai_skills.invalidate(base, old_full)
    ai_skills.invalidate(base, new_full)
    H.json_resp(resp, {ok = true, path = new_path})
end

---------------------------------------------------------------------------
-- Lifetime agent stats for a site (tokens, LLM cache, turns, tool calls)
---------------------------------------------------------------------------

-- O(1) tip read: agent_usage_summary row + unflushed buffer.
-- Bootstrap once from detail SUM or legacy .agent_stats.json when summary missing.
local function sum_agent_usage(user_id, slug)
    local pin, cout, cached, creation, fcalls, turns, calls, updated =
        0, 0, 0, 0, 0, 0, 0, nil
    local function add(row)
        if type(row) ~= "table" then return end
        pin = pin + (tonumber(row.prompt_tokens) or 0)
        cout = cout + (tonumber(row.completion_tokens) or 0)
        cached = cached + (tonumber(row.cached_tokens) or 0)
        creation = creation + (tonumber(row.cache_creation_tokens) or 0)
        fcalls = fcalls + (tonumber(row.function_calls) or 0)
        turns = turns + (tonumber(row.turns) or 0)
        calls = calls + (tonumber(row.call_count) or 0)
        local ts = tonumber(row.updated_at) or tonumber(row.created_at)
        if ts and (not updated or ts > updated) then updated = ts end
    end

    local has_summary = false
    pcall(function()
        ctxpool:safe(function(ctx)
            local row = ctx.agent_usage_summary("one",
                "where user_id=? and slug=?", user_id, slug)
            if row then
                has_summary = true
                add(row)
            end
        end)
    end)

    -- Bootstrap summary from detail log (or legacy file) once.
    if not has_summary then
        local boot = {
            prompt_tokens = 0,
            completion_tokens = 0,
            cached_tokens = 0,
            cache_creation_tokens = 0,
            function_calls = 0,
            turns = 0,
            call_count = 0,
            updated_at = os.time(),
        }
        local boot_from = nil
        pcall(function()
            ctxpool:safe(function(ctx)
                local rows = ctx:select(
                    "SELECT SUM(prompt_tokens) AS prompt_tokens, "
                        .. "SUM(completion_tokens) AS completion_tokens, "
                        .. "SUM(cached_tokens) AS cached_tokens, "
                        .. "SUM(cache_creation_tokens) AS cache_creation_tokens, "
                        .. "SUM(function_calls) AS function_calls, "
                        .. "SUM(turns) AS turns, "
                        .. "MAX(created_at) AS created_at, "
                        .. "COUNT(*) AS row_count "
                        .. "FROM agent_token_usage WHERE user_id=? AND slug=?",
                    user_id, slug
                )
                local r = rows and rows[1]
                if r and (tonumber(r.row_count) or 0) > 0 then
                    boot.prompt_tokens = tonumber(r.prompt_tokens) or 0
                    boot.completion_tokens = tonumber(r.completion_tokens) or 0
                    boot.cached_tokens = tonumber(r.cached_tokens) or 0
                    boot.cache_creation_tokens = tonumber(r.cache_creation_tokens) or 0
                    boot.function_calls = tonumber(r.function_calls) or 0
                    boot.turns = tonumber(r.turns) or 0
                    -- Approximate: detail rows with any tokens ≈ API calls.
                    boot.call_count = tonumber(r.row_count) or 0
                    boot.updated_at = tonumber(r.created_at) or os.time()
                    boot_from = "detail"
                end
            end)
        end)
        if not boot_from then
            local base = agent_tools.workspace_base(user_id, slug)
            if base then
                local legacy = H.read_json_file(base .. "/.agent_stats.json")
                if type(legacy) == "table" then
                    boot.prompt_tokens = tonumber(legacy.prompt_tokens) or 0
                    boot.completion_tokens = tonumber(legacy.completion_tokens) or 0
                    boot.cached_tokens = tonumber(legacy.cached_tokens) or 0
                    boot.cache_creation_tokens = tonumber(legacy.cache_creation_tokens) or 0
                    boot.function_calls = tonumber(legacy.function_calls) or 0
                    boot.turns = tonumber(legacy.turns) or 0
                    boot.updated_at = tonumber(legacy.updated_at) or os.time()
                    local seed_total = boot.prompt_tokens + boot.completion_tokens
                        + boot.cached_tokens + boot.cache_creation_tokens
                        + boot.turns + boot.function_calls
                    if seed_total > 0 then
                        boot_from = "legacy"
                        -- Also keep a detail seed row for audit continuity.
                        pcall(function()
                            ctxpool:safe(function(ctx)
                                ctx.agent_token_usage("new", {
                                    user_id = user_id,
                                    slug = slug,
                                    provider = "",
                                    model = "",
                                    prompt_tokens = boot.prompt_tokens,
                                    completion_tokens = boot.completion_tokens,
                                    cached_tokens = boot.cached_tokens,
                                    cache_creation_tokens = boot.cache_creation_tokens,
                                    function_calls = boot.function_calls,
                                    turns = boot.turns,
                                    created_at = boot.updated_at,
                                })
                            end)
                        end)
                    end
                end
            end
        end
        if boot_from then
            pcall(function()
                ctxpool:safe(function(ctx)
                    ctx.agent_usage_summary("new", {
                        user_id = user_id,
                        slug = slug,
                        prompt_tokens = boot.prompt_tokens,
                        completion_tokens = boot.completion_tokens,
                        cached_tokens = boot.cached_tokens,
                        cache_creation_tokens = boot.cache_creation_tokens,
                        function_calls = boot.function_calls,
                        turns = boot.turns,
                        call_count = boot.call_count,
                        updated_at = boot.updated_at,
                    })
                end)
            end)
            add(boot)
        end
    end

    -- Live buffer (not yet flushed to DB / summary).
    if type(M._get_agent_token_usage_buf) == "function" then
        local buf = M._get_agent_token_usage_buf()
        if type(buf) == "table" then
            for _, row in ipairs(buf) do
                if type(row) == "table"
                    and tonumber(row.user_id) == tonumber(user_id)
                    and row.slug == slug
                then
                    add(row)
                    local rpin = tonumber(row.prompt_tokens) or 0
                    local rcout = tonumber(row.completion_tokens) or 0
                    local rcached = tonumber(row.cached_tokens) or 0
                    local rcreation = tonumber(row.cache_creation_tokens) or 0
                    if rpin > 0 or rcout > 0 or rcached > 0 or rcreation > 0 then
                        calls = calls + 1
                    end
                end
            end
        end
    end

    return {
        prompt_tokens = pin,
        completion_tokens = cout,
        cached_tokens = cached,
        cache_creation_tokens = creation,
        function_calls = fcalls,
        turns = turns,
        call_count = calls,
        total_tokens = pin + cout,
        updated_at = updated,
    }
end

function M.get_agent_stats(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
    end)
    if not site then return H.error_resp(resp, 404, "site not found") end
    local stats = sum_agent_usage(user.id, slug)

    -- Per-model breakdown from detail table + live buffer. Model Pricing is keyed
    -- by model alone, so the Status UI must also merge the same model across providers.
    local model_map = {}
    local function add_to_model(model, row)
        local key = model or ""
        local m = model_map[key]
        if not m then
            m = {
                provider = "",
                model = model or "",
                prompt_tokens = 0,
                completion_tokens = 0,
                cached_tokens = 0,
                cache_creation_tokens = 0,
                function_calls = 0,
                turns = 0,
                call_count = 0,
            }
            model_map[key] = m
        end
        m.prompt_tokens = m.prompt_tokens + (tonumber(row.prompt_tokens) or 0)
        m.completion_tokens = m.completion_tokens + (tonumber(row.completion_tokens) or 0)
        m.cached_tokens = m.cached_tokens + (tonumber(row.cached_tokens) or 0)
        m.cache_creation_tokens = m.cache_creation_tokens + (tonumber(row.cache_creation_tokens) or 0)
        m.function_calls = m.function_calls + (tonumber(row.function_calls) or 0)
        m.turns = m.turns + (tonumber(row.turns) or 0)
        m.call_count = m.call_count + (tonumber(row.call_count) or 1)
    end

    local query_ok, query_result, query_err = pcall(function()
        return ctxpool:safe(function(ctx)
            local rows = ctx:select(
                "SELECT model, "
                    .. "SUM(prompt_tokens) AS prompt_tokens, "
                    .. "SUM(completion_tokens) AS completion_tokens, "
                    .. "SUM(cached_tokens) AS cached_tokens, "
                    .. "SUM(cache_creation_tokens) AS cache_creation_tokens, "
                    .. "SUM(function_calls) AS function_calls, "
                    .. "SUM(turns) AS turns, "
                    .. "COUNT(*) AS call_count "
                    .. "FROM agent_token_usage WHERE user_id=? AND slug=? "
                    .. "GROUP BY model",
                user.id, slug
            )
            if rows then
                for _, r in ipairs(rows) do
                    add_to_model(r.model, r)
                end
            end
        end)
    end)
    if not query_ok or query_err then
        local err = query_err or query_result
        print("[site_agent_stats] database query failed user_id=" .. tostring(user.id)
            .. " slug=" .. tostring(slug)
            .. " error=" .. tostring(err))
    end

    -- Include live buffer entries.
    if type(M._get_agent_token_usage_buf) == "function" then
        local buf = M._get_agent_token_usage_buf()
        if type(buf) == "table" then
            for _, row in ipairs(buf) do
                if type(row) == "table"
                    and tonumber(row.user_id) == tonumber(user.id)
                    and row.slug == slug
                then
                    add_to_model(row.model, row)
                end
            end
        end
    end

    -- Convert model_map to sorted array.
    local models = json.array()
    for _, m in pairs(model_map) do
        m.total_tokens = m.prompt_tokens + m.completion_tokens
        local estimated, currency = model_pricing.cost(m.provider, m.model, m)
        m.estimated_cost = estimated
        m.currency = currency or "USD"
        m.pricing_configured = estimated ~= nil
        table.insert(models, m)
    end
    table.sort(models, function(a, b) return a.total_tokens > b.total_tokens end)

    local has_priced_model = false
    local cost_sum = 0
    local currency = "USD"
    for _, item in ipairs(models) do
        if item.estimated_cost ~= nil then
            has_priced_model = true
            cost_sum = cost_sum + item.estimated_cost
            currency = item.currency or currency
        end
    end
    H.json_resp(resp, {
        ok = true,
        prompt_tokens = stats.prompt_tokens,
        completion_tokens = stats.completion_tokens,
        cached_tokens = stats.cached_tokens,
        cache_creation_tokens = stats.cache_creation_tokens,
        total_tokens = stats.total_tokens,
        estimated_cost = has_priced_model and cost_sum or nil,
        currency = currency,
        pricing_configured = has_priced_model,
        turns = stats.turns,
        function_calls = stats.function_calls,
        call_count = stats.call_count,
        updated_at = stats.updated_at,
        models = models,
    })
end

-- Delete one model's lifetime stats for one site and rebuild its aggregate summary.
function M.delete_agent_model_stats(req, resp, slug, model)
    local user = require_login(req, resp)
    if not user then return end
    if type(model) ~= "string" or model == "" then
        return H.error_resp(resp, 400, "model required")
    end
    local user_id = user.id
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if not site then return H.error_resp(resp, 404, "site not found") end

    if type(M._get_agent_token_usage_buf) == "function" then
        local buf = M._get_agent_token_usage_buf()
        if type(buf) == "table" then
            for i = #buf, 1, -1 do
                local row = buf[i]
                if type(row) == "table"
                    and tonumber(row.user_id) == tonumber(user_id)
                    and row.slug == slug
                    and tostring(row.model or "") == model
                then
                    table.remove(buf, i)
                end
            end
        end
    end

    ctxpool:safe(function(ctx)
        ctx.agent_token_usage("delete", "where user_id=? and slug=? and model=?", user_id, slug, model)
        ctx.agent_usage_summary("delete", "where user_id=? and slug=?", user_id, slug)
        local rows = ctx:select(
            "SELECT SUM(prompt_tokens) AS prompt_tokens, "
                .. "SUM(completion_tokens) AS completion_tokens, "
                .. "SUM(cached_tokens) AS cached_tokens, "
                .. "SUM(cache_creation_tokens) AS cache_creation_tokens, "
                .. "SUM(function_calls) AS function_calls, "
                .. "SUM(turns) AS turns, COUNT(*) AS call_count, "
                .. "MAX(created_at) AS updated_at FROM agent_token_usage "
                .. "WHERE user_id=? AND slug=?",
            user_id, slug
        )
        local row = rows and rows[1]
        if row and tonumber(row.call_count or 0) > 0 then
            ctx.agent_usage_summary("new", {
                user_id = user_id,
                slug = slug,
                prompt_tokens = tonumber(row.prompt_tokens) or 0,
                completion_tokens = tonumber(row.completion_tokens) or 0,
                cached_tokens = tonumber(row.cached_tokens) or 0,
                cache_creation_tokens = tonumber(row.cache_creation_tokens) or 0,
                function_calls = tonumber(row.function_calls) or 0,
                turns = tonumber(row.turns) or 0,
                call_count = tonumber(row.call_count) or 0,
                updated_at = tonumber(row.updated_at) or os.time(),
            })
        end
    end)

    H.json_resp(resp, {ok = true, model = model})
end

-- Reset lifetime stats for one site: detail + summary + pending buf + legacy file.
function M.reset_agent_stats(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    local user_id = user.id
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if not site then return H.error_resp(resp, 404, "site not found") end

    -- Drop unflushed rows for this site so they cannot re-inflate the tip.
    if type(M._get_agent_token_usage_buf) == "function" then
        local buf = M._get_agent_token_usage_buf()
        if type(buf) == "table" then
            for i = #buf, 1, -1 do
                local row = buf[i]
                if type(row) == "table"
                    and tonumber(row.user_id) == tonumber(user_id)
                    and row.slug == slug
                then
                    table.remove(buf, i)
                end
            end
        end
    end

    pcall(function()
        ctxpool:safe(function(ctx)
            ctx.agent_token_usage("delete", "where user_id=? and slug=?", user_id, slug)
            ctx.agent_usage_summary("delete", "where user_id=? and slug=?", user_id, slug)
        end)
    end)

    -- Prevent legacy bootstrap from re-seeding after reset.
    local base = agent_tools.workspace_base(user_id, slug)
    if base then
        pcall(os.remove, base .. "/.agent_stats.json")
    end

    H.json_resp(resp, {
        ok = true,
        prompt_tokens = 0,
        completion_tokens = 0,
        cached_tokens = 0,
        cache_creation_tokens = 0,
        total_tokens = 0,
        turns = 0,
        function_calls = 0,
        call_count = 0,
    })
end

return M
