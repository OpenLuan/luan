-- slug_access.lua: reverse access management for slug-scoped resources.
-- Builtin MCP transports are global and intentionally cannot be restricted here.

local json = require "fan.json"
local ctxpool = require "ctxpool"
local H = require "api_helpers"
local Auth = require "api_auth"
local config_utils = require "config_utils"
local connections = require "service_connections"
local ai_skills = require "ai_skills"

local M = {}

local UNRESTRICTED_SCOPES = {"files", "bash", "git", "lua", "ssh"}
local UNRESTRICTED_SCOPE_SET = {files = true, bash = true, git = true, lua = true, ssh = true}
local GLOBAL_UNRESTRICTED = os.getenv("SANDBOX_UNRESTRICTED") == "1"

local BUILTIN = {
    git = true,
    gh = true,
    ssh = true,
    ["chrome-devtools"] = true,
    ["curl-impersonate"] = true,
}

local function is_builtin(server)
    return type(server) == "table" and BUILTIN[server.transport or "stdio"] == true
end

local function decode_sites(value)
    if type(value) ~= "table" then return json.array() end
    local out = json.array()
    local seen = {}
    for _, slug in ipairs(value) do
        if type(slug) == "string" and (slug == "*" or H.valid_slug(slug)) and not seen[slug] then
            seen[slug] = true
            table.insert(out, slug)
        end
    end
    return out
end

local function allows(slugs, slug)
    for _, item in ipairs(slugs or {}) do
        if item == "*" or item == slug then return true end
    end
    return false
end

local function current_site(user_id, slug)
    if type(slug) ~= "string" or not H.valid_slug(slug) then return nil end
    return ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
end

local function site_config(site)
    if not site or type(site.config) ~= "string" or site.config == "" then return json.object() end
    local ok, value = pcall(json.decode, site.config)
    if ok and type(value) == "table" then return value end
    return json.object()
end

local function unrestricted_scopes(site)
    local cfg = site_config(site)
    local out = json.object()
    for _, scope in ipairs(UNRESTRICTED_SCOPES) do
        out[scope] = false
    end
    if type(cfg.unrestricted_scopes) == "table" then
        for _, scope in ipairs(cfg.unrestricted_scopes) do
            if UNRESTRICTED_SCOPE_SET[scope] then out[scope] = true end
        end
    end
    return out
end

function M.unrestricted_scope_enabled(site, scope)
    if GLOBAL_UNRESTRICTED then return true end
    local scopes = unrestricted_scopes(site)
    return scopes[scope] == true
end

-- Look up by (user_id, slug): resolves the owning site row and checks the scope.
-- Convenience helper for callers that have slug but not a site object (e.g. MCP
-- transport handlers). Returns true if the scope is enabled on the slug's site
-- or if global SANDBOX_UNRESTRICTED is on. Does not impose a role check — the
-- caller decides whether role gating is needed on top.
function M.unrestricted_scope_enabled_for_slug(user_id, slug, scope)
    if GLOBAL_UNRESTRICTED then return true end
    if type(scope) ~= "string" or not UNRESTRICTED_SCOPE_SET[scope] then return false end
    if type(user_id) ~= "number" and type(user_id) ~= "string" then return false end
    local site = current_site(user_id, slug)
    if not site then return false end
    return M.unrestricted_scope_enabled(site, scope)
end

function M.global_unrestricted()
    return GLOBAL_UNRESTRICTED
end

function M.unrestricted_scope_names()
    return UNRESTRICTED_SCOPES
end

local function skill_allowed(config, path)
    for _, item in ipairs(type(config.skills) == "table" and config.skills or json.array()) do
        if item == "*" or item == path then return true end
    end
    return false
end

local function skill_rows(user_id, slug, site)
    local entries, err = ai_skills.list((documentRoot or "/root/") .. "workspaces/" .. tostring(user_id), slug)
    if not entries then return json.array(), err end
    local config = site_config(site)
    local rows = json.array()
    for _, entry in ipairs(entries) do
        table.insert(rows, {
            path = entry.path,
            name = entry.name,
            description = entry.description,
            allowed = skill_allowed(config, entry.path),
        })
    end
    return rows
end

local function can_manage_root_resources(user)
    return user and user.role == "root"
end

local function token_rows(user_id)
    return ctxpool:safe(function(ctx)
        return ctx.api_token("list", "where user_id=? order by created_at desc", user_id)
    end) or json.array()
end

local function token_permissions(row)
    if type(row.permissions) ~= "string" or row.permissions == "" then return json.object() end
    local ok, value = pcall(json.decode, row.permissions)
    if ok and type(value) == "table" then return value end
    return json.object()
