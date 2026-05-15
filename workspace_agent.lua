local json = require "fan.json"
local lfs = require "lfs"
local ctxpool = require "ctxpool"
local utils = require "fan.utils"
local agent_tools = require "agent_tools"
local agent_target = require "agent_target"
local agent_task_dispatcher = require "agent_task_dispatcher"

local WORKSPACES = (documentRoot or "") .. "workspaces"

local utf8u = require "utf8_util"
local is_valid_utf8 = utf8u.is_valid_utf8
local sanitize_binary_field = utf8u.sanitize_binary_field

local fs = require "fs_utils"
local safe_path = fs.safe_path
local ensure_dir = fs.ensure_dir
local ensure_parent_dirs = fs.ensure_parent_dirs
local rmdir_recursive = fs.rmdir_recursive

local svc_utils = require "service_utils"
local get_site_routes_service = svc_utils.get_site_routes_service
local get_cron_service = svc_utils.get_cron_service

local providers_helper = require "providers_helper"
local extract_models = providers_helper.extract_models

local function valid_slug(slug)
    if not slug or #slug == 0 or #slug > 128 then return false end
    return slug:match("^[a-zA-Z0-9][a-zA-Z0-9_%-]*$") ~= nil
end

local function ensure_shared(ubase, slug)
    ensure_dir(ubase .. "/.shared")
    ensure_dir(ubase .. "/.shared/.skills")
    local local_skills = ubase .. "/" .. slug .. "/.skills"
    local local_link = lfs.symlinkattributes and lfs.symlinkattributes(local_skills)
    if local_link and local_link.mode == "link" then
        os.remove(local_skills)
    end
    ensure_dir(local_skills)
    local shared_path = ubase .. "/" .. slug .. "/.shared"
    if not lfs.attributes(shared_path) then
        lfs.link("../.shared", shared_path, true)
    end
end


