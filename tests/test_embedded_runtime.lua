local json = require "fan.json"
local fan = require "fan"
local api_helpers = require "api_helpers"

local passed, failed = 0, 0

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

return function()
print("=== Embedded Runtime Unit Tests ===")
check("json builtin loads", type(json) == "table")
check("json encodes values", json.encode({ok = true}) == '{"ok":true}')
check("fan builtin loads", type(fan) == "table")
check("fan.sleep is available", type(fan.sleep) == "function")
check("runtime module loads", type(api_helpers) == "table")
check("WORKDIR is configured", type(WORKDIR) == "string" and WORKDIR ~= "")
check("package.path contains runtime", type(package.path) == "string" and package.path:find("runtime", 1, true) ~= nil)

local ok, err = pcall(require, "module_that_does_not_exist")
check("missing module returns error", ok == false and tostring(err):find("module_that_does_not_exist", 1, true) ~= nil, err)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