end

local function mcp_servers()
    local cfg = config_utils.read_global_config()
    return cfg.mcp_servers or json.array(), cfg
end

local function service_rows()
    return ctxpool:safe(function(ctx)
        return ctx.service_connection("select", "order by name")
    end) or json.array()
end

local function allowed_from_connection(row)
    local ok, value = pcall(json.decode, row.allowed_slugs_json or "[]")
    if not ok or type(value) ~= "table" then return json.array() end
    return decode_sites(value)
end

function M.is_builtin(server)
    return is_builtin(server)
end

function M.server_allowed(server, slug)
    if type(server) ~= "table" or server.disabled then return false end
    if slug == "__workspace_agent__" then return true end
    return allows(decode_sites(server.allowed_slugs), slug)
end

local function has_all_sites(slugs)
    for _, item in ipairs(slugs or {}) do
        if item == "*" then return true end
    end
    return false
end

function M.get(req, resp, slug, execution_only)
    local user = Auth.require_login(req, resp)
    if not user then return end
    local site = current_site(user.id, slug)
    if not site then return H.error_resp(resp, 404, "site not found") end

    local out = json.object()
    out.slug = slug
    out.can_manage_tokens = true
    out.can_manage_root_resources = can_manage_root_resources(user)
    out.global_unrestricted = GLOBAL_UNRESTRICTED
    out.can_manage_unrestricted_scopes = user.role == "root"
    out.unrestricted_scopes = unrestricted_scopes(site)
    out.unrestricted_scope_names = json.array(UNRESTRICTED_SCOPES)
    out.api_tokens = json.array()
    for _, row in ipairs(token_rows(user.id)) do
        local perms = token_permissions(row)
        local sites = decode_sites(perms.sites)
        table.insert(out.api_tokens, {
            id = row.id,
            prefix = row.token:sub(1, 8),
            name = row.name or "",
            allowed = allows(sites, slug),
            all_sites = has_all_sites(sites),
            api = perms.api == true,
            sites = sites,
            created_at = row.created_at,
        })
    end

    out.mcp_servers = json.array()
    local servers = mcp_servers()
    for _, server in ipairs(servers) do
        if type(server) == "table" and server.name and not server.disabled then
            table.insert(out.mcp_servers, {
                name = server.name,
                transport = server.transport or "stdio",
                description = server.description or "",
                enabled = true,
                builtin = is_builtin(server),
                allowed = M.server_allowed(server, slug),
                sites = decode_sites(server.allowed_slugs),
            })
        end
    end

    out.service_connections = json.array()
    for _, row in ipairs(service_rows()) do
        if tonumber(row.enabled) ~= 0 then
            local sites = allowed_from_connection(row)
            table.insert(out.service_connections, {
                id = row.id,
                name = row.name,
                type = row.type,
                enabled = true,
                allowed = allows(sites, slug),
                sites = sites,
            })
        end
    end

    local skills, skill_err = skill_rows(user.id, slug, site)
    out.skills = skills
    out.skills_error = skill_err
    if execution_only then
        out.api_tokens = json.array()
        out.can_manage_tokens = false
        out.execution_host = "client"
    end
    H.json_resp(resp, out)
end

local function find_token(user_id, token_id)
    local id = tonumber(token_id)
    if not id or id < 1 or id % 1 ~= 0 then return nil end
    return ctxpool:safe(function(ctx)
        return ctx.api_token("one", "where user_id=? and id=?", user_id, id)
    end)
end

local function validate_token_item(user_id, slug, item)
    local row = find_token(user_id, item.id)
    if not row then return nil, "token not found" end
    local sites = decode_sites(token_permissions(row).sites)
    if not item.allowed and has_all_sites(sites) then
        return nil, "cannot revoke one slug from an All sites token; edit the token site scope instead"
    end
    return true
end

local function update_token(user_id, slug, item)
    local row = find_token(user_id, item.id)
    if not row then return nil, "token not found" end
    local perms = token_permissions(row)
    local sites = decode_sites(perms.sites)
    local kept = json.array()
    local had_all = false
    for _, item_slug in ipairs(sites) do
        if item_slug == "*" then
            had_all = true
        elseif item_slug ~= slug then
            table.insert(kept, item_slug)
        end
    end
    if item.allowed then
        if had_all then table.insert(kept, "*") else table.insert(kept, slug) end
    elseif had_all then
        return nil, "cannot revoke one slug from an All sites token; edit the token site scope instead"
    end
    perms.sites = kept
    row.permissions = json.encode(perms)
    ctxpool:safe(function() row:update() end)
    return true
