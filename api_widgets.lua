-- api_widgets.lua: site-scoped widget browser (persistent + live) for the admin panel.
-- Persistent widgets live in the site's .chat.db `widgets` table;
-- live cards are currently-mounted cards in ui_runtime.
-- Open mounts (or reuses) ui_runtime so preview clicks run handlers.
--
-- Wire deps in handle/api.lua:
--   M._WORKSPACES, M._get_slug_chat_db

local H = require "api_helpers"
local Auth = require "api_auth"
local json = require "fan.json"
local ctxpool = require "ctxpool"
local workspace_state = require "workspace_state"
local ui_runtime = require "ui_runtime"
local ui_util = require "ui_runtime_util"
local json_ready = ui_util.json_ready

local M = {}
local require_login = Auth.require_login

local function workspaces_root()
    return M._WORKSPACES or ((documentRoot or "/root/") .. "workspaces")
end

local function get_db(user_id, slug)
    local fn = M._get_slug_chat_db
    if type(fn) ~= "function" then return nil end
    return fn(user_id, slug)
end

local function placed_map(user_id)
    local state = workspace_state.load(workspaces_root(), user_id)
    return workspace_state.placements_by_source_widget(state)
end

local function require_site_slug(user, resp, slug)
    if type(slug) ~= "string" or slug == "" then
        H.error_resp(resp, 400, "slug required")
        return nil
    end
    if slug == "__workspace_agent__" then
        return { slug = slug, name = "Workspace Agent", id = 0 }
    end
    -- orm API is site("one"|"list"|...), not "get" (see agent_tools.read_site_manifest).
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
    end)
    if not site then
        H.error_resp(resp, 404, "site not found")
        return nil
    end
    return site
end

local function param_slug(req)
    local scoped = req.path and req.path:match("^/_api/sites/([^/]+)/widgets")
    if scoped then return scoped end
    local s = req.params and req.params.slug or nil
    if type(s) == "string" and s ~= "" then return s end
    return nil
end

local function decode_body(req)
    if type(req.body) ~= "string" or req.body == "" then return json.object() end
    local ok, data = pcall(json.decode, req.body)
    if ok and type(data) == "table" then return data end
    return json.object()
end

local function each_message_fn(user_id, slug)
    return function(cb)
        local ch = get_db(user_id, slug)
        if not ch or type(ch.each_message) ~= "function" then return end
        ch:each_message(cb)
    end
end

local function row_to_ui(row)
    local ui = json.object()
    ui.version = 1
    ui.id = row.widget_id
    ui.persistent = true
    if row.strip_json and row.strip_json ~= "" then
        local okd, d = pcall(json.decode, row.strip_json)
        if okd and type(d) == "table" then ui.strip = d end
    end
    if row.body_json and row.body_json ~= "" then
        local okd, d = pcall(json.decode, row.body_json)
        if okd and type(d) == "table" then ui.body = d end
    end
    if row.model_json and row.model_json ~= "" then
        local okd, d = pcall(json.decode, row.model_json)
        if okd and type(d) == "table" then ui.model = d end
    end
    if type(row.runtime_ref) == "string" and row.runtime_ref ~= "" then
        ui.runtime = row.runtime_ref
    end
    if type(row.source_slug) == "string" and row.source_slug ~= "" then
        ui.source_slug = row.source_slug
    end
    return ui
end

local function runtime_ref_from_handle(h)
    if not h then return nil end
    if type(h.runtime_src) == "string" and h.runtime_src ~= "" then
        return h.runtime_src
    end
    if type(h.runtime_src) == "table" and h.runtime_src.module then
        return "module:" .. tostring(h.runtime_src.module)
    end
    return nil
end

-- Seed UI from a live/mounted handle (includes runtime source for Copy JSON / re-mount).
-- Clone via json_ready: handle strip/body often use bare {} which json.encode rejects.
local function handle_to_ui(h, card_id)
    local ui = json.object()
    ui.version = 1
    ui.id = card_id
    if h and h.persistent then ui.persistent = true end
    if h and type(h.strip) == "table" and next(h.strip) ~= nil then
        ui.strip = json_ready(h.strip)
    end
    if h and type(h.body) == "table" then
        ui.body = json_ready(h.body)
    end
    local rt = runtime_ref_from_handle(h)
    if rt then ui.runtime = rt end
    if h and type(h.source_slug) == "string" and h.source_slug ~= "" then
        ui.source_slug = h.source_slug
    end
    if h and h.broken then
        ui.broken = true
        ui.broken_error = h.broken_error and tostring(h.broken_error) or "runtime error"
    end
    return ui
