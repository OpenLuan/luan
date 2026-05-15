-- Lightweight process memory snapshots. Never force GC or walk object graphs.
local json = require "fan.json"
local M = {}
local function number(value)
    return type(value) == "number" and value == value and value >= 0 and value < math.huge and value or nil
end

function M.parse_linux_status(text)
    local out = json.object()
    local keys = {VmRSS = "rss_bytes", RssAnon = "anonymous_rss_bytes", RssFile = "file_rss_bytes", RssShmem = "shared_rss_bytes", VmSwap = "swap_bytes", VmHWM = "peak_rss_bytes"}
    for line in (text or ""):gmatch("[^\n]+") do
        local key, value = line:match("^(%w+):%s+(%d+)%s+kB%s*$")
        if keys[key] then out[keys[key]] = tonumber(value) * 1024 end
    end
    return out
end

function M.snapshot(source)
    source = source or _G
    local out = {ok = true, platform = "unknown", metrics = json.object(), sources = json.object()}
    local probe_failures = json.object()
    local function put(key, value, origin)
        value = number(value)
        if value then out.metrics[key] = value; out.sources[key] = origin end
    end
    local function call(name)
        if type(source[name]) ~= "function" then return nil end
        local ok, value = pcall(source[name])
        if ok then return value end
        local key = name == "sqlite3_memory_used" and "sqlite_allocated_bytes"
        if key then probe_failures[key] = true end
        if name == "luan_process_metrics" then probe_failures.lua_allocated_bytes = true end
        if name == "malloc_zone_statistics" then
            probe_failures.lua_allocated_bytes = true
            probe_failures.malloc_in_use_bytes = true
            probe_failures.malloc_reserved_bytes = true
        end
    end
    local fan = source.fan
    if source == _G then fan = require "fan" end
    out.events = {scope = "main_event_base", added = json.null, active = json.null,
        virtual = json.null, base_initialized = json.null, loop_running = json.null}
    if type(fan) == "table" and type(fan.event_stats) == "function" then
        local ok, events = pcall(fan.event_stats)
        if ok and type(events) == "table" and events.scope == "main_event_base" then
            for _, key in ipairs({"base_initialized", "loop_running"}) do
                if type(events[key]) == "boolean" then out.events[key] = events[key] end
            end
            if events.base_initialized == true then
                for _, key in ipairs({"added", "active", "virtual"}) do
                    local value = number(events[key])
                    if value and value <= 2147483647 and value % 1 == 0 then out.events[key] = value end
                end
            end
        end
    end
    local cstats
    if type(fan) == "table" and type(fan.memory_stats) == "function" then
        local ok, value = pcall(fan.memory_stats)
        if ok and type(value) == "table" then cstats = value end
    end
    if cstats then
        if cstats.platform == "macos" or cstats.platform == "linux" then out.platform = cstats.platform end
        local keys = {"rss_bytes", "physical_footprint_bytes", "lua_allocated_bytes", "malloc_in_use_bytes", "malloc_reserved_bytes", "sqlite_allocated_bytes", "anonymous_rss_bytes", "file_rss_bytes", "shared_rss_bytes", "swap_bytes", "peak_rss_bytes"}
        for _, key in ipairs(keys) do
            local origin = key:match("^malloc_") and (cstats.allocator_source or "native_allocator") or "fan_memory_stats"
            put(key, cstats[key], origin)
        end
    else
        local proc
        if source.read_linux_status then
            local ok, value = pcall(source.read_linux_status)
            if ok then proc = value end
        else
            local f = io.open("/proc/self/status", "r")
            if f then proc = f:read(32768); f:close() end
        end
        if type(proc) == "string" and proc:match("^Name:") then
            out.platform = "linux"
            for key, value in pairs(M.parse_linux_status(proc)) do put(key, value, "proc_self_status") end
        end
    end
    local native = call("luan_process_metrics")
    if type(native) == "table" then
        put("rss_bytes", native.rss_bytes, "task_vm_info")
        put("physical_footprint_bytes", native.physical_footprint_bytes, "task_vm_info")
        if out.metrics.lua_allocated_bytes == nil then
            put("lua_allocated_bytes", number(native.lua_memory_kb) and native.lua_memory_kb * 1024, "lua_allocator")
        end
        if out.metrics.physical_footprint_bytes then out.platform = "macos" end
    end
    local zone = call("malloc_zone_statistics")
    if type(zone) == "table" then
        put("malloc_in_use_bytes", zone.size_in_use, "malloc_zone_statistics")
        put("malloc_reserved_bytes", zone.size_allocated, "malloc_zone_statistics")
        put("lua_allocated_bytes", zone.lua_mem_total, "lua_allocator")
    end
    if out.metrics.lua_allocated_bytes == nil and source.bridge ~= nil then
        local found, method = pcall(function() return source.bridge.getLuaMemoryUsage end)
        if found and type(method) == "function" then
            local ok, value = pcall(method, source.bridge)
            if ok then put("lua_allocated_bytes", value, "bridge_lua_allocator") end
            if not ok or not number(value) then probe_failures.lua_allocated_bytes = true end
        elseif not found then
            probe_failures.lua_allocated_bytes = true
        end
    end
    put("sqlite_allocated_bytes", call("sqlite3_memory_used"), "sqlite3_memory_used")
    local sqlite = source.sqlite3
    if source == _G then
        sqlite = package.loaded["fan.sqlite3"] or (type(fan) == "table" and fan.sqlite3) or package.loaded["lsqlite3"]
    end
    if out.metrics.sqlite_allocated_bytes == nil and type(sqlite) == "table" and type(sqlite.memory_used) == "function" then
        local ok, value = pcall(sqlite.memory_used)
        if ok then put("sqlite_allocated_bytes", value, "sqlite_module_memory_used") end
        if not ok or not number(value) then probe_failures.sqlite_allocated_bytes = true end
    end
    local ok, kb = pcall(source.collectgarbage or collectgarbage, "count")
    if ok then put("lua_gc_bytes", number(kb) and kb * 1024, "lua_gc_count") end
    local keys = {"rss_bytes", "physical_footprint_bytes", "lua_allocated_bytes", "lua_gc_bytes", "malloc_in_use_bytes", "malloc_reserved_bytes", "sqlite_allocated_bytes", "anonymous_rss_bytes", "file_rss_bytes", "shared_rss_bytes", "swap_bytes", "peak_rss_bytes"}
    out.unavailable_reasons = json.object()
    for _, key in ipairs(keys) do
        if out.metrics[key] == nil then
            out.metrics[key] = json.null
            local reason = "counter_unavailable"
            if key == "lua_allocated_bytes" then reason = "lua_allocator_untracked"
            elseif key == "sqlite_allocated_bytes" then reason = "sqlite_counter_unavailable"
            elseif key:match("^malloc_") and out.platform == "linux" then
                reason = cstats and cstats.allocator_source == "unavailable" and "allocator_unsupported" or "allocator_counter_unavailable"
            end
            if probe_failures[key] then reason = "counter_probe_failed" end
            out.unavailable_reasons[key] = reason
        end
    end
    return out
end
return M