end

local function update_mcp(slug, item)
    if not can_manage_root_resources(item._user) then return nil, "root required" end
    local servers, cfg = mcp_servers()
    local found = false
    for _, server in ipairs(servers) do
        if type(server) == "table" and server.name == item.name then
            found = true
            local sites = decode_sites(server.allowed_slugs)
            local kept = json.array()
            for _, item_slug in ipairs(sites) do
                if item_slug ~= slug then table.insert(kept, item_slug) end
            end
            if item.allowed then table.insert(kept, slug) end
            server.allowed_slugs = kept
            break
        end
    end
    if not found then return nil, "MCP server not found" end
    if not config_utils.write_global_config(cfg) then return nil, "cannot write config" end
    return true
end

local function update_skills(slug, site, item)
    local path = item.path
    if type(path) ~= "string" or not ai_skills.valid_skill_path(path) then
        return nil, "invalid skill path"
    end
    local entries, err = ai_skills.list((documentRoot or "/root/") .. "workspaces/" .. tostring(site.user_id), slug)
    if not entries then return nil, err or "skills unavailable" end
    local found = false
    for _, entry in ipairs(entries) do
        if entry.path == path then found = true; break end
    end
    if not found then return nil, "skill not found" end

    local cfg = site_config(site)
    local current = json.array()
    for _, item_path in ipairs(type(cfg.skills) == "table" and cfg.skills or json.array()) do
        if type(item_path) == "string" and item_path ~= path then
            table.insert(current, item_path)
        end
    end
    if item.allowed then table.insert(current, path) end
    cfg.skills = current
    site.config = json.encode(cfg)
    site.updated_at = os.time()
    ctxpool:safe(function() site:update() end)
    return true
end

local function update_connection(slug, item)
    if not item._user or item._user.role ~= "root" then return nil, "root required" end
    local row = connections.get(tonumber(item.id) or -1)
    if not row then return nil, "service connection not found" end
    local sites = allowed_from_connection(row)
    local kept = json.array()
    for _, item_slug in ipairs(sites) do
        if item_slug ~= slug then table.insert(kept, item_slug) end
    end
    if item.allowed then table.insert(kept, slug) end
    row.allowed_slugs_json = json.encode(kept)
    row.updated_at = os.time()
    local ok = ctxpool:safe(function() row:update(); return true end)
    return ok and true or nil, ok and nil or "cannot save service connection access"
end

local function validate_mcp_item(slug, item)
    local servers = mcp_servers()
    for _, server in ipairs(servers) do
        if type(server) == "table" and server.name == item.name then
            if server.disabled then return nil, "MCP server is disabled" end
            return true
        end
    end
    return nil, "MCP server not found"
end

local function update_unrestricted_scopes(site, scopes)
    if type(scopes) ~= "table" then return true end
    local cfg = site_config(site)
    local kept = json.array()
    for _, scope in ipairs(UNRESTRICTED_SCOPES) do
        if scopes[scope] == true then table.insert(kept, scope) end
    end
    cfg.unrestricted_scopes = kept
    site.config = json.encode(cfg)
    site.updated_at = os.time()
    ctxpool:safe(function() site:update() end)
    return true
end

local function validate_skill_item(slug, site, item)
    if type(item.path) ~= "string" or not ai_skills.valid_skill_path(item.path) then
        return nil, "invalid skill path"
    end
    local entries, err = ai_skills.list((documentRoot or "/root/") .. "workspaces/" .. tostring(site.user_id), slug)
    if not entries then return nil, err or "skills unavailable" end
    for _, entry in ipairs(entries) do
        if entry.path == item.path then return true end
    end
    return nil, "skill not found"
end