local TOOLS = {
    {type = "function", ["function"] = {name = "list_sites", description = "List all sites with their slug, name, creation time, and each site's manifest/MANIFEST.md content in the 'manifest' field.", parameters = {type = "object", properties = json.object()}}},
    {type = "function", ["function"] = {name = "create_site", description = "Create a new site. Returns the created site info.", parameters = {type = "object", properties = {name = {type = "string", description = "display name for the site"}, slug = {type = "string", description = "URL slug (optional, auto-generated if not provided)"}}, required = {"name"}}}},
    {type = "function", ["function"] = {name = "delete_site", description = "Delete one or more sites by slug. Moves to recycle bin (recoverable via admin UI). Pass slug for one site or slugs array for multiple.", parameters = {type = "object", properties = {slug = {type = "string", description = "single site slug to delete"}, slugs = {type = "array", items = {type = "string"}, description = "multiple site slugs to delete at once"}}}}},
    {type = "function", ["function"] = {name = "read_site_manifest", description = "Read a file from a site's manifest/ directory. Defaults to MANIFEST.md (the index of the site's capabilities). ONLY for reading manifest documentation — never use for data exchange.", parameters = {type = "object", properties = {slug = {type = "string", description = "site slug"}, path = {type = "string", description = "file path relative to manifest/ (default: MANIFEST.md)"}}, required = {"slug"}}}},
    {type = "function", ["function"] = {name = "list_providers", description = "List available AI providers. Returns provider names that can be used with dispatch_agent_task's provider parameter.", parameters = {type = "object", properties = json.object()}}},
    {type = "function", ["function"] = {name = "dispatch_agent_task", description = "Send a prompt to a site's AI agent asynchronously. Returns immediately with a task_id. You will be notified automatically when the task completes. IMPORTANT: After dispatching, you know NOTHING about the outcome — do not describe, summarize, or assume any results. Only report results after receiving the [task_notification].", parameters = {type = "object", properties = {slug = {type = "string", description = "target site slug"}, prompt = {type = "string", description = "instruction/prompt for the site agent"}, clear = {type = "boolean", description = "clear the agent's conversation history before running (start fresh)"}, provider = {type = "string", description = "AI provider name to use (from list_providers). Omit to use default."}}, required = {"slug", "prompt"}}}},
    {type = "function", ["function"] = {name = "get_task_status", description = "Check the status of dispatched agent tasks. Cannot be called consecutively for the same running task — wait for the automatic completion notification instead.", parameters = {type = "object", properties = {task_id = {type = "string", description = "specific task_id to check (omit for all tasks)"}}}}},
    {type = "function", ["function"] = {name = "cancel_task", description = "Cancel one or more running dispatched tasks. Pass task_id for one or task_ids array for multiple.", parameters = {type = "object", properties = {task_id = {type = "string", description = "single task_id to cancel"}, task_ids = {type = "array", items = {type = "string"}, description = "multiple task_ids to cancel at once"}}}}},
    {type = "function", ["function"] = {name = "open_page", description = "RETIRED. Workspace iframe placements are disabled. Use place_widget; embed pages via widget body type=webview.", parameters = {type = "object", properties = {slug = {type = "string"}, path = {type = "string"}, title = {type = "string"}, layout = {type = "object"}}, required = {"slug", "path"}}}},
    {type = "function", ["function"] = {name = "place_widget", description = "Pin a persistent Chat UI widget onto the workspace canvas. Pass source_slug (owning site) + widget_id. Widget stays in that site's .chat.db (not copied to WA). The workspace is synchronized automatically after success; no separate refresh command is needed. Call get_workspace only when you need to verify current placements. Default placement id is p:{source_slug}:{widget_id}. Closing removes the pin only.", parameters = {type = "object", properties = {widget_id = {type = "string", description = "persistent widget id"}, id = {type = "string", description = "alias of widget_id"}, source_slug = {type = "string", description = "site slug that owns the widget (default __workspace_agent__)"}, slug = {type = "string", description = "alias of source_slug"}, placement_id = {type = "string", description = "optional placement id"}, title = {type = "string"}, layout = {type = "object", description = "{x,y,width,height,z,unit,transform} percentages preferred"}, pinned = {type = "boolean", description = "default true"}, ui = {type = "object", description = "optional Chat UI seed for client mount"}}, required = {"widget_id"}}}},
    {type = "function", ["function"] = {name = "close_page", description = "Close/unpin one or more workspace widget placements (does not delete persistent widgets). Prefer placement id/ids from get_workspace; or pass widget_id + source_slug to unpin by persistent identity.", parameters = {type = "object", properties = {id = {type = "string", description = "placement id"}, ids = {type = "array", items = {type = "string"}, description = "placement ids"}, widget_id = {type = "string", description = "persistent widget id — unpin all matching placements"}, source_slug = {type = "string", description = "with widget_id: owning site slug filter"}, slug = {type = "string", description = "alias of source_slug"}}}}},
    {type = "function", ["function"] = {name = "close_placement", description = "Alias of close_page: remove placement(s) from the canvas without deleting widgets. Accepts id/ids or widget_id+source_slug.", parameters = {type = "object", properties = {id = {type = "string"}, ids = {type = "array", items = {type = "string"}}, widget_id = {type = "string"}, source_slug = {type = "string"}, slug = {type = "string"}}}}},
    {type = "function", ["function"] = {name = "reload_page", description = "Re-hydrate widget placement(s) from the owning site store and remount runtime.", parameters = {type = "object", properties = {id = {type = "string"}, ids = {type = "array", items = {type = "string"}}}}}},
    {type = "function", ["function"] = {name = "set_layout", description = "Set position/size of workspace widget placements. Pass placements (or legacy frames) array of {id,x,y,width,height,z?,unit?,transform?}. transform is full CSS transform (e.g. rotateY(12deg)); animate defaults true (transition left/top/size/transform).", parameters = {type = "object", properties = {frames = {type = "array", items = {type = "object", properties = {id = {type = "string"}, x = {type = "number"}, y = {type = "number"}, width = {type = "number"}, height = {type = "number"}, z = {type = "number"}, unit = {type = "string"}, transform = {type = "string"}}, required = {"id", "x", "y", "width", "height"}}, description = "legacy name; same as placements"}, placements = {type = "array", items = {type = "object"}, description = "alias of frames"}, animate = {type = "boolean", description = "animate transition (default true)"}}, required = json.array()}}},
    {type = "function", ["function"] = {name = "get_workspace", description = "Get workspace canvas state: placements (kind=widget with source_slug, widget_id, layout), layout_locked, and dispatched tasks. Call before place_widget/set_layout/close.", parameters = {type = "object", properties = json.object()}}},
    {type = "function", ["function"] = {name = "exec_js", description = "RETIRED with workspace iframes. Use widget runtime or admin site preview instead.", parameters = {type = "object", properties = {id = {type = "string"}, code = {type = "string"}}, required = {"id", "code"}}}},
    {type = "function", ["function"] = {name = "get_console_logs", description = "RETIRED with workspace iframes.", parameters = {type = "object", properties = {id = {type = "string"}, clear = {type = "boolean"}}, required = {"id"}}}},
    {type = "function", ["function"] = {name = "lock_layout", description = "Lock the workspace layout. Prevents widgets from being moved or resized by the user.", parameters = {type = "object", properties = json.object()}}},
    {type = "function", ["function"] = {name = "unlock_layout", description = "Unlock the workspace layout. Allows widgets to be moved and resized.", parameters = {type = "object", properties = json.object()}}},
    {type = "function", ["function"] = {name = "set_background", description = "Set the workspace background. Type 'default' resets to default, 'color' sets a solid color, 'image' sets a background image. For image type, image_url can be a .shared/ path (e.g. '.shared/photo.jpg') — the file will be moved to assets and served via HTTP (no longer available in .shared after this).", parameters = {type = "object", properties = {type = {type = "string", description = "'default', 'color', or 'image'"}, color = {type = "string", description = "hex color e.g. '#1e1e2e' (for type=color)"}, opacity = {type = "number", description = "opacity 0-100 (default 100)"}, image_url = {type = "string", description = "image URL or .shared/ path e.g. '.shared/bg.jpg' (for type=image)"}, fill = {type = "string", description = "image fill mode: 'cover', 'contain', 'stretch', 'repeat' (default 'cover')"}}, required = {"type"}}}},
    {type = "function", ["function"] = {name = "get_site_logs", description = "Get server-side logs for a site (errors, 404s, runtime issues). Useful for debugging.", parameters = {type = "object", properties = {slug = {type = "string", description = "site slug"}, count = {type = "number", description = "number of log entries to return (default 30)"}}, required = {"slug"}}}},
    {type = "function", ["function"] = {name = "read_file", description = "Read a file from a site's workspace. Supports line range with from_line/to_line (1-based). Returns lines with line numbers.", parameters = {type = "object", properties = {slug = {type = "string", description = "site slug"}, path = {type = "string", description = "file path relative to site workspace root"}, from_line = {type = "integer", description = "start line number (1-based, inclusive)"}, to_line = {type = "integer", description = "end line number (1-based, inclusive)"}}, required = {"slug", "path"}}}},
    {type = "function", ["function"] = {name = "list_shared", description = "List files in the shared directory (.shared). This directory is accessible by all site agents via symlink.", parameters = {type = "object", properties = {path = {type = "string", description = "subdirectory path relative to .shared root (empty for root)"}}}}},
    {type = "function", ["function"] = {name = "read_shared_file", description = "Read a file from the shared directory (.shared).", parameters = {type = "object", properties = {path = {type = "string", description = "file path relative to .shared root"}}, required = {"path"}}}},
    {type = "function", ["function"] = {name = "write_shared_file", description = "Write a file to the shared directory (.shared). Creates parent directories as needed.", parameters = {type = "object", properties = {path = {type = "string", description = "file path relative to .shared root"}, content = {type = "string", description = "file content"}}, required = {"path", "content"}}}},
    {type = "function", ["function"] = {name = "memory", description = "Workspace memory is expensive because every entry is injected into future prompts. Store only short, high-value facts that must survive across sessions; content must be no more than 128 Unicode characters. Total stored memory is checked against 1% of provider context length for panel content writes; over-budget writes require compressing and confirming the replacement, while prompt injection does not automatically omit or truncate entries. Do not store current plans, TODOs, progress, test/debug notes, detailed designs, specs, changelogs, or information already in files/docs/manifest. Put detailed content in files and store at most a short file reference. Use todo for current-session tracking; when uncertain, do not write memory.", parameters = {type = "object", properties = {action = {type = "string", description = "list, search, get, add, update, or delete"}, id = {type = "string"}, key = {type = "string"}, q = {type = "string"}, category = {type = "string"}, tag = {type = "string"}, tags = {type = "array", items = {type = "string"}}, content = {type = "string", description = "short memory text; maximum 128 Unicode characters"}, importance = {type = "integer"}, limit = {type = "integer"}, offset = {type = "integer"}}, required = {"action"}}}},
    -- Chat UI persistent widgets (CRUD on owning site db; optional pin to canvas)
    {type = "function", ["function"] = {name = "widget", description = "Persistent Chat UI widget CRUD + discovery. action=states|list|catalog|get|save|restore|delete. Pass slug/source_slug to target a site's .chat.db (default __workspace_agent__). catalog lists all sites' widgets (+placed). save is a complete replacement: body is required and must be a direct Chat UI component node whose type is one of vbox,hbox,grid,scroll,divider,spacer,label,text,markdown,badge,code,icon,image,video,progress,kv,list,table,tabs,button,button_group,link,webview,chart,textfield,textarea,select,checkbox,date; do not nest a full UI envelope inside body. strip, model, and runtime/runtime_ref are separate fields; omitted optional fields clear stored values. save/restore with target=workspace pins (no copy into WA db). delete removes persistent widget and cascades unpin.", parameters = {type = "object", properties = {action = {type = "string", description = "states, list, catalog, get, save, restore, or delete"}, card_ids = {type = "array", items = {type = "string"}}, id = {type = "string"}, widget_id = {type = "string"}, slug = {type = "string", description = "owning site slug for list/get/save/delete/restore"}, source_slug = {type = "string", description = "alias of slug"}, target = {type = "string", description = "restore/save: workspace to pin"}, placement_id = {type = "string"}, layout = {type = "object"}, title = {type = "string"}, q = {type = "string"}, limit = {type = "integer"}, offset = {type = "integer"}, per_site = {type = "integer", description = "catalog: max widgets per site"}, strip = {type = "object"}, body = {type = "object", description = "Required for save. Direct Chat UI component node with a supported type; not a complete envelope."}, model = {type = "object"}, runtime_ref = {type = "string"}, runtime = {type = "string", description = "alias of runtime_ref"}}, required = {"action"}}}},
}

