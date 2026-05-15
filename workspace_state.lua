-- Workspace canvas state (.workspace_state.json) with placements.
-- placements: map id -> { id, kind: "widget", source_slug, widget_id, layout, ... }
-- Legacy kind=webview / frames are dropped on normalize (iframe canvas retired;
-- embed pages via Chat UI webview widget nodes instead).

local json = require "fan.json"
local lfs = require "lfs"

local M = {}

local WA_SLUG = "__workspace_agent__"

local function empty_object()
    return json.object()
end

function M.state_path(workspaces, user_id)
    return workspaces .. "/" .. tostring(user_id) .. "/.workspace_state.json"
end

function M.default_layout()
    return { x = 5, y = 5, width = 40, height = 50, z = 1, unit = "%", transform = "" }
end

function M.pair_key(source_slug, widget_id)
    local s = (type(source_slug) == "string" and source_slug ~= "") and source_slug or WA_SLUG
    local w = (type(widget_id) == "string" and widget_id) or ""
    return s .. "\0" .. w
end

function M.stable_placement_id(source_slug, widget_id)
    local s = (type(source_slug) == "string" and source_slug ~= "") and source_slug or WA_SLUG
    local w = (type(widget_id) == "string" and widget_id) or "widget"
    -- Safe id for DOM/data-id (no spaces / nulls).
    local safe_s = s:gsub("[^%w%._%-]", "_")
    local safe_w = w:gsub("[^%w%._%-]", "_")
    return "p:" .. safe_s .. ":" .. safe_w
end

-- Ensure placements exist; drop legacy webview/frames; normalize widget fields.
function M.normalize(state)
    if type(state) ~= "table" then state = {} end
    if type(state.frameCounter) ~= "number" then state.frameCounter = 0 end
    if type(state.placements) ~= "table" then state.placements = {} end

    -- Migrate legacy frames map into placements only as dropped webviews
    -- (we no longer keep kind=webview). Frames are cleared below.
    local cleaned = {}
    for id, pl in pairs(state.placements) do
        if type(pl) == "table" and type(id) == "string" then
            pl.id = pl.id or id
            if not pl.kind then
                if pl.widget_id or pl.kind == "widget" then
                    pl.kind = "widget"
                elseif pl.url or pl.path then
                    pl.kind = "webview"
                else
                    pl.kind = "widget"
                end
            end
            -- Drop iframe / webview placements (product: webview widget only).
            if pl.kind == "webview" then
                -- skip
            else
                pl.kind = "widget"
                local wid = pl.widget_id or pl.id or id
                if type(wid) ~= "string" or wid == "" then
                    wid = id
                end
                pl.widget_id = wid
                if type(pl.source_slug) ~= "string" or pl.source_slug == "" then
                    -- Legacy pins without source_slug: assume WA store.
                    pl.source_slug = WA_SLUG
                end
                if not pl.layout then pl.layout = M.default_layout() end
                if pl.pinned == nil then pl.pinned = true end
                cleaned[id] = pl
            end
        end
    end
    state.placements = cleaned

    -- Legacy frames mirror retired.
    state.frames = empty_object()

    if not next(state.placements) then state.placements = empty_object() end
    return state
end

function M.load(workspaces, user_id)
    local path = M.state_path(workspaces, user_id)
    local f = io.open(path, "r")
    if not f then
        return M.normalize({ frames = {}, placements = {}, frameCounter = 0 })
    end
    local content = f:read("*a")
    f:close()
    local state = {}
    if content and #content > 0 and content:match("^%s*{") then
        local ok, data = pcall(json.decode, content)
        if ok and type(data) == "table" then state = data end
    end
    return M.normalize(state)
end

function M.save(workspaces, user_id, state)
    state = M.normalize(state)
    local path = M.state_path(workspaces, user_id)
    local enc_ok, encoded = pcall(json.encode, state)
    if not enc_ok then return nil, "encode failed" end
    local wf = io.open(path, "w")
    if not wf then return nil, "cannot write" end
    wf:write(encoded)
    wf:close()
    return true
end

function M.next_id(state, prefix)
    state.frameCounter = (tonumber(state.frameCounter) or 0) + 1
    return (prefix or "place-") .. tostring(state.frameCounter)
end

function M.list_placements(state)
    state = M.normalize(state)
    local arr = json.array()
    for id, pl in pairs(state.placements) do
        if type(pl) == "table" then
            pl.id = pl.id or id
            table.insert(arr, pl)
        end
    end
    return arr
end

-- Map widget_id -> array of placement ids (legacy; ambiguous across slugs).
function M.placements_by_widget(state)
    state = M.normalize(state)
    local map = {}
    for id, pl in pairs(state.placements) do
        if type(pl) == "table" and pl.kind == "widget" then
            local wid = pl.widget_id or pl.id or id
            if type(wid) == "string" and wid ~= "" then
                if not map[wid] then map[wid] = json.array() end
                table.insert(map[wid], pl.id or id)
            end
        end
    end
    return map
end

-- Map pair_key(source_slug, widget_id) -> array of placement ids.
function M.placements_by_source_widget(state)
    state = M.normalize(state)
    local map = {}
    for id, pl in pairs(state.placements) do
        if type(pl) == "table" and pl.kind == "widget" then
            local wid = pl.widget_id or pl.id or id
            if type(wid) == "string" and wid ~= "" then
                local key = M.pair_key(pl.source_slug, wid)
                if not map[key] then map[key] = json.array() end
                table.insert(map[key], pl.id or id)
            end
        end
    end
    return map
end

-- Remove placements that pin (source_slug, widget_id). source_slug nil = any slug with that id.
function M.remove_widget_placements(state, widget_id, source_slug)
    state = M.normalize(state)
    local closed = json.array()
    if type(widget_id) ~= "string" or widget_id == "" then return closed end
    local to_drop = {}
    for id, pl in pairs(state.placements) do
        if type(pl) == "table" and pl.kind == "widget" then
            local wid = pl.widget_id or pl.id or id
            if wid == widget_id then
                if source_slug == nil or source_slug == "" or pl.source_slug == source_slug then
                    table.insert(to_drop, id)
                end
            end
        end
    end
    for _, id in ipairs(to_drop) do
        state.placements[id] = nil
        table.insert(closed, id)
    end
    return closed
end

-- Upsert a widget placement. Returns placement table.
function M.place_widget(state, opts)
    state = M.normalize(state)
    opts = opts or {}
    local widget_id = opts.widget_id or opts.id
    if type(widget_id) ~= "string" or widget_id == "" then
        return nil, "widget_id required"
    end
    local source_slug = opts.source_slug
    if type(source_slug) ~= "string" or source_slug == "" then
        source_slug = WA_SLUG
    end
    local place_id = opts.placement_id
    if type(place_id) ~= "string" or place_id == "" then
        place_id = M.stable_placement_id(source_slug, widget_id)
    end
    local layout = opts.layout or M.default_layout()
    local placement = {
        id = place_id,
        kind = "widget",
        source_slug = source_slug,
        widget_id = widget_id,
        title = opts.title,
        layout = layout,
        pinned = opts.pinned ~= false,
    }
    state.placements[place_id] = placement
    return placement
end

return M
