-- ui_runtime.lua
-- Ephemeral streamed-widget runtime store (facade).
-- Keyed by userId + slug + cardId (ui.id). Live model is NEVER written back into history.
-- Mount: prepare_content / remount_from_history (connect) / ensure_mounted (event recovery).
-- Events: handle_event_batch → ensure_mounted → diff → ui_patch (no empty-handle fallback).
-- Split (P3): model/patch → ui_runtime_model; runtime env/actions → ui_runtime_env;
--   sources bind/http/ws → ui_runtime_sources; shared helpers → ui_runtime_util.

local json = require "fan.json"
local ui_util = require "ui_runtime_util"
local ui_model = require "ui_runtime_model"
local ui_env = require "ui_runtime_env"
local ui_runtime_sources = require "ui_runtime_sources"

local M = {}

local non_empty_id = ui_util.non_empty_id

local walk_nodes = ui_model.walk_nodes
local snapshot_flat = ui_model.snapshot_flat
local diff_flat = ui_model.diff_flat
local full_set_from_handle = ui_model.full_set_from_handle
local ensure_node = ui_model.ensure_node
local write_change = ui_model.write_change
local ensure_model_actions_from_body = ui_model.ensure_model_actions_from_body
local overlay_model_on_body = ui_model.overlay_model_on_body
local resolve_body = ui_model.resolve_body
local is_component_type = ui_model.is_component_type

M.model_from_body = ui_model.model_from_body
M.ensure_ui_id = ui_model.ensure_ui_id

-- runtimes[user_id][slug][card_id] = handle
local runtimes = {}

local function ensure_slug(user_id, slug)
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    if user_id == "" or slug == "" then
        return nil
    end
    local by_user = runtimes[user_id]
    if not by_user then
        by_user = {}
        runtimes[user_id] = by_user
    end
    local by_slug = by_user[slug]
    if not by_slug then
        by_slug = {}
        by_user[slug] = by_slug
    end
    return by_slug
end

local function new_handle(user_id, slug, card_id, opts)
    opts = opts or {}
    return {
        user_id = tostring(user_id),
        slug = tostring(slug),
        card_id = tostring(card_id),
        source_slug = opts.source_slug,
        persistent = opts.persistent and true or false,
        model = opts.model or {},
        handlers = opts.handlers or {},
        onmount = nil,
        strip = opts.strip or {},
        body = opts.body,
        runtime_src = opts.runtime_src,
        sources = opts.sources or {},
        sources_def = opts.sources_def or {},
        dirty_ai = {},
        card_dirty = false,
        created_at = os.time(),
        disposed = false,
        broken = false,
        broken_error = nil,
        _poll_stop = false,
        _ws_unsubs = {},
        _pending_client_actions = {},
    }
end

local patch_publisher = nil

function M.set_patch_publisher(fn)
    patch_publisher = type(fn) == "function" and fn or nil
end

local function publish_card_event(user_id, slug, payload)
    if type(patch_publisher) ~= "function" or type(payload) ~= "table" then return end
    pcall(patch_publisher, user_id, slug, payload)
end

local function publish_patch_if_any(user_id, slug, patch)
    if type(patch) ~= "table" then return end
    local set = patch.set
    local has_set = type(set) == "table" and next(set) ~= nil
    local has_ca = type(patch.client_actions) == "table" and #patch.client_actions > 0
    if not has_set and not has_ca then return end
    publish_card_event(user_id, slug, patch)
end

local ws_source_bus = {}

local function ws_bus_key(slug, path)
    return tostring(slug or "") .. "\0" .. tostring(path or "")
end

function M.ws_source_publish(slug, path, frame)
    local key = ws_bus_key(slug, path)
    local subs = ws_source_bus[key]
    if type(subs) ~= "table" then return 0 end
    local n = 0
    for _, entry in pairs(subs) do
        if type(entry) == "table" and type(entry.on_frame) == "function" then
            pcall(entry.on_frame, frame)
            n = n + 1
        end
    end
    return n
end

local function ws_source_subscribe(slug, path, card_id, on_frame)
    local key = ws_bus_key(slug, path)
    local subs = ws_source_bus[key]
    if not subs then
        subs = {}
        ws_source_bus[key] = subs
    end
    local token = tostring(card_id) .. ":" .. tostring(os.time()) .. ":" .. tostring(math.random(100000, 999999))
    subs[token] = { card_id = card_id, on_frame = on_frame }
    return function()
        local s = ws_source_bus[key]
        if s then s[token] = nil end
    end
end

local function mark_handle_broken(h, err)
    if not h or h.disposed then return end
    h.broken = true
    h.broken_error = err and tostring(err) or "runtime error"
    h._poll_stop = true
    if type(h._ws_unsubs) == "table" then
        for _, unsub in ipairs(h._ws_unsubs) do
            pcall(unsub)
        end
        h._ws_unsubs = {}
    end
