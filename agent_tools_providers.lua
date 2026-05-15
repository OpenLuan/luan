-- agent_tools_providers.lua: providers / memory / todo / media generation tools
-- (split from agent_tools.execute_tool).

local json = require "fan.json"
local ctxpool = require "ctxpool"
local agent_memory = require "agent_memory"
local agent_todo = require "agent_todo"
local providers_helper = require "providers_helper"
local extract_models = providers_helper.extract_models
local preserve_fail_count = providers_helper.preserve_fail_count
local config_utils = require "config_utils"
local read_global_config = config_utils.read_global_config
local write_global_config = config_utils.write_global_config
local svc_utils = require "service_utils"
local get_site_routes_service = svc_utils.get_site_routes_service
local fs = require "fs_utils"
local ensure_dir = fs.ensure_dir

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"

local M = {}

local _root_cache = require("cache_manager").new("roles.providers", {
    label = "Provider role lookups", default = 256, ttl = 30,
    description = "Rebuilt from user records; roles and accounts are not changed.",
})
local function user_role_is_root(user_id)
    if not user_id or user_id == 0 then return false end
    local cached = _root_cache:get(user_id)
    if cached ~= nil then return cached end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    local is_root = db_user and db_user.role == "root" or false
    _root_cache:set(user_id, is_root, nil, 30)
    return is_root
end

local function workspace_base(user_id, slug)
    if slug == "__workspace_agent__" then
        if user_id and user_id ~= 0 then
            return WORKSPACES .. "/" .. tostring(user_id)
        end
        return WORKSPACES
    end
    if user_id and user_id ~= 0 then
        return WORKSPACES .. "/" .. tostring(user_id) .. "/" .. slug
    end
    return WORKSPACES .. "/" .. slug
end

--- Shared ctx fields: err, ok, slug, opts

local function provider_scope(args)
    return (args and args.scope == "global") and "global" or "user"
end

local function provider_selector(args)
    local patch = args and type(args.provider) == "table" and args.provider or nil
    return {
        id = args and (args.id or (patch and patch.id)),
        name = args and args.name,
        ref = args and (args.ref or (patch and patch.ref)),
    }
end

local function find_provider(providers, sel)
    sel = sel or {}
    if sel.id and sel.id ~= "" then
        for idx, p in ipairs(providers or {}) do
            if p.id == sel.id then return p, idx end
        end
    end
    if sel.name and sel.name ~= "" then
        for idx, p in ipairs(providers or {}) do
            if p.name == sel.name then return p, idx end
        end
    end
    if sel.ref and sel.ref ~= "" then
        for idx, p in ipairs(providers or {}) do
            if providers_helper.make_ref(p, idx) == sel.ref then return p, idx end
        end
    end
    return nil, nil
end

local function find_provider_by_key(providers, key)
    if type(key) ~= "string" or key == "" then return nil, nil end
    local p, idx = find_provider(providers, {id = key})
    if p then return p, idx end
    p, idx = find_provider(providers, {name = key})
    if p then return p, idx end
    return find_provider(providers, {ref = key})
end

local function list_for_scope(ctx, scope)
    local opts = ctx.opts
    if scope == "global" then
        if not user_role_is_root(opts.user_id) then return nil, nil, "root role required" end
        local cfg = read_global_config()
        local providers = cfg.ai_providers or json.array()
        local changed = providers_helper.ensure_ids(providers)
        cfg.ai_providers = providers
        if changed and not write_global_config(cfg) then return nil, nil, "cannot write config" end
        return cfg, providers
    end
    local db_user = ctxpool:safe(function(dbctx)
        return dbctx.user("one", "where id=?", opts.user_id)
    end)
    if not db_user then return nil, nil, "user not found" end
    local config_str = (db_user and db_user.config) or "{}"
    local cok, cfg = pcall(json.decode, config_str)
    if not cok or type(cfg) ~= "table" then cfg = json.object() end
    local providers = cfg.ai_providers or json.array()
    local changed = providers_helper.ensure_ids(providers)
    cfg.ai_providers = providers
    if changed then
        db_user.config = json.encode(cfg)
        db_user:update()
    end
    return cfg, providers, nil, db_user
end

local function save_for_scope(scope, cfg, db_user)
    if scope == "global" then
        return write_global_config(cfg), "cannot write config"
    end
    db_user.config = json.encode(cfg)
    db_user:update()
    return true
end

local SECRET_FIELDS = {
    api_key = true,
    client_secret = true,
    gemini_header_value = true,
    copilot_token = true,
    oauth_token = true,
}

