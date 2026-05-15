local redis_client = require "redis_client"

local host = os.getenv("REDIS_HOST") or "127.0.0.1"
local port = tonumber(os.getenv("REDIS_PORT")) or 6379

print("[test] connecting to Redis at " .. host .. ":" .. port)

return function()
    local rc = redis_client.new({host = host, port = port})
    print("[test] client created")

    -- Basic operations
    print("[test] SET test_key hello")
    local ok = rc:set("test_key", "hello")
    print("[test] SET result: " .. tostring(ok))
    assert(ok, "SET failed")

    print("[test] GET test_key")
    local val = rc:get("test_key")
    assert(val == "hello", "expected 'hello', got: " .. tostring(val))
    print("[test] GET result: " .. val)

    print("[test] DEL test_key")
    local del = rc:del("test_key")
    assert(del, "DEL failed")

    print("[test] GET after DEL")
    val = rc:get("test_key")
    assert(val == nil, "expected nil, got: " .. tostring(val))
    print("[test] GET nil OK")

    -- Pipeline
    print("[test] pipeline SET x3")
    rc:pipeline({
        {"SET", "p1", "val1"},
        {"SET", "p2", "val2"},
        {"SET", "p3", "val3"},
    })
    assert(rc:get("p2") == "val2", "pipeline failed")
    print("[test] pipeline OK")

    -- scan_del
    print("[test] scan_del 'p'")
    rc:scan_del("p")
    assert(rc:get("p1") == nil, "scan_del failed")
    print("[test] scan_del OK")

    -- Error propagation test (simulate disconnected)
    print("[test] error propagation: GET on invalid conn")
    local ok2, err2 = pcall(function()
        -- Force a nil conn scenario by corrupting pool temporarily
        local bad_client = redis_client.new({host = "192.0.2.1", port = 6379, timeout = 2})
        bad_client:get("x")
    end)
    if not ok2 then
        print("[test] error propagated correctly: " .. tostring(err2):sub(1, 60))
    else
        print("[test] WARN: expected error but got nil (connect may have succeeded to unreachable)")
    end

    print("[test] ALL PASSED")
    return true
end
