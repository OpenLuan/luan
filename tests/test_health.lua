local http = require "fan.http"

return function()
    local passed, failed = 0, 0
    local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
    local function check(name, condition, detail)
        if condition then
            passed = passed + 1
            print("PASS  " .. name)
        else
            failed = failed + 1
            print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
        end
    end
    local response = http.get({url = base_url .. "/", timeout = 20})
    check("root responds", response and response.responseCode ~= nil, response and response.error)
    check("root response is a redirect or success", response and (response.responseCode == 200 or response.responseCode == 302), response and response.responseCode)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