end

function M.mark_broken(user_id, slug, card_id, err)
    local h = M.get(user_id, slug, card_id)
    if h then mark_handle_broken(h, err) end
    return h
end

function M.is_broken(user_id, slug, card_id)
    local h = M.get(user_id, slug, card_id)
    return h and h.broken or false
end

local function cleanup_handle_side_effects(h)
    if not h then return end
    h._poll_stop = true
    if type(h._ws_unsubs) == "table" then
        for _, unsub in ipairs(h._ws_unsubs) do
            pcall(unsub)
        end
        h._ws_unsubs = {}
    end
end

function M.create(user_id, slug, card_id, opts)
    local by_slug = ensure_slug(user_id, slug)
    if not by_slug then return nil end
    card_id = tostring(card_id or "")
    if card_id == "" then return nil end
    local existing = by_slug[card_id]
    if existing and not existing.disposed then
        cleanup_handle_side_effects(existing)
        existing.disposed = true
    end
    local h = new_handle(user_id, slug, card_id, opts)
    by_slug[card_id] = h
    return h
end

function M.get(user_id, slug, card_id)
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    card_id = tostring(card_id or "")
    local by_user = runtimes[user_id]
    local by_slug = by_user and by_user[slug]
    local h = by_slug and by_slug[card_id]
    if h and h.disposed then return nil end
    return h
end

function M.dispose(user_id, slug, card_id)
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    card_id = tostring(card_id or "")
    local by_user = runtimes[user_id]
    local by_slug = by_user and by_user[slug]
    if not by_slug then return false end
    local h = by_slug[card_id]
    if not h then return false end
    cleanup_handle_side_effects(h)
    h.disposed = true
    by_slug[card_id] = nil
    return true
end

function M.dispose_conversation(user_id, slug)
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    local by_user = runtimes[user_id]
    local by_slug = by_user and by_user[slug]
    if not by_slug then return 0 end
    local n = 0
    for id, h in pairs(by_slug) do
        if h then
            cleanup_handle_side_effects(h)
            h.disposed = true
            n = n + 1
        end
        by_slug[id] = nil
    end
    by_user[slug] = nil
    return n
end

function M.dispose_user(user_id)
    user_id = tostring(user_id or "")
    local by_user = runtimes[user_id]
    if not by_user then return 0 end
    local n = 0
    for slug, by_slug in pairs(by_user) do
        if type(by_slug) == "table" then
            for id, h in pairs(by_slug) do
                if h then
                    cleanup_handle_side_effects(h)
                    h.disposed = true
                    n = n + 1
                end
                by_slug[id] = nil
            end
        end
        by_user[slug] = nil
    end
    runtimes[user_id] = nil
    return n
end

