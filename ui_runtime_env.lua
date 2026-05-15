-- ui_runtime_env.lua: restricted runtime script env, actions, mount lifecycle.
-- Split from ui_runtime.lua (P3 runtime env). Wired with host deps.

local json = require "fan.json"
local ui_util = require "ui_runtime_util"
local is_safe_ident = ui_util.is_safe_ident
local sanitize_site_path = ui_util.sanitize_site_path

local M = {}

-- Host wiring (set by ui_runtime after store / sources exist).
local D = {
    mark_handle_broken = nil,
    snapshot_flat = nil,
    diff_flat = nil,
    publish_patch_if_any = nil,
    rehydrate_sources = nil,
}

function M.wire(deps)
    if type(deps) ~= "table" then return end
    for k, v in pairs(deps) do
        D[k] = v
    end
end

-- Instruction budget for author runtime scripts / handlers (count-mode sethook).
local INSTRUCTION_STEP = 100000
local DEFAULT_MAX_INSTRUCTIONS = 1000000000

local function resolve_max_instructions()
    local env_n = tonumber(os.getenv("MAX_INSTRUCTIONS"))
    if env_n and env_n > 0 then return env_n end
    local ok, config_utils = pcall(require, "config_utils")
    if ok and type(config_utils) == "table" and type(config_utils.read_global_config) == "function" then
        local cfg = config_utils.read_global_config()
        local n = type(cfg) == "table" and tonumber(cfg.max_instructions) or nil
        if n and n > 0 then return n end
    end
    return DEFAULT_MAX_INSTRUCTIONS
end

function M.runtime_pcall(fn, ...)
    if type(fn) ~= "function" then
        return false, "not a function"
    end
    local max_inst = resolve_max_instructions()
    if max_inst < INSTRUCTION_STEP then
        max_inst = INSTRUCTION_STEP
    end
    local steps = math.floor(max_inst / INSTRUCTION_STEP)
    if steps < 1 then steps = 1 end
    local count = 0
    local function limit_hook()
        count = count + 1
        if count >= steps then
            error("execution timeout: instruction limit exceeded")
        end
    end
    local prev_hook, prev_mask, prev_count = debug.gethook()
    debug.sethook(limit_hook, "", INSTRUCTION_STEP)
    local results = { pcall(fn, ...) }
    debug.sethook(prev_hook, prev_mask or "", prev_count or 0)
    return table.unpack(results)
end

function M.call_handler(h, fn, ...)
    if type(fn) ~= "function" then return true end
    local ok, err = M.runtime_pcall(fn, ...)
    if not ok then
        -- Clear sticky button.loading if the handler died mid-flight (e.g. after
        -- set_busy/flush but before loading=false). Canvas may only see the final
        -- patch / broken state otherwise.
        if type(h) == "table" and type(h.model) == "table" then
            for _, node in pairs(h.model) do
                if type(node) == "table" and node.loading then
                    node.loading = false
                end
            end
        end
        if type(D.mark_handle_broken) == "function" then
            D.mark_handle_broken(h, err)
        end
        return false
    end
    return true
end

function M.first_result(results)
    if type(results) ~= "table" then return results end
    if results[1] ~= nil then return results[1] end
    return results
end

local function runtime_call_module(h, module_name, method_name, ...)
    if not is_safe_ident(module_name) then
        return nil, "invalid module"
    end
    if not is_safe_ident(method_name) then
        return nil, "invalid method"
    end
    local args = { ... }
    local svc_utils = require "service_utils"
    local svc = svc_utils.get_site_routes_service()
    if not svc or not svc.exec_module then
        return nil, "service unavailable"
    end
    -- Widgets created on another slug keep running against their source slug:
    -- exec_module must target the owning site, not the mount session (WA canvas).
    local exec_slug = (type(h.source_slug) == "string" and h.source_slug ~= "") and h.source_slug or h.slug
    local results, e = svc.exec_module(h.user_id, exec_slug, module_name, method_name, args, 120)
    if not results then
        return nil, e or "exec_module failed"
    end
    return M.first_result(results)