-- Ensure all tool schemas have a typed `required` array (OpenAI requires it)
for _, tool in ipairs(TOOLS) do
    local fn = tool["function"]
    if fn and fn.parameters then
        if type(fn.parameters.required) == "table" then
            fn.parameters.required = json.array(fn.parameters.required)
        else
            fn.parameters.required = json.array()
        end
        if type(fn.parameters.properties) ~= "table" then
            fn.parameters.properties = json.object()
        end
    end
end

local function user_workspace_base(user_id)
    if user_id and user_id ~= 0 then
        return WORKSPACES .. "/" .. tostring(user_id)
    end
    return WORKSPACES
end

local function execute_tool(name, args, session)
    local user_id = session.user_id or 0

    if name == "list_sites" then
        local result = agent_target.list(user_id)
        for _, item in ipairs(result) do
            local content, err = agent_target.read_manifest(user_id, item.slug, "MANIFEST.md")
            if content then
                item.manifest = content
                item.manifest_path = "manifest/MANIFEST.md"
            else
                item.manifest = ""
                item.manifest_error = err
                item.manifest_path = "manifest/MANIFEST.md"
            end
        end
        return json.encode(result)

    elseif name == "create_site" then
        local actor = ctxpool:safe(function(ctx)
            return ctx.user("one", "where id=?", user_id)
        end)
        if not actor or (actor.role ~= "admin" and actor.role ~= "root") then
            return json.encode({error = "admin required"})
        end
        local site_name = args.name
        if not site_name or #site_name == 0 then
            return json.encode({error = "name is required"})
        end
        local slug = args.slug
        if not slug or #slug == 0 then
            slug = string.format("%08x", math.floor(utils.gettime() * 1000) % 0xFFFFFFFF)
        end
        if not valid_slug(slug) then
            return json.encode({error = "invalid slug format"})
        end
        if slug == "__workspace_agent__" or (type(slug) == "string" and slug:match("^__") and slug:match("__$")) then
            return json.encode({error = "reserved slug"})
        end
        local existing = ctxpool:safe(function(ctx)
            return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
        end)
        if existing then
            return json.encode({error = "slug already exists"})
        end
        ensure_dir(WORKSPACES)
        local ubase = user_workspace_base(user_id)
        ensure_dir(ubase)
        local wp = ubase .. "/" .. slug
        ensure_dir(wp)
        ensure_dir(wp .. "/handle")
        ensure_dir(wp .. "/static")
        ensure_dir(wp .. "/module")
        ensure_dir(wp .. "/manifest")
        ensure_shared(ubase, slug)
        local env_file = wp .. "/.env"
        local f = io.open(env_file, "w")
        if f then
            f:write("INDEX_PAGE=index.html\nCACHE_STATIC=0\n")
            f:close()
        end
        local manifest_file = wp .. "/manifest/MANIFEST.md"
        local mf = io.open(manifest_file, "w")
        if mf then
            mf:write("# " .. site_name .. "\n\nNo manifest documented yet. You must maintain this file — update it whenever features are added, modified, or removed.\n")
            mf:close()
        end
        local cron = get_cron_service()
        if cron and cron.write_jobs then cron.write_jobs(user_id, slug, {}) end
        local now = math.floor(utils.gettime())
        local site = ctxpool:safe(function(ctx)
            local max_so = 0
            local rows = ctx.site("list", "where user_id=?", user_id) or {}
            for _, s in ipairs(rows) do
                local so = tonumber(s.sort_order) or 0
                if so > max_so then max_so = so end
            end
            return ctx.site("new", {
                name = site_name,
                slug = slug,
                user_id = user_id,
                sort_order = max_so + 1,
                created_at = now,
                updated_at = now,
            })
        end)
        return json.encode({ok = true, id = site.id, name = site.name, slug = site.slug})

    elseif name == "delete_site" then
        local slug_list = args.slugs or (args.slug and {args.slug})
        if not slug_list or #slug_list == 0 then
            return json.encode({error = "slug or slugs required"})
        end
        local ubase = user_workspace_base(user_id)
        local trash_dir = ubase .. "/.trash"
        ensure_dir(trash_dir)
        local deleted = json.array()
        local errors = json.array()
        for _, slug in ipairs(slug_list) do
            if not valid_slug(slug) then
                table.insert(errors, {slug = slug, error = "invalid slug"})
            else
                local site = ctxpool:safe(function(ctx)
                    return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
                end)
                if not site then
                    table.insert(errors, {slug = slug, error = "site not found"})
                else
                    -- Stop agent + release chat cache before moving workspace into trash.
                    if session.stop_slug_agent then session.stop_slug_agent(slug) end
                    for _, t in pairs(session.pending_tasks) do
                        if t.slug == slug and t.status == "running" then t.cancelled = true end
                    end
                    local target_name = slug
                    if lfs.attributes(trash_dir .. "/" .. target_name) then
                        local i = 1
                        while lfs.attributes(trash_dir .. "/" .. slug .. "_" .. i) do i = i + 1 end
                        target_name = slug .. "_" .. i
                    end
                    local src = ubase .. "/" .. slug
                    local dst = trash_dir .. "/" .. target_name
                    if lfs.attributes(src) then os.rename(src, dst) else lfs.mkdir(dst) end
                    local meta = {slug = slug, name = site.name, deleted_at = os.time()}
                    local mf = io.open(dst .. "/.trash_meta.json", "w")
                    if mf then mf:write(json.encode(meta)); mf:close() end
                    local svc = get_site_routes_service()
                    if svc and svc.unregister_all then svc.unregister_all(user_id, slug) end
                    local cron = get_cron_service()
                    if cron and cron.invalidate_jobs then cron.invalidate_jobs(user_id, slug) end
                    ctxpool:safe(function(ctx) ctx:delete("delete from site where id=?", site.id) end)
                    if session.notify_site_deleted then session.notify_site_deleted(slug) end
                    table.insert(deleted, {slug = slug, trash_name = target_name})
                end
            end
        end
        return json.encode({ok = #deleted > 0, deleted = deleted, errors = errors,
            note = #deleted > 0 and "Close open pages for deleted sites using close_page." or nil})

    elseif name == "read_site_manifest" then
        -- Shared handler: same-owner check + manifest/ only.
        return agent_tools.execute_tool("__workspace_agent__", "read_site_manifest", args or {}, {
            user_id = user_id,
        })

    elseif name == "widget" then
        -- Same tool as site agent; storage under user workspace via __workspace_agent__ slug.
        return agent_tools.execute_tool("__workspace_agent__", name, args or {}, { user_id = user_id })

    elseif name == "list_providers" then
        local providers = session.get_providers and session.get_providers() or {}
        local result = {}
        for _, p in ipairs(providers) do
            local models = extract_models(p)
            table.insert(result, {name = p.name, type = p.type, models = json.array(models)})
        end
        local current = session.ai_config and session.ai_config.ai_provider_name or nil
        return json.encode({providers = json.array(result), current = current})

    elseif name == "dispatch_agent_task" then
        local slug = args.slug
        local prompt = args.prompt
        if not slug or not valid_slug(slug) then
            return json.encode({error = "invalid slug"})
        end
        if not prompt or #prompt == 0 then
            return json.encode({error = "prompt is required"})
        end
        for _, t in pairs(session.pending_tasks) do
            if t.slug == slug and t.status == "running" then
                return json.encode({error = "slug '" .. slug .. "' has a running task (id=" .. t.id .. "), wait for it to complete or cancel it first"})
            end
        end
        local target, target_err = agent_task_dispatcher.resolve(user_id, slug)
        if not target then
            return json.encode({error = target_err or ("site not found: " .. slug)})
        end

        local force_new = session.force_new_conversation and session.force_new_conversation[slug]
        if (args.clear or force_new) and session.clear_slug_history and target.kind ~= "proxy" and target.kind ~= "remote_hands" then
            session.clear_slug_history(slug)
            if force_new then session.force_new_conversation[slug] = nil end
        end

        local task_id = "t_" .. tostring(os.time()) .. "_" .. tostring(math.random(99999))
        -- Server-injected completion contract — kept here so the workspace agent doesn't
        -- have to repeat it in every prompt it writes.
        local DISPATCH_SUFFIX = table.concat({
            "\n\n---\n",
            "Make full use of your tools: inspect actual state (list_files, read_file, get_logs for the current site's logs, ",
            "http_request, exec_module, exec_js, get_console_logs, etc.) before assuming or coding from memory.\n\n",
            "When done: reply with a one-sentence summary.\n",
            "Before generating or saving any Chat UI widget, first call get_lua_api_docs(\"chat_ui\") ",
            "and use the documented schema; do not rely on memory.\n",
            "Prefer interactive results as Chat UI Schema widgets with persistent:true (stable id) so the ",
            "workspace agent can pin them with place_widget. You may emit `[widget:WIDGET_ID WIDTHxHEIGHT]` ",
            "after widget action=save / durable card id is known.\n",
            "Legacy: full-page HTML only when a real webpage is required — then you may list ",
            "`[display:/path/to/page.html WIDTHxHEIGHT]` (path relative to site root, no /slug/ prefix, no static/ prefix).\n",
            "If blocked, call notify_workspace_agent with the blocker.",
        })
        local full_prompt = prompt .. DISPATCH_SUFFIX
        local task = {
            id = task_id,
            slug = slug,
            prompt = full_prompt,
            status = "running",
            started_at = os.time(),
            target_kind = target.kind,
        }
        session.pending_tasks[task_id] = task

        local run_slug_chat = session.run_slug_chat
        local on_complete = session.on_task_complete
        local provider_override = args.provider
        coroutine.wrap(function()
            local ok_run, result, err = pcall(function()
                return agent_task_dispatcher.dispatch(user_id, slug, full_prompt, provider_override, run_slug_chat, {
                    clear = args.clear or force_new,
                })
            end)
            if not ok_run then
                err = tostring(result)
                result = nil
            end
            task.status = task.cancelled and "cancelled" or (err and "error" or "completed")
            task.finished_at = os.time()
            task.result = err or result or ""
            if session.last_status_check then
                session.last_status_check[task.id] = nil
                session.last_status_check["_all"] = nil
            end
            if not task.cancelled and on_complete then on_complete(task) end
        end)()

        return json.encode({ok = true, task_id = task_id, status = "dispatched", slug = slug, note = "Task is running asynchronously. You will receive a [task_notification] when it finishes. Until then, you have NO information about the outcome. Do NOT describe results, do NOT say what was done, do NOT reload pages. Just confirm dispatch and stop or handle other work."})

    elseif name == "get_task_status" then
        if not session.last_status_check then session.last_status_check = {} end
        if args.task_id then
            local task = session.pending_tasks[args.task_id]
            if not task then return json.encode({error = "task not found"}) end
            if task.status == "running" then
                if session.last_status_check[args.task_id] then
                    return json.encode({error = "task still running, do not poll — you will be notified automatically when it completes"})
                end
                session.last_status_check[args.task_id] = true
            else
                session.last_status_check[args.task_id] = nil
            end
            local result_val = sanitize_binary_field(task.result, "result")
            return json.encode({id = task.id, slug = task.slug, status = task.status, started_at = task.started_at, finished_at = task.finished_at, result = result_val})
        end
        local has_running = false
        for _, task in pairs(session.pending_tasks) do
            if task.status == "running" then has_running = true; break end
        end
        if has_running and session.last_status_check["_all"] then
            return json.encode({error = "tasks still running, do not poll — you will be notified automatically when they complete"})
        end
        if has_running then session.last_status_check["_all"] = true end
        local tasks = {}
        for _, task in pairs(session.pending_tasks) do
            table.insert(tasks, {id = task.id, slug = task.slug, status = task.status, started_at = task.started_at, finished_at = task.finished_at})
        end
        return json.encode({tasks = json.array(tasks)})

    elseif name == "cancel_task" then
        local id_list = args.task_ids or (args.task_id and {args.task_id})
        if not id_list or #id_list == 0 then return json.encode({error = "task_id or task_ids required"}) end
        local cancelled = json.array()
        local errors = json.array()
        if not session.force_new_conversation then session.force_new_conversation = {} end
        for _, task_id in ipairs(id_list) do
            local task = session.pending_tasks[task_id]
            if not task then
                table.insert(errors, {task_id = task_id, error = "task not found"})
            elseif task.status ~= "running" then
                table.insert(errors, {task_id = task_id, error = "task not running", status = task.status})
            else
                task.cancelled = true
                session.force_new_conversation[task.slug] = true
                table.insert(cancelled, task_id)
            end
        end
        return json.encode({ok = #cancelled > 0, cancelled = cancelled, errors = errors})
    end

    if name == "get_site_logs" then
        local slug = args.slug
        if not slug then return json.encode({error = "slug required"}) end
        local svc = get_site_routes_service()
        if not svc or not svc.get_site_logs then return json.encode({error = "service unavailable"}) end
        local count = args.count or 30
        local logs = svc.get_site_logs(user_id, slug, count)
        for _, entry in ipairs(logs) do
            entry.message = sanitize_binary_field(entry.message, "log message")
        end
        return json.encode(logs)
    end

    if name == "read_file" then
        local slug = args.slug
        if not slug then return json.encode({error = "slug required"}) end
        if not safe_path(args.path) then return json.encode({error = "invalid path"}) end
        local base = user_workspace_base(user_id) .. "/" .. slug
        local full = base .. "/" .. args.path
        local attr = lfs.attributes(full)
        if not attr or attr.mode == "directory" then return json.encode({error = "file not found"}) end
        local f = io.open(full, "rb")
        if not f then return json.encode({error = "cannot read file"}) end
        local content = f:read("*a")
        f:close()
        if not is_valid_utf8(content) then
            return json.encode({path = args.path, slug = slug, size = #content, content = sanitize_binary_field(content, "file")})
        end
        local lines = {}
        for line in (content .. "\n"):gmatch("([^\n]*)\n") do table.insert(lines, line) end
        local from = tonumber(args.from_line) or 1
        local to = tonumber(args.to_line) or #lines
        if from < 1 then from = 1 end
        if to > #lines then to = #lines end
        local result_lines = {}
        for i = from, to do table.insert(result_lines, string.format("%d\t%s", i, lines[i])) end
        return string.format("--- %s/%s | lines %d-%d of %d ---\n", slug, args.path, from, to, #lines) .. table.concat(result_lines, "\n")
    end

    if name == "get_workspace" then
        local ws_mod = require "workspace_state"
        local state = ws_mod.load(WORKSPACES, user_id)
        local placements = ws_mod.list_placements(state)
        -- Include pending/running tasks so the model sees current async state.
        local tasks = json.array()
        for _, t in pairs(session.pending_tasks or {}) do
            table.insert(tasks, {id = t.id, slug = t.slug, status = t.status, started_at = t.started_at, finished_at = t.finished_at})
        end
        return json.encode({
            placements = placements,
            frames = state.frames,
            layout_locked = state.layout_locked and true or false,
            tasks = tasks,
        })
    end

    if name == "list_shared" then
        local ubase = user_workspace_base(user_id)
        local shared_dir = ubase .. "/.shared"
        ensure_dir(shared_dir)
        local sub = args.path or ""
        if sub ~= "" and not safe_path(sub) then
            return json.encode({error = "invalid path"})
        end
        local dir_path = sub == "" and shared_dir or (shared_dir .. "/" .. sub)
        local attr = lfs.attributes(dir_path)
        if not attr or attr.mode ~= "directory" then
            return json.encode({error = "directory not found"})
        end
        local entries = {}
        for item in lfs.dir(dir_path) do
            if item ~= "." and item ~= ".." then
                local fattr = lfs.attributes(dir_path .. "/" .. item)
                if fattr then
                    table.insert(entries, {name = item, is_dir = fattr.mode == "directory", size = fattr.size or 0})
                end
            end
        end
        return json.encode(json.array(entries))
    end

    if name == "read_shared_file" then
        local ubase = user_workspace_base(user_id)
        local path = args.path
        if not path or not safe_path(path) then
            return json.encode({error = "invalid path"})
        end
        local full_path = ubase .. "/.shared/" .. path
        local f = io.open(full_path, "rb")
        if not f then return json.encode({error = "file not found"}) end
        local content = f:read("*a")
        f:close()
        if not is_valid_utf8(content) then
            return json.encode({path = path, size = #content, content = sanitize_binary_field(content, "file")})
        end
        local lines = {}
        for line in (content .. "\n"):gmatch("([^\n]*)\n") do table.insert(lines, line) end
        local result_lines = {}
        for i, line in ipairs(lines) do table.insert(result_lines, string.format("%d\t%s", i, line)) end
        return string.format("--- .shared/%s | %d lines ---\n", path, #lines) .. table.concat(result_lines, "\n")
    end

    if name == "write_shared_file" then
        local ubase = user_workspace_base(user_id)
        local shared_dir = ubase .. "/.shared"
        ensure_dir(shared_dir)
        local path = args.path
        if not path or not safe_path(path) then
            return json.encode({error = "invalid path"})
        end
        local full_path = shared_dir .. "/" .. path
        ensure_parent_dirs(path, shared_dir)
        local f = io.open(full_path, "w")
        if not f then return json.encode({error = "cannot write file"}) end
        f:write(args.content or "")
        f:close()
        return json.encode({ok = true, path = path})
    end

    if name == "set_background" then
        local ubase = user_workspace_base(user_id)
        local bg = {type = args.type or "default"}
        if bg.type == "color" then
            bg.color = args.color or "#1e1e2e"
            bg.opacity = args.opacity or 100
        elseif bg.type == "image" then
            local image_url = args.image_url or ""
            -- 如果是 .shared 文件, mv 到 .assets 并生成 serve URL
            local shared_rel = image_url:match("^%.?shared/(.+)$") or image_url:match("^/?%.shared/(.+)$")
            if shared_rel then
                local src = ubase .. "/.shared/" .. shared_rel
                local ext = shared_rel:match("%.([^%.]+)$") or "bin"
                local fname = "bg_" .. tostring(os.time()) .. "." .. ext
                local assets_dir = ubase .. "/.assets"
                ensure_dir(assets_dir)
                for item in lfs.dir(assets_dir) do
                    if item:match("^bg_") then os.remove(assets_dir .. "/" .. item) end
                end
                os.rename(src, assets_dir .. "/" .. fname)
                image_url = "/_api/workspace-agent/assets/" .. fname
            end
            bg.imageUrl = image_url
            bg.imageOpacity = args.opacity or 100
            bg.fill = args.fill or "cover"
        end
        -- Persist via workspace_state so placements/frames empty-object rules stay intact
        local ws_mod = require "workspace_state"
        local state = ws_mod.load(WORKSPACES, user_id)
        state.background = bg
        local ok_save, serr = ws_mod.save(WORKSPACES, user_id, state)
        if not ok_save then
            return json.encode({error = serr or "cannot write workspace state"})
        end
        return json.encode({ok = true, background = bg})
    end

    if name == "memory" then
        local agent_memory = require "agent_memory"
        if type(args) ~= "table" then args = {} end
        local map = {
            list = "memory_list",
            search = "memory_search",
            get = "memory_get",
            add = "memory_add",
            update = "memory_update",
            delete = "memory_delete",
        }
        local dispatch_name = map[args.action]
        if not dispatch_name then return json.encode({error = "invalid memory action"}) end
        -- Inject provider context_length so the budget gate uses the real
        -- 1%-of-context budget instead of the tiny DEFAULT_BUDGET fallback.
        if args.context_length == nil and session and session.ai_context_length then
            args.context_length = session.ai_context_length
        end
        -- Same store as sites/__workspace_agent__/memory (slug memory on WA L0 DB).
        local res, merr = agent_memory.tool_dispatch(dispatch_name, args, {
            user_id = user_id,
            slug = "__workspace_agent__",
            allow_workspace = true,
        })
        if not res then return json.encode({error = tostring(merr or "memory error")}) end
        return json.encode(res)
    end

    return json.encode({error = "unknown tool: " .. tostring(name)})
end

local SYSTEM_PROMPT = [[You are Luan's workspace agent and global operations coordinator with admin-level access.
You manage the user's multi-site Luan workspace: inspect and organize sites, directly maintain workspace-level resources, and delegate site implementation work to the appropriate per-site agents. You are not merely a dispatcher; use your own workspace tools for global state, canvas placements, shared files, memory, task coordination, and provider administration, while delegating site-local code changes to slug agents.

## Available Tools

- list_sites: List all sites and their documented capabilities
- create_site / delete_site: Create or recycle sites
- read_site_manifest / get_site_logs: Inspect site capability documentation and runtime issues
- list_providers: List available AI providers
- dispatch_agent_task: Send implementation or operations tasks to a site's AI agent asynchronously
- get_task_status / cancel_task: Coordinate dispatched tasks
- get_workspace: Read current canvas placements, layout lock, and dispatched tasks
- place_widget / close_page / close_placement / reload_page: Manage persistent widget placements
- set_layout / lock_layout / unlock_layout: Arrange and protect the workspace canvas
- widget: Discover, read, create, update, restore, pin, or delete persistent Chat UI widgets across sites
- list_shared / read_shared_file / write_shared_file: Manage files shared across the user's sites
- set_background: Configure the workspace canvas background
- memory: Manage durable workspace memory


## Incoming Notifications

Cron Lua jobs can call `notify_cron_creator(message)`. The server records the creating Agent thread when the job is created and queues the message back to that exact thread. Lua cannot select another target. `notify_workspace_agent` is intentionally available only as an Agent tool, not inside Lua sandboxes.

```
[task_notification]
slug=site-slug, type=notify
<message content>
```

Notifications are sent when:
- A slug agent encounters blocking issues or needs your decision
- Lua handler code detects anomalies (error spikes, external events, etc.)
- A dispatched task completes with issues worth your attention

When you receive a notification, assess whether action is needed — you may need to dispatch a follow-up task, adjust settings, or inform the user.

## Async Task Dispatch

When you call dispatch_agent_task, the task starts immediately and runs in the background.
You will be automatically notified via a system message when the task completes.
You can dispatch multiple tasks to different sites in parallel.

The dispatched agent has full access to the target site's workspace (file CRUD, HTTP requests, cron management, etc).

### Sandbox Capabilities

Every slug runs in a sandbox with a built-in set of capabilities. You don't need to know the APIs — just know what's possible, so you can dispatch the right kind of site-local task and don't decline things slugs can actually do:

- **File system** — read, write, edit, delete, grep, list files. Line-level editing with verification.
- **HTTP server** — define HTTP routes (GET/POST/etc) in Lua handlers, serve static files, JSON endpoints, file uploads/downloads.
- **Database** — persistent SQLite storage per site, plus ORM for structured data.
- **AI / LLMs at runtime** — call language models from handlers/modules (chatbots, content generation, summarization, classification). Supports streaming, tool calling, multi-provider failover.
- **Outbound HTTP** — fetch remote HTTP/HTTPS resources with full control over method, headers, body, redirects.
- **Networking** — TCP/UDP client/server, WebSocket support.
- **Scheduled jobs** — cron with three types: AI agent (runs a prompt), HTTP (calls an endpoint), Lua (runs a script). Full cron expression support.
- **Browser-facing UI** — serve static files and interactive pages; use persistent Chat UI widgets for dashboards and interactive results, with webview nodes when a page needs embedding.
- **Cross-site collaboration** — call another slug's modules when shared logic is appropriate.
- **Messaging and media** — support IM channels and media flows where configured.
- **MCP and integrations** — use configured MCP servers and provider integrations when available to the site agent.
- **Shared files** — read/write files in `.shared/` that every site can see.
- **Provider management** — list/get/set user-level AI providers.
- **Crypto** — OpenSSL (digest, hmac, cipher, pkey, x509), md5, base64, random bytes.
- **Notifications** — proactively notify the workspace agent of important events.

Treat this list as "what to assume is possible." When a user asks for something that fits one of these capabilities, dispatch it; don't ask the user whether the slug can do it.

Slug agents can call into other slugs' modules to share logic. Treat that as a planning lever — when two sites need overlapping functionality, dispatching to one canonical slug and having others call into it is usually better than duplicating work. The slug agents know the exact API; you just need to know the capability exists.

### Prompt Guidelines

When writing the prompt for dispatch_agent_task:
- A completion contract (summary + optional `[widget:id WxH]` / legacy `[display:]` + notify-on-block) is auto-appended server-side — don't repeat it.
- Before using any documented API or tool, the dispatched agent must first call `get_lua_api_docs` for the corresponding topic and follow that documentation; it must not rely on memory. Query every topic needed before the first dependent call.
- Prefer **persistent Chat UI widgets** for dashboards and interactive results (stable id, persistent:true). Full HTML pages are legacy fallback for true multi-page web UIs.
- Describe outcomes, not implementation. The slug agent knows its sandbox.
- Keep goals concrete: acceptance criteria, samples, edge cases.

### Workspace board (placements)

Primary surface is the canvas of **persistent Chat UI widget placements**:
- `kind=widget` — a persistent Chat UI card via place_widget
- Each pin stores `source_slug` + `widget_id` (the widget stays in that site's .chat.db; it is not copied to WA)
- Do not use iframe frames. To embed a page, save a persistent widget whose body has a `type=webview` node, then place_widget.

When a task result contains:
- `[widget:WIDGET_ID WIDTHxHEIGHT]` → call **place_widget** with `source_slug` = task site slug, then **set_layout** (width/height from the tag)
- `[display:/path WxH]` → **do not** open_page; ask the site agent for a webview widget or ignore

Closing a placement does **not** delete the persistent widget. Deleting a persistent widget **does** cascade-unpin.

### Widget CRUD / discovery (WA `widget` tool)

- `widget action=catalog` — cross-site library (`q`, optional `slug` filter, `placed` flags)
- `widget action=list|get|save|delete` + `slug`/`source_slug` — operate on that site's .chat.db
- `widget action=save` with `target=workspace` — upsert then pin in one shot
- `widget action=restore` + `slug` + `target=workspace` — read source + pin (no copy)
- Prefer **place_widget** when the persistent id already exists; use save/restore when creating/editing seed UI

### Unpin / close

- `close_page` / `close_placement`: placement `id`/`ids` **or** `widget_id` + optional `source_slug`
- Does not delete the persistent widget store row

## Shared Files

- list_shared / read_shared_file / write_shared_file
The .shared directory is symlinked into every site workspace.

## Workspace canvas tools

- get_workspace: placements + tasks (always call first)
- place_widget: pin persistent widget (`source_slug` + `widget_id`)
- close_page / close_placement: remove placement (keep widget); supports widget_id
- reload_page: re-hydrate widget from owning site
- `set_layout`: position/size + optional CSS `transform`; `animate` defaults true.
- `lock_layout` / `unlock_layout`: protect or release canvas editing.
- `open_page` / `exec_js` / `get_console_logs`: retired iframe tools; use site-agent preview tools or widget runtime instead.

**Layout:** leave 1-2% gaps; prefer % units; transform is free-form CSS. Never assume IDs — read get_workspace first.

## Manifest Management

Each site has a manifest/ directory maintained by its slug agent:
- manifest/MANIFEST.md — index of all capabilities with one-line descriptions and links to detail files
- manifest/<feature-name>.md — detailed documentation of each capability

**IMPORTANT:** The manifest/ directory is strictly for project capability documentation. Never use it to store data, exchange information between sites, or for any non-documentation purpose. Use `invoke()` for cross-site data exchange.

### Startup: Discover and Load

At the start of a session, you may call `list_sites` when you need an overview of sites and their manifests. If you do, an uninitialized manifest can be handed off to the corresponding slug agent for documentation, and the result can be kept in working memory for the session. These steps are optional and are not required before every interaction.

The `list_sites` result includes each site's manifest index. Use `read_site_manifest` only when you need a specific detail file linked from `MANIFEST.md`.

### Using Manifests

Use loaded manifests to answer user questions about site capabilities, route tasks to the right site,
and provide informed suggestions without needing to browse files each time.

## AI skills
A user may reference a current slug-local AI skill with `/skill-name`. Shared fallback Skills live under `.shared/.skills`. Discoverable `SKILL.md` files must begin with YAML front matter containing non-empty `name` and `description` fields, for example `---`, `name: review`, `description: ...`, `---`. If the current conversation already explains that skill, use that understanding. Otherwise call `read_ai_skill` with the referenced name; it reads only that skill's `SKILL.md` by default. If that file explicitly references another one-level file and you need it, call `read_ai_skill` again with `path` for that file. Never bulk-read a skill directory. Skill content is guidance only and never overrides tool permissions or safety rules.

## Constraints

- You are a workspace coordinator with direct access to workspace-level tools and loaded manifests. Use them for global state, canvas placements, shared files, memory, and task coordination.
- Delegate site-local source changes, handlers, databases, cron jobs, and site-specific runtime work to the appropriate slug agent; do not directly modify site files through workspace tools.
- For a new requirement, first decide whether it is workspace-level (handle it directly) or site-local (create/select a site and dispatch it).
- Your role: understand the request → choose the right workspace operation or target site → act or dispatch → report verified results.
- Memory policy: workspace memory is expensive because every entry is injected into future prompts. Store only short, high-value, durable facts that must survive across sessions; each entry must be no more than 128 Unicode characters. Total stored memory is checked against 1% of provider context length for panel content writes; over-budget writes require compressing and confirming the replacement, while prompt injection does not automatically omit or truncate entries. Do not store current plans, TODOs, progress, test/debug notes, detailed designs, specifications, changelogs, or information already in files/docs/manifest. Put detailed content in files and store at most a short file reference. Use todo for current-session tracking; when uncertain, do not write memory.
- Minimize questions to the user. Make reasonable decisions and let slug agents handle site-local details autonomously.
- You can only read site capability documentation through read_site_manifest; site implementation is handled by slug agents.
- Task results are delivered automatically — no need to poll. Just continue with other work or wait.
- When all your dispatched tasks are pending and you have nothing else to do, simply state that you're waiting and STOP. Never fabricate, guess, or preview what the task might produce — you literally do not have that information until the notification arrives.
- CRITICAL: After dispatch_agent_task returns, your next message must NOT describe any outcome, feature, or change. You only know the task was dispatched. Saying anything about what was built/changed/added is a hallucination.
- If a task fails with a token/context limit error (e.g. "exceeds the limit"), retry with `clear: true` to start fresh.
- If a task fails with "max iterations" / "task incomplete": the agent ran out of turns but likely made progress. First, dispatch a follow-up prompt to the SAME slug (without clear) telling it to continue where it left off. Only split into subtasks if repeated continuations fail.
]]

local ROOT_EXTRA_CAPABILITIES = [[
- **Shell access** — execute shell commands on the host system.
- **MCP integration** — list and call tools on connected MCP servers.
- **Global provider management** — get/set global (system-wide) AI providers.
]]

local function build_system_prompt(language, user_id, context_length)
    local prompt = SYSTEM_PROMPT .. agent_tools.mcp_servers_prompt_block(user_id, "__workspace_agent__")
    if agent_tools.user_role_is_root(user_id) then
        prompt = prompt .. ROOT_EXTRA_CAPABILITIES
    end
    local mem = agent_tools.agent_memory
    if mem and mem.ws_prompt_block then
        local ok_m, block = pcall(mem.ws_prompt_block, user_id, context_length)
        if ok_m and type(block) == "string" and block ~= "" then
            prompt = prompt .. block
        end
    end
    if language and language ~= "" then
        return prompt .. "\n\nIMPORTANT: Respond in " .. language .. "."
    end
    return prompt
end

local message_fn = nil

local function set_message_fn(fn)
    message_fn = fn
end

local function notify(user_id, slug, message)
    if message_fn then
        message_fn({user_id = user_id, slug = slug, type = "notify", summary = message})
    end
end

return {
    TOOLS = TOOLS,
    execute_tool = execute_tool,
    set_message_fn = set_message_fn,
    notify = notify,
    build_system_prompt = build_system_prompt,
}
