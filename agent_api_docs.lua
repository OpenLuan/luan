-- agent_api_docs.lua: static Lua sandbox API docs for get_lua_api_docs.
-- Content split into agent_api_docs_*.lua parts (from agent_tools.lua).
local M = {}

local static_docs = {}
local parts = {
    "agent_api_docs_net",
    "agent_api_docs_crypto",
    "agent_api_docs_data_db",
    "agent_api_docs_data_ai",
    "agent_api_docs_data_misc",
    "agent_api_docs_site",
    "agent_api_docs_ui",
}

for _, name in ipairs(parts) do
    local ok, chunk = pcall(require, name)
    if ok and type(chunk) == "table" then
        for k, v in pairs(chunk) do
            if type(k) == "string" and type(v) == "string" then
                static_docs[k] = v
            end
        end
    else
        print("[agent_api_docs] failed to load part " .. name .. ": " .. tostring(chunk))
    end
end

function M.get(topic)
    if type(topic) ~= "string" or topic == "" then
        return nil
    end
    return static_docs[topic]
end

function M.topics()
    local keys = {}
    for k in pairs(static_docs) do
        keys[#keys + 1] = k
    end
    table.sort(keys)
    return keys
end

M.static_docs = static_docs

return M
