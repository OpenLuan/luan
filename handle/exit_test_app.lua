local fan = require "fan"
local json = require "fan.json"

local function onPost(req, resp)
    if os.getenv("LUAN_TEST_ENV") ~= "1" then
        resp:addheader("Content-Type", "application/json; charset=UTF-8")
        resp:reply(404, "Not Found", json.encode({error = "test exit is unavailable"}))
        return
    end

    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:reply(200, "OK", json.encode({ok = true, message = "test app is shutting down"}))

    -- Let the response flush before breaking the event loop. This follows the
    -- normal shutdown path so registered shutdown hooks still run.
    fan.sleep(0.05)
    fan.loopbreak()
end

return {
    route = "/_test/exit",
    onPost = onPost,
}
