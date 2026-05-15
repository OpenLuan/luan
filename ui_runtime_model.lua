-- ui_runtime_model.lua: body walk, model seed, flat snapshot/diff for Chat UI.
-- Split from ui_runtime.lua (P3 model/patch).

local json = require "fan.json"
local ui_util = require "ui_runtime_util"
local non_empty_id = ui_util.non_empty_id

local M = {}

local COMPONENT_TYPES = {
    vbox = 1, hbox = 1, grid = 1, scroll = 1, popup = 1, divider = 1, spacer = 1,
    label = 1, text = 1, markdown = 1, badge = 1, code = 1, icon = 1,
    image = 1, video = 1, progress = 1, kv = 1, list = 1, table = 1, tabs = 1,
    button = 1, button_group = 1, link = 1, webview = 1, chart = 1,
    textfield = 1, textarea = 1, select = 1, checkbox = 1, date = 1,
}

local TEXT_VALUE_ALIAS_TYPES = {
    label = true, text = true, markdown = true, badge = true, code = true,
    icon = true, textfield = true, textarea = true, date = true,
    button = true, link = true,
}

function M.is_component_type(t)
    return t and COMPONENT_TYPES[tostring(t)]
end

function M.walk_nodes(node, fn, depth)
    depth = depth or 0
    if depth > 8 or type(node) ~= "table" then return end
    fn(node)
    if type(node.children) == "table" then
        for _, ch in ipairs(node.children) do
            M.walk_nodes(ch, fn, depth + 1)
        end
    end
    if type(node.buttons) == "table" then
        for _, ch in ipairs(node.buttons) do
            if type(ch) == "table" then
                M.walk_nodes(ch, fn, depth + 1)
            end
        end
    end
    local tab_items = nil
    if type(node.tabs) == "table" then
        tab_items = node.tabs
    elseif tostring(node.type or "") == "tabs" and type(node.items) == "table" then
        tab_items = node.items
    end
    if tab_items then
        for _, tab in ipairs(tab_items) do
            if type(tab) == "table" then
                if type(tab.body) == "table" then
                    M.walk_nodes(tab.body, fn, depth + 1)
                end
                if type(tab.children) == "table" then
                    for _, ch in ipairs(tab.children) do
                        M.walk_nodes(ch, fn, depth + 1)
                    end
                end
            end
        end
    end
end

function M.model_from_body(body)
    local model = {}
    if type(body) ~= "table" then return model end
    M.walk_nodes(body, function(node)
        local nid = non_empty_id(node.id)
        if not nid then return end
        local n = model[nid] or {}
        local ntype = tostring(node.type or "")
        local alias = TEXT_VALUE_ALIAS_TYPES[ntype] == true
        if node.ai then n.ai = true end
        if node.text ~= nil then
            n.text = node.text
            if alias then n.value = node.text end
        end
        if node.value ~= nil then
            n.value = node.value
            if alias then n.text = node.value end
        end
        if node.checked ~= nil then n.checked = node.checked end
        if node.disabled ~= nil then n.disabled = node.disabled end
        if node.loading ~= nil then n.loading = node.loading end
        if node.open ~= nil then n.open = node.open end
        if node.modal ~= nil then n.modal = node.modal end
        if node.placement ~= nil then n.placement = node.placement end
        if node.closeOnBackdrop ~= nil then n.closeOnBackdrop = node.closeOnBackdrop end
        if node.closeOnEscape ~= nil then n.closeOnEscape = node.closeOnEscape end
        if node.width ~= nil then n.width = node.width end
        if node.maxWidth ~= nil then n.maxWidth = node.maxWidth end
        if node.height ~= nil then n.height = node.height end
        if node.maxHeight ~= nil then n.maxHeight = node.maxHeight end
        if node.title ~= nil then n.title = node.title end
        if node.variant ~= nil then n.variant = node.variant end
        if node.placeholder ~= nil then n.placeholder = node.placeholder end
        if node.src ~= nil then n.src = node.src end
        if node.href ~= nil then n.href = node.href end
        if type(node.items) == "table" then n.items = node.items end
        if type(node.rows) == "table" then n.rows = node.rows end
        if type(node.columns) == "table" then n.columns = node.columns end
        if type(node.options) == "table" then n.options = node.options end
        -- chart: labels + series / candles (OHLC); kind via chart|kind|chartType
        if type(node.labels) == "table" then n.labels = node.labels end
        if type(node.series) == "table" then n.series = node.series end
        if type(node.values) == "table" then n.values = node.values end
        if type(node.candles) == "table" then n.candles = node.candles end
        if type(node.ohlc) == "table" then n.ohlc = node.ohlc end
        if type(node.bars) == "table" then n.bars = node.bars end
        if node.chart ~= nil then n.chart = node.chart end
        if node.kind ~= nil then n.kind = node.kind end
        if node.chartType ~= nil then n.chartType = node.chartType end
        if node.title ~= nil then n.title = node.title end
        if node.legend ~= nil then n.legend = node.legend end
        if node.stacked ~= nil then n.stacked = node.stacked end
        if node.upColor ~= nil then n.upColor = node.upColor end
        if node.downColor ~= nil then n.downColor = node.downColor end
        if node.height ~= nil then n.height = node.height end
        if node.fill ~= nil then n.fill = node.fill end
        if type(node.action) == "table" then n.action = node.action end
        if node.confirm ~= nil then n.confirm = node.confirm end
        model[nid] = n
    end)
    return model
end

function M.ensure_ui_id(ui, seed)
    if type(ui) ~= "table" then return nil, false end
    local is_tree = M.is_component_type(ui.type)
        or (type(ui.body) == "table" and M.is_component_type(ui.body.type))
    if not is_tree then
        return non_empty_id(ui.id), false
    end
    local id = non_empty_id(ui.id)
    if id then return id, false end
    local sid = seed and tostring(seed) or ""
    if sid == "" then
        sid = tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
    end
    id = "auto:" .. sid
    ui.id = id
    return id, true
