local json = require "fan.json"

return function()
    -- Load a fresh registry so fixture clearing never touches live service caches.
    local path = (WORKDIR or "") .. "cache_manager.lua"
    local now = 1000
    local env = setmetatable({os = {time = function() return now end}}, {__index = _G})
    local chunk = assert(loadfile(path, "t", env))
    local manager = chunk()
    local a = manager.new("fixture.a", {label = "fixture", default = 2, measure_bytes = true})
    local b = manager.new("fixture.b", {label = "fixture", default = 2})
    local checks = 0
    local function check(name, condition)
        assert(condition, "FAIL " .. name)
        checks = checks + 1
        print("PASS " .. name)
    end
    a:set("one", "a"); a:set("two", "bb")
    check("hit retains value", a:get("one") == "a")
    a:set("three", "ccc")
    check("LRU removes oldest", a:get("two") == nil and a:get("one") == "a")
    local snapshot = manager.snapshot()
    check("count and payload bytes", snapshot.items[1].count == 2 and snapshot.items[1].bytes == 4)
    check("strict JSON snapshot", type(json.encode(snapshot)) == "string")
    check("limit shrink applies immediately", manager.configure({["fixture.a"] = 1}) and manager.snapshot().items[1].count == 1)
    check("zero disables", manager.configure({["fixture.a"] = 0}) and manager.snapshot().items[1].count == 0)
    a:set("disabled", "no")
    check("disabled cache does not retain", a:get("disabled") == nil)
    manager.configure({["fixture.a"] = 2})
    a:set("expired", "x", nil, 0)
    check("zero TTL does not retain entries", manager.snapshot().items[1].count == 0)
    a:set("timed", "ttl", nil, 10)
    now = 1009
    check("positive TTL remains cached before expiry", a:get("timed") == "ttl")
    now = 1010
    check("cache hits do not extend fixed TTL", a:get("timed") == nil)
    a:set("snapshot-expiry", "ttl", nil, 10)
    now = 1020
    check("usage prunes expired entries and bytes", manager.snapshot().items[1].count == 0
        and manager.snapshot().items[1].bytes == 0)
    a:set("target", "old"); a:set("other", "keep")
    check("targeted invalidation preserves other entries", manager.delete_entry("fixture.a", "target")
        and a:get("target") == nil and a:get("other") == "keep")
    check("targeted invalidation tolerates unregistered cache", not manager.delete_entry("absent", "x"))
    a:set("x", "x"); b:set("y", false)
    check("false is a cached value", b:get("y") == false)
    local cleared = manager.clear("fixture.a")
    check("independent clear", cleared.ok and a:get("x") == nil and b:get("y") == false)
    check("all clear", manager.clear("all").ok and b:get("y") == nil)
    for _, value in ipairs({-1, 0.5, 1000001, "2", json.null, math.huge}) do
        check("reject invalid limit " .. tostring(value), manager.validate({["fixture.a"] = value}) == nil)
    end
    check("reject unknown cache", manager.validate({unknown = 1}) == nil and manager.clear("unknown") == nil)
    check("reject list and null", manager.validate({1}) == nil and manager.validate(json.array()) == nil
        and manager.validate(json.null) == nil)
    check("accept empty object", manager.validate(json.object()) ~= nil)
    check("partial policy preserves current", manager.validate({["fixture.a"] = 1}, {["fixture.b"] = 0})["fixture.b"] == 0)
    local migrated = manager.load_persisted({["fixture.a"] = 1, ["fixture.b"] = 0,
        ["webfile.body_cache"] = 99, ["webfile.file_cache"] = 99})
    check("startup ignores obsolete policies preserving valid limits", #migrated.ignored == 2
        and migrated.limits["fixture.a"] == 1 and manager.snapshot().items[2].limit == 0)
    local invalid = manager.load_persisted({["fixture.a"] = -1, ["fixture.b"] = 1})
    check("startup isolates invalid persisted values", #invalid.ignored == 1
        and manager.snapshot().items[1].limit == 2 and manager.snapshot().items[2].limit == 1)
    check("startup rejects nonobject container", manager.load_persisted(json.array()) == nil)
    check("migration does not weaken API validation", manager.validate({["webfile.body_cache"] = 1}) == nil)
    check("startup accepts missing policy", manager.load_persisted(nil) ~= nil)
    print("cache manager checks=" .. checks)
    return true
end
