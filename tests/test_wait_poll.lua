-- Mock time to verify polling cadence and real elapsed-time timeout accounting.
return function()
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local now, sleeps, delays, on_sleep = 10, 0, {}, nil
    local fake = {gettime = function() return now end, sleep = function(sec)
        sleeps = sleeps + 1; delays[sleeps] = sec
        now = now + sec
        if on_sleep then on_sleep(sec) end
    end}
    local env = setmetatable({require = function(name)
        if name == "fan" then return fake end
        return require(name)
    end}, {__index = _G})
    local wait = assert(loadfile((WORKDIR or "") .. "wait_poll.lua", "t", env))()
    check("shared cadence is 100ms", wait.INTERVAL == 0.1)
    check("ordinary pause yields 100ms", wait.pause() and delays[1] == 0.1)
    local before = sleeps
    check("expired deadline never sleeps", not wait.pause(now) and sleeps == before)
    check("near deadline yields only remaining time", wait.pause(now + 0.025) and math.abs(delays[sleeps] - 0.025) < 1e-9)
    check("custom deadline clock is respected", wait.pause(100.05, function() return 100 end) and math.abs(delays[sleeps] - 0.05) < 1e-9)
    before = sleeps
    check("completed state never sleeps", wait.until_done({done = true}, 1) and sleeps == before)
    local state = {done = false}
    now, sleeps, delays = 0, 0, {}
    check("timeout uses fractional final sleep", not wait.until_done(state, 0.25) and sleeps == 3 and math.abs(now - 0.25) < 1e-9 and math.abs(delays[3] - 0.05) < 1e-9)
    now, sleeps, delays = 0, 0, {}
    on_sleep = function() now = now + 0.6 end
    check("busy event loop uses elapsed time not sleep count", not wait.until_done(state, 0.5) and sleeps == 1)
    now, sleeps, delays = 0, 0, {}
    on_sleep = function() state.done = true end
    check("completion on deadline returns done not running", wait.until_done(state, 0.1) and sleeps == 1)
    on_sleep = nil
    check("timeout does not mutate or close state", state.done and state.cancelled == nil and state.proc == nil)
    print("wait polling checks=" .. count)
    return true
end