local function apply_provider_patch(target, patch)
    if type(patch) ~= "table" then return nil, "provider object required" end
    local out = json.object()
    for k, v in pairs(target or {}) do out[k] = v end
    for k, v in pairs(patch) do
        if k ~= "action" and k ~= "scope" and k ~= "id" and k ~= "ref" and k ~= "provider" then
            if SECRET_FIELDS[k] and (v == nil or v == "" or v == "***" or v == "••••••") then
                -- Do not erase secrets with placeholders/empty values.
            else
                out[k] = v
            end
        end
    end
    providers_helper.normalize_modality_fields(out)
    if (not out.id or out.id == "") then providers_helper.ensure_ids({out}) end
    return out
end

local function validate_provider_list(providers)
    local err = providers_helper.validate_providers(providers)
    if err then return err end
    providers_helper.ensure_ids(providers)
    for _, p in ipairs(providers or {}) do providers_helper.normalize_modality_fields(p) end
    return nil
end

function M.provider_list(ctx, args)
    local err = ctx.err
    local scope = provider_scope(args)
    local cfg, providers, perr = list_for_scope(ctx, scope)
    if perr then return err(perr) end
    return json.encode({scope = scope, providers = providers_helper.sanitize_list(providers)})
end

function M.provider_get(ctx, args)
    local err = ctx.err
    local scope = provider_scope(args)
    local cfg, providers, perr = list_for_scope(ctx, scope)
    if perr then return err(perr) end
    local p, idx = find_provider(providers, provider_selector(args))
    if not p then return err("provider not found") end
    return json.encode({scope = scope, provider = providers_helper.sanitize_one(p, idx)})
end

