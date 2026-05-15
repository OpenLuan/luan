local M = {}

local function nonempty_string(value)
    if type(value) == "string" and value ~= "" then return value end
    return nil
end

function M.is_error(data)
    if type(data) ~= "table" then return false end
    if data.error ~= nil or data.errorMessage ~= nil then return true end
    local status = tonumber(data.statusCode)
    return status ~= nil and status >= 400
end

function M.message(data, fallback, status_code)
    local message = nil
    local code = nil
    if type(data) == "table" then
        local err = data.error
        if type(err) == "table" then
            message = nonempty_string(err.message) or nonempty_string(err.detail)
            code = nonempty_string(err.code) or nonempty_string(err.type)
        elseif type(err) == "string" then
            message = err
        end
        message = message or nonempty_string(data.errorMessage) or nonempty_string(data.message)
        code = code or nonempty_string(data.errorCode)
        if not status_code then status_code = data.statusCode end
    end
    status_code = tonumber(status_code) or status_code
    message = message or nonempty_string(fallback) or "AI provider request failed"
    local prefix = ""
    if status_code then prefix = "HTTP " .. tostring(status_code) .. ": " end
    if code then prefix = prefix .. "[" .. code .. "] " end
    return prefix .. message
end

return M