function M.put(req, resp, slug, execution_only)
    local user = Auth.require_login(req, resp)
    if not user then return end
    if execution_only and user._api_token then
        return H.error_resp(resp, 403, "Execution permissions require a browser login")
    end
    local site = current_site(user.id, slug)
    if not site then return H.error_resp(resp, 404, "site not found") end
    local body = H.parse_json_body(req, resp)
    if not body then return end
    if not execution_only and require("remote_hands").is_proxy_kind(site.kind) then
        for _, field in ipairs({"skills", "mcp_servers", "service_connections", "unrestricted_scopes"}) do
            if body[field] ~= nil then
                return H.error_resp(resp, 400, "Use client execution permissions for this proxy site")
            end
        end
    end
    if execution_only and body.api_tokens ~= nil then
        return H.error_resp(resp, 400, "API token permissions belong to the remote host")
    end

    if body.unrestricted_scopes ~= nil then
        if user.role ~= "root" then return H.error_resp(resp, 403, "root required") end
        if type(body.unrestricted_scopes) ~= "table" then
            return H.error_resp(resp, 400, "unrestricted_scopes must be an object")
        end
        if not update_unrestricted_scopes(site, body.unrestricted_scopes) then
            return H.error_resp(resp, 500, "cannot save unrestricted scopes")
        end
    end

    local token_items = type(body.api_tokens) == "table" and body.api_tokens or json.array()
    local skill_items = type(body.skills) == "table" and body.skills or json.array()
    local mcp_items = type(body.mcp_servers) == "table" and body.mcp_servers or json.array()
    local connection_items = type(body.service_connections) == "table" and body.service_connections or json.array()

    for _, item in ipairs(token_items) do
        item.allowed = item.allowed == true
        local ok, err = validate_token_item(user.id, slug, item)
        if not ok then return H.error_resp(resp, 400, err) end
    end
    for _, item in ipairs(skill_items) do
        local ok, err = validate_skill_item(slug, site, item)
        if not ok then return H.error_resp(resp, 400, err) end
    end
    if #mcp_items > 0 or #connection_items > 0 then
        if user.role ~= "root" then return H.error_resp(resp, 403, "root required") end
        for _, item in ipairs(mcp_items) do
            local ok, err = validate_mcp_item(slug, item)
            if not ok then return H.error_resp(resp, 400, err) end
        end
        for _, item in ipairs(connection_items) do
            if not connections.get(tonumber(item.id) or -1) then
                return H.error_resp(resp, 400, "service connection not found")
            end
        end
    end

    for _, item in ipairs(token_items) do
        local ok, err = update_token(user.id, slug, item)
        if not ok then return H.error_resp(resp, 400, err) end
    end
    for _, item in ipairs(skill_items) do
        local ok, err = update_skills(slug, site, item)
        if not ok then return H.error_resp(resp, 400, err) end
    end
    if user.role == "root" then
        for _, item in ipairs(mcp_items) do
            item._user = user
            local ok, err = update_mcp(slug, item)
            if not ok then return H.error_resp(resp, 403, err) end
        end
        for _, item in ipairs(connection_items) do
            item._user = user
            local ok, err = update_connection(slug, item)
            if not ok then return H.error_resp(resp, 403, err) end
        end
    end
    H.json_resp(resp, {ok = true})
end

function M.skill_prompt_block(user_id, slug)
    if not user_id or type(slug) ~= "string" or slug == "__workspace_agent__" then return "" end
    local site = current_site(user_id, slug)
    if not site then return "" end
    local cfg = site_config(site)
    local allowed = type(cfg.skills) == "table" and cfg.skills or json.array()
    if #allowed == 0 then return "" end
    local entries = ai_skills.list((documentRoot or "/root/") .. "workspaces/" .. tostring(user_id), slug)
    if not entries then return "" end
    local blocks = json.array()
    for _, entry in ipairs(entries) do
        if type(entry.path) == "string" and skill_allowed(cfg, entry.path) then
            table.insert(blocks, string.format("  - %s — %s: %s", entry.path, entry.name or entry.path, entry.description or ""))
        end
    end
    if #blocks == 0 then return "" end
    return "\n\nAI skills available for automatic system-prompt metadata injection (read SKILL.md on demand when referenced):\n"
        .. table.concat(blocks, "\n")
        .. "\n\nThis list controls only automatic metadata injection. A user’s explicit /skill-name reference may be read with read_ai_skill even when that skill is not listed above; do not substitute another skill.\n"
end

function M.mcp_access_prompt_block(slug)
    if type(slug) ~= "string" then return "" end
    local cfg = config_utils.read_global_config()
    if not cfg or type(cfg.mcp_servers) ~= "table" then return "" end
    local lines = json.array()
    for _, server in ipairs(cfg.mcp_servers) do
        if type(server) == "table" and server.name and not server.disabled
            and not M.server_allowed(server, slug) then
            table.insert(lines, "  - " .. tostring(server.name) .. " (not enabled for this slug)")
        end
    end
    if #lines == 0 then return "" end
    return "\n\nBuiltin MCP servers not enabled for this slug:\n"
        .. table.concat(lines, "\n")
        .. "\nEnable them by clicking the shield icon (`Permission and status`) beside the current site's title, then open `MCP Servers`, check the server, and click `Save`.\n"
end

return M