function M.list_card_ids(user_id, slug)
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    local out = {}
    local by_user = runtimes[user_id]
    local by_slug = by_user and by_user[slug]
    if not by_slug then return out end
    for id, h in pairs(by_slug) do
        if h and not h.disposed then
            out[#out + 1] = id
        end
    end
    return out
end

function M.mark_ai_dirty(user_id, slug, card_id, node_id)
    local h = M.get(user_id, slug, card_id)
    if not h then return false end
    node_id = tostring(node_id or "")
    if node_id == "" then return false end
    h.dirty_ai[node_id] = true
    h.card_dirty = true
    return true
end

function M.take_ai_dirty(user_id, slug, card_id)
    local h = M.get(user_id, slug, card_id)
    if not h then return {} end
    local out = h.dirty_ai
    h.dirty_ai = {}
    h.card_dirty = false
    return out
end

function M.build_connect_sync_events(user_id, slug)
    local out = {}
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    local by_user = runtimes[user_id]
    local by_slug = by_user and by_user[slug]
    if not by_slug then return out end
    for id, h in pairs(by_slug) do
        if h and not h.disposed then
            local set = full_set_from_handle(h)
            if set then
                out[#out + 1] = {
                    type = "ui_patch",
                    card_id = id,
                    set = set,
                    force = true,
                }
            end
            if h.broken then
                out[#out + 1] = {
                    type = "ui_broken",
                    card_id = id,
                    error = h.broken_error and tostring(h.broken_error) or "runtime error",
                }
            end
        end
    end
    return out
end

-- Wire sources + env (needs store locals / model helpers).
ui_runtime_sources.wire({
    walk_nodes = walk_nodes,
    model_from_body = M.model_from_body,
    mark_handle_broken = mark_handle_broken,
    snapshot_flat = snapshot_flat,
    diff_flat = diff_flat,
    publish_patch_if_any = publish_patch_if_any,
    publish_card_event = publish_card_event,
    ws_source_subscribe = ws_source_subscribe,
})

M.resolve_source_path = ui_runtime_sources.resolve_source_path
M.load_static_sources = ui_runtime_sources.load_static_sources
M.fetch_http_source = ui_runtime_sources.fetch_http_source
M.fetch_http_sources = ui_runtime_sources.fetch_http_sources
M.apply_binds = ui_runtime_sources.apply_binds
M.count_nodes = ui_runtime_sources.count_nodes
M.rehydrate_sources = ui_runtime_sources.rehydrate_sources
M.start_http_polls = ui_runtime_sources.start_http_polls
M.start_ws_sources = ui_runtime_sources.start_ws_sources

ui_env.wire({
    mark_handle_broken = mark_handle_broken,
    snapshot_flat = snapshot_flat,
    diff_flat = diff_flat,
    publish_patch_if_any = publish_patch_if_any,
    rehydrate_sources = function(h, opts)
        return M.rehydrate_sources(h, opts)
    end,
})

M.load_runtime_script = ui_env.load_runtime_script
M.run_mount_lifecycle = ui_env.run_mount_lifecycle

local persist_widget

function M.handle_event_batch(user_id, slug, card_id, events, each_message_fn)
    card_id = tostring(card_id or "")
    if card_id == "" then return nil, "card_id required" end
    if type(events) ~= "table" then return nil, "events required" end

    local h = M.ensure_mounted(user_id, slug, card_id, each_message_fn)
    if not h then
        return nil, "not_mounted"
    end
    if h.disposed then return nil, "outdated" end
    if h.broken then
        return nil, "broken: " .. tostring(h.broken_error or "runtime error")
    end
    ensure_model_actions_from_body(h)

    local before = snapshot_flat(h)
    h._event_baseline = before
    local client_actions = {}

    for _, ev in ipairs(events) do
        if h.broken then break end
        if type(ev) == "table" then
            local node_id = tostring(ev.node_id or "")
            local et = tostring(ev.event or "")
            if node_id ~= "" and et ~= "" then
                local handlers = h.handlers[node_id] or {}
                if et == "change" then
                    write_change(h, node_id, ev.value)
                    if not ui_env.call_handler(h, handlers.onchange, ev.value) then break end
                elseif et == "close" then
                    if type(handlers.onclose) == "function" then
                        h._pending_client_actions = {}
                        if not ui_env.call_handler(h, handlers.onclose, ev.value) then break end
                        if type(h._pending_client_actions) == "table" then
                            for _, ca in ipairs(h._pending_client_actions) do
                                if type(ca) == "table" and type(ca.type) == "string" then
                                    client_actions[#client_actions + 1] = ca
                                end
                            end
                            h._pending_client_actions = {}
                        end
                        M.rehydrate_sources(h, { on_action_only = true, fetch_http = true })
                    else
                        write_change(h, node_id, false)
                    end
                elseif et == "click" then
                    if type(handlers.onclick) == "function" then
                        h._pending_client_actions = {}
                        if not ui_env.call_handler(h, handlers.onclick, ev.value) then break end
                        if type(h._pending_client_actions) == "table" then
                            for _, ca in ipairs(h._pending_client_actions) do
                                if type(ca) == "table" and type(ca.type) == "string" then
                                    client_actions[#client_actions + 1] = ca
                                end
                            end
                            h._pending_client_actions = {}
                        end
                        M.rehydrate_sources(h, { on_action_only = true, fetch_http = true })
                    end

                    local node = h.model[node_id]
                    local action = node and node.action
                    if type(action) == "table" then
                        local ok_a, aerr, acts = ui_env.run_action(user_id, slug, h, action)
                        if not ok_a then
                            client_actions[#client_actions + 1] = {
                                type = "toast",
                                level = "error",
                                text = tostring(aerr or "action failed"),
                            }
                        elseif type(acts) == "table" then
                            for _, ca in ipairs(acts) do
                                client_actions[#client_actions + 1] = ca
                            end
                        end
                    end
                end
            end
        end
    end

    if h.broken then
        h._event_baseline = nil
        return nil, "broken: " .. tostring(h.broken_error or "runtime error")
    end

    before = h._event_baseline or before
    h._event_baseline = nil
    local after = snapshot_flat(h)
    local set = diff_flat(before, after)

    if h.persistent then
        persist_widget(user_id, slug, h)
    end

    local out = {
        type = "ui_patch",
        card_id = card_id,
        set = set or json.object(),
    }
    if #client_actions > 0 then
        local arr = json.array()
        for i = 1, #client_actions do
            arr[i] = client_actions[i]
        end
        out.client_actions = arr
    end
    return out
end

function M.handle_event(user_id, slug, card_id, node_id, event, value)
    return M.handle_event_batch(user_id, slug, card_id, {
        { node_id = node_id, event = event, value = value },
    })
end

function M.bind_handlers(user_id, slug, card_id, handlers)
    local h = M.get(user_id, slug, card_id)
    if not h then
        h = M.create(user_id, slug, card_id, {})
    end
    if not h then return nil end
    if type(handlers) == "table" then
        for node_id, hn in pairs(handlers) do
            if type(hn) == "table" then
                h.handlers[tostring(node_id)] = hn
            end
        end
    end
    return h
end

function M.set_model_fields(user_id, slug, card_id, fields)
    local h = M.get(user_id, slug, card_id)
    if not h then
        h = M.create(user_id, slug, card_id, {})
    end
    if not h or type(fields) ~= "table" then return h end
    for node_id, props in pairs(fields) do
        if type(props) == "table" then
            local n = ensure_node(h, node_id)
            for k, v in pairs(props) do
                n[k] = v
            end
        end
    end
    return h
end

function M.snapshot_ai_state(user_id, slug, card_id)
    local h = M.get(user_id, slug, card_id)
    if not h then return nil end
    local state = json.object()
    local n = 0
    for node_id, node in pairs(h.model) do
        if type(node) == "table" and node.ai then
            local v = node.value
            if v == nil then v = node.text end
            if v == nil then v = node.checked end
            state[tostring(node_id)] = v
            n = n + 1
        end
    end
    if n == 0 then return nil end
    return state
end

function M.collect_widget_states(user_id, slug, card_ids, opts)
    opts = opts or {}
    local only_dirty = opts.only_dirty ~= false
    local clear_dirty = opts.clear_dirty ~= false
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")

    local ids = {}
    if type(card_ids) == "table" and #card_ids > 0 then
        for _, id in ipairs(card_ids) do
            ids[#ids + 1] = tostring(id)
        end
    else
        local by_user = runtimes[user_id]
        local by_slug = by_user and by_user[slug]
        if by_slug then
            for id, h in pairs(by_slug) do
                if h and not h.disposed then
                    if (not only_dirty) or h.card_dirty then
                        ids[#ids + 1] = id
                    end
                end
            end
        end
    end

    local widgets = json.array()
    for _, id in ipairs(ids) do
        local h = M.get(user_id, slug, id)
        if h and not h.disposed then
            if (not only_dirty) or h.card_dirty then
                local state = M.snapshot_ai_state(user_id, slug, id)
                if state then
                    local item = json.object()
                    item.card_id = id
                    item.state = state
                    widgets[#widgets + 1] = item
                    if clear_dirty then
                        h.dirty_ai = {}
                        h.card_dirty = false
                    end
                elseif clear_dirty and h then
                    h.dirty_ai = {}
                    h.card_dirty = false
                end
            end
        end
    end

    local result = json.object()
    result.ok = true
    result.widgets = widgets
    return result
end

function M.build_inject_messages(user_id, slug, gen_id_fn)
    local result = M.collect_widget_states(user_id, slug, nil, {
        only_dirty = true,
        clear_dirty = true,
    })
    if not result or not result.widgets or #result.widgets == 0 then
        return nil
    end
    local card_ids = json.array()
    for _, w in ipairs(result.widgets) do
        card_ids[#card_ids + 1] = w.card_id
    end
    local tc_id = "uiobs_"
    if type(gen_id_fn) == "function" then
        -- Keep 128 bits from the hex generator, leaving room below API limits.
        tc_id = tc_id .. tostring(gen_id_fn()):sub(1, 32)
    else
        tc_id = tc_id .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
    end
    local args_obj = json.object()
    args_obj.card_ids = card_ids
    local args_str = "{}"
    do
        local ok, enc = pcall(json.encode, args_obj)
        if ok and type(enc) == "string" then args_str = enc end
    end
    local content_str = "{}"
    do
        local ok, enc = pcall(json.encode, result)
        if ok and type(enc) == "string" then content_str = enc end
    end

    local tc = json.object()
    tc.id = tc_id
    tc.type = "function"
    tc["function"] = {
        name = "get_widget_states",
        arguments = args_str,
    }
    local tool_calls = json.array()
    tool_calls[1] = tc

    local assistant_msg = {
        role = "assistant",
        content = "",
        tool_calls = tool_calls,
    }
    local tool_msg = {
        role = "tool",
        tool_call_id = tc_id,
        content = content_str,
    }
    return assistant_msg, tool_msg
end

function M.list_dirty_cards(user_id, slug)
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    local out = {}
    local by_user = runtimes[user_id]
    local by_slug = by_user and by_user[slug]
    if not by_slug then return out end
    for id, h in pairs(by_slug) do
        if h and not h.disposed and h.card_dirty then
            out[#out + 1] = id
        end
    end
    return out
end

function M._reset_all()
    runtimes = {}
end

local function open_site_chat_db(user_id, slug)
    local chat_history = require "chat_history"
    local agent_tools = require "agent_tools"
    local base = agent_tools.workspace_base(user_id, slug)
    if not base then return nil end
    return chat_history.open_slug(base)
end

local function decode_json_obj(s)
    if type(s) ~= "string" or s == "" then return nil end
    local ok, d = pcall(json.decode, s)
    if ok and type(d) == "table" then return d end
    return nil
end

local function load_saved_widget(user_id, slug, card_id)
    if type(card_id) ~= "string" or card_id == "" then return nil end
    if card_id:sub(1, 5) == "auto:" then return nil end
    local row
    pcall(function()
        local ch = open_site_chat_db(user_id, slug)
        if not ch then return end
        row = ch:widget_get(card_id)
        pcall(function() ch:close() end)
    end)
    return row
end

persist_widget = function(user_id, slug, h)
    if not h or not h.persistent then return end
    if type(h.card_id) == "string" and h.card_id:sub(1, 5) == "auto:" then return end
    pcall(function()
        local ch = open_site_chat_db(user_id, slug)
        if not ch then return end
        -- Empty string must stay nil: widget_upsert uses SQL COALESCE, and "" would
        -- wipe a previously saved runtime_ref (buttons go dead after model-only saves).
        local runtime_ref = nil
        if type(h.runtime_src) == "string" and h.runtime_src ~= "" then
            runtime_ref = h.runtime_src
        elseif type(h.runtime_src) == "table" and h.runtime_src.module then
            runtime_ref = "module:" .. tostring(h.runtime_src.module)
        end
        ch:widget_upsert({
            widget_id = h.card_id,
            strip = h.strip,
            body = h.body,
            model = h.model,
            runtime_ref = runtime_ref,
            source_slug = h.source_slug,
        })
        pcall(function() ch:close() end)
    end)
end

function M.mount_from_ui(user_id, slug, ui, opts)
    opts = opts or {}
    if type(ui) ~= "table" then return nil, "no ui" end
    local id, id_changed = M.ensure_ui_id(ui, opts.message_id or opts.seed)
    if not id then return nil, "no id" end

    local saved = load_saved_widget(user_id, slug, id)
    local saved_model = saved and decode_json_obj(saved.model_json) or nil
    local has_saved_model = type(saved_model) == "table" and next(saved_model) ~= nil
    local saved_strip = saved and decode_json_obj(saved.strip_json) or nil
    local saved_body = saved and decode_json_obj(saved.body_json) or nil

    local body = resolve_body(ui)
    if (not body) and type(saved_body) == "table" then
        body = saved_body
    end
    local strip = nil
    if type(ui.strip) == "table" then
        strip = ui.strip
    elseif type(saved_strip) == "table" then
        strip = saved_strip
    end
    if has_saved_model and type(saved_strip) == "table" then
        strip = saved_strip
    end

    local runtime_src = ui.runtime
    if runtime_src == nil and saved and type(saved.runtime_ref) == "string" and saved.runtime_ref ~= "" then
        runtime_src = saved.runtime_ref
    end

    local source_slug = ui.source_slug
    if source_slug == nil and saved and type(saved.source_slug) == "string" and saved.source_slug ~= "" then
        source_slug = saved.source_slug
    end

    local sources = M.load_static_sources(ui.sources)
    M.fetch_http_sources(slug, sources, ui.sources)
    if body or strip then
        M.apply_binds(body, strip, sources)
    end

    local model = M.model_from_body(body)
    if type(ui.model) == "table" then
        for k, v in pairs(ui.model) do
            model[k] = v
        end
    end
    local persistent = not not ui.persistent
    if has_saved_model then
        persistent = true
        for k, v in pairs(saved_model) do
            model[k] = v
        end
        overlay_model_on_body(body, model)
        ui.persistent = true
    end

    local h = M.create(user_id, slug, id, {
        persistent = persistent,
        model = model,
        strip = strip or {},
        body = body,
        runtime_src = runtime_src,
        source_slug = source_slug,
        sources = sources,
        sources_def = ui.sources,
    })
    if not h then return nil, "create failed" end

    if type(body) == "table" and M.count_nodes(body) > 80 then
        mark_handle_broken(h, "node limit exceeded (max 80)")
    end

    if not h.broken then
        h._mount_baseline = snapshot_flat(h)
    end

    if runtime_src ~= nil and not h.broken then
        M.load_runtime_script(h, runtime_src)
    end

    if not h.broken then
        M.run_mount_lifecycle(h)
    else
        h._mount_baseline = nil
    end

    if not h.broken then
        M.start_ws_sources(h)
        M.start_http_polls(h)
    end

    if h.broken then
        publish_card_event(user_id, slug, {
            type = "ui_broken",
            card_id = h.card_id,
            error = h.broken_error,
        })
    end

    persist_widget(user_id, slug, h)
    return h, id_changed and id or nil
end

local function find_next_ui_fence(text, pos)
    if type(text) ~= "string" or text == "" then return nil end
    pos = pos or 1
    if pos < 1 then pos = 1 end
    if pos > #text then return nil end
    local function first_of(langs)
        local best_s, best_e, best_lang, best_inner = nil, nil, nil, nil
        for _, lang in ipairs(langs) do
            local esc = lang:gsub("%-", "%%-")
            local pat = "```" .. esc .. "%s*\n(.-)```"
            local s, e, inner = text:find(pat, pos)
            if s and (not best_s or s < best_s) then
                best_s, best_e, best_lang, best_inner = s, e, lang, inner
            end
        end
        if not best_s then return nil end
        return best_s, best_e, best_lang, best_inner
    end
    local s, e, lang, inner = first_of({ "ui", "cell", "json-ui" })
    if not s then
        s, e, lang, inner = first_of({ "json" })
    end
    if not s then return nil end
    return s, e, lang, inner
end

local function find_ui_fence(text)
    local s, e, lang, inner = find_next_ui_fence(text, 1)
    if not s then return nil end
    return text:sub(1, s - 1), lang, inner, text:sub(e + 1)
end

local function classify_ui_object(obj)
    if type(obj) ~= "table" then return nil end
    if type(obj.ui) == "table" then return obj.ui, obj, "ui" end
    if type(obj.cell) == "table" then return obj.cell, obj, "cell" end
    if is_component_type(obj.type)
        or (type(obj.body) == "table" and is_component_type(obj.body.type)) then
        return obj, obj, "bare"
    end
    return nil
end

local function trim_ui_root_tail(src)
    local t = tostring(src or "")
    local depth = 0
    local in_str = false
    local esc = false
    for i = 1, #t do
        local c = t:sub(i, i)
        if in_str then
            if esc then
                esc = false
            elseif c == "\\" then
                esc = true
            elseif c == '"' then
                in_str = false
            end
        else
            if c == '"' then
                in_str = true
            elseif c == "{" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == "]" then
                depth = depth - 1
                if depth == 0 then
                    local tail = t:sub(i + 1)
                    local j = 1
                    while j <= #tail do
                        local tc = tail:sub(j, j)
                        if tc:match("%s") then
                            j = j + 1
                        elseif tc == "}" then
                            j = j + 1
                        elseif tc == "\\" and tail:sub(j + 1, j + 1):match("[nrt]") then
                            j = j + 2
                        else
                            return t
                        end
                    end
                    return t:sub(1, i)
                end
            end
        end
    end
    return t
end

local function repair_ui_json_text(src)
    if type(src) ~= "string" then return src end
    local t = src:match("^%s*(.-)%s*$") or src
    if t == "" then return t end

    t = trim_ui_root_tail(t)
    local out = {}
    local depth = 0
    local in_str = false
    local esc = false
    local changed = false

    for i = 1, #t do
        local c = t:sub(i, i)
        if in_str then
            if esc then
                out[#out + 1] = c
                esc = false
            elseif c == "\\" then
                out[#out + 1] = c
                esc = true
            elseif c == "\"" then
                out[#out + 1] = c
                in_str = false
            elseif c == "\n" then
                out[#out + 1] = "\\n"
                changed = true
            elseif c == "\r" then
                out[#out + 1] = "\\r"
                changed = true
            elseif c == "\t" then
                out[#out + 1] = "\\t"
                changed = true
            else
                out[#out + 1] = c
            end
        else
            out[#out + 1] = c
            if c == "\"" then
                in_str = true
            elseif c == "{" then
                depth = depth + 1
            elseif c == "}" then
                depth = math.max(0, depth - 1)
            end
        end
    end

    if not in_str and depth > 0 and depth <= 8 then
        for _ = 1, depth do out[#out + 1] = "}" end
        changed = true
    end
    if not changed then return t end
    return table.concat(out)
end

local function decode_ui_json_text(src)
    if type(src) ~= "string" then return nil end
    local ok, dec = pcall(json.decode, src)
    if ok and type(dec) == "table" then return dec end
    local fixed = repair_ui_json_text(src)
    if fixed == src then return nil end
    ok, dec = pcall(json.decode, fixed)
    if ok and type(dec) == "table" then return dec, fixed end
    return nil
end

function M.extract_ui(payload)
    local obj = payload
    if type(payload) == "string" then
        local t = payload:match("^%s*(.-)%s*$")
        if not t or t == "" then return nil end
        obj = nil
        if t:sub(1, 1) == "{" then
            obj = decode_ui_json_text(t)
        end
        if not obj then
            local _before, _lang, fence = find_ui_fence(t)
            if fence then
                obj = decode_ui_json_text(fence)
                if not obj then return nil end
            else
                return nil
            end
        end
    end
    return classify_ui_object(obj)
end

local function encode_ui_payload(ui, root, kind)
    if kind == "ui" or kind == "cell" then
        root[kind] = ui
        local ok, enc = pcall(json.encode, root)
        if ok and type(enc) == "string" then return enc end
        return nil
    end
    local ok, enc = pcall(json.encode, ui)
    if ok and type(enc) == "string" then return enc end
    return nil
end

local function mount_one_ui(user_id, slug, ui, seed)
    if type(ui) ~= "table" then return nil end
    local h = M.mount_from_ui(user_id, slug, ui, { message_id = seed })
    if not h then return nil end
    if h.broken then
        ui.broken = true
        ui.broken_error = h.broken_error
    end
    return h
end

function M.prepare_content(user_id, slug, content, seed)
    if type(content) ~= "string" then
        local ui = select(1, M.extract_ui(content))
        if not ui then return content, nil end
        local h = mount_one_ui(user_id, slug, ui, seed)
        return content, h and h.card_id or nil
    end

    local t = content
    if t == "" then return content, nil end

    local trimmed = t:match("^%s*(.-)%s*$") or t
    if trimmed:sub(1, 1) == "{" and not find_next_ui_fence(trimmed, 1) then
        local dec = decode_ui_json_text(trimmed)
        if dec then
            local ui, root, kind = classify_ui_object(dec)
            if ui then
                local h = mount_one_ui(user_id, slug, ui, seed)
                if not h then return content, nil end
                local enc = encode_ui_payload(ui, root, kind)
                if enc then return enc, h.card_id end
                return content, h.card_id
            end
        end
    end

    local out = {}
    local pos = 1
    local n = 0
    local last_id = nil
    while true do
        local s, e, lang, inner = find_next_ui_fence(t, pos)
        if not s then
            out[#out + 1] = t:sub(pos)
            break
        end
        out[#out + 1] = t:sub(pos, s - 1)
        local fence_body = inner
        local dec, repaired = decode_ui_json_text(inner)
        if dec then
            if repaired then fence_body = repaired end
            local ui, root, kind = classify_ui_object(dec)
            if ui then
                n = n + 1
                local seed_i = seed
                if n > 1 and seed_i then
                    seed_i = tostring(seed_i) .. ":" .. tostring(n)
                elseif n > 1 then
                    seed_i = "fence_" .. tostring(n)
                end
                local h = mount_one_ui(user_id, slug, ui, seed_i)
                if h then
                    last_id = h.card_id
                    local enc = encode_ui_payload(ui, root, kind)
                    if enc then fence_body = enc end
                end
            end
        end
        out[#out + 1] = "```" .. tostring(lang or "ui") .. "\n" .. fence_body .. "\n```"
        pos = e + 1
    end

    if n == 0 then
        local ui = select(1, M.extract_ui(content))
        if not ui then return content, nil end
        local h = mount_one_ui(user_id, slug, ui, seed)
        return content, h and h.card_id or nil
    end
    return table.concat(out), last_id
end

function M.prepare_history_message(user_id, slug, msg, seed)
    if type(msg) ~= "table" then return msg end
    local role = msg.role
    if role == "tool" and type(msg.content) == "string" then
        local seed2 = seed or msg.tool_call_id
        msg.content = M.prepare_content(user_id, slug, msg.content, seed2)
    elseif role == "assistant" and type(msg.content) == "string" and msg.content ~= "" then
        local seed2 = seed or ("asst_" .. tostring(os.time()))
        local c = msg.content
        if M.content_looks_like_ui(c) then
            msg.content = M.prepare_content(user_id, slug, c, seed2)
        end
    end
    return msg
end

function M.content_looks_like_ui(c)
    if type(c) ~= "string" or c == "" then return false end
    if c:find("```ui") or c:find("```cell") or c:find("```json%-ui") then return true end
    if c:find('"version"%s*:%s*2') then return true end
    if c:find('"body"%s*:') then return true end
    if c:find('"strip"%s*:') then return true end
    if c:find('"runtime"%s*:') then return true end
    if c:find('"ui"%s*:') then return true end
    if c:find('"cell"%s*:') then return true end
    if c:find('"type"%s*:%s*"vbox"') or c:find('"type"%s*:%s*"hbox"')
        or c:find('"type"%s*:%s*"grid"') or c:find('"type"%s*:%s*"scroll"') then return true end
    return false
end

local function each_ui_in_content(content, cb)
    if type(cb) ~= "function" then return 0 end
    if type(content) ~= "string" or content == "" then
        local ui = select(1, M.extract_ui(content))
        if type(ui) == "table" then
            cb(ui, 1)
            return 1
        end
        return 0
    end
    local n = 0
    local pos = 1
    local any_fence = false
    while true do
        local s, e, _lang, inner = find_next_ui_fence(content, pos)
        if not s then break end
        any_fence = true
        local dec = decode_ui_json_text(inner)
        if dec then
            local ui = select(1, classify_ui_object(dec))
            if type(ui) == "table" then
                n = n + 1
                cb(ui, n)
            end
        end
        pos = e + 1
    end
    if any_fence then return n end
    local ui = select(1, M.extract_ui(content))
    if type(ui) == "table" then
        cb(ui, 1)
        return 1
    end
    return 0
end

local function ui_from_widget_row(row)
    if type(row) ~= "table" then return nil end
    local id = row.widget_id or row.id
    if type(id) ~= "string" or id == "" then return nil end
    local ui = { id = id, persistent = true }
    local body = decode_json_obj(row.body_json)
    local strip = decode_json_obj(row.strip_json)
    if body then ui.body = body end
    if strip then ui.strip = strip end
    if type(row.runtime_ref) == "string" and row.runtime_ref ~= "" then
        ui.runtime = row.runtime_ref
    end
    if type(row.source_slug) == "string" and row.source_slug ~= "" then
        ui.source_slug = row.source_slug
    end
    return ui
end

-- Mount persistent widgets table first (same path as admin Open). Fast; keeps live model.
-- Optional ch: reuse connect's chat db handle (do not close caller-owned ch).
function M.remount_saved_widgets(user_id, slug, ch)
    user_id = tostring(user_id or "")
    slug = tostring(slug or "")
    local n = 0
    local owned = false
    pcall(function()
        if not ch or type(ch.widget_list) ~= "function" then
            ch = open_site_chat_db(user_id, slug)
            owned = ch ~= nil
        end
        if not ch or type(ch.widget_list) ~= "function" then return end
        local items = ch:widget_list({ limit = 200 }) or {}
        for _, it in ipairs(items) do
            local id = type(it) == "table" and it.id or nil
            if type(id) == "string" and id ~= "" and not M.get(user_id, slug, id) then
                local row = ch:widget_get(id)
                local ui = ui_from_widget_row(row)
                if ui then
                    local h = M.mount_from_ui(user_id, slug, ui, { message_id = id })
                    if h then n = n + 1 end
                end
            end
        end
    end)
    if owned and ch then pcall(function() ch:close() end) end
    return n
end

function M.ensure_mounted_from_content(user_id, slug, content, seed)
    if not M.content_looks_like_ui(content) then return nil, 0 end
    local last = nil
    local n = 0
    each_ui_in_content(content, function(ui, idx)
        local id = non_empty_id(ui.id)
        -- Keep an already-live handle (durable remount / prior event); do not destroy it.
        local existing = id and M.get(user_id, slug, id) or nil
        if existing then
            last = existing
            n = n + 1
            return
        end
        local seed_i = seed or id
        if idx > 1 and seed_i then
            seed_i = tostring(seed_i) .. ":" .. tostring(idx)
        end
        local h = M.mount_from_ui(user_id, slug, ui, { message_id = seed_i or id })
        if h then
            last = h
            n = n + 1
        end
    end)
    return last, n
end

function M.ensure_mounted(user_id, slug, card_id, each_message_fn)
    card_id = tostring(card_id or "")
    if card_id == "" then return nil, "card_id required" end
    local h = M.get(user_id, slug, card_id)
    if h then return h end

    local saved = load_saved_widget(user_id, slug, card_id)
    if saved then
        local ui = ui_from_widget_row(saved)
        if ui then
            M.mount_from_ui(tostring(user_id), tostring(slug), ui, { message_id = card_id })
            h = M.get(user_id, slug, card_id)
            if h then return h end
        end
    end

    if type(each_message_fn) == "function" then
        pcall(each_message_fn, function(msg)
            if type(msg) ~= "table" then return end
            if msg.role ~= "assistant" and msg.role ~= "tool" then return end
            if type(msg.content) ~= "string" then return end
            if not M.content_looks_like_ui(msg.content) then return end
            local seed = msg.tool_call_id or msg.id
            each_ui_in_content(msg.content, function(ui, idx)
                local uid = non_empty_id(ui.id)
                if not uid or uid ~= card_id then return end
                if M.get(user_id, slug, card_id) then return end
                local seed_i = seed
                if idx > 1 and seed_i then
                    seed_i = tostring(seed_i) .. ":" .. tostring(idx)
                end
                M.mount_from_ui(tostring(user_id), tostring(slug), ui, { message_id = seed_i })
            end)
        end)
        h = M.get(user_id, slug, card_id)
        if h then return h end
    end
    return nil, "not_mounted"
end

function M.remount_from_history(user_id, slug, each_message_fn)
    if type(each_message_fn) ~= "function" then return 0 end
    local n = 0
    pcall(each_message_fn, function(msg)
        if type(msg) ~= "table" then return end
        if msg.role ~= "assistant" and msg.role ~= "tool" then return end
        if type(msg.content) ~= "string" then return end
        local seed = msg.tool_call_id or msg.id
        local _h, count = M.ensure_mounted_from_content(user_id, slug, msg.content, seed)
        if type(count) == "number" then
            n = n + count
        elseif _h then
            n = n + 1
        end
    end)
    return n
end

return M
