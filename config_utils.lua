local json = require "fan.json"

local M = {}

-- Built-in MCP transports: ensure present and enabled by default on fresh installs.
-- Existing entries are left alone (user may disable or customize).
local DEFAULT_BUILTIN_MCP = {
    { name = "git", transport = "git", description = "Built-in Git MCP (workspace cwd)" },
    { name = "gh", transport = "gh", description = "Built-in GitHub CLI MCP (gh)" },
    { name = "ssh", transport = "ssh", description = "Built-in SSH service (host/key from tool args)", max_sessions = 3 },
    { name = "chrome-devtools", transport = "chrome-devtools",
      description = "Built-in Chrome DevTools CDP (loopback)" },
    -- macOS-only: standalone subprocess that wraps libcurl-impersonate so
    -- the Apple-side TLS verify leak cannot grow in the main luan process.
    -- On Linux/Docker the in-process curlimp.so is used directly and this
    -- entry is still created but silently never spawned (the binary is
    -- bundled with the Mac app only).
    { name = "curl-impersonate", transport = "curl-impersonate",
      description = "Built-in curl-impersonate (browser TLS fingerprinting via stdio subprocess)" },
}

function M.config_path()
    return (documentRoot or "") .. "workspaces/.config.json"
end

-- Migrate the retired direct-CDP port without touching non-loopback endpoints.
-- Native MCP uses 9323 as its listener, while Chrome CDP remains on 9222.
function M.migrate_legacy_mcp_endpoints(config)
    if type(config) ~= "table" or type(config.mcp_servers) ~= "table" then return false end
    local changed = false
    for _, server in ipairs(config.mcp_servers) do
        if type(server) == "table" and server.transport == "chrome-devtools"
            and type(server.default_endpoint) == "string" then
            local endpoint = server.default_endpoint:gsub("/+$", "")
            if endpoint == "http://127.0.0.1:9223" or endpoint == "http://localhost:9223" then
                server.default_endpoint = endpoint:gsub(":9223$", ":9222")
                changed = true
            end
        end
    end
    return changed
end

-- Insert missing builtin MCP servers and normalize SSH's concurrency default.
-- Existing entries are left disabled/enabled as configured; only a missing SSH
-- max_sessions field receives the backwards-compatible default of 3.
function M.ensure_default_builtin_mcp_servers(config)
    if type(config) ~= "table" then return false end
    local list = config.mcp_servers
    if type(list) ~= "table" then
        list = json.array()
        config.mcp_servers = list
    end
    local by_name = {}
    local changed = false
    for _, s in ipairs(list) do
        if type(s) == "table" and s.transport == "ssh" and s.max_sessions == nil then
            s.max_sessions = 3
            changed = true
        end
        if type(s) == "table" and type(s.name) == "string" and s.name ~= "" then
            by_name[s.name] = true
        end
    end
    for _, def in ipairs(DEFAULT_BUILTIN_MCP) do
        if not by_name[def.name] then
            table.insert(list, json.object({
                name = def.name,
                transport = def.transport,
                description = def.description,
                max_sessions = def.max_sessions,
                disabled = false,
            }))
            changed = true
        end
    end
    return changed
end

-- Read .config.json. Returns table on success, empty table on missing/invalid.
-- Ensures builtin MCP entries exist (and persists once if any were added).
function M.read_global_config()
    local f = io.open(M.config_path(), "r")
    local data
    if not f then
        data = {}
    else
        local content = f:read("*a")
        f:close()
        if not content or #content == 0 then
            data = {}
        else
            local ok, decoded = pcall(json.decode, content)
            if not ok or type(decoded) ~= "table" then
                data = {}
            else
                data = decoded
            end
        end
    end
    local changed = M.migrate_legacy_mcp_endpoints(data)
    if M.ensure_default_builtin_mcp_servers(data) then changed = true end
    if changed then pcall(M.write_global_config, data) end
    return data
end

-- Write table back to .config.json. Returns true on success.
function M.write_global_config(data)
    local f = io.open(M.config_path(), "w")
    if not f then return false end
    f:write(json.encode(data))
    f:close()
    return true
end

return M
