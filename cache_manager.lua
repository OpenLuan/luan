-- Process-local cache registry. Only explicitly registered, rebuildable data is cleared.
local json = require "fan.json"
local M = {}
local caches = {}
local limits = json.object()

local function valid_limit(value)
    return type(value) == "number" and value == value and value >= 0
        and value <= 1000000 and value % 1 == 0
end

function M.register(id, spec, adapter)
    assert(type(id) == "string" and type(spec) == "table" and type(adapter) == "table")
    assert(not caches[id], "duplicate cache: " .. id)
    caches[id] = {spec = spec, adapter = adapter}
    adapter.resize(limits[id] or spec.default)
    return adapter
end

function M.validate(patch, current)
    if type(patch) ~= "table" or patch == json.null then return nil, "Cache limits must be an object" end
    local encoded_ok, encoded = pcall(json.encode, patch)
    if not encoded_ok or encoded:sub(1, 1) ~= "{" then return nil, "Cache limits must be an object" end
    local out = json.object()
    for id, value in pairs(current or {}) do
        if caches[id] and valid_limit(value) then out[id] = value end
    end
    for id, value in pairs(patch) do
        if not caches[id] then return nil, "Unknown cache" end
        if not valid_limit(value) then return nil, "Cache limit must be an integer between 0 and 1000000" end
        out[id] = value
    end
    return out
end

function M.configure(values)
    local next_limits, err = M.validate(values or json.object())
    if not next_limits then return nil, err end
    limits = next_limits
    for id, entry in pairs(caches) do entry.adapter.resize(limits[id] or entry.spec.default) end
    return true
end

-- Startup migration is deliberately separate from strict API patch validation.
-- Removed/invalid persisted entries must not discard unrelated valid policies.
function M.load_persisted(values)
    if values == nil then values = json.object() end
    local ok, encoded = pcall(json.encode, values)
    if type(values) ~= "table" or not ok or encoded:sub(1, 1) ~= "{" then
        return nil, "Cache limits must be an object"
    end
    local clean, ignored = json.object(), json.array()
    for id, value in pairs(values) do
        if caches[id] and valid_limit(value) then clean[id] = value
        else ignored[#ignored + 1] = tostring(id) end
    end
    table.sort(ignored)
    local applied, err = M.configure(clean)
    if not applied then return nil, err end
    return {limits = clean, ignored = ignored}
end

-- Targeted invalidation for derived maps; never clears unrelated users or resources.
function M.delete_entry(id, key)
    local entry = caches[id]
    if not entry or type(entry.adapter.delete) ~= "function" then return false end
    entry.adapter:delete(key)
    return true
end

function M.snapshot()
    local items = json.array()
    for id, entry in pairs(caches) do
        local stats = entry.adapter.stats()
        items[#items + 1] = {
            id = id, label = entry.spec.label, description = entry.spec.description,
            scope = "process", default_limit = entry.spec.default,
            limit = limits[id] or entry.spec.default, count = stats.size or 0,
            bytes = stats.bytes_used, byte_limit = stats.max_bytes,
            hits = stats.hits or 0, misses = stats.misses or 0,
            evictions = stats.evictions or 0, ttl_seconds = entry.spec.ttl,
        }
    end
    table.sort(items, function(a, b) return a.id < b.id end)
    return {items = items}
end

function M.clear(id)
    if id ~= "all" and not caches[id] then return nil, "Unknown cache" end
    local cleared = json.array()
    local errors = json.array()
    local ids = {}
    for key in pairs(caches) do if id == "all" or id == key then ids[#ids + 1] = key end end
    table.sort(ids)
    for _, key in ipairs(ids) do
        local ok, err = pcall(caches[key].adapter.clear)
        if ok then cleared[#cleared + 1] = key
        else errors[#errors + 1] = {id = key, error = tostring(err)} end
    end
    return {ok = #errors == 0, cleared = cleared, errors = errors, items = M.snapshot().items}
end

-- LRU map for data without resource ownership. Dropping entries is safe.
function M.new(id, spec)
    local values = {}
    local size, used, maximum = 0, 0, spec.default
    local hits, misses, evictions = 0, 0, 0
    local first, last
    local cache = {}
    local function unlink(item)
        if item.prev then item.prev.next = item.next else first = item.next end
        if item.next then item.next.prev = item.prev else last = item.prev end
        item.prev, item.next = nil, nil
    end
    local function append(item)
        item.prev = last
        if last then last.next = item else first = item end
        last = item
    end
    local function remove(key)
        local item = values[key]
        if not item then return end
        unlink(item)
        size = size - 1; used = used - item.bytes; values[key] = nil
    end
    local function prune()
        local now = os.time()
        local item = first
        while item do
            local following = item.next
            if item.expires and item.expires <= now then remove(item.key) end
            item = following
        end
    end
    local function trim()
        while size > maximum do
            remove(first.key)
            evictions = evictions + 1
        end
    end
    function cache:get(key)
        local item = values[key]
        if item and item.expires and item.expires <= os.time() then remove(key); item = nil end
        if not item then misses = misses + 1; return nil end
        unlink(item); append(item); hits = hits + 1
        return item.value
    end
    function cache:set(key, value, bytes, ttl)
        remove(key)
        if maximum == 0 or value == nil then return end
        ttl = ttl or spec.ttl
        if ttl and ttl <= 0 then return end
        -- Expiry is lazy on lookup/snapshot; writes stay O(1) even for TTL caches.
        local count = bytes or (type(value) == "string" and #value or 0)
        local item = {key = key, value = value, bytes = count,
            expires = ttl and os.time() + ttl or nil}
        values[key] = item; append(item)
        size = size + 1; used = used + count
        trim()
    end
    function cache:delete(key) remove(key) end
    function cache:invalidate(predicate)
        local item, count = first, 0
        while item do
            local following = item.next
            if predicate(item.key) then remove(item.key); count = count + 1 end
            item = following
        end
        return count
    end
    return M.register(id, spec, {
        resize = function(value) prune(); maximum = value; trim() end,
        clear = function() values = {}; first = nil; last = nil; size = 0; used = 0 end,
        stats = function()
            prune()
            return {size = size, bytes_used = spec.measure_bytes and used or nil,
                hits = hits, misses = misses, evictions = evictions}
        end,
        get = function(_, key) return cache:get(key) end,
        set = function(_, ...) return cache:set(...) end,
        delete = function(_, key) return cache:delete(key) end,
        invalidate = function(_, predicate) return cache:invalidate(predicate) end,
    })
end

return M
