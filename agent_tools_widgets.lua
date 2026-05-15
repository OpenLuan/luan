-- agent_tools_widgets.lua: widget tool handlers (split from agent_tools.execute_tool).
-- Tools: get_widget_states, list_widgets, get_widget, save_widget, delete_widget,
-- restore_widget, catalog (cross-site).
-- When args.slug / source_slug is set (esp. from WA), open that site's .chat.db.

local json = require "fan.json"
local chat_history = require "chat_history"
local ui_util = require "ui_runtime_util"
local ui_runtime_model = require "ui_runtime_model"
local json_ready = ui_util.json_ready

local M = {}

local WA_SLUG = "__workspace_agent__"

--- Shared ctx fields:
--   err, encode_and_maybe_spill (unused), slug, opts, base, WORKSPACES, workspace_base

local function open_chat_db_at(ctx, slug)
    if type(slug) ~= "string" or slug == "" then return nil end
    if slug == ctx.slug and ctx.base then
        return chat_history.open_slug(ctx.base)
    end
    if type(ctx.workspace_base) == "function" and ctx.opts and ctx.opts.user_id then
        local base = ctx.workspace_base(ctx.opts.user_id, slug)
        if base then return chat_history.open_slug(base) end
    end
    return nil
end

local function open_chat_db(ctx)
    return open_chat_db_at(ctx, ctx.slug)
end

-- Resolve owning site for widget CRUD. Prefer explicit slug/source_slug.
local function resolve_owner_slug(ctx, args)
    local a = args or {}
    if type(a.source_slug) == "string" and a.source_slug ~= "" then
        return a.source_slug
    end
    if type(a.slug) == "string" and a.slug ~= "" then
        return a.slug
    end
    return ctx.slug
end

local function site_owned_by_user(user_id, slug)
    if slug == WA_SLUG then return true end
    if not user_id or user_id == 0 then return false end
    local ok, site = pcall(function()
        local ctxpool = require "ctxpool"
        return ctxpool:safe(function(c)
            return c.site("one", "where user_id=? and slug=?", user_id, slug)
        end)
    end)
    return ok and site ~= nil
end

