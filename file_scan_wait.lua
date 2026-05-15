-- Await a native scan cooperatively; release only after the worker has ended.
local control = require "lua_exec_control"
local M = {}
M.POLL_INTERVAL = 0.1
function M.run(scanner, sleep, args, options)
    local token = control.push(options)
    local task
    local result = table.pack(pcall(function()
        if control.stopped(token) then return false, "file_scan_cancelled", true end
        local start_err
        task, start_err = scanner.start(table.unpack(args, 1, args.n))
        if not task then return false, start_err or "failed to start file scan" end
        local cancelled = false
        while true do
            if not cancelled and control.stopped(token) then
                cancelled = true
                scanner.cancel(task)
            end
            local state, ok, value = scanner.poll(task)
            if state == "pending" then
                sleep(M.POLL_INTERVAL)
            else
                scanner.release(task)
                task = nil
                if cancelled or state == "cancelled" then return false, "file_scan_cancelled", true end
                if state == "done" then return ok, value end
                return false, value or "file scan failed"
            end
        end
    end))
    -- Native cancellation is cooperative: never release/join a pending task.
    if task then
        local cleanup_ok, cleanup_err = pcall(function()
            scanner.cancel(task)
            while scanner.poll(task) == "pending" do sleep(M.POLL_INTERVAL) end
            scanner.release(task)
        end)
        if not cleanup_ok then
            control.pop()
            error("file scan cleanup failed: " .. tostring(cleanup_err), 0)
        end
    end
    control.pop()
    if not result[1] then error(result[2], 0) end
    return table.unpack(result, 2, result.n)
end
return M
