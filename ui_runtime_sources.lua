-- ui_runtime_sources.lua: bind / http / ws sources for Chat UI cards.
-- Split from ui_runtime.lua. Wired with host deps (walk_nodes, model, patch).

local json = require "fan.json"
local util = require "ui_runtime_util"
local deep_copy = util.deep_copy
local sanitize_site_path = util.sanitize_site_path
local path_get = util.path_get
local split_path = util.split_path
local format_bind_value = util.format_bind_value
local non_empty_id = util.non_empty_id

local M = {}

-- Host wiring (set by ui_runtime after its locals exist).
local D = {
    walk_nodes = nil,
    model_from_body = nil,
    mark_handle_broken = nil,
    snapshot_flat = nil,
    diff_flat = nil,
    publish_patch_if_any = nil,
    publish_card_event = nil,
    ws_source_subscribe = nil,
}

function M.wire(deps)
    if type(deps) ~= "table" then return end
    for k, v in pairs(deps) do
        D[k] = v
    end
end

--- Resolve bind path against sources map.
-- path forms: "order.title", "order.items.0.name", "$status.order", "$error.order", "seed"
function M.resolve_source_path(sources, path)
    if type(path) ~= "string" or path == "" then return nil end
    sources = sources or {}
    if path:sub(1, 8) == "$status." then
        local name = path:sub(9)
        local src = sources[name]
        return src and src.status or "idle"
    end
    if path:sub(1, 7) == "$error." then
        local name = path:sub(8)
        local src = sources[name]
        return src and src.error or nil
    end
    local name, rest = path:match("^([%w_]+)%.?(.*)$")
    if not name then return nil end
    local src = sources[name]
    if not src then return nil end
    local data = src.data
    if rest == nil or rest == "" then
        return data
    end
    return path_get(data, rest)
end

local function resolve_bind_spec(sources, spec)
    if type(spec) == "string" then
        return M.resolve_source_path(sources, spec)
    end
    if type(spec) == "table" then
        local p = spec.path or spec.p
        if type(p) ~= "string" then return nil end
        local val = M.resolve_source_path(sources, p)
        if spec.format then
            return format_bind_value(val, tostring(spec.format))
        end
        return val
    end
    return nil
end

