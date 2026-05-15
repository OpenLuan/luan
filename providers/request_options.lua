local M = {}

local RESERVED = {
    model = true,
    messages = true,
    input = true,
    tools = true,
    stream = true,
    stream_options = true,
    store = true,
    instructions = true,
    max_completion_tokens = true,
    max_output_tokens = true,
    max_tokens_key = true,
    prompt_cache_ttl = true,
}

function M.apply(body, options, skip_reasoning_effort)
    if type(body) ~= "table" or type(options) ~= "table" then return body end
    for key, value in pairs(options) do
        if type(key) == "string" and not RESERVED[key]
            and not (skip_reasoning_effort and key == "reasoning_effort") then
            body[key] = value
        end
    end
    return body
end

return M
