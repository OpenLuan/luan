-- agent_tools_docs.lua: get_lua_api_docs handler (split from agent_tools.execute_tool).
-- Static topics live in agent_api_docs*; unknown modules fall back to require + member list.

local json = require "fan.json"

local M = {}

--- @param ctx table { err = function }
--- @param args table tool args
function M.get_lua_api_docs(ctx, args)
    local err = ctx.err
    local mod_name = args.module
    if not mod_name or mod_name == "" then return err("module name required") end

    local agent_api_docs = require "agent_api_docs"
    local doc = agent_api_docs.get(mod_name)
    if doc then
        return json.encode({module = mod_name, documentation = doc})
    end

    local ok_req, mod = pcall(require, mod_name)
    if not ok_req then
        return err("module not found: " .. mod_name)
    end
    if type(mod) ~= "table" then
        return json.encode({module = mod_name, type = type(mod), note = "not a table module"})
    end
    local members = json.array()
    for k, v in pairs(mod) do
        table.insert(members, {name = k, type = type(v)})
    end
    table.sort(members, function(a, b) return a.name < b.name end)
    -- No static topic matched: this is a runtime introspection fallback, not
    -- the curated documentation. Flag it so callers do not read the member
    -- list as "the API only has these functions with no parameters".
    return json.encode({
        module = mod_name,
        members = members,
        note = "no static topic doc for '" .. mod_name .. "'; showing runtime module members via introspection (parameter/return details unavailable — consult source or ask for a topic doc)",
    })
end

return M
