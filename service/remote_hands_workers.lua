name = "remote_hands_workers"
status = "n/a"

-- Restore durable remote-hands client workers after process start.
-- Previously auto-started at require("remote_hands_client") time (handle load),
-- which raced the entry coroutine / fan.loop. Belongs in service/.

function onStart()
    status = "starting"
    local fan = require "fan"
    coroutine.wrap(function()
        fan.sleep(0.5)
        local ok_mod, Client = pcall(require, "remote_hands_client")
        if not ok_mod or type(Client) ~= "table" or type(Client.restore_all) ~= "function" then
            print("[remote_hands_workers] remote_hands_client unavailable: " .. tostring(Client))
            status = "error"
            return
        end
        local ok, res = pcall(Client.restore_all)
        if not ok then
            print("[remote_hands_workers] restore_all error: " .. tostring(res))
            status = "error"
            return
        end
        if type(res) == "table" then
            print(string.format(
                "[remote_hands_workers] restore_all started=%s skipped=%s failed=%s",
                tostring(res.started), tostring(res.skipped), tostring(res.failed)
            ))
        end
        status = "running"
    end)()
    print("[remote_hands_workers] started (restore scheduled)")
end

function onStop()
    -- Do not call Client.stop(): it sets durable desired=false and would
    -- prevent restore_all on next process start. Workers die with the process.
    status = "stopped"
    print("[remote_hands_workers] stopped")
end

function getStatus()
    return status
end