local function mark_placed_on_items(items, ctx, owner_slug)
    local ok_ws, ws_mod = pcall(require, "workspace_state")
    if not ok_ws or not ws_mod then return end
    local st = ws_mod.load(ctx.WORKSPACES, ctx.opts.user_id)
    local placed_map = ws_mod.placements_by_source_widget(st)
    for _, it in ipairs(items or {}) do
        local sid = owner_slug or it.source_slug or ctx.slug
        it.source_slug = sid
        local key = ws_mod.pair_key(sid, it.id or it.widget_id)
        local pids = placed_map[key]
        it.placed = (pids and #pids > 0) and true or false
        if pids and #pids > 0 then it.placement_ids = pids end
    end
end

function M.get_widget_states(ctx, args)
    local ui_runtime = require "ui_runtime"
    local card_ids = args and args.card_ids or nil
    local owner = resolve_owner_slug(ctx, args)
    local res = ui_runtime.collect_widget_states(ctx.opts.user_id, owner, card_ids, {
        only_dirty = false,
        clear_dirty = false,
    })
    return json.encode(res or { ok = true, widgets = json.array() })
end

function M.list_widgets(ctx, args)
    local err = ctx.err
    local owner = resolve_owner_slug(ctx, args)
    if not site_owned_by_user(ctx.opts and ctx.opts.user_id, owner) then
        return err("site not found: " .. tostring(owner))
    end
    local ch = open_chat_db_at(ctx, owner)
    if not ch then return err("chat db unavailable") end
    local function close_ch() pcall(function() ch:close() end) end

    local items = ch:widget_list({
        q = args and args.q,
        limit = args and args.limit,
        offset = args and args.offset,
        sort = args and args.sort,
    })
    local ui_runtime = require "ui_runtime"
    local mounted = {}
    for _, id in ipairs(ui_runtime.list_card_ids(ctx.opts.user_id, owner) or {}) do
        mounted[id] = true
    end
    for _, it in ipairs(items) do
        it.mounted = mounted[it.id] and true or false
        it.source_slug = owner
        it.persistent = true
        -- Compatibility alias for older clients; prefer `persistent` in new code.
        it.durable = true
    end
    mark_placed_on_items(items, ctx, owner)
    close_ch()
    return json.encode({ ok = true, source_slug = owner, widgets = items })
end

-- Cross-site catalog (WA Library / agent discovery).
function M.catalog_widgets(ctx, args)
    local err = ctx.err
    local user_id = ctx.opts and ctx.opts.user_id
    if not user_id then return err("user required") end

    local q = args and args.q or nil
    local filter_slug = args and (args.slug or args.source_slug) or nil
    if type(filter_slug) == "string" and filter_slug == "" then filter_slug = nil end
    local per_site = tonumber(args and args.per_site) or 200
    if per_site < 1 then per_site = 1 end
    if per_site > 500 then per_site = 500 end
    local hard_cap = tonumber(args and args.limit) or 2000
    if hard_cap < 1 then hard_cap = 1 end
    if hard_cap > 5000 then hard_cap = 5000 end

    local items = json.array()
    local total = 0
    local ok_ws, ws_mod = pcall(require, "workspace_state")
    local by_pair = nil
    if ok_ws and ws_mod then
        local st = ws_mod.load(ctx.WORKSPACES, user_id)
        by_pair = ws_mod.placements_by_source_widget(st)
    end

    local function add_from_slug(slug, site_name)
        if total >= hard_cap then return end
        local ch = open_chat_db_at(ctx, slug)
        if not ch then return end
        local rows = ch:widget_list({ q = q, limit = per_site, offset = 0, sort = "updated_at" }) or {}
        pcall(function() ch:close() end)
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
            if by_pair and ws_mod then
                local pids = by_pair[ws_mod.pair_key(slug, it.id)]
                entry.placed = (pids and #pids > 0) and true or false
                if pids and #pids > 0 then entry.placement_ids = pids end
            else
                entry.placed = false
            end
            table.insert(items, entry)
            total = total + 1
        end
    end

    if not filter_slug or filter_slug == WA_SLUG then
        add_from_slug(WA_SLUG, "Workspace Agent")
    end
    if not filter_slug or filter_slug ~= WA_SLUG then
        local ok_sites, sites = pcall(function()
            local ctxpool = require "ctxpool"
            return ctxpool:safe(function(c)
                return c.site("list", "where user_id=? order by sort_order, id", user_id)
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

    return json.encode({
        ok = true,
        items = items,
        total = total,
        capped = total >= hard_cap,
    })
end

function M.get_widget(ctx, args)
    local err = ctx.err
    local owner = resolve_owner_slug(ctx, args)
    if not site_owned_by_user(ctx.opts and ctx.opts.user_id, owner) then
        return err("site not found: " .. tostring(owner))
    end
    local ch = open_chat_db_at(ctx, owner)
    if not ch then return err("chat db unavailable") end
    local function close_ch() pcall(function() ch:close() end) end

    local id = args and (args.id or args.widget_id)
    local row = ch:widget_get(id)
    close_ch()
    if not row then return err("not found") end
    local out = json.object()
    out.ok = true
    out.id = row.widget_id
    out.persistent = true
    out.durable = true -- compatibility alias; prefer persistent
    out.updated_at = row.updated_at
    out.created_at = row.created_at
    out.runtime_ref = row.runtime_ref
    out.source_slug = row.source_slug or owner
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
    do
        local ok_ws, ws_mod = pcall(require, "workspace_state")
        if ok_ws and ws_mod then
            local st = ws_mod.load(ctx.WORKSPACES, ctx.opts.user_id)
            local key = ws_mod.pair_key(owner, id)
            local pids = ws_mod.placements_by_source_widget(st)[key]
            out.placed = (pids and #pids > 0) and true or false
            if pids and #pids > 0 then out.placement_ids = pids end
        end
    end
    return json.encode(out)
end

function M.save_widget(ctx, args)
    local err = ctx.err
    local owner = resolve_owner_slug(ctx, args)
    if not site_owned_by_user(ctx.opts and ctx.opts.user_id, owner) then
        return err("site not found: " .. tostring(owner))
    end
    local ch = open_chat_db_at(ctx, owner)
    if not ch then return err("chat db unavailable") end
    local function close_ch() pcall(function() ch:close() end) end

    local id = args and (args.id or args.widget_id)
    if type(id) ~= "string" or id == "" then
        close_ch()
        return err("widget_id required")
    end
    local runtime_ref = args and args.runtime_ref
    -- Also accept args.runtime as alias (Chat UI envelope field name).
    if runtime_ref == nil and args and args.runtime ~= nil then
        runtime_ref = args.runtime
    end
    local saved_body = args and args.body
    local saved_strip = args and args.strip
    if type(saved_body) ~= "table" or not ui_runtime_model.is_component_type(saved_body.type) then
        close_ch()
        return err("invalid body: expected a Chat UI component node with a supported direct type; pass strip/runtime/model separately, not a complete UI envelope")
    end
    -- save is a complete replacement: omitted optional fields clear the stored values.
    if type(runtime_ref) == "string" and runtime_ref == "" then
        runtime_ref = nil
    end
    local ok_up, uerr = ch:widget_upsert({
        widget_id = id,
        strip = saved_strip,
        body = saved_body,
        model = args and args.model,
        runtime_ref = runtime_ref,
        source_slug = owner,
        replace = true,
    })
    close_ch()
    if not ok_up then return err(uerr or "save failed") end

    local out = json.object()
    out.ok = true
    out.id = id
    out.source_slug = owner

    -- Optional: pin to canvas in one shot (WA-friendly).
    local target = args and args.target
    if target == "workspace" then
        local ok_ws, place_err = pcall(function()
            local ws_mod = require "workspace_state"
            local st = ws_mod.load(ctx.WORKSPACES, ctx.opts.user_id)
            local title = args.title
            if not title and type(args.strip) == "table" then
                title = args.strip.label or args.strip.title
            end
            local placement, perr = ws_mod.place_widget(st, {
                widget_id = id,
                source_slug = owner,
                placement_id = args.placement_id,
                title = title or id,
                layout = args.layout,
                pinned = true,
            })
            if not placement then error(perr or "place failed") end
            ws_mod.save(ctx.WORKSPACES, ctx.opts.user_id, st)
            out.placed = true
            out.placement_id = placement.id
            out.placement = placement
        end)
        if not ok_ws then
            out.place_error = tostring(place_err)
        end
    end

    return json.encode(out)
end

function M.delete_widget(ctx, args)
    local err = ctx.err
    local opts = ctx.opts
    local owner = resolve_owner_slug(ctx, args)
    if not site_owned_by_user(opts and opts.user_id, owner) then
        return err("site not found: " .. tostring(owner))
    end
    local ch = open_chat_db_at(ctx, owner)
    if not ch then return err("chat db unavailable") end
    local function close_ch() pcall(function() ch:close() end) end

    local id = args and (args.id or args.widget_id)
    if type(id) ~= "string" or id == "" then
        close_ch()
        return err("widget_id required")
    end
    local ok_del = ch:widget_delete(id)
    close_ch()
    if not ok_del then return err("delete failed") end
    -- Dispose runtime on owning site
    pcall(function()
        local ui_runtime = require "ui_runtime"
        ui_runtime.dispose(opts.user_id, owner, id)
    end)
    -- Cascade: remove canvas placements that pin this persistent widget
    local closed_placements = json.array()
    pcall(function()
        local ws_mod = require "workspace_state"
        local st = ws_mod.load(ctx.WORKSPACES, opts.user_id)
        closed_placements = ws_mod.remove_widget_placements(st, id, owner)
        if closed_placements and #closed_placements > 0 then
            ws_mod.save(ctx.WORKSPACES, opts.user_id, st)
        end
    end)
    return json.encode({
        ok = true,
        id = id,
        source_slug = owner,
        closed_placements = closed_placements,
    })
end

function M.restore_widget(ctx, args)
    local err = ctx.err
    local slug, opts = ctx.slug, ctx.opts
    -- Optional cross-slug restore: read the widget from another site's chat db
    -- (e.g. pin a site widget onto the WA canvas) while mounting here.
    local src_slug = args and type(args.source_slug) == "string" and args.source_slug ~= "" and args.source_slug
        or (args and type(args.slug) == "string" and args.slug ~= "" and args.slug)
        or slug
    if not site_owned_by_user(opts and opts.user_id, src_slug) then
        return err("site not found: " .. tostring(src_slug))
    end
    local ch = open_chat_db_at(ctx, src_slug)
    if not ch then return err("chat db unavailable") end
    local function close_ch() pcall(function() ch:close() end) end

    local id = args and (args.id or args.widget_id)
    local row = ch:widget_get(id)
    close_ch()
    if not row then return err("not found") end
    local ui_runtime = require "ui_runtime"
    -- Build ui envelope; mount_from_ui prefers widgets.model_json over schema seeds.
    local ui_env = { id = id, persistent = true }
    if row.body_json and row.body_json ~= "" then
        local okd, d = pcall(json.decode, row.body_json)
        if okd and type(d) == "table" then ui_env.body = d end
    end
    if row.strip_json and row.strip_json ~= "" then
        local okd, d = pcall(json.decode, row.strip_json)
        if okd and type(d) == "table" then ui_env.strip = d end
    end
    if type(row.runtime_ref) == "string" and row.runtime_ref ~= "" then
        ui_env.runtime = row.runtime_ref
    end
    -- Keep the owning slug so exec_module/call_module target the source site.
    if type(row.source_slug) == "string" and row.source_slug ~= "" then
        ui_env.source_slug = row.source_slug
    elseif src_slug ~= slug then
        ui_env.source_slug = src_slug
    end
    -- Prefer model_json body when present (live snapshot)
    if row.model_json and row.model_json ~= "" then
        local okd, d = pcall(json.decode, row.model_json)
        if okd and type(d) == "table" then
            if type(d.body) == "table" then ui_env.body = d.body end
            if type(d.strip) == "table" then ui_env.strip = d.strip end
        end
    end
    local h = ui_runtime.mount_from_ui(opts.user_id, slug, ui_env, { message_id = id })
    if not h then return err("mount failed") end
    local state = ui_runtime.snapshot_ai_state(opts.user_id, slug, id)
    local ui = json.object()
    ui.version = 1
    ui.id = id
    ui.persistent = true
    if type(h.strip) == "table" and next(h.strip) ~= nil then
        ui.strip = json_ready(h.strip)
    end
    if type(h.body) == "table" then
        ui.body = json_ready(h.body)
    end
    if h.broken then
        ui.broken = true
        ui.broken_error = h.broken_error and tostring(h.broken_error) or "runtime error"
    end
    local out = json.object()
    out.ok = true
    out.id = id
    out.mounted = true
    out.state = json_ready(state or json.object())
    out.ui = ui
    if h.broken then
        out.broken = true
        out.broken_error = ui.broken_error
    end
    -- Optional: pin onto workspace canvas when target=workspace.
    -- Placement keeps source_slug; widget body stays in source site db (no copy to WA).
    local target = args and args.target
    if target == "workspace" then
        local ok_ws, place_err = pcall(function()
            local ws_mod = require "workspace_state"
            local st = ws_mod.load(ctx.WORKSPACES, opts.user_id)
            local pin_slug = src_slug
            if type(pin_slug) ~= "string" or pin_slug == "" then pin_slug = slug end
            local placement, perr = ws_mod.place_widget(st, {
                widget_id = id,
                source_slug = pin_slug,
                placement_id = args and args.placement_id,
                title = (args and args.title) or (ui.strip and ui.strip.label) or id,
                layout = args and args.layout,
                pinned = true,
            })
            if not placement then error(perr or "place failed") end
            ws_mod.save(ctx.WORKSPACES, opts.user_id, st)
            out.placed = true
            out.placement_id = placement.id
            out.source_slug = pin_slug
            out.placement = placement
        end)
        if not ok_ws then
            out.place_error = tostring(place_err)
        end
    end
    return json.encode(out)
end

function M.widget(ctx, args)
    local err = ctx.err
    local action = args and args.action
    if action == "states" then
        return M.get_widget_states(ctx, args)
    elseif action == "list" then
        return M.list_widgets(ctx, args)
    elseif action == "catalog" then
        return M.catalog_widgets(ctx, args)
    elseif action == "get" then
        return M.get_widget(ctx, args)
    elseif action == "save" then
        return M.save_widget(ctx, args)
    elseif action == "delete" then
        return M.delete_widget(ctx, args)
    elseif action == "restore" then
        return M.restore_widget(ctx, args)
    end
    return err("invalid widget action: use states|list|catalog|get|save|restore|delete")
end

return M
