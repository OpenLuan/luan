-- Isolated cross-platform memory snapshots; no service state or forced GC.
local json = require "fan.json"
return function()
    local root = WORKDIR or ""
    local memory = assert(loadfile(root .. "process_memory.lua"))()
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local gc_calls = 0
    local function gc(mode) assert(mode == "count", "forced GC"); gc_calls = gc_calls + 1; return 12 end
    local status = "Name:\tluan\nVmRSS:\t100 kB\nRssAnon: 60 kB\nRssFile: 30 kB\nRssShmem: 10 kB\nVmSwap: 4 kB\nVmHWM: 120 kB\n"
    local linux = memory.snapshot({read_linux_status = function() return status end, collectgarbage = gc})
    check("Linux detected from proc", linux.platform == "linux")
    check("RSS KiB converted to bytes", linux.metrics.rss_bytes == 102400)
    check("RSS subsets parsed", linux.metrics.anonymous_rss_bytes == 61440 and linux.metrics.file_rss_bytes == 30720 and linux.metrics.shared_rss_bytes == 10240)
    check("Swap and peak parsed", linux.metrics.swap_bytes == 4096 and linux.metrics.peak_rss_bytes == 122880)
    check("Linux never substitutes RSS for footprint", linux.metrics.physical_footprint_bytes == json.null)
    check("Unsupported allocator stays null", linux.metrics.malloc_in_use_bytes == json.null)
    check("GC accounting distinct from allocator", linux.metrics.lua_gc_bytes == 12288 and linux.metrics.lua_allocated_bytes == json.null)
    check("JSON encodes unavailable counters", json.encode(linux):find('"physical_footprint_bytes":null', 1, true) ~= nil)
    local mac = memory.snapshot({read_linux_status = function() return nil end, collectgarbage = gc,
        luan_process_metrics = function() return {rss_bytes = 50, physical_footprint_bytes = 40, lua_memory_kb = 2} end,
        malloc_zone_statistics = function() return {size_in_use = 30, size_allocated = 90, lua_mem_total = 2049, libevent_mem_total = 0} end,
        sqlite3_memory_used = function() return 7 end})
    check("macOS native process counters", mac.platform == "macos" and mac.metrics.rss_bytes == 50 and mac.metrics.physical_footprint_bytes == 40)
    check("Allocator raw bytes override rounded KiB", mac.metrics.lua_allocated_bytes == 2049)
    check("Malloc in-use and reserved independent", mac.metrics.malloc_in_use_bytes == 30 and mac.metrics.malloc_reserved_bytes == 90)
    check("Removed libevent memory field is absent", mac.metrics.libevent_allocated_bytes == nil)
    local zero = memory.snapshot({read_linux_status = function() return nil end, collectgarbage = gc,
        sqlite3_memory_used = function() return 0 end})
    check("Removed libevent memory field is not serialized", not json.encode(mac):find('"libevent_allocated_bytes"', 1, true))
    check("SQLite real zero is valid", zero.metrics.sqlite_allocated_bytes == 0)
    check("SQLite native counter", mac.metrics.sqlite_allocated_bytes == 7)
    local c = memory.snapshot({collectgarbage = gc, fan = {memory_stats = function() return {platform = "linux", allocator_source = "glibc_mallinfo2", rss_bytes = 88, malloc_in_use_bytes = 33, malloc_reserved_bytes = 77} end}})
    check("C Linux counters used", c.platform == "linux" and c.metrics.rss_bytes == 88 and c.metrics.malloc_in_use_bytes == 33)
    check("Allocator source preserved", c.sources.malloc_in_use_bytes == "glibc_mallinfo2")
    local failed = memory.snapshot({read_linux_status = function() return nil end, collectgarbage = gc,
        luan_process_metrics = function() error("failed") end, malloc_zone_statistics = function() return {size_in_use = -1, size_allocated = math.huge} end})
    check("Failed native probes degrade safely", failed.metrics.rss_bytes == json.null)
    check("Invalid numbers rejected", failed.metrics.malloc_in_use_bytes == json.null and failed.metrics.malloc_reserved_bytes == json.null)
    check("Malformed proc fields ignored", next(memory.parse_linux_status("VmRSS: -1 kB\nRssFile: 1 MB\n")) == nil)
    check("Snapshots call GC count only", gc_calls == 5)
    local allowed, reads = false, 0
    local deps = {
        api_helpers = {json_resp = function(_, value) return value end},
        api_auth = {require_web_root = function() return allowed end},
        process_memory = {snapshot = function() reads = reads + 1; return mac end},
    }
    local env = setmetatable({require = function(name) return assert(deps[name]) end}, {__index = _G})
    local api = assert(loadfile(root .. "api_process_memory.lua", "t", env))()
    local response = {addheader = function(_, name, value) check("No-store response", name == "Cache-Control" and value == "no-store") end}
    check("Unauthorized request does not sample", api.get({}, response) == nil and reads == 0)
    allowed = true
    check("Root gets snapshot", api.get({}, response) == mac and reads == 1)
    -- Exercise the real web-root gate, without a database or real credentials.
    local current_user
    deps.ctxpool = json.object(); deps["fan.json"] = json; deps["fan.utils"] = json.object()
    deps.jwt = json.object(); deps.auth_cache = {jwt_secret = "fixture-only"}; deps.auth_identity = json.object()
    deps.api_helpers.error_resp = function(resp, code) resp.status = code end
    local auth = assert(loadfile(root .. "api_auth.lua", "t", env))()
    auth.get_current_user = function() return current_user end
    for _, user in ipairs({{role = "user"}, {role = "admin"}, {role = "root", _api_token = true}}) do
        current_user = user
        local denied = json.object()
        check("Real web-root gate rejects " .. user.role .. (user._api_token and " API token" or " session"), auth.require_web_root({}, denied) == nil and denied.status == 403)
    end
    current_user = nil
    local denied = json.object()
    check("Real web-root gate rejects missing session", auth.require_web_root({}, denied) == nil and denied.status == 403)
    current_user = {role = "root"}
    check("Real web-root gate accepts root browser", auth.require_web_root({}, json.object()) == current_user)
    local native = memory.snapshot({collectgarbage = gc, fan = {memory_stats = function() return {
        platform = "macos", allocator_source = "malloc_zone_statistics", rss_bytes = 44,
        physical_footprint_bytes = 22, malloc_in_use_bytes = 11, sqlite_allocated_bytes = 7} end}})
    check("C macOS footprint retained", native.platform == "macos" and native.metrics.physical_footprint_bytes == 22)
    check("C SQLite field contract", native.metrics.sqlite_allocated_bytes == 7)
    local native_linux = memory.snapshot({collectgarbage = gc, fan = {memory_stats = function() return {
        platform = "linux", anonymous_rss_bytes = 2, file_rss_bytes = 3, shared_rss_bytes = 4, peak_rss_bytes = 9} end}})
    check("C Linux RSS field contract", native_linux.metrics.anonymous_rss_bytes == 2 and native_linux.metrics.file_rss_bytes == 3 and native_linux.metrics.shared_rss_bytes == 4 and native_linux.metrics.peak_rss_bytes == 9)
    check("C Linux footprint unavailable", native_linux.metrics.physical_footprint_bytes == json.null)
    local function event_snapshot(value)
        return memory.snapshot({read_linux_status = function() return nil end,
            collectgarbage = gc, fan = {event_stats = function() return value end}}).events
    end
    check("Old native event counters are unavailable", linux.events.added == json.null and linux.events.loop_running == json.null)
    local events = event_snapshot({scope = "main_event_base", base_initialized = true, loop_running = false, added = 12, active = 0, virtual = 0})
    check("Event counts preserve real zero", events.added == 12 and events.active == 0 and events.virtual == 0)
    check("Event boolean false preserved", events.base_initialized == true and events.loop_running == false)
    local absent = event_snapshot({scope = "main_event_base", base_initialized = false, loop_running = false, added = 0})
    check("Missing base is not a fake zero count", absent.base_initialized == false and absent.added == json.null)
    local invalid = event_snapshot({scope = "main_event_base", base_initialized = true, added = -1, active = 1.5, virtual = math.huge})
    check("Invalid event counts rejected", invalid.added == json.null and invalid.active == json.null and invalid.virtual == json.null)
    local wrong = event_snapshot({scope = "worker", base_initialized = true, added = 2})
    check("Unexpected event scope rejected", wrong.added == json.null)
    local failed_events = memory.snapshot({read_linux_status = function() return nil end, collectgarbage = gc,
        fan = {event_stats = function() error("probe failure") end}}).events
    check("Failed event probe degrades safely", failed_events.added == json.null)
    check("Events encode unavailable fields", json.encode(absent):find('"added":null', 1, true) ~= nil)
    local bridge_stats = memory.snapshot({collectgarbage = gc,
        bridge = {getLuaMemoryUsage = function() return 4097 end},
        sqlite3 = {memory_used = function() return 0 end}})
    check("Bridge allocator raw bytes", bridge_stats.metrics.lua_allocated_bytes == 4097 and bridge_stats.sources.lua_allocated_bytes == "bridge_lua_allocator")
    check("SQLite module real zero", bridge_stats.metrics.sqlite_allocated_bytes == 0 and bridge_stats.unavailable_reasons.sqlite_allocated_bytes == nil)
    local musl = memory.snapshot({collectgarbage = gc, fan = {memory_stats = function() return {
        platform = "linux", allocator_source = "unavailable", rss_bytes = 100, lua_allocated_bytes = 37} end}})
    check("Native Lua allocator counter", musl.metrics.lua_allocated_bytes == 37)
    check("Unsupported malloc has explicit reason", musl.metrics.malloc_in_use_bytes == json.null and musl.unavailable_reasons.malloc_in_use_bytes == "allocator_unsupported" and musl.unavailable_reasons.malloc_reserved_bytes == "allocator_unsupported")
    check("Missing allocator tracking explained", linux.unavailable_reasons.lua_allocated_bytes == "lua_allocator_untracked")
    check("Missing SQLite counter explained", linux.unavailable_reasons.sqlite_allocated_bytes == "sqlite_counter_unavailable")
    local probe_fail = memory.snapshot({collectgarbage = gc,
        bridge = {getLuaMemoryUsage = function() error("fixture failure") end},
        sqlite3 = {memory_used = function() error("fixture failure") end}})
    check("Failed fallback counters remain null", probe_fail.metrics.lua_allocated_bytes == json.null and probe_fail.metrics.sqlite_allocated_bytes == json.null)
    check("Untracked allocator never aliases GC", probe_fail.metrics.lua_gc_bytes == 12288 and probe_fail.metrics.lua_allocated_bytes == json.null)
    check("Probe failures have distinct reasons", probe_fail.unavailable_reasons.lua_allocated_bytes == "counter_probe_failed" and probe_fail.unavailable_reasons.sqlite_allocated_bytes == "counter_probe_failed")
    check("Reason map is JSON encodable", json.encode(probe_fail):find('"counter_probe_failed"', 1, true) ~= nil)
    local no_method = memory.snapshot({collectgarbage = gc, bridge = json.object()})
    check("Bridge without method is untracked", no_method.unavailable_reasons.lua_allocated_bytes == "lua_allocator_untracked")
    local exact = memory.snapshot({collectgarbage = gc,
        fan = {memory_stats = function() return {lua_allocated_bytes = 2049} end},
        luan_process_metrics = function() return {lua_memory_kb = 2} end})
    check("Native byte counter precedes host KiB", exact.metrics.lua_allocated_bytes == 2049)
    local recovered = memory.snapshot({collectgarbage = gc,
        sqlite3_memory_used = function() error("fixture failure") end,
        sqlite3 = {memory_used = function() return 9 end}})
    check("Working fallback clears failed reason", recovered.metrics.sqlite_allocated_bytes == 9 and recovered.unavailable_reasons.sqlite_allocated_bytes == nil)
    print("memory snapshot checks=" .. count)
    return true
end