end

local function queue_client_action(h, act)
    if type(h) ~= "table" or type(act) ~= "table" or type(act.type) ~= "string" then
        return
    end
    h._pending_client_actions = h._pending_client_actions or {}
    h._pending_client_actions[#h._pending_client_actions + 1] = act
end

function M.build_runtime_env(h)
    local snapshot_flat = D.snapshot_flat
    local diff_flat = D.diff_flat
    local publish_patch_if_any = D.publish_patch_if_any

    local env = {
        print = print,
        tostring = tostring,
        tonumber = tonumber,
        type = type,
        pairs = pairs,
        ipairs = ipairs,
        next = next,
        select = select,
        pcall = pcall,
        error = error,
        assert = assert,
        math = math,
        string = string,
        table = table,
        json = json,
        call_module = function(module_name, method_name, ...)
            return runtime_call_module(h, module_name, method_name, ...)
        end,
        exec_module = function(module_name, method_name, ...)
            return runtime_call_module(h, module_name, method_name, ...)
        end,
        send_chat = function(text)
            local msg = type(text) == "string" and text or ""
            if msg == "" then
                error("send_chat: empty text", 2)
            end
            if #msg > 8000 then msg = msg:sub(1, 8000) end
            queue_client_action(h, { type = "send_chat", text = msg })
            return true
        end,
        flush = function()
            if type(h._event_baseline) ~= "table" then return false end
            if h.disposed or h.broken then return false end
            if type(snapshot_flat) ~= "function" or type(diff_flat) ~= "function" then
                return false
            end
            local after = snapshot_flat(h)
            local set = diff_flat(h._event_baseline, after)
            if set and type(publish_patch_if_any) == "function" then
                publish_patch_if_any(h.user_id, h.slug, {
                    type = "ui_patch",
                    card_id = h.card_id,
                    set = set,
                })
                h._event_baseline = after
            end
            return true
        end,
        toast = function(text, level)
            queue_client_action(h, {
                type = "toast",
                text = tostring(text or ""),
                level = (level == "error" or level == "danger") and "error" or "info",
            })
        end,
        copy = function(text)
            queue_client_action(h, { type = "copy", text = tostring(text or "") })
            return true
        end,
        dismiss = function()
            queue_client_action(h, { type = "dismiss", card_id = h.card_id })
        end,
    }
    env.load = function(chunk, chunkname, mode, _env_arg)
        if type(chunk) ~= "string" then
            return nil, "load: chunk must be a string"
        end
        if mode ~= nil and mode ~= "t" then
            return nil, "load: only text mode (\"t\") is allowed"
        end
        local name
        if type(chunkname) == "string" and chunkname ~= "" then
            name = "ui.runtime.load:" .. tostring(h.card_id) .. ":" .. chunkname
        else
            name = "ui.runtime.load:" .. tostring(h.card_id)
        end
        if #name > 200 then name = name:sub(1, 200) end
        return load(chunk, name, "t", env)
    end
    rawset(env, "_G", env)
    setmetatable(env, {
        __index = function(_, key)
            if type(key) ~= "string" then return nil end
            local node = h.model[key]
            if not node then
                node = {}
                h.model[key] = node
            end
            local proxy = {}
            setmetatable(proxy, {
                __index = function(_, prop)
                    if prop == "onclick" or prop == "onchange" or prop == "onclose" then
                        local hn = h.handlers[key]
                        return hn and hn[prop] or nil
                    end
                    return node[prop]
                end,
                __newindex = function(_, prop, val)
                    if prop == "onclick" or prop == "onchange" or prop == "onclose" then
                        h.handlers[key] = h.handlers[key] or {}
                        h.handlers[key][prop] = val
                        return
                    end
                    if prop == "ai" then
                        node.ai = not not val
                        return
                    end
                    node[prop] = val
                    if prop == "text" then node.value = val end
                    if prop == "value" and type(val) ~= "boolean" then node.text = val end
                end,
            })
            return proxy
        end,
        __newindex = function(_, key, val)
            if key == "strip" and type(val) == "table" then
                h.strip = val
                return
            end
            if (key == "onmount" or key == "onload") and type(val) == "function" then
                h.onmount = val
                return
            end
        end,
    })
    local strip_proxy = {}
    setmetatable(strip_proxy, {
        __index = function(_, k) return h.strip and h.strip[k] end,
        __newindex = function(_, k, v)
            h.strip = h.strip or {}
            h.strip[k] = v
        end,
    })
    rawset(env, "strip", strip_proxy)
    rawset(env, "card_id", h.card_id)
    return env
end

function M.load_runtime_script(h, runtime)
    if not h or runtime == nil then return h end
    if type(runtime) == "table" then
        if type(runtime.handlers) == "table" then
            for nid, hn in pairs(runtime.handlers) do
                if type(hn) == "table" then
                    h.handlers[tostring(nid)] = hn
                end
            end
        end
        if type(runtime.onmount) == "function" then
            h.onmount = runtime.onmount
        elseif type(runtime.onload) == "function" then
            h.onmount = runtime.onload
        end
        if type(runtime.module) == "string" then
            h.runtime_src = runtime
        end
        local looks_like_handlers = false
        for k, v in pairs(runtime) do
            if type(v) == "table" and (v.onclick or v.onchange or v.onclose) and k ~= "handlers"
                and k ~= "onmount" and k ~= "onload" then
                looks_like_handlers = true
                h.handlers[tostring(k)] = {
                    onclick = v.onclick,
                    onchange = v.onchange,
                    onclose = v.onclose,
                }
            end
        end
        if looks_like_handlers then return h end
        return h
    end
    if type(runtime) == "string" and runtime ~= "" then
        h.runtime_src = runtime
        local env = M.build_runtime_env(h)
        local chunk, err = load(runtime, "ui.runtime:" .. tostring(h.card_id), "t", env)
        if not chunk then
            if type(D.mark_handle_broken) == "function" then
                D.mark_handle_broken(h, "load failed: " .. tostring(err))
            end
            return h
        end
        local ok, run_err = M.runtime_pcall(chunk)
        if not ok then
            if type(D.mark_handle_broken) == "function" then
                D.mark_handle_broken(h, run_err)
            end
            return h
        end
    end
    return h
end

function M.run_mount_lifecycle(h)
    if not h or h.disposed or h.broken then return h end
    local snapshot_flat = D.snapshot_flat
    local diff_flat = D.diff_flat
    local publish_patch_if_any = D.publish_patch_if_any
    if type(snapshot_flat) ~= "function" then return h end

    local before = h._mount_baseline
    if type(before) ~= "table" then
        before = snapshot_flat(h)
    end
    h._mount_baseline = nil

    h._event_baseline = snapshot_flat(h)
    h._pending_client_actions = {}

    local fn = h.onmount
    if type(fn) == "function" then
        if not M.call_handler(h, fn) then
            h._event_baseline = nil
            h._pending_client_actions = {}
            return h
        end
    end

    if h.broken or h.disposed then
        h._event_baseline = nil
        h._pending_client_actions = {}
        return h
    end

    local after = snapshot_flat(h)
    local set = type(diff_flat) == "function" and diff_flat(before, after) or nil
    local client_actions = {}
    if type(h._pending_client_actions) == "table" then
        for _, ca in ipairs(h._pending_client_actions) do
            if type(ca) == "table" and type(ca.type) == "string" then
                client_actions[#client_actions + 1] = ca
            end
        end
    end
    h._pending_client_actions = {}
    h._event_baseline = nil

    local patch = {
        type = "ui_patch",
        card_id = h.card_id,
        set = set or json.object(),
    }
    if #client_actions > 0 then
        local arr = json.array()
        for i = 1, #client_actions do
            arr[i] = client_actions[i]
        end
        patch.client_actions = arr
    end
    if type(publish_patch_if_any) == "function" then
        publish_patch_if_any(h.user_id, h.slug, patch)
    end
    return h
end

function M.run_action(user_id, slug, h, action)
    if type(action) ~= "table" then return false, "invalid action", nil end
    local at = tostring(action.type or "")
    local client = {}
    local rehydrate = D.rehydrate_sources

    if at == "noop" then
        return true, nil, client
    end

    if at == "open_url" then
        local url = action.url
        if type(url) ~= "string" or url == "" then return false, "open_url.url required", nil end
        local ok_url = url:match("^https?://") or url:match("^mailto:")
            or (url:sub(1, 1) == "/" and not url:find("://", 1, true))
            or (url:match("^[%w_./@%%+-]+$") and not url:find("://", 1, true))
        if not ok_url then return false, "open_url.url not allowed", nil end
        if url:match("^[jJ][aA][vV][aA][sS][cC][rR][iI][pP][tT]:") or url:match("^[fF][iI][lL][eE]:") then
            return false, "open_url.url not allowed", nil
        end
        client[#client + 1] = { type = "open_url", url = url }
        return true, nil, client
    end

    if at == "copy" then
        local text = action.text
        if text == nil then text = "" end
        client[#client + 1] = { type = "copy", text = tostring(text) }
        return true, nil, client
    end

    if at == "dismiss" then
        client[#client + 1] = { type = "dismiss", card_id = h and h.card_id or nil }
        return true, nil, client
    end

    if at == "send_chat" then
        local text = action.text
        if type(text) ~= "string" or text == "" then return false, "send_chat.text required", nil end
        if #text > 8000 then text = text:sub(1, 8000) end
        client[#client + 1] = { type = "send_chat", text = text }
        return true, nil, client
    end

    if at == "reload_ui" then
        client[#client + 1] = { type = "reload_ui" }
        return true, nil, client
    end

    if at == "refetch" then
        local only = type(action.source) == "string" and action.source or nil
        if type(rehydrate) == "function" then
            rehydrate(h, { only = only, fetch_http = true })
        end
        return true, nil, client
    end

    if at == "call_module" then
        local mod = action.module or action.module_name
        local method = action.method or action.method_name
        if not is_safe_ident(mod) then return false, "call_module.module invalid", nil end
        if not is_safe_ident(method) then return false, "call_module.method invalid", nil end
        local svc_utils = require "service_utils"
        local svc = svc_utils.get_site_routes_service()
        if not svc or not svc.exec_module then
            return false, "call_module: service unavailable", nil
        end
        local args = action.args
        if args == nil then args = {} end
        if type(args) ~= "table" then return false, "call_module.args must be array/table", nil end
        local timeout = tonumber(action.timeout) or 60
        if timeout < 1 then timeout = 1 end
        if timeout > 120 then timeout = 120 end
        local exec_slug = (type(h.source_slug) == "string" and h.source_slug ~= "") and h.source_slug or slug
        local results, e = svc.exec_module(user_id, exec_slug, mod, method, args, timeout)
        if not results then
            return false, "call_module failed: " .. tostring(e or "error"), nil
        end
        local result = M.first_result(results)
        local refresh = action.refresh
        local rtype = type(refresh) == "table" and tostring(refresh.type or "") or ""
        if rtype == "" and type(result) == "table" and (result.ui or result.cell) then
            rtype = "replace_card"
        end
        if rtype == "replace_card" and type(result) == "table" then
            local ui = result.ui or result.cell
            if type(ui) == "table" then
                client[#client + 1] = { type = "replace_card", card_id = h.card_id, ui = ui }
            end
        elseif rtype == "patch_strip" and type(result) == "table" then
            local st = result.strip or (result.ui and result.ui.strip)
            if type(st) == "table" then
                h.strip = h.strip or {}
                for k, v in pairs(st) do h.strip[k] = v end
            end
        elseif rtype == "reload_chat" then
            client[#client + 1] = { type = "reload_chat" }
        elseif rtype == "refetch" then
            if type(rehydrate) == "function" then
                rehydrate(h, {
                    only = type(refresh) == "table" and refresh.source or nil,
                    fetch_http = true,
                })
            end
        end
        if not (type(result) == "table" and result.ok == false) then
            if type(rehydrate) == "function" then
                rehydrate(h, { on_action_only = true, fetch_http = true })
            end
        end
        if type(result) == "table" and result.ok == false and result.error then
            client[#client + 1] = { type = "toast", level = "error", text = tostring(result.error) }
        elseif type(result) == "table" and result.message then
            client[#client + 1] = { type = "toast", level = "info", text = tostring(result.message) }
        end
        return true, nil, client
    end

    if at == "http" then
        local path = sanitize_site_path(action.path)
        if not path then return false, "http.path invalid", nil end
        local method = string.upper(tostring(action.method or "GET"))
        if method ~= "GET" and method ~= "POST" and method ~= "PUT" and method ~= "DELETE" then
            return false, "http.method not allowed", nil
        end
        local rel = path
        if rel:sub(1, 1) == "/" then
            local prefix = "/" .. tostring(slug) .. "/"
            if rel == "/" .. tostring(slug) or rel:sub(1, #prefix) == prefix then
                -- keep
            elseif rel:sub(1, 5) == "/_api" then
                return false, "http.path cannot target /_api", nil
            else
                rel = "/" .. tostring(slug) .. rel
            end
        else
            rel = "/" .. tostring(slug) .. "/" .. rel
        end
        local fan_http = require "fan.http"
        local req = { url = rel, timeout = tonumber(action.timeout) or 30 }
        if method ~= "GET" then
            local body = action.body
            if type(body) == "table" then
                local ok_e, enc = pcall(json.encode, body)
                if not ok_e then return false, "http.body encode failed", nil end
                req.body = enc
                req.headers = { ["Content-Type"] = "application/json; charset=utf-8" }
            elseif type(body) == "string" then
                req.body = body
            end
        end
        local resp
        if method == "GET" then
            resp = fan_http.get(req)
        elseif method == "POST" then
            resp = fan_http.post(req)
        elseif method == "PUT" then
            resp = fan_http.put(req)
        else
            resp = fan_http.delete(req)
        end
        local status = resp and (resp.status or resp.responseCode) or 0
        local body_s = resp and (resp.body or resp.responseBody) or ""
        local decoded = nil
        if type(body_s) == "string" and body_s:sub(1, 1) == "{" then
            local ok_d, d = pcall(json.decode, body_s)
            if ok_d then decoded = d end
        end
        local refresh = action.refresh
        local rtype = type(refresh) == "table" and tostring(refresh.type or "") or ""
        if rtype == "" and type(decoded) == "table" and (decoded.ui or decoded.cell) then
            rtype = "replace_card"
        end
        if status and tonumber(status) and tonumber(status) >= 400 then
            client[#client + 1] = {
                type = "toast",
                level = "error",
                text = "HTTP " .. tostring(status),
            }
            return true, nil, client
        end
        if rtype == "replace_card" and type(decoded) == "table" then
            local ui = decoded.ui or decoded.cell
            if type(ui) == "table" then
                client[#client + 1] = { type = "replace_card", card_id = h.card_id, ui = ui }
            end
        elseif rtype == "patch_strip" and type(decoded) == "table" then
            local st = decoded.strip or (decoded.ui and decoded.ui.strip)
            if type(st) == "table" then
                h.strip = h.strip or {}
                for k, v in pairs(st) do h.strip[k] = v end
            end
        elseif rtype == "reload_chat" then
            client[#client + 1] = { type = "reload_chat" }
        elseif rtype == "refetch" then
            if type(rehydrate) == "function" then
                rehydrate(h, {
                    only = type(refresh) == "table" and refresh.source or nil,
                    fetch_http = true,
                })
            end
        end
        if status and tonumber(status) and tonumber(status) < 400 then
            if type(rehydrate) == "function" then
                rehydrate(h, { on_action_only = true, fetch_http = true })
            end
        end
        return true, nil, client
    end

    return false, "unknown action type: " .. at, nil
end

return M
