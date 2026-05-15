-- api_memory.lua: HTTP handlers for durable agent memory (all via sites/:slug/memory).
-- Reserved slug __workspace_agent__ uses WA L0 chat DB (no site table row required).
-- Legacy /workspace-agent/memory* routes thin-alias to the same handlers.

local H = require "api_helpers"
local Auth = require "api_auth"
local ctxpool = require "ctxpool"
local agent_memory = require "agent_memory"

local require_login = Auth.require_login
local RESERVED_WA = agent_memory.RESERVED_WA_SLUG or "__workspace_agent__"

local M = {}


-- True site row, or reserved WA slug (platform; valid_slug rejects leading _).
local function require_memory_slug(user, slug, resp)
    if not slug or slug == "" then
        H.error_resp(resp, 400, "slug required")
        return nil
    end
    if tostring(slug) == RESERVED_WA then
        return { slug = RESERVED_WA, reserved = true }
    end
    if not H.valid_slug(slug) then
        H.error_resp(resp, 400, "invalid slug")
        return nil
    end
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user.id, slug)
    end)
    if not site then
        H.error_resp(resp, 404, "site not found")
        return nil
    end
    return site
end

function M.list_site_memory(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    if not require_memory_slug(user, slug, resp) then return end
    local p = req.params or {}
    local res, err = agent_memory.list({
        scope = "slug",
        user_id = user.id,
        slug = slug,
        category = p.category,
        tag = p.tag,
        key = p.key,
        q = p.q,
        limit = tonumber(p.limit),
        offset = tonumber(p.offset),
    })
    if not res then return H.error_resp(resp, 500, tostring(err or "list failed")) end
    local budget = agent_memory.budget_chars(tonumber(p.context_length))
    local total_chars = agent_memory.total_content_chars({
        scope = "slug", user_id = user.id, slug = slug,
    }) or 0
    res.budget = budget
    res.total_content_chars = total_chars
    res.over_budget = total_chars > budget
    H.json_resp(resp, res)
end

function M.get_site_memory(req, resp, slug, mem_id)
    local user = require_login(req, resp)
    if not user then return end
    if not require_memory_slug(user, slug, resp) then return end
    local p = req.params or {}
    local res, err = agent_memory.get({
        scope = "slug",
        user_id = user.id,
        slug = slug,
        id = mem_id,
        key = p.key,
    })
    if not res then
        local code = (err == "not found") and 404 or 400
        return H.error_resp(resp, code, tostring(err or "not found"))
    end
    H.json_resp(resp, res)
end

local function write_memory(req, resp, slug, force_id)
    local user = require_login(req, resp)
    if not user then return end
    if not require_memory_slug(user, slug, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    if force_id and force_id ~= "" then
        data.id = force_id
    end

    local content_in_request = (type(data.content) == "string")
    local existing
    if data.id or data.key then
        existing = agent_memory.get({
            scope = "slug",
            user_id = user.id,
            slug = slug,
            id = data.id,
            key = data.key,
        })
        if force_id and not existing then
            return H.error_resp(resp, 404, "not found")
        end
    end
    if content_in_request then
        local normalized, nerr = agent_memory.validate_content(data.content)
        if not normalized then return H.error_resp(resp, 400, tostring(nerr or "invalid content")) end
        data.content = normalized
    elseif existing then
        data.content = existing.content
        if data.id == nil then data.id = existing.id end
    end

    local check
    if content_in_request then
        check = agent_memory.budget_check({
            scope = "slug",
            user_id = user.id,
            slug = slug,
            context_length = data.context_length,
            pending = {
                id = data.id,
                key = data.key,
                content = data.content,
                category = data.category,
                tags = data.tags,
                importance = data.importance,
            },
        })
        if check and check.over and data.confirm_compress ~= true then
            return H.json_resp(resp, {
                ok = false,
                needs_compress_confirm = true,
                budget = check.budget,
                total = check.total,
                over_by = check.total - check.budget,
                message = "Edit would exceed current injection budget. Compress content in the UI, let the user confirm the compressed text, then retry with confirm_compress=true.",
            })
        end
    end

    local res, err = agent_memory.upsert({
        scope = "slug",
        user_id = user.id,
        slug = slug,
        id = data.id,
        key = data.key,
        content = data.content,
        category = data.category,
        tags = data.tags,
        importance = data.importance,
        source = data.source or "user",
    })
    if not res then
        local code = 400
        if err == "not found" then code = 404 end
        return H.error_resp(resp, code, tostring(err or "upsert failed"))
    end
    H.json_resp(resp, {ok = true, item = res, budget = check})
end

function M.create_site_memory(req, resp, slug)
    return write_memory(req, resp, slug, nil)
end

function M.update_site_memory(req, resp, slug, mem_id)
    return write_memory(req, resp, slug, mem_id)
end

function M.delete_site_memory(req, resp, slug, mem_id)
    local user = require_login(req, resp)
    if not user then return end
    if not require_memory_slug(user, slug, resp) then return end
    local p = req.params or {}
    local res, err = agent_memory.delete({
        scope = "slug",
        user_id = user.id,
        slug = slug,
        id = mem_id,
        key = p.key,
    })
    if not res then
        local code = (err == "not found") and 404 or 400
        return H.error_resp(resp, code, tostring(err or "delete failed"))
    end
    H.json_resp(resp, res)
end

function M.budget_site_memory(req, resp, slug)
    local user = require_login(req, resp)
    if not user then return end
    if not require_memory_slug(user, slug, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local res, err = agent_memory.budget_check({
        scope = "slug",
        user_id = user.id,
        slug = slug,
        context_length = data.context_length,
        pending = data.pending,
    })
    if not res then return H.error_resp(resp, 400, tostring(err or "check failed")) end
    H.json_resp(resp, res)
end

-- Legacy thin aliases: /workspace-agent/memory* → sites/__workspace_agent__/memory*
function M.list_ws_memory(req, resp)
    return M.list_site_memory(req, resp, RESERVED_WA)
end
function M.get_ws_memory(req, resp, mem_id)
    return M.get_site_memory(req, resp, RESERVED_WA, mem_id)
end
function M.create_ws_memory(req, resp)
    return M.create_site_memory(req, resp, RESERVED_WA)
end
function M.update_ws_memory(req, resp, mem_id)
    return M.update_site_memory(req, resp, RESERVED_WA, mem_id)
end
function M.delete_ws_memory(req, resp, mem_id)
    return M.delete_site_memory(req, resp, RESERVED_WA, mem_id)
end
function M.budget_ws_memory(req, resp)
    return M.budget_site_memory(req, resp, RESERVED_WA)
end

return M
