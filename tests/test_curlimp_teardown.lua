-- test_curlimp_teardown.lua (cli mode)
--
-- Regression for curlimp callbacks surviving Lua runtime teardown. The script
-- starts several curlimp transfers and yields once so the embedded host enters
-- its event loop. It then breaks the loop while transfers are still pending.
-- LuaBridge must cancel curl's check/timer/socket events and pending coroutine
-- resumes before it closes the Lua state; a stale callback previously crashed
-- in ci_complete at lua_pushboolean().

local fan = require "fan"
local ok, curlimp = pcall(require, "curlimp")
local ok_httpd, httpd = pcall(require, "fan.httpd")
if not ok or type(curlimp) ~= "table" or type(curlimp.request) ~= "function" or not ok_httpd then
    print("SKIP curlimp or fan.httpd is unavailable")
    return
end

-- Keep every request in the multi handle. The handler intentionally does not
-- reply; it is destroyed with the event base during the host's teardown.
local port = 25000 + (os.time() % 1000)
local server = httpd.bind({
    host = "127.0.0.1",
    port = port,
    onService = function(req, resp) end,
})
if not server then
    print("FAIL could not bind local delayed HTTP server on " .. tostring(port))
    os.exit(1)
end
local bound_port = server.port or port

local started = 0
for _ = 1, 16 do
    coroutine.wrap(function()
        started = started + 1
        curlimp.request({
            url = "http://127.0.0.1:" .. tostring(bound_port) .. "/",
            target = "chrome150",
            timeout = 10,
            ssl_verify = false,
        })
    end)()
end
if started ~= 16 then error("failed to start all curlimp transfers") end
print("PASS curlimp started 16 in-flight transfers")

-- Yield the entry coroutine so LuaBridge executes fan_loop_run(), then break
-- it while the local server still holds all curlimp requests. Returning makes
-- the host run Lua-state teardown immediately afterwards.
fan.sleep(0.05)
fan.loopbreak()
print("PASS curlimp teardown cancels pending transfers before lua_close")
