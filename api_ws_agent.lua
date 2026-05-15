-- api_ws_agent.lua: workspace-agent HTTP helpers (split from handle/api.lua).
--   workspace / assets / widgets / fallback_client_tool
-- Interactive chat is agent_chat (sites/__workspace_agent__/chat) with WA profile.
-- stop / tool_result use sites/:slug/chat/stop|tool_result (shared with site agents).
--
-- Wire deps in handle/api.lua:
--   M._WORKSPACES, M._get_slug_chat_db, M._workspace_base (optional)

local H = require "api_helpers"
local Auth = require "api_auth"
local json = require "fan.json"
local lfs = require "lfs"
local ctxpool = require "ctxpool"
local workspace_state = require "workspace_state"
local agent_tools = require "agent_tools"

local M = {}
local require_login = Auth.require_login

local function workspaces_root()
    return M._WORKSPACES or ((documentRoot or "/root/") .. "workspaces")
end

function M.load_ws_state(user_id)
    local WORKSPACES = workspaces_root()
    H.ensure_dir(WORKSPACES)
    H.ensure_dir(WORKSPACES .. "/" .. tostring(user_id))
    return workspace_state.load(WORKSPACES, user_id)
end

function M.save_ws_state(user_id, state)
    return workspace_state.save(workspaces_root(), user_id, state)
end

local function apply_layout_spec(target, spec)
    if type(target) ~= "table" or type(spec) ~= "table" then return end
    target.layout = {
        x = spec.x, y = spec.y,
        width = spec.width, height = spec.height,
        z = spec.z or 1, unit = spec.unit or "%",
        transform = spec.transform or "",
    }
end

local function workspace_base_fn(user_id, slug)
    if type(M._workspace_base) == "function" then
        return M._workspace_base(user_id, slug)
    end
    return agent_tools.workspace_base(user_id, slug)
end

-- Canvas tools when browser client is gone (place_widget / layout).
-- open_page iframe path is retired — use Chat UI webview widget nodes instead.
function M.fallback_client_tool(user_id, tool_name, tool_args)
    tool_args = tool_args or {}

    if tool_name == "get_workspace" then
        local state = M.load_ws_state(user_id)
        local placements = workspace_state.list_placements(state)
        return json.encode({
            frames = json.object(),
            placements = placements,
            frameCounter = state.frameCounter,
            layout_locked = state.layout_locked and true or false,
        })
    end

    local state = M.load_ws_state(user_id)

    local function save_state()
        M.save_ws_state(user_id, state)
    end

    if tool_name == "open_page" then
        return json.encode({
            ok = false,
            error = "open_page is retired: workspace iframe placements are disabled. "
                .. "Pin a persistent Chat UI widget (place_widget) or embed pages via a widget body node type=webview.",
            deprecated = true,
        })
    end

    if tool_name == "place_widget" then
        local widget_id = tool_args.widget_id or tool_args.id
        if type(widget_id) ~= "string" or widget_id == "" then
            return json.encode({error = "widget_id required"})
        end
        local source_slug = tool_args.source_slug or tool_args.slug
        if type(source_slug) ~= "string" or source_slug == "" then
            source_slug = "__workspace_agent__"
        end
        -- Verify widget exists in source site db when possible.
        local get_db = M._get_slug_chat_db
        if type(get_db) == "function" then
            local ch = get_db(user_id, source_slug)
            if ch then
                local row = ch:widget_get(widget_id)
                if not row then
                    return json.encode({
                        error = "widget not found: " .. source_slug .. "/" .. widget_id,
                    })
                end
            end
        end
        local placement, perr = workspace_state.place_widget(state, {
            widget_id = widget_id,
            source_slug = source_slug,
            placement_id = tool_args.placement_id,
            title = tool_args.title,
            layout = tool_args.layout,
            pinned = tool_args.pinned,
        })
        if not placement then
            return json.encode({error = perr or "place failed"})
        end
        save_state()
        return json.encode({
            ok = true,
            id = placement.id,
            kind = "widget",
            widget_id = widget_id,
            source_slug = source_slug,
            placement = placement,
        })
    end

    if tool_name == "set_layout" then
        local specs = tool_args.frames or tool_args.placements
        if type(specs) == "table" then
            for _, fl in ipairs(specs) do
                if fl.id and state.placements[fl.id] then
                    apply_layout_spec(state.placements[fl.id], fl)
                end
            end
        end
        save_state()
        return json.encode({ok = true})
    end

    if tool_name == "close_page" or tool_name == "close_placement" then
        local closed = json.array()
        local seen = {}
        local function mark_closed(id)
            if type(id) ~= "string" or id == "" or seen[id] then return end
            seen[id] = true
            if state.placements[id] then
                state.placements[id] = nil
            end
            table.insert(closed, id)
        end
        if type(tool_args.ids) == "table" then
            for _, id in ipairs(tool_args.ids) do mark_closed(id) end
        elseif type(tool_args.id) == "string" then
            mark_closed(tool_args.id)
        end
        -- Unpin by persistent widget identity (placement id optional).
        local widget_id = tool_args.widget_id or tool_args.widgetId
        if type(widget_id) == "string" and widget_id ~= "" then
            local src = tool_args.source_slug or tool_args.slug
            if type(src) ~= "string" or src == "" then src = nil end
            local more = workspace_state.remove_widget_placements(state, widget_id, src)
            for _, id in ipairs(more or {}) do mark_closed(id) end
        end
        save_state()
        return json.encode({ok = true, closed = closed})
    end

    if tool_name == "reload_page" then
        return json.encode({ok = true})
    end

    if tool_name == "exec_js" or tool_name == "get_console_logs" then
        return json.encode({
            ok = false,
            deprecated = true,
            error = tool_name .. " requires legacy workspace iframes which are retired. "
                .. "Use widget runtime or admin site preview instead.",
        })
    end

    if tool_name == "lock_layout" then
        state.layout_locked = true
        save_state()
        return json.encode({ok = true})
    end

    if tool_name == "unlock_layout" then
        state.layout_locked = false
        save_state()
        return json.encode({ok = true})
    end

    return nil
