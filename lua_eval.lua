-- lua_eval.lua: root-only diagnostic evaluation in the live top-level Lua environment.
-- The caller is responsible for authentication and transport policy.

local json = require "fan.json"
local utils = require "fan.utils"
local sanitize_utf8 = require("utf8_util").sanitize_utf8

local M = {}

local function safe_value_text(value)
    local value_type = type(value)
    if value_type == "string" or value_type == "number" or value_type == "boolean" or value_type == "nil" then
        return tostring(value)
    end
    return "<" .. value_type .. ">"
end

function M.eval(script, timeout)
    if type(script) ~= "string" then return nil, "script must be a string" end
    if #script > 65536 then return nil, "script exceeds 64 KiB limit" end

    local output = json.array()
    local output_bytes = 0
    local max_output_bytes = 32768
    local max_entries = 100
    local function append_output(level, ...)
        if #output >= max_entries or output_bytes >= max_output_bytes then return end
        local parts = {}
        for i = 1, select("#", ...) do parts[i] = safe_value_text(select(i, ...)) end
        local msg = sanitize_utf8(table.concat(parts, "\t"))
        local available = max_output_bytes - output_bytes
        if available <= 0 then return end
        if #msg > available then
            msg = available > 14 and utf8_truncate(msg, available - 14) .. "...(truncated)" or utf8_truncate(msg, available)
        end
        output_bytes = output_bytes + #msg
        output[#output + 1] = {level = level, text = msg}
    end

    local function eval_print(...) append_output("print", ...) end
    local env = setmetatable({print = eval_print}, {
        __index = _G,
        __newindex = _G,
    })
    env._G = env
    local fn, compile_err = load(script, "=lua_eval", "t", env)
    if not fn then
        append_output("error", "compile error: " .. tostring(compile_err))
        return {ok = false, output = output, elapsed_ms = 0}
    end

    local started = utils.gettime()
    local timeout_sec = math.min(30, math.max(1, tonumber(timeout) or 30))
    local deadline = started + timeout_sec
    local function hook()
        if utils.gettime() >= deadline then error("execution timeout: wall-clock limit exceeded", 2) end
    end
    local ok, results
    if debug and debug.sethook then debug.sethook(hook, "", 10000) end
    ok, results = xpcall(function() return table.pack(fn()) end, debug and debug.traceback or tostring)
    if debug and debug.sethook then debug.sethook() end
    if not ok then
        append_output("error", safe_value_text(results))
    else
        for i = 1, results.n do append_output("return", results[i]) end
    end
    return {ok = true == ok, output = output, elapsed_ms = math.floor((utils.gettime() - started) * 1000)}
end

return M
