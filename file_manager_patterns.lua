-- Filename-only warning exemptions; this policy does not validate file content.
local json = require "fan.json"
local M = {}
local defaults = {".bash_history", ".zsh_history", "Dockerfile", "Dockerfile.*", "Containerfile", "Containerfile.*", "Makefile", "GNUmakefile", "LICENSE", "LICENSE.*", "COPYING", "COPYING.*", "README"}

function M.defaults()
    local out = json.array()
    for _, value in ipairs(defaults) do out[#out + 1] = value end
    return out
end

function M.validate(value)
    local err = "file_manager.text_filename_patterns must be an array of up to 100 non-empty filename patterns (max 256 bytes each; no paths or control characters)"
    if type(value) ~= "table" then return nil, err end
    local ok, encoded = pcall(json.encode, value)
    if not ok or encoded:sub(1, 1) ~= "[" or #value > 100 then return nil, err end
    local out = json.array()
    for _, pattern in ipairs(value) do
        if type(pattern) ~= "string" or #pattern == 0 or #pattern > 256
            or pattern:find("[/\\%c]") or pattern:match("^%s") or pattern:match("%s$") then
            return nil, err
        end
        out[#out + 1] = pattern
    end
    return out
end

function M.get(config)
    if config and config.text_filename_patterns ~= nil then
        return M.validate(config.text_filename_patterns) or M.defaults()
    end
    return M.defaults()
end

return M