local function set_nested_prop(node, prop_path, val)
    if type(node) ~= "table" or type(prop_path) ~= "string" or prop_path == "" then return end
    local parts = split_path(prop_path)
    if #parts == 0 then return end
    if #parts == 1 then
        node[parts[1]] = val
        return
    end
    local cur = node
    for i = 1, #parts - 1 do
        local k = parts[i]
        if type(cur[k]) ~= "table" then
            cur[k] = {}
        end
        cur = cur[k]
    end
    cur[parts[#parts]] = val
end

local function apply_bind_map(node, sources)
    if type(node) ~= "table" or type(node.bind) ~= "table" then return end
    for prop, spec in pairs(node.bind) do
        if prop ~= "children_from" and type(prop) == "string" then
            local val = resolve_bind_spec(sources, spec)
            if val ~= nil then
                set_nested_prop(node, prop, val)
            end
        end
    end
end

local function apply_bind_tree(node, sources, depth)
    depth = depth or 0
    if depth > 8 or type(node) ~= "table" then return end
    apply_bind_map(node, sources)

    local cf = type(node.bind) == "table" and node.bind.children_from or nil
    if type(cf) == "table" and type(cf.template) == "table" and type(cf.path) == "string" then
        local items = M.resolve_source_path(sources, cf.path)
        local as_name = type(cf.as) == "string" and cf.as ~= "" and cf.as or "item"
        local kids = {}
        if type(items) == "table" then
            local lim = math.min(#items, 30)
            for i = 1, lim do
                local item = items[i]
                local child = deep_copy(cf.template, 0)
                local scoped = {}
                for k, v in pairs(sources) do
                    scoped[k] = v
                end
                scoped[as_name] = {
                    type = "static",
                    data = item,
                    status = "ready",
                }
                apply_bind_tree(child, scoped, depth + 1)
                kids[#kids + 1] = child
            end
        end
        node.children = kids
    elseif type(node.children) == "table" then
        for _, ch in ipairs(node.children) do
            apply_bind_tree(ch, sources, depth + 1)
        end
    end
    if type(node.buttons) == "table" then
        for _, ch in ipairs(node.buttons) do
            if type(ch) == "table" then
                apply_bind_tree(ch, sources, depth + 1)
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
                    apply_bind_tree(tab.body, sources, depth + 1)
                end
                if type(tab.children) == "table" then
                    for _, ch in ipairs(tab.children) do
                        apply_bind_tree(ch, sources, depth + 1)
                    end
                end
            end
        end
    end
end

function M.load_static_sources(ui_sources)
    local out = {}
    if type(ui_sources) ~= "table" then return out end
    local n = 0
    for name, def in pairs(ui_sources) do
        if type(name) == "string" and type(def) == "table" and n < 8 then
            local st = tostring(def.type or "")
            if st == "static" then
                out[name] = {
                    type = "static",
                    data = def.data,
                    status = "ready",
                    error = nil,
                    def = def,
                }
                n = n + 1
            elseif st == "http" then
                out[name] = {
                    type = "http",
                    data = nil,
                    status = "idle",
                    error = nil,
                    def = def,
                }
                n = n + 1
            elseif st == "websocket" then
                out[name] = {
                    type = "websocket",
                    data = nil,
                    status = "idle",
                    error = nil,
                    def = def,
                }
                n = n + 1
            end
        end
    end
    return out
end

local function resolve_http_url(slug, path)
    local p = sanitize_site_path(path)
    if not p then return nil end
    if p:sub(1, 1) == "/" then
        local prefix = "/" .. tostring(slug) .. "/"
        if p == "/" .. tostring(slug) or p:sub(1, #prefix) == prefix then
            return p
        end
        if p:sub(1, 5) == "/_api" then return nil end
        return "/" .. tostring(slug) .. p
    end
    return "/" .. tostring(slug) .. "/" .. p
end

local function apply_map_path(decoded, map)
    if map == nil or map == "" then return decoded end
    if type(map) ~= "string" then return decoded end
    return path_get(decoded, map)
end

function M.fetch_http_source(slug, src)
    if type(src) ~= "table" or src.type ~= "http" then return src end
    local def = src.def or {}
    local url = resolve_http_url(slug, def.path)
    if not url then
        src.status = "error"
        src.error = "invalid path"
        src.data = nil
        return src
    end
    local method = string.upper(tostring(def.method or "GET"))
    if method ~= "GET" and method ~= "POST" and method ~= "PUT" and method ~= "DELETE" then
        src.status = "error"
        src.error = "method not allowed"
        return src
    end
    if type(def.query) == "table" and next(def.query) then
        local qs = {}
        for k, v in pairs(def.query) do
            if type(k) == "string" then
                qs[#qs + 1] = tostring(k) .. "=" .. tostring(v):gsub("([^%w%-_%.~])", function(c)
                    return string.format("%%%02X", string.byte(c))
                end)
            end
        end
        if #qs > 0 then
            url = url .. (url:find("?", 1, true) and "&" or "?") .. table.concat(qs, "&")
        end
    end
    src.status = "loading"
    src.error = nil
    local ok_req, fan_http = pcall(require, "fan.http")
    if not ok_req or not fan_http then
        src.status = "error"
        src.error = "http client unavailable"
        return src
    end
    local timeout = tonumber(def.timeout) or 15
    if timeout < 1 then timeout = 1 end
    if timeout > 60 then timeout = 60 end
    local req = { url = url, timeout = timeout }
    if method ~= "GET" and def.body ~= nil then
        if type(def.body) == "table" then
            local ok_e, enc = pcall(json.encode, def.body)
            if ok_e then
                req.body = enc
                req.headers = { ["Content-Type"] = "application/json; charset=utf-8" }
            end
        elseif type(def.body) == "string" then
            req.body = def.body
        end
    end
    local ok_call, resp = pcall(function()
        if method == "GET" then return fan_http.get(req) end
        if method == "POST" then return fan_http.post(req) end
        if method == "PUT" then return fan_http.put(req) end
        return fan_http.delete(req)
    end)
    if not ok_call then
        src.status = "error"
        src.error = tostring(resp or "request failed")
        src.data = nil
        return src
    end
    local status = resp and (resp.status or resp.responseCode) or 0
    local body_s = resp and (resp.body or resp.responseBody) or ""
    local code = tonumber(status) or 0
    if code < 200 or code >= 300 then
        src.status = "error"
        src.error = "HTTP " .. tostring(code)
        src.data = nil
        return src
    end
    local decoded = nil
    if type(body_s) == "string" and body_s ~= "" then
        local ok_d, d = pcall(json.decode, body_s)
        if ok_d then decoded = d end
    end
    if decoded == nil then
        src.data = { raw = body_s }
    else
        src.data = apply_map_path(decoded, def.map)
    end
    src.status = "ready"
    src.error = nil
    return src
end

function M.fetch_http_sources(slug, sources, ui_sources)
    if type(sources) ~= "table" then return sources end
    for name, src in pairs(sources) do
        if type(src) == "table" and src.type == "http" then
            local def = src.def or (type(ui_sources) == "table" and ui_sources[name]) or {}
            local refresh = tostring(def.refresh or "mount")
            if refresh == "manual" then
                src.status = "idle"
            else
                M.fetch_http_source(slug, src)
            end
        end
    end
    return sources
end

function M.apply_binds(body, strip, sources)
    sources = sources or {}
    if type(body) == "table" then
        apply_bind_tree(body, sources, 0)
    end
    if type(strip) == "table" then
        apply_bind_map(strip, sources)
        if type(strip.bind) == "table" then
            apply_bind_map(strip, sources)
        end
    end
    return body, strip
end

function M.count_nodes(node, depth)
    depth = depth or 0
    if depth > 8 or type(node) ~= "table" then return 0 end
    local n = 1
    if type(node.children) == "table" then
        for _, ch in ipairs(node.children) do
            n = n + M.count_nodes(ch, depth + 1)
            if n > 80 then return n end
        end
    end
    if type(node.buttons) == "table" then
        for _, ch in ipairs(node.buttons) do
            if type(ch) == "table" then
                n = n + M.count_nodes(ch, depth + 1)
                if n > 80 then return n end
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
                    n = n + M.count_nodes(tab.body, depth + 1)
                    if n > 80 then return n end
                end
                if type(tab.children) == "table" then
                    for _, ch in ipairs(tab.children) do
                        n = n + M.count_nodes(ch, depth + 1)
                        if n > 80 then return n end
                    end
                end
            end
        end
    end
    return n
end

function M.rehydrate_sources(h, opts)
    if not h or h.disposed then return end
    opts = opts or {}
    local only = opts.only
    if opts.fetch_http and type(h.sources) == "table" then
        for name, src in pairs(h.sources) do
            if type(src) == "table" and src.type == "http" then
                if not only or only == name then
                    local def = src.def or {}
                    local refresh = tostring(def.refresh or "mount")
                    if opts.on_action_only then
                        if refresh == "on_action" then
                            M.fetch_http_source(h.slug, src)
                        end
                    else
                        M.fetch_http_source(h.slug, src)
                    end
                end
            end
        end
    end
    if h.body or h.strip then
        M.apply_binds(h.body, h.strip, h.sources)
    end
    if type(h.body) == "table" and M.count_nodes(h.body) > 80 then
        if D.mark_handle_broken then
            D.mark_handle_broken(h, "node limit exceeded after bind/children_from")
        end
        return
    end
    local bound = {}
    if type(h.body) == "table" and type(D.walk_nodes) == "function" then
        D.walk_nodes(h.body, function(node)
            local nid = non_empty_id(node.id)
            if nid and type(node.bind) == "table" then
                bound[nid] = true
            end
        end)
    end
    local fresh = type(D.model_from_body) == "function" and D.model_from_body(h.body) or {}
    -- Live runtime writes must survive rehydrate. Bound nodes are fully refreshed from
    -- body+bind; unbound nodes keep existing interactive/data fields when already set.
    local keep_if_set = {
        text = true, value = true, checked = true,
        items = true, options = true, rows = true, columns = true,
        loading = true, src = true, href = true, variant = true,
        -- chart (cartesian + financial)
        labels = true, series = true, values = true,
        candles = true, ohlc = true, bars = true,
        chart = true, kind = true, chartType = true,
        title = true, legend = true, stacked = true,
        upColor = true, downColor = true, height = true, open = true,
    }
    for nid, props in pairs(fresh) do
        if type(props) == "table" then
            local n = h.model[nid] or {}
            if bound[nid] then
                for k, v in pairs(props) do
                    n[k] = v
                end
            else
                for k, v in pairs(props) do
                    if keep_if_set[k] then
                        if n[k] == nil then n[k] = v end
                    else
                        n[k] = v
                    end
                end
            end
            h.model[nid] = n
        end
    end
end

function M.start_http_polls(h)
    if not h or type(h.sources) ~= "table" then return end
    h._poll_stop = false
    local ok_sleep, fan_sleep = pcall(require, "fan.sleep")
    if not ok_sleep or type(fan_sleep) ~= "function" then return end
    for name, src in pairs(h.sources) do
        if type(src) == "table" and src.type == "http" then
            local def = src.def or {}
            local refresh = tostring(def.refresh or "mount")
            local poll_ms = tonumber(def.poll_ms) or 0
            if refresh == "poll" or poll_ms > 0 then
                if poll_ms < 2000 then poll_ms = 2000 end
                if poll_ms > 60000 then poll_ms = 60000 end
                local sec = poll_ms / 1000
                local src_name = name
                local co = coroutine.create(function()
                    while h and not h.disposed and not h._poll_stop and not h.broken do
                        fan_sleep(sec)
                        if h.disposed or h._poll_stop or h.broken then break end
                        local before = D.snapshot_flat and D.snapshot_flat(h) or nil
                        M.rehydrate_sources(h, { only = src_name, fetch_http = true })
                        if h.broken then
                            if D.publish_card_event then
                                D.publish_card_event(h.user_id, h.slug, {
                                    type = "ui_broken",
                                    card_id = h.card_id,
                                    error = h.broken_error,
                                })
                            end
                            break
                        end
                        if before and D.diff_flat and D.publish_patch_if_any then
                            local after = D.snapshot_flat(h)
                            local set = D.diff_flat(before, after)
                            if set then
                                D.publish_patch_if_any(h.user_id, h.slug, {
                                    type = "ui_patch",
                                    card_id = h.card_id,
                                    set = set,
                                })
                            end
                        end
                    end
                end)
                pcall(coroutine.resume, co)
            end
        end
    end
end

function M.start_ws_sources(h)
    if not h or type(h.sources) ~= "table" then return end
    if type(D.ws_source_subscribe) ~= "function" then return end
    h._ws_unsubs = h._ws_unsubs or {}
    for name, src in pairs(h.sources) do
        if type(src) == "table" and src.type == "websocket" then
            local def = src.def or {}
            local path = sanitize_site_path(def.path)
            if not path then
                src.status = "error"
                src.error = "invalid path"
            else
                src.status = "ready"
                src.error = nil
                local select_path = def.select
                local src_ref = src
                local unsub = D.ws_source_subscribe(h.slug, path, h.card_id, function(frame)
                    if h.disposed or h.broken then return end
                    local data = frame
                    if type(frame) == "string" then
                        local ok_d, d = pcall(json.decode, frame)
                        if ok_d then data = d end
                    end
                    if type(data) == "table" and data.data ~= nil and select_path == nil then
                        if type(data.data) == "table" or type(data.data) == "string" then
                            data = data.data
                        end
                    end
                    if type(select_path) == "string" and select_path ~= "" and type(data) == "table" then
                        data = path_get(data, select_path)
                    end
                    local before = D.snapshot_flat and D.snapshot_flat(h) or nil
                    src_ref.data = data
                    src_ref.status = "ready"
                    M.rehydrate_sources(h, { fetch_http = false })
                    if h.broken then
                        if D.publish_card_event then
                            D.publish_card_event(h.user_id, h.slug, {
                                type = "ui_broken",
                                card_id = h.card_id,
                                error = h.broken_error,
                            })
                        end
                        return
                    end
                    if before and D.diff_flat and D.publish_patch_if_any then
                        local after = D.snapshot_flat(h)
                        local set = D.diff_flat(before, after)
                        if set then
                            D.publish_patch_if_any(h.user_id, h.slug, {
                                type = "ui_patch",
                                card_id = h.card_id,
                                set = set,
                            })
                        end
                    end
                end)
                h._ws_unsubs[#h._ws_unsubs + 1] = unsub
            end
        end
    end
end

return M