function M.provider_add(ctx, args)
    local err = ctx.err
    local scope = provider_scope(args)
    local provider = args.provider or args
    local cfg, providers, perr, db_user = list_for_scope(ctx, scope)
    if perr then return err(perr) end
    local p, patch_err = apply_provider_patch(nil, provider)
    if not p then return err(patch_err) end
    if find_provider(providers, {id = p.id}) or find_provider(providers, {name = p.name}) then
        return err("provider already exists")
    end
    table.insert(providers, p)
    local verr = validate_provider_list(providers)
    if verr then return err(verr) end
    cfg.ai_providers = providers
    local ok_save, serr = save_for_scope(scope, cfg, db_user)
    if not ok_save then return err(serr or "save failed") end
    return json.encode({ok = true, action = "add", scope = scope, provider = providers_helper.sanitize_one(p, #providers), count = #providers})
end

function M.provider_update(ctx, args)
    local err = ctx.err
    local scope = provider_scope(args)
    local patch = args.provider or args
    local cfg, providers, perr, db_user = list_for_scope(ctx, scope)
    if perr then return err(perr) end
    local old, idx = find_provider(providers, provider_selector(args))
    if not old then return err("provider not found") end
    local updated, patch_err = apply_provider_patch(old, patch)
    if not updated then return err(patch_err) end
    if updated.fail_count == nil and old.fail_count ~= nil then updated.fail_count = old.fail_count end
    providers[idx] = updated
    local verr = validate_provider_list(providers)
    if verr then return err(verr) end
    cfg.ai_providers = providers
    local ok_save, serr = save_for_scope(scope, cfg, db_user)
    if not ok_save then return err(serr or "save failed") end
    return json.encode({ok = true, action = "update", scope = scope, provider = providers_helper.sanitize_one(updated, idx), count = #providers})
end

function M.provider_delete(ctx, args)
    local err = ctx.err
    local scope = provider_scope(args)
    local cfg, providers, perr, db_user = list_for_scope(ctx, scope)
    if perr then return err(perr) end
    local p, idx = find_provider(providers, provider_selector(args))
    if not p then return err("provider not found") end
    table.remove(providers, idx)
    local verr = validate_provider_list(providers)
    if verr then return err(verr) end
    cfg.ai_providers = providers
    local ok_save, serr = save_for_scope(scope, cfg, db_user)
    if not ok_save then return err(serr or "save failed") end
    return json.encode({ok = true, action = "delete", scope = scope, id = p.id, name = p.name, count = #providers})
end

function M.provider_reorder(ctx, args)
    local err = ctx.err
    local scope = provider_scope(args)
    local order = args.order
    if type(order) ~= "table" then return err("order array required") end
    local cfg, providers, perr, db_user = list_for_scope(ctx, scope)
    if perr then return err(perr) end
    local used, reordered = {}, json.array()
    for _, key in ipairs(order) do
        local p, idx = find_provider_by_key(providers, key)
        if not p then return err("provider not found in order: " .. tostring(key)) end
        if not used[idx] then
            table.insert(reordered, p)
            used[idx] = true
        end
    end
    for idx, p in ipairs(providers) do
        if not used[idx] then table.insert(reordered, p) end
    end
    cfg.ai_providers = reordered
    local ok_save, serr = save_for_scope(scope, cfg, db_user)
    if not ok_save then return err(serr or "save failed") end
    return json.encode({ok = true, action = "reorder", scope = scope, count = #reordered})
end

function M.notify_workspace_agent(ctx, args)
    local err, ok = ctx.err, ctx.ok
    local message = args.message
    if not message or message == "" then return err("message required") end
    local ws_agent = require "workspace_agent"
    ws_agent.notify(ctx.opts.user_id, ctx.slug, message)
    return ok()
end

function M.provider(ctx, args)
    local err = ctx.err
    args = args or {}
    local action = args.action
    if action == "list_models" then
        return M.list_models(ctx, args)
    elseif action == "list" or action == "get_user" or action == "get_global" then
        if action == "get_global" then args.scope = "global" end
        return M.provider_list(ctx, args)
    elseif action == "get" then
        return M.provider_get(ctx, args)
    elseif action == "add" then
        return M.provider_add(ctx, args)
    elseif action == "update" then
        return M.provider_update(ctx, args)
    elseif action == "delete" or action == "remove" then
        return M.provider_delete(ctx, args)
    elseif action == "reorder" then
        return M.provider_reorder(ctx, args)
    elseif action == "set_user" or action == "set_global" then
        return err("full provider replacement was removed; use provider action=list/add/update/delete/reorder")
    end
    return err("invalid provider action")
end

function M.memory_dispatch(ctx, name, args)
    local err = ctx.err
    local opts = ctx.opts
    -- Inject provider context_length so the budget gate uses the real 1%-of-context
    -- budget instead of the tiny DEFAULT_BUDGET fallback (agent never passes this arg).
    if args and args.context_length == nil then
        local cl = opts and (opts.context_length or opts.ai_context_length)
        if cl then args.context_length = cl end
    end
    local res, merr = agent_memory.tool_dispatch(name, args, {
        user_id = opts.user_id,
        slug = ctx.slug,
        allow_workspace = false,
    })
    if not res then return err(merr or "memory error") end
    return json.encode(res)
end

function M.memory(ctx, args)
    local err = ctx.err
    local action = args and args.action
    local map = {
        list = "memory_list",
        search = "memory_search",
        get = "memory_get",
        add = "memory_add",
        update = "memory_update",
        delete = "memory_delete",
    }
    local name = map[action]
    if not name then return err("invalid memory action") end
    return M.memory_dispatch(ctx, name, args)
end

function M.todo_dispatch(ctx, name, args)
    local err = ctx.err
    local opts = ctx.opts
    -- Scope board to the calling chat thread (main vs forks must not share).
    local res, terr = agent_todo.tool_dispatch(name, args, {
        user_id = opts.user_id,
        slug = ctx.slug,
        thread_id = opts.thread_id,
    })
    if not res then return err(terr or "todo error") end
    return json.encode(res)
end

function M.todo(ctx, args)
    local err = ctx.err
    local action = args and args.action
    local map = {
        list = "todo_list",
        add = "todo_add",
        update = "todo_update",
        remove = "todo_remove",
    }
    local name = map[action]
    if not name then return err("invalid todo action") end
    return M.todo_dispatch(ctx, name, args)
end

function M.list_models(ctx, args)
    local err = ctx.err
    local opts = ctx.opts
    local svc = get_site_routes_service()
    if not svc or not svc.list_providers then
        return err("service unavailable")
    end
    local providers = svc.list_providers(opts.user_id)
    local providers_mod = require "providers"
    local result = {}
    for _, p in ipairs(providers or {}) do
        local models = extract_models(p)
        local mods = providers_mod.effective_modalities(p)
        local slots = providers_mod.models_map(p)
        local model_slots = json.object()
        model_slots.text = slots.text
        model_slots.image = slots.image
        model_slots.video = slots.video
        table.insert(result, {
            name = p.name,
            type = p.type,
            models = json.array(models),
            modalities = json.array(mods),
            model_slots = model_slots,
            base_url = p.base_url,
        })
    end
    return json.encode({providers = json.array(result)})
end

-- Shared luan_generate_image / luan_generate_video (name selects modality).
function M.generate_media(ctx, name, args)
    local err = ctx.err
    local opts = ctx.opts
    local slug = ctx.slug
    local modality = (name == "luan_generate_image") and "image" or "video"
    local prompt = args.prompt
    if type(prompt) ~= "string" or prompt:match("^%s*$") then
        return err("prompt required")
    end
    local providers_mod = require "providers"
    local list = nil
    local ok_cfg, api_config = pcall(require, "api_config")
    if ok_cfg and api_config and api_config.read_config_for_user and opts.user_id then
        local cfg = api_config.read_config_for_user(opts.user_id)
        list = cfg and cfg.ai_providers
    end
    if type(list) ~= "table" then
        local svc = get_site_routes_service()
        if svc and svc.list_providers then
            list = svc.list_providers(opts.user_id)
        end
    end
    local requested_name = (type(args.provider) == "string" and args.provider ~= "") and args.provider or nil
    local method_name = (modality == "image") and "generate_image" or "generate_video"

    -- Find a provider that both explicitly supports the modality and has the
    -- adapter method. Image/video support is enabled by non-empty
    -- models.image/models.video slots (or equivalent normalized modalities).
    local p, perr
    if requested_name then
        p, perr = providers_mod.pick_provider(list or {}, { name = requested_name, modality = modality })
        if p then
            local ctype = p.type or "openai"
            local cadapter = providers_mod.get(ctype)
            if not cadapter or type(cadapter[method_name]) ~= "function" then
                p = nil
                perr = "provider type does not support " .. modality .. " generation: " .. tostring(ctype)
            end
        end
    else
        for _, candidate in ipairs(list or {}) do
            if type(candidate) == "table" and not candidate.disabled
                and providers_mod.supports_modality(candidate, modality) then
                local ctype = candidate.type or "openai"
                local cadapter = providers_mod.get(ctype)
                if cadapter and type(cadapter[method_name]) == "function" then
                    p = candidate
                    break
                end
            end
        end
        if not p then perr = "no provider with " .. modality .. " adapter (need " .. method_name .. ")" end
    end
    if not p then return err(perr or ("no " .. modality .. " provider")) end

    local cfg = {}
    local model_override = (type(args.model) == "string" and args.model ~= "") and args.model or nil
    local ok_a, aerr = providers_mod.apply_to_config(p, cfg, model_override, { modality = modality })
    if not ok_a then return err(aerr or "provider config failed") end

    local adapter = providers_mod.get(cfg.ai_provider_type)
    if not adapter then return err("adapter not found: " .. tostring(cfg.ai_provider_type)) end

    -- Helper: download a URL (or data: URL) to static/gen/{slug}/{filename}
    -- Returns site-relative URL (e.g. /slug/gen/img_xxxx.png) or nil, err
    -- opts_dl.auth_bearer: optional API key for OpenAI video content endpoint
    local function download_to_static(url, ext, dl_slug, opts_dl)
        if type(url) ~= "string" or url == "" then return nil, "empty url" end
        opts_dl = opts_dl or {}
        local base = workspace_base(opts.user_id, dl_slug)
        local gen_dir = base .. "/static/gen"
        ensure_dir(gen_dir)
        local ts = tostring(math.floor(os.time()))
        local rand = string.format("%06x", math.random(0, 0xFFFFFF))
        ext = ext or "bin"
        local filename = (modality == "video" and "vid_" or "img_") .. ts .. "_" .. rand .. "." .. ext
        local filepath = gen_dir .. "/" .. filename
        local body

        -- OpenAI Images often return data:image/png;base64,...
        local b64 = url:match("^data:[^;]+;base64,(.+)$")
        if b64 then
            local ok_b, decoded = pcall(require("base64").decode, b64)
            if not ok_b or type(decoded) ~= "string" or #decoded == 0 then
                return nil, "data-url base64 decode failed"
            end
            body = decoded
        else
            local fan_http = require "fan.http"
            local headers = nil
            if type(opts_dl.auth_bearer) == "string" and opts_dl.auth_bearer ~= "" then
                headers = { ["Authorization"] = "Bearer " .. opts_dl.auth_bearer }
            end
            local r = fan_http.get({ url = url, headers = headers, timeout = 120 })
            if not r or r.error then return nil, "download failed: " .. tostring(r and r.error or "no response") end
            local code = r.responseCode or r.status or 0
            if code < 200 or code >= 300 then return nil, "download HTTP " .. tostring(code) end
            body = r.body
            if type(body) ~= "string" or #body == 0 then return nil, "download empty body" end
        end

        local f, ferr = io.open(filepath, "wb")
        if not f then return nil, "write failed: " .. tostring(ferr) end
        f:write(body)
        f:close()
        local site_url = "/" .. tostring(dl_slug) .. "/gen/" .. filename
        return site_url, nil, filepath
    end

    if modality == "image" then
        if type(adapter.generate_image) ~= "function" then
            return err("provider type does not support image generation: " .. tostring(p.type))
        end
        local res, rerr = adapter.generate_image(cfg, {
            prompt = prompt,
            model = cfg.ai_model,
            n = args.n,
            size = args.size,
        })
        if not res then return err(rerr or "image generation failed") end
        -- Download each URL to static/gen/ for persistence
        local local_urls = json.array()
        local local_paths = json.array()
        local remote_urls = res.urls or json.array()
        for _, rurl in ipairs(remote_urls) do
            local lurl, derr, fpath = download_to_static(rurl, "png", slug)
            if lurl then
                table.insert(local_urls, lurl)
                table.insert(local_paths, fpath)
            else
                print("[generate_image] download failed: " .. tostring(derr) .. " url=" .. tostring(rurl):sub(1, 200))
                table.insert(local_urls, rurl) -- fallback to remote
            end
        end
        return json.encode({
            ok = true,
            provider = p.name,
            model = res.model or cfg.ai_model,
            urls = local_urls,
            paths = local_paths,
            id = res.id,
        })
    end

    if type(adapter.generate_video) ~= "function" and type(adapter.create_video) ~= "function" then
        return err("provider type does not support video generation: " .. tostring(p.type))
    end
    local wait = args.wait
    if wait == nil then wait = true end
    -- Tool schema uses first_frame_url (not image_url) so some upstream proxies
    -- do not mis-classify the tools payload as a vision request.
    local first_frame = args.first_frame_url
    if type(first_frame) ~= "string" or first_frame == "" then
        first_frame = args.image_url -- legacy arg name
    end
    if type(first_frame) ~= "string" or first_frame == "" then
        first_frame = nil
    end
    local vreq = {
        prompt = prompt,
        model = cfg.ai_model,
        wait = wait and true or false,
        max_wait = args.max_wait,
        poll_interval = args.poll_interval,
        image_url = first_frame, -- adapters/OpenAI map this to provider fields
    }
    local res, rerr
    if type(adapter.generate_video) == "function" then
        res, rerr = adapter.generate_video(cfg, vreq)
    else
        res, rerr = adapter.create_video(cfg, vreq)
    end
    if not res then return err(rerr or "video generation failed") end
    -- Download videos + covers to static/gen/
    -- OpenAI content URL needs Bearer; pass api key when adapter says so.
    local dl_opts = nil
    if res.content_auth and type(cfg.ai_api_key) == "string" and cfg.ai_api_key ~= "" then
        dl_opts = { auth_bearer = cfg.ai_api_key }
    end
    local local_videos = json.array()
    local local_video_paths = json.array()
    local local_covers = json.array()
    local local_cover_paths = json.array()
    if res.video_urls and type(res.video_urls) == "table" then
        for _, vurl in ipairs(res.video_urls) do
            local lurl, derr, fpath = download_to_static(vurl, "mp4", slug, dl_opts)
            if lurl then
                table.insert(local_videos, lurl)
                table.insert(local_video_paths, fpath)
            else
                print("[generate_video] video download failed: " .. tostring(derr))
                table.insert(local_videos, vurl)
            end
        end
    end
    if res.cover_urls and type(res.cover_urls) == "table" then
        for _, curl in ipairs(res.cover_urls) do
            local lurl, derr, fpath = download_to_static(curl, "png", slug, dl_opts)
            if lurl then
                table.insert(local_covers, lurl)
                table.insert(local_cover_paths, fpath)
            else
                print("[generate_video] cover download failed: " .. tostring(derr))
                table.insert(local_covers, curl)
            end
        end
    end
    return json.encode({
        ok = true,
        provider = p.name,
        model = res.model or cfg.ai_model,
        id = res.id,
        task_status = res.task_status,
        progress = res.progress,
        video_urls = local_videos,
        video_paths = local_video_paths,
        cover_urls = local_covers,
        cover_paths = local_cover_paths,
        waited = res.waited,
        timed_out = res.timed_out,
    })
end

function M.luan_generate_image(ctx, args)
    return M.generate_media(ctx, "luan_generate_image", args)
end

function M.luan_generate_video(ctx, args)
    return M.generate_media(ctx, "luan_generate_video", args)
end

return M
