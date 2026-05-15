name = "site_routes"
status = "n/a"

local route = require "route"
local json = require "fan.json"
local markdown = require "markdown"
local json_err = require "json_err_util"
local utils = require "fan.utils"
local fs = require "fs_utils"
local exec_control = require "lua_exec_control"

-- Sandbox-facing json wrapper over require "fan.json" (C module).
-- Strict: bare {} errors. On failure re-raise at level 2 with exec-ctx tags.
local function preview_input(s)
    if type(s) ~= "string" then return type(s) end
    local snippet = s:sub(1, 80):gsub("[\r\n]+", " ")
    if #s > 80 then snippet = snippet .. "..." end
    return snippet
end

local _warn_sk = ""  -- set by serve_site to site_key for logging
local _warn_req = ""  -- set by serve_site to "METHOD /path" for logging
local warn_encode_err  -- forward-declare; defined after append_site_log

-- Execution context stack: when Lua tail-calls into json.encode, the user
-- chunk frame may disappear; we still know user/slug/script|module|handler.
local _exec_ctx_stack = {}

-- Wall-clock deadline stack for exec_lua / exec_module (and nested invoke).
-- Per-coroutine: a global stack would leak into concurrent HTTP handlers that
-- run while fan.http yields (e.g. local /slow handler saw exec's budget).
local _deadline_by_co = setmetatable({}, { __mode = "k" })
local _DEADLINE_MAIN = {}  -- key when running on main thread
local EXEC_TIMEOUT_DEFAULT = 60
local EXEC_TIMEOUT_MAX = 300
local SLEEP_MAX_SEC = 5

local function deadline_key()
    local co, ismain = coroutine.running()
    if ismain or not co then return _DEADLINE_MAIN end
    return co
end

local function push_exec_ctx(ctx)
    _exec_ctx_stack[#_exec_ctx_stack + 1] = ctx
end

local function pop_exec_ctx()
    _exec_ctx_stack[#_exec_ctx_stack] = nil
end

local function current_exec_ctx()
    return _exec_ctx_stack[#_exec_ctx_stack]
end

local function push_deadline(deadline_at)
    local key = deadline_key()
    local stack = _deadline_by_co[key]
    if not stack then
        stack = {}
        _deadline_by_co[key] = stack
    end
    stack[#stack + 1] = deadline_at
end

local function pop_deadline()
    local key = deadline_key()
    local stack = _deadline_by_co[key]
    if not stack then return end
    stack[#stack] = nil
    if #stack == 0 then
        _deadline_by_co[key] = nil
    end
end

local function current_deadline()
    local token = exec_control.current()
    local inherited = token and token.deadline
    local stack = _deadline_by_co[deadline_key()]
    local local_deadline = stack and stack[#stack]
    if inherited and local_deadline then return math.min(inherited, local_deadline) end
    return inherited or local_deadline
end

-- Normalize tool/API timeout (seconds). nil/invalid → default 60; clamp 1..300.
local function normalize_exec_timeout(timeout)
    local t = tonumber(timeout)
    if not t or t ~= t then
        return EXEC_TIMEOUT_DEFAULT
    end
    if t < 1 then t = 1 end
    if t > EXEC_TIMEOUT_MAX then t = EXEC_TIMEOUT_MAX end
    return t
end

local function remaining_deadline_sec()
    local dl = current_deadline()
    if not dl then return nil end
    local left = dl - utils.gettime()
    if left < 0 then left = 0 end
    return left
end

local function check_deadline()
    exec_control.check()
    local left = remaining_deadline_sec()
    if left and left <= 0 then
        local token = exec_control.current()
        if token then token.failure = "execution timeout: wall-clock limit exceeded" end
        error("execution timeout: wall-clock limit exceeded", 2)
    end
    return left
end

local function format_encode_failure(raw)
    return json_err.format_encode_failure(raw, current_exec_ctx())
end

-- Strict encode: bare {} is ambiguous (array vs object) and MUST error.
-- Do not coerce to json.object() — that hides bugs when the value should be [].
local json_object_mt = getmetatable(json.object())
local json_array_mt = getmetatable(json.array())
local function reject_bare_empty(value, seen)
    -- JSON null is a valid scalar sentinel, even when represented by a table.
    if value == json.null then return end
    if type(value) ~= "table" then return end
    if seen[value] then return end
    seen[value] = true
    local mt = getmetatable(value)
    if next(value) == nil and mt ~= json_object_mt and mt ~= json_array_mt then
        error("ambiguous empty table", 0)
    end
    for _, child in pairs(value) do reject_bare_empty(child, seen) end
end

local function sandbox_encode(v)
    local ok, result = pcall(function()
        reject_bare_empty(v, {})
        return json.encode(v)
    end)
    if ok then return result end
    error("json.encode failed: " .. format_encode_failure(result), 2)
end

local sandbox_json = setmetatable({
    decode = function(s)
        local ok, result = pcall(json.decode, s)
        if ok then return result end
        error("json.decode failed: " .. json_err.short_err(result)
            .. " | input: " .. preview_input(s)
            .. json_err.ctx_suffix(current_exec_ctx()), 2)
    end,
    encode = sandbox_encode,
    array = json.array,
    object = json.object,
    null = json.null,
}, {__index = json})

-- Encode handler return tables using the same strict policy as sandbox json.encode.
local function encode_handler_table(t)
    local ok, result = pcall(function()
        reject_bare_empty(t, {})
        return json.encode(t)
    end)
    if ok then return result end
    return nil, format_encode_failure(result)
end

local lfs = require "lfs"
local mimetypes = require "mimetypes"
local ctxpool = require "ctxpool"
local utils = require "fan.utils"
local jwt = require "jwt"
local auth_cache = require "auth_cache"
local identity = require "auth_identity"
local usage_mod = require "usage"

local function utf8_truncate(s, max_bytes)
    if not s or #s <= max_bytes then return s end
    local pos = max_bytes
    while pos > 0 and s:byte(pos) >= 0x80 and s:byte(pos) < 0xC0 do
        pos = pos - 1
    end
    if pos > 0 and s:byte(pos) >= 0xC0 then
        pos = pos - 1
    end
    return s:sub(1, pos)
end

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local INTERNAL_SECRET = string.format("%016x%016x", math.random(0, 2^52), math.random(0, 2^52))

local site_routes = {}
local site_envs = {}
local site_sandboxes = {}
local loaded_sites = {}
local CONFIG_FILE = WORKSPACES .. "/.config.json"

local function read_system_config()
    local f = io.open(CONFIG_FILE, "r")
    if not f then return {} end
    local content = f:read("*a")
    f:close()
    if not content or #content == 0 then return {} end
    local ok, data = pcall(json.decode, content)
    if ok and type(data) == "table" then return data end
    return {}
end

local function write_system_config(cfg)
    local f = io.open(CONFIG_FILE, "w")
    if not f then return false end
    f:write(json.encode(cfg))
    f:close()
    return true
end
local site_logs = {}
local loaded_funcs = setmetatable({}, {__mode = "v"})
local loaded_funcs_total = 0

local md5 = require "md5"
local function content_hash(content)
    return md5.new():update(content):digest(false):sub(1, 8)
end

local function track_loaded_func(user_id, slug, file_path, content, func)
    local hash = content_hash(content)
    local key = tostring(user_id) .. "/" .. slug .. "/" .. file_path .. "/" .. hash
    loaded_funcs[key] = func
    loaded_funcs_total = loaded_funcs_total + 1
end

local function site_key(user_id, slug)
    return tostring(user_id) .. ":" .. slug
end

-- Align with agent_tools.workspace_base: WA reserved slug is user root L0.
local function site_dir_path(user_id, slug)
    if slug == "__workspace_agent__" then
        return WORKSPACES .. "/" .. tostring(user_id)
    end
    return WORKSPACES .. "/" .. tostring(user_id) .. "/" .. slug
end

--- Collapse // . and .. so path prefix checks match resolved paths.
-- documentRoot often comes from TMPDIR with a trailing slash (…/T/ + luan-ws → …/T//luan-ws).
local function normalize_abs_path(p)
    if type(p) ~= "string" or p == "" then return p end
    local abs = p:sub(1, 1) == "/"
    local parts = {}
    for part in p:gmatch("[^/]+") do
        if part == ".." then
            if #parts > 0 then parts[#parts] = nil end
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    local out = table.concat(parts, "/")
    if abs then return "/" .. out end
    return out
end

local CONSOLE_CAPTURE_SCRIPT = [[<script>(function(){var L=window.__console_logs__=[];var M=200;["log","warn","error","info"].forEach(function(l){var o=console[l];console[l]=function(){var a=[].slice.call(arguments).map(function(x){try{return typeof x==="object"?JSON.stringify(x):String(x)}catch(e){return String(x)}}).join(" ");L.push({level:l,text:a,ts:Date.now()});if(L.length>M)L.shift();if(o)o.apply(console,arguments)};});window.addEventListener("error",function(e){L.push({level:"error",text:e.message+" ("+(e.filename||"")+":"+(e.lineno||0)+")",ts:Date.now()});if(L.length>M)L.shift();});window.addEventListener("unhandledrejection",function(e){L.push({level:"error",text:"Unhandled rejection: "+e.reason,ts:Date.now()});if(L.length>M)L.shift();});})()</script>]]

local function inject_console_capture(content)
    local lower = content:lower()
    local head_pos = lower:find("<head")
    if head_pos then
        local close = content:find(">", head_pos)
        if close then
            return content:sub(1, close) .. CONSOLE_CAPTURE_SCRIPT .. content:sub(close + 1)
        end
    end
    return CONSOLE_CAPTURE_SCRIPT .. content
end


local fan = require "fan"
local lru = require "lru"
local sqlite3 = require "sqlite_compat"
local iconv = require "iconv"
local providers_mod = require "providers"
local ph = require "providers_helper"
local http_core = require "http_compat"
local local_http_guard = require "local_http_guard"
local ai_stream = require "ai_streaming"

local is_valid_utf8_fn = require("utf8_util").is_valid_utf8

-- Textual Content-Type allowlist (matches agent_tools_http.should_transcode).
-- Anything not in this set is treated as opaque bytes: body left untouched.
local TEXT_TYPE_EXACT = {
    ["application/json"] = true,
    ["application/xml"] = true,
    ["application/javascript"] = true,
    ["application/ecmascript"] = true,
    ["application/xhtml+xml"] = true,
    ["application/ld+json"] = true,
    ["application/manifest+json"] = true,
    ["application/x-www-form-urlencoded"] = true,
    ["application/graphql"] = true,
    ["application/yaml"] = true,
    ["application/x-yaml"] = true,
    ["application/toml"] = true,
    ["image/svg+xml"] = true,
}
local function is_textual_ct(ct)
    if not ct then return false end
    ct = ct:lower()
    if ct:sub(1, 5) == "text/" then return true end
    if TEXT_TYPE_EXACT[ct] then return true end
    if ct:match("%+json$") or ct:match("%+xml$") or ct:match("%+yaml$") or ct:match("%+text$") then
        return true
    end
    return false
end

local iconv_cache = require("cache_manager").new("http.iconv", {
    label = "HTTP charset converters", default = 32,
    description = "Rebuilt on demand; active conversions retain their own references.",
})
--- Best-effort transcode of r.body to UTF-8 for sandboxed fan.http callers.
-- Policy:
--   * opts.no_charset_convert = true  -> never touch body/headers.
--   * Non-textual Content-Type        -> leave body as-is (opaque bytes).
--   * Body already valid UTF-8         -> leave body as-is even when the
--     server labels a non-UTF-8 charset (common mislabel; trust the bytes).
--   * Textual CT with non-UTF-8 charset and non-UTF-8 body -> iconv,
--     rewrite CT header charset to utf-8 on success.
local function convert_body_to_utf8(r, opts)
    if not r or not r.body or r.body == "" then return end
    if opts and opts.no_charset_convert then return end
    if not r.headers then return end
    local ct_key, ct_val
    for k, v in pairs(r.headers) do
        if k:lower() == "content-type" and type(v) == "string" then ct_key = k; ct_val = v; break end
    end
    if not ct_val then return end
    -- Strip parameters to get bare media type.
    local bare = ct_val:match("^%s*([^;%s]+)")
    if not is_textual_ct(bare) then return end
    local charset = ct_val:match("[Cc][Hh][Aa][Rr][Ss][Ee][Tt]%s*=%s*([%w%-_]+)")
    if not charset or charset:lower():match("^utf%-?8$") then return end
    -- If the body is already valid UTF-8 the charset header is a mislabel
    -- (server said latin1 but sent utf-8). Trust the bytes.
    if is_valid_utf8_fn(r.body) then return end
    charset = charset:upper()
    local cd = iconv_cache:get(charset)
    if not cd then
        cd = iconv.new("UTF-8//IGNORE", charset)
        if not cd then return end
        iconv_cache:set(charset, cd)
    end
    local converted = cd:iconv(r.body)
    if converted then
        r.body = converted
        r.headers[ct_key] = ct_val:gsub("[Cc][Hh][Aa][Rr][Ss][Ee][Tt]%s*=%s*[%w%-_]+", "charset=utf-8")
    end
end

local INSTRUCTION_STEP = 100000

local token_usage_buf = {}
local instruction_buf = {}

local function track_token_usage(user_id, provider, model, usage)
    if not usage or not user_id then return end
    local u = usage_mod.extract(usage)
    -- Each ai_client :chat / :chat_stream is one upstream API call.
    local calls = tonumber(usage.api_calls) or tonumber(usage.call_count)
    if not calls or calls < 1 then calls = 1 end
    local pkey = provider or ""
    local mkey = model or ""
    if not token_usage_buf[user_id] then token_usage_buf[user_id] = {} end
    local buf = token_usage_buf[user_id]
    if not buf[pkey] then buf[pkey] = {} end
    if not buf[pkey][mkey] then
        buf[pkey][mkey] = {
            prompt_tokens = 0, completion_tokens = 0,
            cached_tokens = 0, cache_creation_tokens = 0, call_count = 0,
            cost = 0,
        }
    end
    local b = buf[pkey][mkey]
    b.prompt_tokens = b.prompt_tokens + u.prompt_tokens
    b.completion_tokens = b.completion_tokens + u.completion_tokens
    b.cached_tokens = b.cached_tokens + u.cached_tokens
    b.cache_creation_tokens = b.cache_creation_tokens + u.cache_creation_tokens
    b.call_count = (b.call_count or 0) + calls
    b.cost = (b.cost or 0) + (tonumber(u.cost) or 0)
end

local function track_instructions(user_id, slug, count)
    if not user_id or count <= 0 then return end
    if not instruction_buf[user_id] then instruction_buf[user_id] = {} end
    local buf = instruction_buf[user_id]
    buf[slug or ""] = (buf[slug or ""] or 0) + count
end

coroutine.wrap(function()
    while true do
        fan.sleep(5)
        local tbuf = token_usage_buf
        token_usage_buf = {}
        for uid, providers in pairs(tbuf) do
            for provider, models in pairs(providers) do
                if type(models) == "table" then
                    for model, u in pairs(models) do
                        if type(u) == "table" then
                            local calls = tonumber(u.call_count) or 0
                            pcall(function()
                                ctxpool:safe(function(ctx)
                                    local existing = ctx.token_usage("one", "where user_id=? and provider=? and model=?", uid, provider, model)
                                    if existing then
                                        existing.prompt_tokens = existing.prompt_tokens + u.prompt_tokens
                                        existing.completion_tokens = existing.completion_tokens + u.completion_tokens
                                        existing.cached_tokens = existing.cached_tokens + u.cached_tokens
                                        existing.cache_creation_tokens = existing.cache_creation_tokens + u.cache_creation_tokens
                                        existing.call_count = (tonumber(existing.call_count) or 0) + calls
                                        existing.cost = (tonumber(existing.cost) or 0) + (tonumber(u.cost) or 0)
                                        existing:update()
                                    else
                                        ctx.token_usage("new", {
                                            user_id = uid, provider = provider, model = model,
                                            prompt_tokens = u.prompt_tokens,
                                            completion_tokens = u.completion_tokens,
                                            cached_tokens = u.cached_tokens,
                                            cache_creation_tokens = u.cache_creation_tokens,
                                            call_count = calls,
                                            cost = tonumber(u.cost) or 0,
                                        })
                                    end
                                end)
                            end)
                        end
                    end
                end
            end
        end
        local ibuf = instruction_buf
        instruction_buf = {}
        for uid, slugs in pairs(ibuf) do
            -- Sum all slugs for total user instruction_count
            local total = 0
            for _, c in pairs(slugs) do total = total + c end
            pcall(function()
                ctxpool:safe(function(ctx)
                    local u = ctx.user("one", "where id=?", uid)
                    if u then
                        u.instruction_count = (u.instruction_count or 0) + total
                        u:update()
                    end
                    -- Write per-slug breakdown
                    for slug, count in pairs(slugs) do
                        if count > 0 then
                            local existing = ctx.slug_instruction_usage("one", "where user_id=? and slug=?", uid, slug)
                            if existing then
                                existing.instruction_count = existing.instruction_count + count
                                existing:update()
                            else
                                ctx.slug_instruction_usage("new", {user_id=uid, slug=slug, instruction_count=count})
                            end
                        end
                    end
                end)
            end)
        end
    end
end)()

local function sandboxed_pcall(user_id, slug, fn, ...)
    local args = table.pack(...)
    local max_instructions = tonumber(os.getenv("MAX_INSTRUCTIONS")) or read_system_config().max_instructions or 1000000000
    local steps = math.floor(max_instructions / INSTRUCTION_STEP)
    local count = 0
    local token = exec_control.current()
    local function limit_hook()
        local ok, reason = pcall(function()
            count = count + 1
            exec_control.check()
            if token then token.instruction_ticks = (token.instruction_ticks or 0) + 1 end
            if (token and token.instruction_ticks or count) >= steps then
                if token then token.failure = "execution timeout: instruction limit exceeded" end
                error("execution timeout: instruction limit exceeded")
            end
            check_deadline()
        end)
        if not ok then
            -- Do not re-enter an exhausted hook while the host unwinds/cleans up.
            debug.sethook()
            error(reason, 0)
        end
    end
    local previous_token_hook = token and token.hook
    if token then token.hook = limit_hook end
    local prev_hook, prev_mask, prev_count = debug.gethook()
    debug.sethook(limit_hook, "", INSTRUCTION_STEP)
    local results = table.pack(pcall(function()
        check_deadline()
        local result = table.pack(fn(table.unpack(args, 1, args.n)))
        check_deadline()
        return table.unpack(result, 1, result.n)
    end))
    debug.sethook(prev_hook, prev_mask or "", prev_count or 0)
    if token then token.hook = previous_token_hook end
    local used = count * INSTRUCTION_STEP
    if user_id and used > 0 then
        track_instructions(user_id, slug, used)
    end
    return table.unpack(results, 1, results.n)
end

-- Run sandboxed_pcall with exec context for encode/decode error attribution.
-- ctx.timeout (seconds): optional wall-clock budget (exec_lua/exec_module). Handlers omit it.
local function sandboxed_pcall_ctx(ctx, fn, ...)
    push_exec_ctx(ctx)
    local token = exec_control.push(ctx)
    local previous_deadline = token.deadline
    local pushed_dl = false
    if ctx and ctx.timeout ~= nil then
        local deadline = utils.gettime() + normalize_exec_timeout(ctx.timeout)
        token.deadline = previous_deadline and math.min(previous_deadline, deadline) or deadline
        push_deadline(token.deadline)
        pushed_dl = true
    end
    local outer = table.pack(pcall(sandboxed_pcall, ctx.user_id, ctx.slug, fn, ...))
    if pushed_dl then pop_deadline() end
    -- Keep the deadline on surviving children; nested calls may only tighten it.
    exec_control.pop()
    pop_exec_ctx()
    if not outer[1] then return false, outer[2] end
    return table.unpack(outer, 2, outer.n)
end

local MAX_LOGS = 50
local MAX_MSG_LEN = 4096

local function append_site_log(sk, level, msg)
    if not site_logs[sk] then site_logs[sk] = {} end
    if #msg > MAX_MSG_LEN then
        msg = utf8_truncate(msg, MAX_MSG_LEN) .. "...(truncated)"
    end
    local logs = site_logs[sk]
    table.insert(logs, {time = os.date("%Y-%m-%d %H:%M:%S"), level = level, msg = msg})
    while #logs > MAX_LOGS do
        table.remove(logs, 1)
    end
end

warn_encode_err = function(err)
    local ctx = ""
    if _warn_sk ~= "" then ctx = ctx .. " [" .. _warn_sk .. "]" end
    if _warn_req ~= "" then ctx = ctx .. " " .. _warn_req end
    local msg = "[WARN] site_routes:" .. ctx .. " " .. tostring(err)
    if _warn_sk ~= "" then
        append_site_log(_warn_sk, "warn", msg)
    else
        print(msg)
    end
end

-- HTTP handler dispatch: always pop exec ctx even if reply/logging throws.
local function dispatch_handler_http(user_id, slug, filepath, unit, fn, req, resp, timeout_sec)
    local previous_http_ctx, http_ctx, http_kind = local_http_guard.push(req.headers)
    if not http_ctx then
        if http_kind == "invalid" then
            resp:reply(400, "Bad Request", "invalid X-Luan-Call-Depth")
        else
            resp:reply(508, "Loop Detected", "recursive local HTTP call blocked")
        end
        return
    end
    _warn_sk = site_key(user_id, slug)
    _warn_req = req.method .. " " .. (req.path or "")
    push_exec_ctx({
        user_id = user_id, slug = slug, kind = "handler", name = unit, req = _warn_req,
    })
    local pushed_dl = false
    if timeout_sec ~= nil and not current_deadline() then
        push_deadline(utils.gettime() + normalize_exec_timeout(timeout_sec))
        pushed_dl = true
    end
    local ok_outer, err_outer = pcall(function()
        local ok, ret = sandboxed_pcall(user_id, slug, fn, req, resp)
        if not ok then
            append_site_log(_warn_sk, "error", "runtime error: " .. filepath .. " " .. tostring(ret))
            pcall(resp.reply, resp, 500, "Error", tostring(ret))
        elseif ret and type(ret) == "table" then
            local body, enc_err = encode_handler_table(ret)
            if not body then
                local msg = "json.encode failed: " .. tostring(enc_err)
                append_site_log(_warn_sk, "error", "encode error: " .. filepath .. " " .. msg)
                warn_encode_err(enc_err)
                pcall(resp.reply, resp, 500, "Error", msg)
            else
                resp:addheader("Content-Type", "application/json; charset=UTF-8")
                resp:reply(200, "OK", body)
            end
        elseif ret and type(ret) == "string" then
            resp:reply(200, "OK", ret)
        end
    end)
    if pushed_dl then pop_deadline() end
    pop_exec_ctx()
    local_http_guard.pop(previous_http_ctx)
    _warn_sk = ""
    _warn_req = ""
    if not ok_outer then
        append_site_log(site_key(user_id, slug), "error",
            "handler dispatch error: " .. filepath .. " " .. tostring(err_outer))
        pcall(resp.reply, resp, 500, "Error", tostring(err_outer))
    end
end

local function get_providers_for_user(user_id)
    local providers = {}
    for _, p in ipairs(read_system_config().ai_providers or {}) do
        if not p.disabled then table.insert(providers, p) end
    end
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    if db_user and db_user.config and db_user.config ~= "" then
        local ok, uc = pcall(json.decode, db_user.config)
        if ok and type(uc) == "table" then
            for _, p in ipairs(uc.ai_providers or {}) do
                if not p.disabled then table.insert(providers, p) end
            end
        end
    end
    return providers
end

local sanitize_utf8 = require("utf8_util").sanitize_utf8

local function get_user_config(user_id)
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    if not db_user or not db_user.config or db_user.config == "" then return {} end
    local ok, uc = pcall(json.decode, db_user.config)
    if not ok or type(uc) ~= "table" then return {} end
    return uc
end

local function get_default_provider_name(user_id)
    local uc = get_user_config(user_id)
    if uc.default_provider_ai_client and uc.default_provider_ai_client ~= "" then
        return uc.default_provider_ai_client
    end
    if uc.default_provider_slug_agent and uc.default_provider_slug_agent ~= "" then
        return uc.default_provider_slug_agent
    end
    return nil
end

local function get_default_model(user_id)
    local uc = get_user_config(user_id)
    if uc.default_model_ai_client and uc.default_model_ai_client ~= "" then
        return uc.default_model_ai_client
    end
    return nil
end


-- build_sandbox / build_ai_client live in site_routes_sandbox.lua (P3).
-- Installed after exec_module exists so invoke can call it (D.exec_module).
local build_sandbox


local function load_site_env(user_id, slug)
    local sk = site_key(user_id, slug)
    local env_map = {}
    local env_file = site_dir_path(user_id, slug) .. "/.env"
    local f = io.open(env_file, "r")
    if f then
        for line in f:lines() do
            local key, value = line:match("^([^#][^=]*)=(.*)$")
            if key then
                env_map[key:match("^%s*(.-)%s*$")] = value:match("^%s*(.-)%s*$")
            end
        end
        f:close()
    end
    site_envs[sk] = env_map
end


function get_site_logs(user_id, slug, count)
    local sk = site_key(user_id, slug)
    local logs = site_logs[sk]
    if not logs or #logs == 0 then return json.array() end
    count = count or MAX_LOGS
    local start = math.max(1, #logs - count + 1)
    local result = {}
    for i = start, #logs do
        table.insert(result, logs[i])
    end
    return result
end

function clear_site_logs(user_id, slug)
    local sk = site_key(user_id, slug)
    site_logs[sk] = nil
end

function pub_append_site_log(user_id, slug, level, msg)
    local sk = site_key(user_id, slug)
    append_site_log(sk, level, msg)
end

function register_handler(user_id, slug, file_path, content)
    local sk = site_key(user_id, slug)
    local relative = file_path:match("^handle/(.+)%.lua$")
    if not relative then return false, "not a handle file" end

    local route_path = "/" .. slug .. "/" .. relative
    local sandbox = build_sandbox(user_id, slug)

    local func, err = load(content, "=" .. route_path, "t", sandbox)
    if not func then
        print("[site_routes] compile error:", route_path, err)
        append_site_log(sk, "error", "compile error: " .. route_path .. " " .. tostring(err))
        return false, err
    end
    track_loaded_func(user_id, slug, file_path, content, func)

    local ok, ret = sandboxed_pcall_ctx({
        user_id = user_id, slug = slug, kind = "handler", name = "handle/" .. relative,
    }, func)
    if not ok then
        print("[site_routes] exec error:", route_path, ret)
        append_site_log(sk, "error", "exec error: " .. route_path .. " " .. tostring(ret))
        return false, ret
    end

    if type(ret) == "table" then
        for k, v in pairs(ret) do
            sandbox[k] = v
        end
    end

    local handler = {}
    for k, v in pairs(sandbox) do
        if type(v) == "function" and type(k) == "string" then
            if k:lower():find("on", 1, true) == 1 then
                handler[k] = v
            end
        end
    end

    if not site_routes[sk] then
        site_routes[sk] = {}
    end
    site_routes[sk][route_path] = handler

    return true
end

function unregister_handler(user_id, slug, file_path)
    local sk = site_key(user_id, slug)
    local relative = file_path:match("^handle/(.+)%.lua$")
    if not relative then return end

    local route_path = "/" .. slug .. "/" .. relative
    if site_routes[sk] then
        site_routes[sk][route_path] = nil
    end
end

function unregister_all(user_id, slug)
    local sk = site_key(user_id, slug)
    site_routes[sk] = nil
    site_envs[sk] = nil
    site_sandboxes[sk] = nil
end

function reload_site(user_id, slug)
    local sk = site_key(user_id, slug)
    -- Preserve _S (shared_state) across reload; only module_cache is reset.
    -- This lets db connections and runtime state survive reload_lua.
    local sk_sandbox = site_sandboxes[sk]
    local preserved_state = sk_sandbox and sk_sandbox.shared_state or nil
    unregister_all(user_id, slug)
    if preserved_state then
        site_sandboxes[sk] = {module_cache = {}, shared_state = preserved_state}
    end
    loaded_sites[sk] = nil
    ensure_site_loaded(user_id, slug)
    collectgarbage("collect")
end

function ensure_site_loaded(user_id, slug)
    local sk = site_key(user_id, slug)
    if loaded_sites[sk] then return end
    loaded_sites[sk] = true

    local sd = site_dir_path(user_id, slug)
    local attr = lfs.attributes(sd)
    if not attr or attr.mode ~= "directory" then return end

    load_site_env(user_id, slug)

    -- Ensure base/tmp symlink exists (self-heals broken links on restart).
    fs.ensure_tmp_dir(sd)

    local handle_dir = sd .. "/handle"
    attr = lfs.attributes(handle_dir)
    if not attr or attr.mode ~= "directory" then return end

    local function scan_handlers(dir, prefix)
        for item_name in lfs.dir(dir) do
            if item_name ~= "." and item_name ~= ".." then
                local full_path = dir .. "/" .. item_name
                local item_attr = lfs.attributes(full_path)
                if item_attr then
                    if item_attr.mode == "directory" then
                        scan_handlers(full_path, prefix .. item_name .. "/")
                    elseif item_name:match("%.lua$") then
                        local f = io.open(full_path, "rb")
                        if f then
                            local content = f:read("*a")
                            f:close()
                            register_handler(user_id, slug, "handle/" .. prefix .. item_name, content)
                        end
                    end
                end
            end
        end
    end
    scan_handlers(handle_dir, "")
end

function get_config(key)
    return read_system_config()[key]
end

function read_config_table()
    return read_system_config()
end

function write_config_table(cfg)
    return write_system_config(cfg)
end


function list_providers(user_id)
    return get_providers_for_user(user_id)
end

function get_site_env(user_id, slug)
    local sk = site_key(user_id, slug)
    return site_envs[sk]
end

local JWT_SECRET = auth_cache.jwt_secret

function get_request_user(req)
    local token = require("api_helpers").get_token_from_request(req)
    if not token then return nil end
    local payload = jwt.verify(token, JWT_SECRET)
    if payload then
        return identity.resolve(payload)
    end
    local row = ctxpool:safe(function(ctx)
        return ctx.api_token("one", "where token=?", token)
    end)
    if not row then return nil end
    local user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", row.user_id)
    end)
    if not user or identity.is_disabled(user.disabled) then return nil end
    local perms = nil
    if row.permissions and row.permissions ~= "" then
        local ok, p = pcall(json.decode, row.permissions)
        if ok and type(p) == "table" then perms = p end
    end
    return {id = user.id, username = user.username, role = user.role, _is_api_token = true, _token_perms = perms}
end

local function find_handler(sk, slug, filepath)
    local routes = site_routes[sk]
    if not routes then return nil end
    local route_path = "/" .. slug .. "/" .. filepath
    if routes[route_path] then return routes[route_path] end
    local prefix = filepath
    while true do
        prefix = prefix:match("^(.+)/[^/]*$")
        if not prefix then break end
        local candidate = "/" .. slug .. "/" .. prefix
        if routes[candidate] then return routes[candidate] end
    end
    return nil
end

local function markdown_viewer_html(source, raw_url, title)
    local rendered = markdown.to_html(source)
    local function esc_attr(value)
        return tostring(value or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")
    end
    return [[<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>]] .. esc_attr(title) .. [[</title><style>body{margin:0;background:#f6f8fa;color:#24292f;font:16px/1.6 -apple-system,sans-serif}main{max-width:900px;margin:0 auto;padding:28px 24px 56px;background:#fff;min-height:100vh;box-sizing:border-box}header{display:flex;justify-content:space-between;align-items:center;border-bottom:1px solid #d0d7de;padding-bottom:14px;margin-bottom:24px}h1{font-size:22px;margin:0}.raw{padding:6px 12px;border:1px solid #afb8c1;border-radius:6px;color:#24292f;background:#f6f8fa;text-decoration:none}article{overflow-wrap:anywhere}h2,h3,h4,h5,h6{margin:24px 0 10px}p{margin:0 0 16px}a{color:#0969da}img{max-width:100%;height:auto}table{border-collapse:collapse;width:100%;margin:0 0 16px}th,td{border:1px solid #d0d7de;padding:6px 10px;text-align:left}thead{background:#f6f8fa}ul,ol{padding-left:2em}blockquote{margin:0 0 16px;padding-left:1em;color:#57606a;border-left:4px solid #d0d7de}pre{overflow:auto;padding:16px;background:#f6f8fa;border:1px solid #d0d7de}code{padding:2px 5px;background:#eff1f3;font:85% monospace}pre code{padding:0;background:transparent}</style></head><body><main><header><h1>]] .. esc_attr(title) .. [[</h1><a class="raw" href="]] .. esc_attr(raw_url) .. [[">Raw</a></header><article>]] .. rendered .. [[</article></main></body></html>]]
end

function serve_site(user_id, slug, filepath, req, resp, timeout_sec)
    local sk = site_key(user_id, slug)
    ensure_site_loaded(user_id, slug)

    if filepath == "" then
        local index_page = (site_envs[sk] and site_envs[sk].INDEX_PAGE) or "index.html"
        filepath = index_page
    end

    local handler = find_handler(sk, slug, filepath)
    if handler then
        local unit = "handle/" .. filepath
        if handler.onWebSocket and req:is_websocket_upgrade() then
            local ok, ret = sandboxed_pcall_ctx({
                user_id = user_id, slug = slug, kind = "handler", name = unit, req = "WS",
            }, handler.onWebSocket, req, resp)
            if not ok then
                append_site_log(sk, "error", "ws error: " .. filepath .. " " .. tostring(ret))
            end
            return
        end

        local method_key = "on" .. req.method:sub(1,1) .. req.method:sub(2):lower()
        local fn = handler[method_key]
        if fn then
            dispatch_handler_http(user_id, slug, filepath, unit, fn, req, resp, timeout_sec)
            return
        else
            local allowed = {}
            for k, _ in pairs(handler) do
                if type(k) == "string" and k:sub(1, 2) == "on" then
                    allowed[#allowed + 1] = k:sub(3):upper()
                end
            end
            if #allowed > 0 then
                table.sort(allowed)
                resp:addheader("Allow", table.concat(allowed, ", "))
                resp:reply(405, "Method Not Allowed", method_key .. " Not Found")
            else
                resp:reply(501, "Not Implemented", "No handler methods defined")
            end
            return
        end
    end

    if filepath:find("%.%./") or filepath:find("/%.%.") or filepath == ".." then
        resp:reply(400, "Bad Request", "Invalid path: directory traversal not allowed")
        return
    end

    local full_path = site_dir_path(user_id, slug) .. "/static/" .. filepath
    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then
        append_site_log(sk, "warn", "404 not found: /" .. slug .. "/" .. filepath)
        resp:reply(404, "Not Found", "Static file not found: " .. filepath)
        return
    end

    local ext = filepath:match("%.([^%.]+)$")
    local mime = (ext and mimetypes[ext]) or "application/octet-stream"
    local transform
    if (ext == "html" or ext == "htm") and req.params and req.params._preview then
        transform = inject_console_capture
    end
    if not require("site_static").serve(req, resp, full_path, attr, mime,
        site_envs[sk] and site_envs[sk].CACHE_STATIC, transform) then
        append_site_log(sk, "warn", "404 not readable: /" .. slug .. "/" .. filepath)
        resp:reply(404, "Not Found", "Static file not readable: " .. filepath)
    end
end

local function serve_site_request(req, resp)
    local maint_svc = (function()
        local ok, svc = pcall(function() return require("service").get("maintenance") end)
        return ok and svc or nil
    end)()
    if maint_svc and maint_svc.is_active() then
        resp:addheader("Content-Type", "text/html; charset=utf-8")
        resp:reply(503, "Service Unavailable", [[<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Maintenance</title>
<style>body{font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;background:#f8f9fa;color:#333}
.box{text-align:center;max-width:480px;padding:40px}h1{font-size:24px;margin-bottom:12px}p{color:#666;line-height:1.6}
code{background:#eee;padding:2px 6px;border-radius:3px;font-size:13px}</style></head>
<body><div class="box"><h1>System Maintenance</h1>
<p>The system is currently undergoing maintenance. Please wait for the administrator to complete the operation.</p>
<p style="margin-top:24px;font-size:13px;color:#888">If you are the admin and lost your maintenance cookie, you can restore access by restarting the server container — this will automatically exit maintenance mode.</p>
</div></body></html>]])
        return
    end

    local user = get_request_user(req)
    local internal_uid = nil
    local anonymous = false
    if not user then
        local internal = req.headers and (req.headers["X-Internal-Token"] or req.headers["x-internal-token"])
        if internal then
            local uid_str, secret = internal:match("^(%d+):(.+)$")
            if uid_str and secret == INTERNAL_SECRET then
                internal_uid = tonumber(uid_str)
            end
        end
        if not internal_uid then
            -- Optional global anonymous account: serve that user's sites/root_redirect.
            local anon_id = tonumber(read_system_config().anonymous_user_id)
            if anon_id and anon_id > 0 then
                local db_user = ctxpool:safe(function(ctx)
                    return ctx.user("one", "where id=?", anon_id)
                end)
                -- tinyint 0 is truthy in Lua; only non-zero means disabled
                if db_user and not (db_user.disabled and db_user.disabled ~= 0) then
                    internal_uid = anon_id
                    anonymous = true
                end
            end
        end
        if not internal_uid then
            resp:addheader("Location", "/_login.html?redirect=" .. (req.path or "/"))
            resp:reply(302, "Found", "")
            return
        end
    end
    if user then req.user = user end
    local user_id = user and user.id or internal_uid

    local incoming_http_ok, incoming_http_err, incoming_http_kind = local_http_guard.inspect_headers(req.headers)
    if not incoming_http_ok then
        if incoming_http_kind == "invalid" then
            resp:reply(400, "Bad Request", tostring(incoming_http_err))
        else
            resp:reply(508, "Loop Detected", "recursive local HTTP call blocked")
        end
        return
    end

    local slug, filepath = req.path:match("^/([^/]+)/(.*)$")
    if not slug then
        slug = req.path:match("^/([^/]+)$")
    end
    if not slug then
        resp:reply(404, "Not Found", "Invalid path: no site slug found")
        return
    end

    -- Anonymous visitors cannot open admin/agent UI under a slug path.
    if anonymous and (slug == "_admin" or slug == "_agent") then
        resp:addheader("Location", "/_login.html?redirect=" .. (req.path or "/"))
        resp:reply(302, "Found", "")
        return
    end

    -- Remote proxy slug: no DOCROOT — forward public/static via hands slug_proxy.
    do
        local ok_rh, RemoteHands = pcall(require, "remote_hands")
        if ok_rh and RemoteHands and RemoteHands.is_proxy_kind then
            local kind = select(1, RemoteHands.get_site_kind(user_id, slug))
            if RemoteHands.is_proxy_kind(kind) then
                if not user then
                    resp:addheader("Location", "/_login.html?redirect=" .. (req.path or "/"))
                    resp:reply(302, "Found", "")
                    return
                end
                if not filepath then
                    resp:addheader("Location", "/" .. slug .. "/")
                    resp:reply(302, "Found", "")
                    return
                end
                return RemoteHands.handle_proxy_static(req, resp, user, slug, filepath)
            end
        end
    end

    local sd = site_dir_path(user_id, slug)
    local site_attr = lfs.attributes(sd)
    if not site_attr or site_attr.mode ~= "directory" then
        -- Anonymous: unknown slug must not fall through to root_redirect (that
        -- would 404 as a static path under the public site). Send to login.
        if anonymous then
            resp:addheader("Location", "/_login.html?redirect=" .. (req.path or "/"))
            resp:reply(302, "Found", "")
            return
        end
        -- Authenticated: first path segment may be a route under root_redirect
        -- (e.g. /v1/foo → rootsite handlers), so fall through when configured.
        local uc = user_id and get_user_config(user_id) or {}
        local root_slug = uc.root_redirect
        if root_slug and root_slug ~= "" and root_slug ~= "_admin" and root_slug ~= "_agent" and root_slug ~= slug then
            local root_dir = site_dir_path(user_id, root_slug)
            local root_attr = lfs.attributes(root_dir)
            if root_attr and root_attr.mode == "directory" then
                local fp = req.path:gsub("^/", "")
                slug = root_slug
                filepath = fp
                sd = root_dir
                site_attr = root_attr
            end
        end
        if not site_attr or site_attr.mode ~= "directory" then
            resp:reply(404, "Not Found", "Site not found: " .. slug)
            return
        end
    end

    -- API token slug permission check
    if user and user._is_api_token then
        local perms = user._token_perms
        local allowed_sites = perms and perms.sites
        if not allowed_sites then
            resp:reply(403, "Forbidden", "API token has no site access permissions")
            return
        end
        if type(allowed_sites) == "table" then
            local ok = false
            for _, s in ipairs(allowed_sites) do
                if s == "*" or s == slug then ok = true; break end
            end
            if not ok then
                resp:reply(403, "Forbidden", "API token not authorized for site: " .. slug)
                return
            end
        end
    end

    local sk = site_key(user_id, slug)
    ensure_site_loaded(user_id, slug)

    if not filepath then
        resp:addheader("Location", "/" .. slug .. "/")
        resp:reply(302, "Found", "")
        return
    end

    if filepath == "" then
        local index_page = (site_envs[sk] and site_envs[sk].INDEX_PAGE) or "index.html"
        filepath = index_page
    end

    local handler = find_handler(sk, slug, filepath)
    if handler then
        local unit = "handle/" .. filepath
        if handler.onWebSocket and req:is_websocket_upgrade() then
            local ok, ret = sandboxed_pcall_ctx({
                user_id = user_id, slug = slug, kind = "handler", name = unit, req = "WS",
            }, handler.onWebSocket, req, resp)
            if not ok then
                append_site_log(sk, "error", "ws error: " .. filepath .. " " .. tostring(ret))
            end
            return
        end

        local method_key = "on" .. req.method:sub(1,1) .. req.method:sub(2):lower()
        local fn = handler[method_key]
        if fn then
            dispatch_handler_http(user_id, slug, filepath, unit, fn, req, resp)
            return
        else
            local allowed = {}
            for k, _ in pairs(handler) do
                if type(k) == "string" and k:sub(1, 2) == "on" then
                    allowed[#allowed + 1] = k:sub(3):upper()
                end
            end
            if #allowed > 0 then
                table.sort(allowed)
                resp:addheader("Allow", table.concat(allowed, ", "))
                resp:reply(405, "Method Not Allowed", method_key .. " Not Found")
            else
                resp:reply(501, "Not Implemented", "No handler methods defined")
            end
            return
        end
    end

    if filepath:find("%.%./") or filepath:find("/%.%.") or filepath == ".." then
        resp:reply(400, "Bad Request", "Invalid path: directory traversal not allowed")
        return
    end

    local full_path = sd .. "/static/" .. filepath
    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then
        append_site_log(sk, "warn", "404 not found: /" .. slug .. "/" .. filepath)
        resp:reply(404, "Not Found", "Static file not found: " .. filepath)
        return
    end

    local ext = filepath:match("%.([^%.]+)$")
    local mime = (ext and mimetypes[ext]) or "application/octet-stream"
    local is_markdown = ext == "md" or ext == "markdown"
    local raw_markdown = req.params and (req.params.raw == "1" or req.params.raw == "true")
    local transform
    if is_markdown and not raw_markdown then
        mime = "text/html; charset=utf-8"
        transform = function(content)
            return markdown_viewer_html(content, (req.path or "/") .. "?raw=1", filepath)
        end
    elseif is_markdown then
        mime = "text/markdown; charset=utf-8"
    elseif (ext == "html" or ext == "htm") and req.params and req.params._preview then
        transform = inject_console_capture
    end
    if not require("site_static").serve(req, resp, full_path, attr, mime,
        site_envs[sk] and site_envs[sk].CACHE_STATIC, transform) then
        append_site_log(sk, "warn", "404 not readable: /" .. slug .. "/" .. filepath)
        resp:reply(404, "Not Found", "Static file not readable: " .. filepath)
    end
end

function onStart()
    route.add({
        pattern = "^/[^_][^/]+",
        onGet = serve_site_request,
        onPost = serve_site_request,
        onPut = serve_site_request,
        onDelete = serve_site_request,
        onHead = serve_site_request,
        onWebSocket = serve_site_request,
    })

    -- Ensure tmp/ exists for all workspace slug dirs at startup.
    local ws_attr = lfs.attributes(WORKSPACES)
    if ws_attr and ws_attr.mode == "directory" then
        for uid_name in lfs.dir(WORKSPACES) do
            if uid_name ~= "." and uid_name ~= ".." and not uid_name:match("^%.") then
                local uid_path = WORKSPACES .. "/" .. uid_name
                local uid_attr = lfs.attributes(uid_path)
                if uid_attr and uid_attr.mode == "directory" then
                    -- WA-level tmp (workspaces/{uid}/tmp)
                    fs.ensure_tmp_dir(uid_path)
                    -- Per-slug tmp (workspaces/{uid}/{slug}/tmp)
                    for slug_name in lfs.dir(uid_path) do
                        if slug_name ~= "." and slug_name ~= ".." and not slug_name:match("^%.") then
                            local slug_path = uid_path .. "/" .. slug_name
                            local slug_attr = lfs.attributes(slug_path)
                            if slug_attr and slug_attr.mode == "directory" then
                                fs.ensure_tmp_dir(slug_path)
                            end
                        end
                    end
                end
            end
        end
    end

    status = "running"
    print("[site_routes] started")
end

function onStop()
    site_routes = {}
    site_envs = {}
    site_sandboxes = {}
    loaded_sites = {}
    route.remove("^/[^_][^/]+/")
    status = "stopped"
end

function getStatus()
    return status
end

-- timeout: optional wall-clock seconds. Agent tools always pass a value (default 60).
-- Omitted (nil) = no wall-clock budget (handlers/cron/invoke stay unrestricted).
-- Nested under an active deadline: do not reset; remaining time still applies via wrappers.
function exec_module(user_id, slug, module_name, method_name, args, timeout, control)
    local ctx = {
        user_id = user_id, slug = slug, kind = "module",
        name = "module/" .. module_name .. "." .. method_name,
        timeout = timeout, session_id = control and control.session_id,
        is_stopped = control and control.is_stopped,
    }
    local results = {sandboxed_pcall_ctx(ctx, function()
        ensure_site_loaded(user_id, slug)
        local sandbox = build_sandbox(user_id, slug)
        local mod = sandbox.require(module_name)
        if type(mod) ~= "table" then error("module '" .. module_name .. "' does not return a table", 0) end
        local fn = mod[method_name]
        if type(fn) ~= "function" then
            error("method '" .. method_name .. "' not found in module '" .. module_name .. "'", 0)
        end
        return fn(table.unpack(args or {}))
    end)}
    if not results[1] then return nil, tostring(results[2]) end
    table.remove(results, 1)
    return results
end


do
    local sb = require("site_routes_sandbox").install({
        site_key = site_key,
        site_dir_path = site_dir_path,
        normalize_abs_path = normalize_abs_path,
        site_envs = site_envs,
        site_sandboxes = site_sandboxes,
        append_site_log = append_site_log,
        track_loaded_func = track_loaded_func,
        sandboxed_pcall_ctx = sandboxed_pcall_ctx,
        current_deadline = current_deadline,
        check_deadline = check_deadline,
        remaining_deadline_sec = remaining_deadline_sec,
        SLEEP_MAX_SEC = SLEEP_MAX_SEC,
        INTERNAL_SECRET = INTERNAL_SECRET,
        sandbox_json = sandbox_json,
        convert_body_to_utf8 = convert_body_to_utf8,
        get_providers_for_user = get_providers_for_user,
        get_user_config = get_user_config,
        get_default_provider_name = get_default_provider_name,
        get_default_model = get_default_model,
        track_token_usage = track_token_usage,
        read_config_table = read_config_table,
        write_config_table = write_config_table,
        exec_module = exec_module,
    })
    build_sandbox = sb.build_sandbox
end

local function eval_lua(script, timeout)
    return require("lua_eval").eval(script, timeout)
end

function run_console(script, timeout)
    return eval_lua(script, timeout)
end

function run_site_eval(user_id, slug, script, timeout, control)
    local ChatSession = require "chat_session"
    local site = ctxpool:safe(function(ctx)
        return ctx.site("one", "where user_id=? and slug=?", user_id, slug)
    end)
    if not site then return nil, "site not found" end
    ensure_site_loaded(user_id, slug)
    local chat_db = ChatSession.get_slug_chat_db(user_id, slug)
    if not chat_db then return nil, "site chat database unavailable" end
    local ctx = {
        user_id = user_id, slug = slug, kind = "site_eval", name = "site_eval",
        timeout = timeout, session_id = control and control.session_id,
        is_stopped = control and control.is_stopped,
    }
    local results = {sandboxed_pcall_ctx(ctx, function()
        ensure_site_loaded(user_id, slug)
        local sandbox = build_sandbox(user_id, slug, chat_db)
        local fn, compile_err = load(script, "=site_eval", "t", sandbox)
        if not fn then error("compile error: " .. tostring(compile_err), 0) end
        track_loaded_func(user_id, slug, "site_eval", script, fn)
        return fn()
    end)}
    if not results[1] then return nil, tostring(results[2]) end
    table.remove(results, 1)
    local output = json.array()
    for i, value in ipairs(results) do output[i] = value end
    return output
end

function run_script(user_id, slug, script, timeout, control)
    local ctx = {
        user_id = user_id, slug = slug, kind = "script", name = "cron_script",
        timeout = timeout, session_id = control and control.session_id,
        is_stopped = control and control.is_stopped,
    }
    local notify_cron_creator = control and control.notify_cron_creator
    local results = {sandboxed_pcall_ctx(ctx, function()
        ensure_site_loaded(user_id, slug)
        local sandbox = build_sandbox(user_id, slug, nil, notify_cron_creator)
        local fn, compile_err = load(script, "=cron_script", "t", sandbox)
        if not fn then error("compile error: " .. tostring(compile_err), 0) end
        track_loaded_func(user_id, slug, "cron_script", script, fn)
        return fn()
    end)}
    if not results[1] then return nil, tostring(results[2]) end
    table.remove(results, 1)
    return results
end

function invalidate_module(user_id, slug, module_name)
    local sk = site_key(user_id, slug)
    if site_sandboxes[sk] then
        site_sandboxes[sk].module_cache = {}
    end
    if site_routes[sk] then
        local sd = site_dir_path(user_id, slug)
        local handle_dir = sd .. "/handle"
        local attr = lfs.attributes(handle_dir)
        if attr and attr.mode == "directory" then
            local function scan_reregister(dir, prefix)
                for item_name in lfs.dir(dir) do
                    if item_name ~= "." and item_name ~= ".." then
                        local full_path = dir .. "/" .. item_name
                        local item_attr = lfs.attributes(full_path)
                        if item_attr then
                            if item_attr.mode == "directory" then
                                scan_reregister(full_path, prefix .. item_name .. "/")
                            elseif item_name:match("%.lua$") then
                                local f = io.open(full_path, "rb")
                                if f then
                                    local content = f:read("*a")
                                    f:close()
                                    register_handler(user_id, slug, "handle/" .. prefix .. item_name, content)
                                end
                            end
                        end
                    end
                end
            end
            scan_reregister(handle_dir, "")
        end
    end
end

function get_internal_secret()
    return INTERNAL_SECRET
end

function get_pending_token_usage()
    return token_usage_buf
end

function get_loaded_func_stats()
    local alive = {}
    for key, _ in pairs(loaded_funcs) do
        table.insert(alive, key)
    end
    return {entries = alive, total_alive = #alive, total_tracked = loaded_funcs_total}
end