end

local function patch_for_card(user_id, slug, card_id)
    local events = ui_runtime.build_connect_sync_events(user_id, slug) or {}
    for _, ev in ipairs(events) do
        if type(ev) == "table" and ev.card_id == card_id and ev.type == "ui_patch" then
            return json_ready(ev)
        end
    end
    return nil
end

-- Persistent widgets for one site (current admin slug).
function M.list(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local slug = param_slug(req)
    local site = require_site_slug(user, resp, slug)
    if not site then return end

    local q = req.params and req.params.q or nil
    local sort = req.params and req.params.sort or nil
    if sort ~= "id" then sort = nil end

    local by_w = placed_map(user.id)
    local widgets = json.array()
    local total = 0
    local ch = get_db(user.id, slug)
    if ch then
        local items = ch:widget_list({ q = q, limit = 500, offset = 0, sort = sort }) or {}
        for _, it in ipairs(items) do
            local key = workspace_state.pair_key(slug, it.id)
            local pids = by_w[key]
            it.source_slug = slug
            it.persistent = true
            -- Compatibility alias for older clients; prefer `persistent` in new UI/API code.
            it.durable = true
            it.placed = (pids and #pids > 0) and true or false
            if pids and #pids > 0 then it.placement_ids = pids end
            table.insert(widgets, it)
            total = total + 1
        end
    end
    H.json_resp(resp, {
        ok = true,
        slug = slug,
        name = site.name or slug,
        widgets = widgets,
        total = total,
    })
end

-- Currently-mounted cards for one site.
function M.live(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local slug = param_slug(req)
    local site = require_site_slug(user, resp, slug)
    if not site then return end

    local cards = json.array()
    local total = 0
    local ids = ui_runtime.list_card_ids(user.id, slug)
    for _, cid in ipairs(ids) do
        local h = ui_runtime.get(user.id, slug, cid)
        if h and not h.disposed then
            local item = json.object()
            item.card_id = cid
            if type(h.strip) == "table" then item.strip = h.strip end
            if h.persistent then item.persistent = true end
            if h.broken then
                item.broken = true
                item.broken_error = h.broken_error and tostring(h.broken_error) or "runtime error"
            end
            table.insert(cards, item)
            total = total + 1
        end
    end
    H.json_resp(resp, {
        ok = true,
        slug = slug,
        name = site.name or slug,
        cards = cards,
        total = total,
    })
end

-- Full UI seed (strip/body/model/runtime) for one persistent widget.
function M.get(req, resp, slug, widget_id)
    local user = require_login(req, resp)
    if not user then return end
    if not require_site_slug(user, resp, slug) then return end
    if type(widget_id) ~= "string" or widget_id == "" then
        return H.error_resp(resp, 400, "widget id required")
    end
    local ch = get_db(user.id, slug)
    if not ch then return H.error_resp(resp, 500, "chat db unavailable") end
    local row = ch:widget_get(widget_id)
    if not row then return H.error_resp(resp, 404, "not found") end

    local out = json.object()
    out.ok = true
    out.id = row.widget_id
    out.source_slug = row.source_slug
    out.persistent = true
    out.durable = true -- compatibility alias; prefer persistent
    out.updated_at = row.updated_at
    out.created_at = row.created_at
    if row.strip_json and row.strip_json ~= "" then
        local okd, d = pcall(json.decode, row.strip_json)
        if okd and type(d) == "table" then out.strip = d end
    end
    if row.body_json and row.body_json ~= "" then
        local okd, d = pcall(json.decode, row.body_json)
        if okd and type(d) == "table" then out.body = d end
    end
    if row.model_json and row.model_json ~= "" then
        local okd, d = pcall(json.decode, row.model_json)
        if okd and type(d) == "table" then out.model = d end
    end
    out.ui = row_to_ui(row)

    local by_w = placed_map(user.id)
    local pids = by_w[workspace_state.pair_key(slug, row.widget_id)]
    out.placed = (pids and #pids > 0) and true or false
    if pids and #pids > 0 then out.placement_ids = pids end
    H.json_resp(resp, out)
end

-- Mount persistent widget (or reuse live handle) and return ui + initial full model patch.
function M.open(req, resp, slug, widget_id)
    local user = require_login(req, resp)
    if not user then return end
    if not require_site_slug(user, resp, slug) then return end
    if type(widget_id) ~= "string" or widget_id == "" then
        return H.error_resp(resp, 400, "widget id required")
    end

    local body = decode_body(req)
    local live_only = body.live == true

    local h = ui_runtime.get(user.id, slug, widget_id)
    if (not h or h.disposed) and not live_only then
        local ch = get_db(user.id, slug)
        if not ch then return H.error_resp(resp, 500, "chat db unavailable") end
        local row = ch:widget_get(widget_id)
        if not row then return H.error_resp(resp, 404, "not found") end
        local ui_env = row_to_ui(row)
        local mh, merr = ui_runtime.mount_from_ui(user.id, slug, ui_env, { message_id = widget_id })
        if not mh then
            return H.error_resp(resp, 500, tostring(merr or "mount failed"))
        end
        h = mh
    elseif not h or h.disposed then
        return H.error_resp(resp, 404, "live card not mounted")
    end

    local ui = handle_to_ui(h, widget_id)
    local patch = patch_for_card(user.id, slug, widget_id)
    local out = json.object()
    out.ok = true
    out.id = widget_id
    out.slug = slug
    out.ui = ui
    out.mounted = true
    if h.broken then
        out.broken = true
        out.broken_error = h.broken_error and tostring(h.broken_error) or "runtime error"
    end
    if patch then out.patch = patch end
    H.json_resp(resp, out)
end

-- Preview interaction: run ui_event_batch against the mounted card.
function M.event(req, resp, slug, widget_id)
    local user = require_login(req, resp)
    if not user then return end
    if not require_site_slug(user, resp, slug) then return end
    if type(widget_id) ~= "string" or widget_id == "" then
        return H.error_resp(resp, 400, "widget id required")
    end
    local body = decode_body(req)
    local events = body.events
    if type(events) ~= "table" then
        if body.node_id and body.event then
            events = json.array()
            local one = json.object()
            one.node_id = body.node_id
            one.event = body.event
            one.value = body.value
            table.insert(events, one)
        else
            return H.error_resp(resp, 400, "events required")
        end
    end

    local handle_client_event = M._handle_ui_client_message
    local patch, err
    if type(handle_client_event) == "function" then
        local payload = json.object()
        payload.type = "ui_event_batch"
        payload.card_id = widget_id
        payload.events = events
        patch, err = handle_client_event(user.id, slug, payload)
    else
        patch, err = ui_runtime.handle_event_batch(
            user.id, slug, widget_id, events, each_message_fn(user.id, slug))
    end
    if not patch then
        local err_s = tostring(err or "handle_failed")
        local out = json.object()
        out.ok = false
        out.error = err_s
        if err_s:find("^broken", 1, true) or err_s:find("broken:", 1, true) then
            out.broken = true
            out.broken_error = err_s:gsub("^broken:%s*", "")
        end
        -- 200 with ok=false so the preview client can freeze the card without treating it as transport error.
        return H.json_resp(resp, out)
    end
    local out = json.object()
    out.ok = true
    out.patch = json_ready(patch)
    H.json_resp(resp, out)
end

function M.delete(req, resp, slug, widget_id)
    local user = require_login(req, resp)
    if not user then return end
    if not require_site_slug(user, resp, slug) then return end
    local ch = get_db(user.id, slug)
    if not ch then return H.error_resp(resp, 500, "chat db unavailable") end
    local row = ch:widget_get(widget_id)
    if not row then return H.error_resp(resp, 404, "not found") end
    local ok = ch:widget_delete(widget_id)
    if not ok then return H.error_resp(resp, 500, "delete failed") end
    pcall(function()
        ui_runtime.dispose(user.id, slug, widget_id)
    end)
    local state = workspace_state.load(workspaces_root(), user.id)
    local closed = workspace_state.remove_widget_placements(state, widget_id, slug)
    if #closed > 0 then
        workspace_state.save(workspaces_root(), user.id, state)
    end
    H.json_resp(resp, { ok = true, closed_placements = closed })
end

return M
