-- Background job resource policy. Only root may persist these global settings.
local json = require "fan.json"
local M = {}
M.spec = {
    max_active = {default = 128, min = 1, max = 1024},
    max_user_active = {default = 32, min = 1, max = 1024},
    max_slug_active = {default = 8, min = 1, max = 1024},
    retain_seconds = {default = 3600, min = 0, max = 86400},
    max_finished = {default = 128, min = 0, max = 4096},
    capture_limit_bytes = {default = 65536, min = 1024, max = 1048576},
}
M.defaults = json.object()
for key, spec in pairs(M.spec) do M.defaults[key] = spec.default end

function M.validate(patch, current)
    if type(patch) ~= "table" then return nil, "background_process must be an object" end
    for key in pairs(patch) do
        -- Accept legacy keys during upgrades, but never apply or persist them.
        if not M.spec[key] and key ~= "default_timeout_ms" and key ~= "max_timeout_ms" then
            return nil, "unknown background_process setting: " .. tostring(key)
        end
    end
    local out = json.object()
    for key, spec in pairs(M.spec) do
        local value = patch[key]
        if value == nil and type(current) == "table" then value = current[key] end
        if value == nil then value = spec.default end
        if type(value) ~= "number" or value ~= value or value < spec.min or value > spec.max or value % 1 ~= 0 then
            return nil, string.format("background_process.%s must be an integer between %d and %d", key, spec.min, spec.max)
        end
        out[key] = value
    end
    return out
end

function M.get()
    local config = require("config_utils").read_global_config()
    return M.validate(type(config) == "table" and config.background_process or {}) or M.validate({})
end
return M
