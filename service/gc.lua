name = "gc"
status = "n/a"

local fan = require "fan"

local INTERVAL = tonumber(os.getenv("LUAN_GC_INTERVAL") or 10) or 10
local running = false
local last_kb = 0
local last_freed_kb = 0
local last_run_at = 0

function getStatus()
    return status
end

function get_stats()
    return {
        interval = INTERVAL,
        last_kb = last_kb,
        last_freed_kb = last_freed_kb,
        last_run_at = last_run_at,
    }
end

function onStart()
    running = true
    status = "running"
    print(string.format("[gc] started, interval=%ds", INTERVAL))
    coroutine.wrap(function()
        while running do
            fan.sleep(INTERVAL)
            if not running then break end
            local before = collectgarbage("count")
            local ok, err = pcall(collectgarbage, "collect")
            if not ok then
                print("[gc] collect error: " .. tostring(err))
            else
                local after = collectgarbage("count")
                last_kb = math.floor(after)
                last_freed_kb = math.floor(before - after)
                last_run_at = os.time()
            end
        end
    end)()
end

function onStop()
    running = false
    status = "stopped"
end
