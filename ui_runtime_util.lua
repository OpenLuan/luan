-- ui_runtime_util.lua: shared helpers for ui_runtime split (path, copy, idents).

local json = require "fan.json"

local M = {}

function M.deep_copy(v, depth)
    depth = depth or 0
    if depth > 12 then return v end
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do
        out[k] = M.deep_copy(val, depth + 1)
    end
    return out
end

-- Deep-clone for json.encode: bare {} is ambiguous; empty maps → json.object(),
-- dense 1..n tables → json.array(), else object. Used at HTTP/tool export edges.
function M.json_ready(v, depth)
    depth = depth or 0
    if depth > 20 then return v end
    if type(v) ~= "table" then return v end
    local n = #v
    local key_n = 0
    local only_array_keys = true
    for k, _ in pairs(v) do
        key_n = key_n + 1
        if type(k) ~= "number" or k < 1 or k ~= math.floor(k) or (n > 0 and k > n) then
            only_array_keys = false
        end
    end
    if key_n == 0 then
        return json.object()
    end
    local as_array = n > 0 and only_array_keys and key_n == n
    local out = as_array and json.array() or json.object()
    if as_array then
        for i = 1, n do
            out[i] = M.json_ready(v[i], depth + 1)
        end
    else
        for k, val in pairs(v) do
            out[k] = M.json_ready(val, depth + 1)
        end
    end
    return out
end

function M.is_safe_ident(s)
    return type(s) == "string" and s:match("^[%w_]+$") ~= nil
end

--- Site-relative path only (no scheme, no //host).
function M.sanitize_site_path(path)
    if type(path) ~= "string" then return nil end
    local p = path:match("^%s*(.-)%s*$") or ""
    if p == "" then return nil end
    if p:find("://", 1, true) or p:find("%.%.") then return nil end
    if p:sub(1, 2) == "//" then return nil end
    if p:match("^[%w_./@%%+-]+$") == nil and p:sub(1, 1) ~= "/" then return nil end
    return p
end

function M.split_path(path)
    local parts = {}
    if type(path) ~= "string" or path == "" then return parts end
    for seg in string.gmatch(path, "[^%.]+") do
        parts[#parts + 1] = seg
    end
    return parts
end

function M.path_get(root, path)
    if root == nil then return nil end
    if type(path) ~= "string" or path == "" then return root end
    local cur = root
    for _, seg in ipairs(M.split_path(path)) do
        if type(cur) ~= "table" then return nil end
        local idx = tonumber(seg)
        if idx and tostring(idx) == seg then
            cur = cur[idx]
        else
            cur = cur[seg]
        end
    end
    return cur
end

function M.format_bind_value(val, fmt)
    if fmt == nil or fmt == "" or fmt == "string" then
        if val == nil then return nil end
        return tostring(val)
    end
    if fmt == "currency" then
        local n = tonumber(val)
        if not n then return val ~= nil and tostring(val) or nil end
        return string.format("%.2f", n)
    end
    if fmt == "percent" then
        local n = tonumber(val)
        if not n then return val ~= nil and tostring(val) or nil end
        if n >= 0 and n <= 1 then n = n * 100 end
        return string.format("%d%%", math.floor(n + 0.5))
    end
    if val == nil then return nil end
    return tostring(val)
end

function M.non_empty_id(id)
    if type(id) ~= "string" then return nil end
    local s = id:match("^%s*(.-)%s*$")
    if not s or s == "" then return nil end
    if #s > 128 then s = s:sub(1, 128) end
    return s
end

return M
