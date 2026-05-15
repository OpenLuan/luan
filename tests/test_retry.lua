local json = require "fan.json"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local sequence = 0

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function request(model)
    sequence = sequence + 1
    return fan_http.post({
        url = base_url .. "/_test/retry/chat/completions",
        timeout = 20,
        headers = {
            ["Content-Type"] = "application/json; charset=utf-8",
            ["X-Test-Session"] = "lua-retry-" .. run_id .. "-" .. tostring(sequence),
        },
        body = json.encode({model = model, messages = {{role = "user", content = "hi"}}}),
    })
end

local function request_with_session(model, session)
    return fan_http.post({
        url = base_url .. "/_test/retry/chat/completions",
        timeout = 20,
        headers = {
            ["Content-Type"] = "application/json; charset=utf-8",
            ["X-Test-Session"] = session,
        },
        body = json.encode({model = model, messages = {{role = "user", content = "hi"}}}),
    })
end

local function collect_stream(response)
    local body = response and response.body or ""
    local content = ""
    for payload in body:gmatch("data:%s*(.-)\n") do
        if payload ~= "[DONE]" then
            local ok, event = pcall(json.decode, payload)
            if ok and event.choices and event.choices[1] and event.choices[1].delta then
                content = content .. (event.choices[1].delta.content or "")
            end
        end
    end
    return content
end

return function()
print("=== Lua AI Retry Mock Tests ===")

local session_one = "one-" .. run_id
local first = request_with_session("retry-fail-1", session_one)
    local second = request_with_session("retry-fail-1", session_one)
check("first transient call returns 429", first and first.responseCode == 429, first and first.responseCode)
check("second transient call returns 200", second and second.responseCode == 200, second and second.responseCode)
check("success stream contains retry content", collect_stream(second):find("retry success", 1, true) ~= nil, second and second.body)

local non_retry = request("retry-fail400-1")
check("400 error is returned without retry", non_retry and non_retry.responseCode == 400, non_retry and non_retry.responseCode)

local session_three = "three-" .. run_id
local failures_are_429 = true
for _ = 1, 3 do
    local response = request_with_session("retry-fail-3", session_three)
    if not response or response.responseCode ~= 429 then failures_are_429 = false end
end
local fourth = request_with_session("retry-fail-3", session_three)
check("three configured failures return 429", failures_are_429)
check("fourth call succeeds after three failures", fourth and fourth.responseCode == 200, fourth and fourth.responseCode)

local session_five = "five-" .. run_id
local custom_first = request_with_session("retry-fail500-1", session_five)
local custom_second = request_with_session("retry-fail500-1", session_five)
check("custom failure code 500 is preserved", custom_first and custom_first.responseCode == 500, custom_first and custom_first.responseCode)
check("custom 500 sequence then succeeds", custom_second and custom_second.responseCode == 200, custom_second and custom_second.responseCode)

local immediate = request("no-fail-model")
check("non-failing model succeeds immediately", immediate and immediate.responseCode == 200, immediate and immediate.responseCode)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
