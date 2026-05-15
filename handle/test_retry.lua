local fan = require "fan"
local json = require "fan.json"

-- In-memory counter per session key (resets on app restart)
local fail_counters = {}

local function mock_retry_provider(req, resp)
    local body = req.body
    local ok, data = pcall(json.decode, body or "")
    if not ok then data = {} end

    -- Parse fail_count from model name:
    --   "retry-fail-N"        → fail N times with 429, then succeed
    --   "retry-fail{code}-N"  → fail N times with {code}, then succeed
    local model = data.model or ""
    local fail_n = 0
    local error_code = 429
    local code_str, count_str = model:match("^retry%-fail(%d*)%-(%d+)$")
    if count_str then
        fail_n = tonumber(count_str) or 0
        error_code = tonumber(code_str) or 429
    end

    local key = model .. ":" .. tostring(req.headers["X-Test-Session"] or "")
    fail_counters[key] = (fail_counters[key] or 0) + 1
    local attempt = fail_counters[key]

    if attempt <= fail_n then
        -- Return retryable error
        resp:addheader("Content-Type", "application/json")
        resp:reply(error_code, "Rate Limited", json.encode({
            error = {message = "simulated failure " .. attempt .. "/" .. fail_n, type = "rate_limit"}
        }))
        return
    end

    -- Success: return a simple text response
    resp:addheader("Content-Type", "text/event-stream")
    resp:addheader("Cache-Control", "no-cache")
    resp:reply_start(200, "OK")

    local lines = {
        'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}',
        'data: {"choices":[{"index":0,"delta":{"content":"retry success on attempt ' .. attempt .. '"},"finish_reason":null}]}',
        'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}',
        'data: [DONE]',
    }
    for _, line in ipairs(lines) do
        resp:reply_chunk(line .. "\n\n")
        fan.sleep(0.01)
    end
    resp:reply_end()
end

function onPost(req, resp)
    mock_retry_provider(req, resp)
end

return {
    pattern = "^/_test/retry",
    onPost = onPost,
}