end

function M.workspace_get(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local state = M.load_ws_state(user.id)
    local out = {
        frames = json.object(),
        placements = state.placements,
        frameCounter = state.frameCounter,
        layout_locked = state.layout_locked and true or false,
        background = state.background,
        chatCollapsed = state.chatCollapsed,
        bg = state.bg,
    }
    if type(out.placements) == "table" and not next(out.placements) then out.placements = json.object() end
    H.json_resp(resp, out)
end

function M.workspace_post(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local state = M.load_ws_state(user.id)
    for k, v in pairs(data) do
        -- Ignore client attempts to reintroduce legacy frames/webviews.
        if k ~= "frames" then
            state[k] = v
        end
    end
    local ok_save, serr = M.save_ws_state(user.id, state)
    if not ok_save then return H.error_resp(resp, 500, serr or "cannot write workspace state") end
    H.json_resp(resp, {ok = true})
end

function M.background(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local body = req.body
    if not body or #body == 0 then return H.error_resp(resp, 400, "empty body") end

    local mp = H.parse_multipart(req)
    if not mp or not mp.file_data then return H.error_resp(resp, 400, "no file found") end

    local file_data = mp.file_data
    local filename = mp.filename
    local ext = (filename or ""):match("%.([^%.]+)$") or "bin"
    local safe_ext = ext:match("^%w+$") and ext or "bin"
    local fname = "bg_" .. tostring(os.time()) .. "." .. safe_ext

    local WORKSPACES = workspaces_root()
    local ubase = WORKSPACES .. "/" .. tostring(user.id)
    H.ensure_dir(WORKSPACES)
    H.ensure_dir(ubase)
    local assets_dir = ubase .. "/.assets"
    H.ensure_dir(assets_dir)

    for item in lfs.dir(assets_dir) do
        if item:match("^bg_") then
            os.remove(assets_dir .. "/" .. item)
        end
    end

    local fpath = assets_dir .. "/" .. fname
    local f = io.open(fpath, "wb")
    if not f then return H.error_resp(resp, 500, "cannot write file") end
    f:write(file_data)
    f:close()

    local url = "/_api/workspace-agent/assets/" .. fname
    H.json_resp(resp, {ok = true, url = url})
end

function M.assets_get(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local fname = req.path:match("/workspace%-agent/assets/([%w_%.%-]+)$")
    if not fname or fname:find("%.%.") then return H.error_resp(resp, 400, "invalid path") end
    local fpath = workspaces_root() .. "/" .. tostring(user.id) .. "/.assets/" .. fname
    local f = io.open(fpath, "rb")
    if not f then return H.error_resp(resp, 404, "not found") end
    local data = f:read("*a")
    f:close()
    local ext = fname:match("%.([^%.]+)$") or ""
    local mime_map = {png="image/png", jpg="image/jpeg", jpeg="image/jpeg", gif="image/gif", webp="image/webp", svg="image/svg+xml", bmp="image/bmp"}
    local mime = mime_map[ext:lower()] or "application/octet-stream"
    resp:addheader("Content-Type", mime)
    resp:addheader("Cache-Control", "max-age=86400")
    resp:reply(200, "OK", data)
end

local function widget_row_to_ui(widget_id, row)
    local ui = json.object()
    ui.version = 1
    ui.id = widget_id
    ui.persistent = true
    if row.source_slug and row.source_slug ~= "" then
        ui.source_slug = row.source_slug
    end
    if row.strip_json and row.strip_json ~= "" then
        local okd, d = pcall(json.decode, row.strip_json)
        if okd and type(d) == "table" then ui.strip = d end
    end
    if row.model_json and row.model_json ~= "" then
        local okd, d = pcall(json.decode, row.model_json)
        if okd and type(d) == "table" then
            if type(d.body) == "table" then ui.body = d.body end
            if type(d.strip) == "table" and not ui.strip then ui.strip = d.strip end
            if d.version then ui.version = d.version end
            if d.flush ~= nil then ui.flush = d.flush end
            if d.width ~= nil then ui.width = d.width end
            if d.maxWidth ~= nil then ui.maxWidth = d.maxWidth end
        end
    end
    if not ui.body and row.body_json and row.body_json ~= "" then
        local okd, d = pcall(json.decode, row.body_json)
        if okd and type(d) == "table" then ui.body = d end
    end
    if type(row.runtime_ref) == "string" and row.runtime_ref ~= "" then
        ui.runtime = row.runtime_ref
    end
    return ui
end

local function mark_placed(items, state, source_slug)
    local by_pair = workspace_state.placements_by_source_widget(state)
    for _, it in ipairs(items or {}) do
        local slug = source_slug or it.source_slug or "__workspace_agent__"
        local key = workspace_state.pair_key(slug, it.id or it.widget_id)
        local pids = by_pair[key]
        it.source_slug = slug
        it.persistent = true
        -- Compatibility alias for older clients; prefer `persistent` in new code.
        it.durable = true
        it.placed = (pids and #pids > 0) and true or false
        if pids and #pids > 0 then it.placement_ids = pids end
    end
end

function M.widgets_list(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local get_db = M._get_slug_chat_db
    if type(get_db) ~= "function" then return H.error_resp(resp, 500, "chat db unavailable") end
    local ch = get_db(user.id, "__workspace_agent__")
    if not ch then return H.error_resp(resp, 500, "chat db unavailable") end
    local q = req.params and req.params.q or nil
    local limit = req.params and tonumber(req.params.limit) or nil
    local offset = req.params and tonumber(req.params.offset) or nil
    local sort = req.params and req.params.sort or nil
    local items = ch:widget_list({ q = q, limit = limit, offset = offset, sort = sort })
    local state = M.load_ws_state(user.id)
    mark_placed(items, state, "__workspace_agent__")
    H.json_resp(resp, { ok = true, widgets = items or json.array() })
end

-- Cross-site persistent widget catalog for workspace Library.
function M.widget_catalog(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local get_db = M._get_slug_chat_db
    if type(get_db) ~= "function" then return H.error_resp(resp, 500, "chat db unavailable") end

    local q = req.params and req.params.q or nil
    local filter_slug = req.params and req.params.slug or nil
    if type(filter_slug) == "string" and filter_slug == "" then filter_slug = nil end
    local per_site = tonumber(req.params and req.params.per_site) or 200
    if per_site < 1 then per_site = 1 end
    if per_site > 500 then per_site = 500 end
    local hard_cap = tonumber(req.params and req.params.limit) or 2000
    if hard_cap < 1 then hard_cap = 1 end
    if hard_cap > 5000 then hard_cap = 5000 end

    local state = M.load_ws_state(user.id)
    local items = json.array()
    local total = 0

    local by_pair = workspace_state.placements_by_source_widget(state)

    local function add_from_slug(slug, site_name)
        if total >= hard_cap then return end
        local ch = get_db(user.id, slug)
        if not ch then return end
        local rows = ch:widget_list({ q = q, limit = per_site, offset = 0, sort = "updated_at" }) or {}
        for _, it in ipairs(rows) do
            if total >= hard_cap then break end
            local entry = json.object()
            entry.source_slug = slug
            entry.site_name = site_name or slug
            entry.widget_id = it.id
            entry.id = it.id
            entry.persistent = true
            entry.durable = true -- compatibility alias; prefer persistent
            if it.strip then entry.strip = it.strip end
            entry.updated_at = it.updated_at
            entry.created_at = it.created_at
            local key = workspace_state.pair_key(slug, it.id)
            local pids = by_pair[key]
            entry.placed = (pids and #pids > 0) and true or false
            if pids and #pids > 0 then entry.placement_ids = pids end
            table.insert(items, entry)
            total = total + 1
        end
    end

    -- Always include WA store first.
    if not filter_slug or filter_slug == "__workspace_agent__" then
        add_from_slug("__workspace_agent__", "Workspace Agent")
    end

    if not filter_slug or filter_slug ~= "__workspace_agent__" then
        local ok_sites, sites = pcall(function()
            return ctxpool:safe(function(ctx)
                return ctx.site("list", "where user_id=? order by sort_order, id", user.id)
            end)
        end)
        if ok_sites and type(sites) == "table" then
            for _, s in ipairs(sites) do
                if type(s) == "table" and type(s.slug) == "string" and s.slug ~= "" then
                    if not filter_slug or filter_slug == s.slug then
                        add_from_slug(s.slug, s.name or s.slug)
                    end
                end
            end
        end
    end

    H.json_resp(resp, {
        ok = true,
        items = items,
        total = total,
        capped = total >= hard_cap,
    })
end

function M.widget_get(req, resp, widget_id)
    local user = require_login(req, resp)
    if not user then return end
    if type(widget_id) ~= "string" or widget_id == "" then
        return H.error_resp(resp, 400, "widget id required")
    end
    local get_db = M._get_slug_chat_db
    if type(get_db) ~= "function" then return H.error_resp(resp, 500, "chat db unavailable") end
    local ch = get_db(user.id, "__workspace_agent__")
    if not ch then return H.error_resp(resp, 500, "chat db unavailable") end
    local row = ch:widget_get(widget_id)
    if not row then return H.error_resp(resp, 404, "not found") end
    local out = json.object()
    out.ok = true
    out.id = row.widget_id
    out.persistent = true
    out.durable = true -- compatibility alias; prefer persistent
    out.updated_at = row.updated_at
    out.created_at = row.created_at
    out.runtime_ref = row.runtime_ref
    out.source_slug = row.source_slug or "__workspace_agent__"
    if row.strip_json and row.strip_json ~= "" then
        local okd, d = pcall(json.decode, row.strip_json)
        if okd then out.strip = d end
    end
    if row.body_json and row.body_json ~= "" then
        local okd, d = pcall(json.decode, row.body_json)
        if okd then out.body = d end
    end
    if row.model_json and row.model_json ~= "" then
        local okd, d = pcall(json.decode, row.model_json)
        if okd then out.model = d end
    end
    out.ui = widget_row_to_ui(widget_id, row)
    local state = M.load_ws_state(user.id)
    local key = workspace_state.pair_key("__workspace_agent__", widget_id)
    local pids = workspace_state.placements_by_source_widget(state)[key]
    out.placed = (pids and #pids > 0) and true or false
    if pids and #pids > 0 then out.placement_ids = pids end
    H.json_resp(resp, out)
end

return M