end

function M.resolve_body(ui)
    if type(ui) ~= "table" then return nil end
    if type(ui.body) == "table" and M.is_component_type(ui.body.type) then
        return ui.body
    end
    if M.is_component_type(ui.type) then
        return ui
    end
    return nil
end

function M.ensure_node(h, node_id)
    node_id = tostring(node_id or "")
    if node_id == "" then return nil end
    local n = h.model[node_id]
    if not n then
        n = {}
        h.model[node_id] = n
    end
    return n
end

function M.write_change(h, node_id, value)
    local n = M.ensure_node(h, node_id)
    if not n then return end
    if type(value) == "boolean" then
        n.checked = value
        n.value = value
    elseif type(value) == "table" then
        n.value = value
    else
        n.text = value
        n.value = value
    end
    if n.ai then
        h.dirty_ai[node_id] = true
        h.card_dirty = true
    end
end

function M.snapshot_flat(h)
    local flat = {}
    for node_id, n in pairs(h.model) do
        if type(n) == "table" then
            for prop, val in pairs(n) do
                if prop ~= "ai" and prop ~= "onchange" and prop ~= "onclick"
                    and prop ~= "action" and prop ~= "confirm" then
                    flat[tostring(node_id) .. "." .. tostring(prop)] = val
                end
            end
        end
    end
    if type(h.strip) == "table" then
        for prop, val in pairs(h.strip) do
            flat["strip." .. tostring(prop)] = val
        end
    end
    return flat
end

function M.values_equal(a, b, depth)
    depth = depth or 0
    if a == b then return true end
    local ta, tb = type(a), type(b)
    if ta ~= tb then return false end
    if ta ~= "table" then return false end
    if depth > 4 then return false end
    local na, nb = #a, #b
    if na > 0 or nb > 0 then
        if na ~= nb then return false end
        for i = 1, na do
            if not M.values_equal(a[i], b[i], depth + 1) then return false end
        end
    end
    for k, v in pairs(a) do
        if type(k) ~= "number" or k < 1 or k > na or k ~= math.floor(k) then
            if not M.values_equal(v, b[k], depth + 1) then return false end
        end
    end
    for k, v in pairs(b) do
        if type(k) ~= "number" or k < 1 or k > nb or k ~= math.floor(k) then
            if not M.values_equal(v, a[k], depth + 1) then return false end
        end
    end
    return true
end

function M.diff_flat(before, after)
    local set = json.object()
    local n = 0
    for k, v in pairs(after) do
        if not M.values_equal(before[k], v) then
            set[k] = v
            n = n + 1
        end
    end
    if n == 0 then return nil end
    return set
end

function M.full_set_from_handle(h)
    if not h or h.disposed then return nil end
    local flat = M.snapshot_flat(h)
    local set = json.object()
    local n = 0
    for k, v in pairs(flat) do
        set[k] = v
        n = n + 1
    end
    if n == 0 then return nil end
    return set
end

function M.overlay_model_on_body(body, model)
    if type(body) ~= "table" or type(model) ~= "table" then return end
    M.walk_nodes(body, function(node)
        local nid = non_empty_id(node.id)
        if not nid then return end
        local m = model[nid]
        if type(m) ~= "table" then return end
        if m.text ~= nil then node.text = m.text end
        if m.value ~= nil then node.value = m.value end
        if m.checked ~= nil then node.checked = m.checked end
        if m.disabled ~= nil then node.disabled = m.disabled end
        if m.loading ~= nil then node.loading = m.loading end
        if m.variant ~= nil then node.variant = m.variant end
        if m.src ~= nil then node.src = m.src end
        if m.href ~= nil then node.href = m.href end
        if type(m.items) == "table" then node.items = m.items end
        if type(m.rows) == "table" then node.rows = m.rows end
        if type(m.columns) == "table" then node.columns = m.columns end
        if type(m.options) == "table" then node.options = m.options end
        -- chart fields (cartesian + financial)
        if type(m.labels) == "table" then node.labels = m.labels end
        if type(m.series) == "table" then node.series = m.series end
        if type(m.values) == "table" then node.values = m.values end
        if type(m.candles) == "table" then node.candles = m.candles end
        if type(m.ohlc) == "table" then node.ohlc = m.ohlc end
        if type(m.bars) == "table" then node.bars = m.bars end
        if m.chart ~= nil then node.chart = m.chart end
        if m.kind ~= nil then node.kind = m.kind end
        if m.chartType ~= nil then node.chartType = m.chartType end
        if m.title ~= nil then node.title = m.title end
        if m.legend ~= nil then node.legend = m.legend end
        if m.stacked ~= nil then node.stacked = m.stacked end
        if m.upColor ~= nil then node.upColor = m.upColor end
        if m.downColor ~= nil then node.downColor = m.downColor end
        if m.height ~= nil then node.height = m.height end
        if m.fill ~= nil then node.fill = m.fill end
        if m.ai then node.ai = true end
    end)
end

function M.ensure_model_actions_from_body(h)
    if not h or type(h.body) ~= "table" or type(h.model) ~= "table" then return end
    local seeded = M.model_from_body(h.body)
    if type(seeded) ~= "table" then return end
    for nid, sn in pairs(seeded) do
        if type(sn) == "table" and type(sn.action) == "table" then
            local n = h.model[nid]
            if type(n) ~= "table" then
                h.model[nid] = sn
            elseif type(n.action) ~= "table" then
                n.action = sn.action
                if sn.confirm ~= nil then n.confirm = sn.confirm end
            end
        end
    end
end

return M
