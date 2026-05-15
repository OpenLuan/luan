-- agent_target.lua: unified local/proxy site target resolution for Workspace Agent.
local ctxpool = require "ctxpool"
local json = require "fan.json"
local lfs = require "lfs"
local remote_hands = require "remote_hands"
local manifest = require "manifest"
local utf8u = require "utf8_util"

local M = {}
local WORKSPACES = (documentRoot or "") .. "workspaces"

local function site_kind(site)
    local kind = site and site.kind
    return type(kind) == "string" and kind ~= "" and kind or "local"
end

local function site_row(user_id, slug)
    if type(slug) ~= "string" or slug == "" then return nil end
    return ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
end

local function target_from_site(user_id, site)
    if not site then return nil, "site not found" end
    local kind = site_kind(site)
    local target = {
        id = site.id,
        name = site.name,
        slug = site.slug,
        kind = kind,
        created_at = site.created_at,
        updated_at = site.updated_at,
        available = true,
    }
    if remote_hands.is_proxy_kind(kind) then
        local binding = remote_hands.get_binding_for_remote(user_id, site.slug)
        target.binding_status = binding and binding.status or "none"
        target.local_slug = binding and binding.local_slug or nil
        target.online = remote_hands.is_online_for_remote(user_id, site.slug) and true or false
        target.bound = binding and binding.status == "active" or false
        target.available = target.bound and target.online
        target.manifest_source = "remote_client"
    else
        target.online = true
        target.bound = false
        target.manifest_source = "local"
    end
    return target
end

function M.resolve(user_id, slug)
    return target_from_site(user_id, site_row(user_id, slug))
end

function M.list(user_id)
    local sites = ctxpool:safe(function(ctx)
        return ctx.site("list", "where user_id=? order by sort_order, id", user_id)
    end) or json.array()
    local out = json.array()
    for _, site in ipairs(sites) do
        local target = target_from_site(user_id, site)
        if target then out[#out + 1] = target end
    end
    return out
end

local function valid_manifest_path(path)
    return type(path) == "string" and path ~= "" and path:sub(1, 1) ~= "/"
        and not path:find("..", 1, true)
end

function M.read_manifest(user_id, slug, path)
    if not valid_manifest_path(path) then return nil, "invalid path" end
    local target, err = M.resolve(user_id, slug)
    if not target then return nil, err end
    if target.kind == "proxy" or target.kind == "remote_hands" then
        if not target.available then return nil, "remote client offline" end
        local result, code, message = remote_hands.proxy_api_request(
            user_id, slug, "GET", "/files/manifest/" .. path, {
                ["accept"] = "application/json",
            }, nil, 60)
        if not result then return nil, message or code or "remote manifest unavailable" end
        if tonumber(result.responseCode or result.status) and tonumber(result.responseCode or result.status) >= 400 then
            return nil, "remote manifest request failed"
        end
        local ok, body = pcall(json.decode, result.body or "")
        if not ok or type(body) ~= "table" then return nil, "invalid remote manifest response" end
        return body.content or ""
    end

    local base = WORKSPACES .. "/" .. tostring(user_id) .. "/" .. slug
    manifest.ensure(base)
    local full = base .. "/manifest/" .. path
    local attr = lfs.attributes(full)
    if not attr or attr.mode == "directory" then return nil, "file not found" end
    local f = io.open(full, "rb")
    if not f then return nil, "file not found" end
    local content = f:read("*a") or ""
    f:close()
    return utf8u.sanitize_binary_field(content, "manifest")
end

return M
