-- Shared cooperative polling cadence; deadlines use the caller's clock domain.
local fan = require "fan"
local M = {INTERVAL = 0.1}
function M.pause(deadline, clock)
    local delay = M.INTERVAL
    if deadline then
        delay = math.min(delay, deadline - (clock or fan.gettime)())
        if delay <= 0 then return false end
    end
    fan.sleep(delay)
    return true
end
function M.until_done(state, timeout)
    local deadline = fan.gettime() + timeout
    while not state.done do
        if not M.pause(deadline) then return false end
    end
    return true
end
return M
