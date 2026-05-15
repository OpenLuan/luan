-- Standalone CLI smoke test for `luan --script`.
-- The host injects script arguments using the standard Lua `arg` table.
local json = require "fan.json"

return function()
    local fan = require "fan"
    assert(type(json) == "table", "json module is unavailable")
    assert(type(fan) == "table", "fan module is unavailable")
    assert(arg and arg[2] == "cli-arg", "script argument was not injected")

    print(json.encode({runtime = "embedded", argument = arg[2], fan = type(fan.sleep)}))
    return true
end
