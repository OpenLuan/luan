-- api_helpers.lua: Pure utility functions extracted from handle.api
-- All functions here are stateless — they only use require-able modules or each other.

local json = require "fan.json"
local lfs = require "lfs"
local fan = require "fan"
local md5 = require "md5"

local sanitize_utf8 = require("utf8_util").sanitize_utf8

local function url_decode(s)
    if not s then return s end
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local M = {}
local JSON_OBJECT_MT = getmetatable(json.object())

function M.is_json_object(value)
    return type(value) == "table" and getmetatable(value) == JSON_OBJECT_MT
end

-- Session cookie is scoped by port so services on the same host but
-- different ports (e.g. 8080 vs 8081) don't share sessions: browsers do not
-- separate cookies by port, so the port becomes part of the cookie name.
-- Reads accept both the ported name (luan_token_{port}) and the legacy bare
-- name (luan_token) for a smooth transition.
local _service_port
function M.service_port()
    if _service_port == nil then
        local p = os.getenv("SERVICE_PORT") or "8080"
        if not p:match("^%d+$") then p = "8080" end
        _service_port = p
    end
    return _service_port
end

function M.session_cookie_name()
    return "luan_token_" .. M.service_port()
end

function M.legacy_session_cookie_name()
    return "luan_token"
end

-- Build stamp cached at first read (reflects the build this PROCESS loaded).
-- If disk was rebuilt but the process not restarted, this stays at the old
-- value — a quick way to detect stale running processes via the X-Luan-Build
-- response header. Not a version number.
local _build_stamp
local function build_stamp()
    if _build_stamp ~= nil then return _build_stamp end
    local paths = {".build-stamp", "runtime/.build-stamp"}
    for _, p in ipairs(paths) do
        local f = io.open(p, "r")
        if f then
            local s = f:read("*l") or ""
            f:close()
            _build_stamp = s:gsub("%s+$", "")
            if _build_stamp ~= "" then return _build_stamp end
        end
    end
    _build_stamp = "unknown"
    return _build_stamp
end
M.build_stamp = build_stamp

function M.gen_id()
    local now = fan.gettime()
    local s = math.floor(now)
    local us = math.floor((now - s) * 1000000)
    return tostring(s) .. string.format("%06d", us)
end

function M.get_content_type(req)
    local headers = req.headers
    if not headers then return "" end
    if headers["Content-Type"] then return headers["Content-Type"] end
    if headers["content-type"] then return headers["content-type"] end
    for k, v in pairs(headers) do
        if k:lower() == "content-type" then return v end
    end
    return ""
end

function M.parse_multipart(req)
    local body = req.body
    if not body or #body == 0 then return nil end
    local ct = M.get_content_type(req)
    local boundary = ct:match("boundary=([^\r\n;]+)")
    if not boundary then return nil end

    local delimiter = "--" .. boundary
    local result = {fields = {}, file_data = nil, filename = nil}

    -- Split body by boundary delimiter. Each segment sits between delimiters.
    local segments = {}
    local pos = body:find(delimiter, 1, true)
    if not pos then return nil end
    pos = pos + #delimiter
    while true do
        -- Skip \r\n after delimiter
        if body:sub(pos, pos + 1) == "\r\n" then
            pos = pos + 2
        elseif body:sub(pos, pos) == "\n" then
            pos = pos + 1
        else
            break -- closing "--" or end
        end
        -- Find next boundary
        local next_delim = body:find(delimiter, pos, true)
        if not next_delim then break end
        -- Content between current pos and 2 bytes before next delimiter (\r\n before boundary)
        local segment_end = next_delim - 1
        if body:sub(segment_end - 1, segment_end) == "\r\n" then
            segment_end = segment_end - 2
        elseif body:sub(segment_end, segment_end) == "\n" then
            segment_end = segment_end - 1
        end
        local part = body:sub(pos, segment_end)
        table.insert(segments, part)
        pos = next_delim + #delimiter
    end

    for _, part in ipairs(segments) do
        local headers_str, content = part:match("^(.-)\r\n\r\n(.*)$")
        if not headers_str then
            headers_str, content = part:match("^(.-)\n\n(.*)$")
        end
        if headers_str and content then
            local fname = headers_str:match('filename="([^"]+)"')
            local field_name = headers_str:match('name="([^"]+)"')
            if fname then
                result.file_data = content
                result.filename = fname
            elseif field_name then
                result.fields[field_name] = content
            end
        end
    end
    return result
end

function M.read_json_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    content = sanitize_utf8(content)
    local ok, data = pcall(json.decode, content)
    if ok and type(data) == "table" then return data end
    return nil
end

function M.write_json_file(path, data)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(sanitize_utf8(json.encode(data)))
    f:close()
    return true
end

-- Per-slug live usage tip file. Main keeps the canonical .agent_usage.json for
-- compatibility; non-main chat threads use a thread-suffixed file so fork tabs
-- never inherit main-thread prompt usage.
local function is_non_main_usage_thread(thread_id)
    return type(thread_id) == "string" and thread_id ~= "" and thread_id ~= "main"
end

function M.agent_usage_path(base, thread_id)
    if type(base) ~= "string" or base == "" then return nil end
    if is_non_main_usage_thread(thread_id) then
        if #thread_id > 64 or not thread_id:match("^[%w_%-]+$") then return nil end
        return base .. "/.agent_usage_" .. thread_id .. ".json"
    end
    return base .. "/.agent_usage.json"
end

function M.agent_usage_legacy_path(base)
    if type(base) ~= "string" or base == "" then return nil end
    return base .. "/.ws_agent_usage.json"
end

function M.read_agent_usage(base, thread_id, chat_db)
    thread_id = thread_id or "main"
    if chat_db and type(chat_db.read_live_usage) == "function" then
        local data = chat_db:read_live_usage(thread_id)
        if data then return data end
    end
    local path = M.agent_usage_path(base, thread_id)
    if not path then return nil end
    local data = M.read_json_file(path)
    if data then
        if chat_db and type(chat_db.write_live_usage) == "function" then
            local ok = chat_db:write_live_usage(thread_id, data)
            if ok then M.clear_agent_usage(base, thread_id, chat_db, true) end
        end
        return data
    end
    -- Legacy WA migration applies only to the main/root usage file.
    if not is_non_main_usage_thread(thread_id) then
        local legacy = M.agent_usage_legacy_path(base)
        if legacy then
            data = M.read_json_file(legacy)
            if data and chat_db and type(chat_db.write_live_usage) == "function" then
                local ok = chat_db:write_live_usage(thread_id, data)
                if ok then M.clear_agent_usage(base, thread_id, chat_db, true) end
            end
            if data then return data end
        end
    end
    return nil
end

function M.write_agent_usage(base, data, thread_id, chat_db)
    thread_id = thread_id or "main"
    if chat_db and type(chat_db.write_live_usage) == "function" then
        local ok = chat_db:write_live_usage(thread_id, data)
        if ok then M.clear_agent_usage(base, thread_id, chat_db, true) end
        return ok
    end
    local path = M.agent_usage_path(base, thread_id)
    if not path then return false end
    local ok = M.write_json_file(path, data)
    if ok and not is_non_main_usage_thread(thread_id) then
        local legacy = M.agent_usage_legacy_path(base)
        if legacy then pcall(os.remove, legacy) end
    end
    return ok
end

function M.clear_agent_usage(base, thread_id, chat_db, keep_db)
    thread_id = thread_id or "main"
    if chat_db and type(chat_db.clear_live_usage) == "function" and not keep_db then
        pcall(chat_db.clear_live_usage, chat_db, thread_id)
    end
    if type(base) ~= "string" or base == "" then return end
    local path = M.agent_usage_path(base, thread_id)
    if path then pcall(os.remove, path) end
    if not is_non_main_usage_thread(thread_id) then
        pcall(os.remove, M.agent_usage_legacy_path(base))
    end
end

function M.build_history_payload_from_raw(raw_array, envelope)
    local raw = raw_array or "[]"
    if raw == "" or not raw:match("^%s*%[") then raw = "[]" end
    local env_json = json.encode(envelope or json.object({}))
    if env_json == "{}" then
        return '{"messages":' .. raw .. "}"
    end
    return env_json:sub(1, -2) .. ',"messages":' .. raw .. "}"
end

-- One-shot HTTP history snapshot from message list (includes id).
function M.build_history_payload_from_messages(messages, envelope)
    local out = json.object()
    if type(envelope) == "table" then
        for k, v in pairs(envelope) do out[k] = v end
    end
    if type(messages) == "table" then
        out.messages = messages
    else
        out.messages = json.array()
    end
    return json.encode(out)
end

-- SSE line helper.
function M.sse_data(obj)
    local ok, enc = pcall(json.encode, obj)
    if not ok then return nil, enc end
    return "data: " .. enc .. "\n\n"
end

function M.json_resp(resp, data, code)
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:addheader("X-Luan-Build", build_stamp())
    resp:reply(code or 200, "OK", json.encode(data))
end

function M.error_resp(resp, code, msg)
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    resp:addheader("X-Luan-Build", build_stamp())
    resp:reply(code, "Error", json.encode({error = msg}))
end

-- Run a shell command without blocking the live event loop.
-- opts: timeout (seconds, default 120), stdin (string?), owner (metadata?).
-- Returns: stdout_string, err_or_nil, exit_code
function M.run_shell(cmd, opts)
    opts = opts or {}
    if type(cmd) ~= "string" or cmd == "" then
        return nil, "command required", nil
    end
    local timeout = tonumber(opts.timeout) or 120
    if timeout < 1 then timeout = 1 end
    if timeout > 600 then timeout = 600 end

    local result, run_err = require("process_manager").run({
        command = {"/bin/sh", "-c", cmd},
        stdin = opts.stdin,
        timeout = timeout,
        capture_limit = opts.capture_limit,
        is_cancelled = opts.is_cancelled,
        process_group = true,
        owner = opts.owner or {kind = "shell"},
    })
    if not result then return nil, run_err, nil end
    if result.cancelled then return result.stdout, "command cancelled", result.exit_code end
    if result.timed_out then
        return result.stdout, "command timed out after " .. tostring(timeout) .. "s", result.exit_code
    end
    if result.exit_code ~= nil and result.exit_code ~= 0 then
        return result.stdout, "exit " .. tostring(result.exit_code), result.exit_code
    end
    return result.stdout, nil, result.exit_code or 0
end

function M.parse_json_body(req, resp)
    local body = req.body
    if not body or #body == 0 then M.error_resp(resp, 400, "empty body"); return nil end
    local ok, data = pcall(json.decode, body)
    if not ok or type(data) ~= "table" then M.error_resp(resp, 400, "invalid json"); return nil end
    return data
end

-- One-line preview for a user message content (mirrors _admin userContentPreview):
-- string → text; array → concat text parts + [N image(s)] tag; else stringify.
local function user_content_preview(content, max_len)
    max_len = max_len or 80
    local s = ""
    if type(content) == "string" then
        s = content
    elseif type(content) == "table" then
        local texts = {}
        local n_img = 0
        for _, p in ipairs(content) do
            if type(p) == "table" then
                if p.type == "text" then
                    texts[#texts + 1] = p.text or ""
                elseif p.type == "image" then
                    n_img = n_img + 1
                end
            end
        end
        s = table.concat(texts, "\n")
        if n_img > 0 then
            local tag = "[" .. n_img .. " image" .. (n_img > 1 and "s" or "") .. "]"
            s = (s ~= "") and (s .. " " .. tag) or tag
        end
    elseif content ~= nil then
        s = tostring(content)
    end
    s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if utf8 and utf8.len then
        local n = utf8.len(s)
        if n and n > max_len then
            local cut = utf8.offset(s, max_len + 1)
            if cut then return s:sub(1, cut - 1) .. "…" end
        end
    elseif #s > max_len then
        return s:sub(1, max_len) .. "…"
    end
    return (s ~= "") and s or "(empty)"
end

-- Rollback list: return a lightweight summary per archive (no full messages).
-- Only the most recent HISTORY_LIMIT archives are read; older ones are skipped
-- (truncated=true). Each summary carries user messages with their ORIGINAL
-- array index so the client can slice(0, index) after fetching full content.
local HISTORY_LIMIT = 50

function M.list_conversation_history(archive_dir, resp, ch, thread_id)
    local files = {}
    local attr = lfs.attributes(archive_dir)
    if attr and attr.mode == "directory" then
        for entry in lfs.dir(archive_dir) do
            if entry:match("%.json$") then
                local fattr = lfs.attributes(archive_dir .. "/" .. entry)
                local mtime = fattr and fattr.modification or 0
                files[#files + 1] = { name = entry, mtime = mtime }
            end
        end
    end
    -- Sort by modification time descending (newest first). Filename fallback
    -- keeps ordering stable when several archives share the same timestamp.
    table.sort(files, function(a, b)
        if a.mtime == b.mtime then return a.name > b.name end
        return a.mtime > b.mtime
    end)
    local truncated = #files > HISTORY_LIMIT
    -- Keep only the most recent HISTORY_LIMIT.
    local history = json.array()
    for i = 1, math.min(#files, HISTORY_LIMIT) do
        local fname = files[i].name
        local af = io.open(archive_dir .. "/" .. fname, "r")
        if af then
            local content = af:read("*a")
            af:close()
            local ok, arr = pcall(json.decode, content)
            if ok and type(arr) == "table" then
                local user_messages = json.array()
                for idx, msg in ipairs(arr) do
                    if type(msg) == "table" and msg.role == "user" then
                        table.insert(user_messages, json.object({
                            index = idx - 1, -- 0-based to match client slice
                            preview = user_content_preview(msg.content, 80),
                        }))
                    end
                end
                if #user_messages > 0 then
                    table.insert(history, json.object({
                        filename = fname,
                        user_messages = user_messages,
                    }))
                end
            end
        end
    end

    -- Current chat: extract user_messages from DB so rollback is not memory-dependent.
    local current_user_messages = nil
    if ch and type(ch.load_messages) == "function" then
        local msgs = ch:load_messages(thread_id)
        if msgs and #msgs > 0 then
            local um = json.array()
            for idx, msg in ipairs(msgs) do
                if type(msg) == "table" and msg.role == "user" then
                    table.insert(um, json.object({
                        index = idx - 1,
                        preview = user_content_preview(msg.content, 80),
                    }))
                end
            end
            if #um > 0 then
                current_user_messages = um
            end
        end
    end

    local result = { ok = true, history = history, truncated = truncated }
    if current_user_messages then
        result.current_user_messages = current_user_messages
    end
    M.json_resp(resp, result)
end

-- Rollback: return the full messages array for ONE archive (lazy load on click).
function M.read_conversation_archive(archive_dir, filename, resp)
    if type(filename) ~= "string"
        or not filename:match("^[%w%-_%.]+%.json$")
        or filename:find("%.%.", 1, true) then
        M.error_resp(resp, 400, "invalid filename")
        return
    end
    local af = io.open(archive_dir .. "/" .. filename, "r")
    if not af then
        M.error_resp(resp, 404, "archive not found")
        return
    end
    local content = af:read("*a")
    af:close()
    if not content or not content:match("^%s*%[") then
        M.error_resp(resp, 400, "archive not a message array")
        return
    end
    resp:addheader("Content-Type", "application/json; charset=UTF-8")
    -- Splice raw JSON array to avoid a decode+encode round-trip.
    resp:reply(200, "OK", '{"ok":true,"filename":' .. json.encode(filename)
        .. ',"messages":' .. content .. '}')
end

function M.valid_slug(slug)
    if not slug or #slug == 0 or #slug > 128 then return false end
    return slug:match("^[a-zA-Z0-9][a-zA-Z0-9_%-]*$") ~= nil
end

function M.safe_path(path)
    if not path or path == "" then return nil end
    if path:find("%.%./") or path:find("/%.%.") or path == ".." then return nil end
    if path:sub(1, 1) == "/" then return nil end
    return path
end

function M.ensure_dir(path)
    local attr = lfs.attributes(path)
    if not attr then
        lfs.mkdir(path)
    end
end

function M.ensure_shared(ubase, slug)
    M.ensure_dir(ubase .. "/.shared")
    M.ensure_dir(ubase .. "/.shared/.skills")
    local local_skills = ubase .. "/" .. slug .. "/.skills"
    local local_link = lfs.symlinkattributes and lfs.symlinkattributes(local_skills)
    if local_link and local_link.mode == "link" then
        os.remove(local_skills)
    end
    M.ensure_dir(local_skills)
    local shared_link = ubase .. "/" .. slug .. "/.shared"
    if not lfs.attributes(shared_link) then
        lfs.link("../.shared", shared_link, true)
    end
end

function M.ensure_parent_dirs(filepath)
    if not filepath or filepath == "" then return end
    local is_abs = filepath:sub(1, 1) == "/"
    local parts = {}
    for part in filepath:gmatch("([^/]+)") do
        table.insert(parts, part)
    end
    if #parts <= 1 then return end
    table.remove(parts)
    -- Preserve absolute paths: start from "" so first join yields "/root", not "root".
    local current = is_abs and "" or nil
    for _, part in ipairs(parts) do
        if current == nil then
            current = part
        else
            current = current .. "/" .. part
        end
        M.ensure_dir(current)
    end
end

function M.rmdir_recursive(path)
    -- Prefer symlinkattributes so a directory symlink is removed as a link,
    -- never walked into (would wipe host targets of linked dirs).
    local sattr = lfs.symlinkattributes(path)
    if sattr and sattr.mode == "link" then
        os.remove(path)
        return
    end
    local attr = lfs.attributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                M.rmdir_recursive(path .. "/" .. name)
            end
        end
        os.remove(path)
    else
        os.remove(path)
    end
end

function M.generate_uuid()
    local parts = {}
    for i = 1, 32 do
        parts[i] = string.format("%02x", math.random(0, 255))
    end
    return table.concat(parts)
end

function M.hash_password(password, salt)
    return md5.new():update(salt .. password .. salt):digest()
end

function M.get_site_routes_service()
    local service = require "service"
    return service.get("site_routes")
end

function M.get_maintenance_service()
    local service = require "service"
    return service.get("maintenance")
end

function M.is_maintenance_active()
    local maint = M.get_maintenance_service()
    return maint and maint.is_active()
end

function M.get_maint_token(req)
    if not req.headers then return nil end
    local cookie = req.headers["Cookie"] or req.headers["cookie"] or ""
    return cookie:match("luan_maint_token=([^;]+)")
end

function M.check_maint_auth(req)
    local maint = M.get_maintenance_service()
    if not maint then return false end
    local token = M.get_maint_token(req)
    return token and maint.check_token(token)
end

function M.get_token_from_request(req)
    if not req.headers then return nil end
    local auth = req.headers["Authorization"] or req.headers["authorization"]
    if auth then
        local token = auth:match("^Bearer%s+(.+)$")
        if token then return token end
    end
    local api_key = req.headers["X-Api-Key"] or req.headers["x-api-key"]
    if api_key and api_key ~= "" then return api_key end
    -- HTTP Basic Auth: GitHub PAT convention — ignore username, password = token.
    -- Accepts `curl -u :token …` or `curl -u anyname:token …`.
    if auth then
        local b64 = auth:match("^Basic%s+(.+)$")
        if b64 then
            local ok, decoded = pcall(require("base64").decode, b64)
            if ok and decoded then
                -- decoded is "user:pass"; drop user, take pass.
                local pass = decoded:match("^[^:]*:(.*)$")
                if pass and pass ~= "" then return pass end
            end
        end
    end
    local cookie = req.headers["Cookie"] or req.headers["cookie"]
    if cookie then
        -- Port-scoped cookie first, then legacy bare name.
        local token = cookie:match(M.session_cookie_name() .. "=([^;]+)")
        if not token then
            token = cookie:match(M.legacy_session_cookie_name() .. "=([^;]+)")
        end
        if token then return token end
    end
    return nil
end

function M.resolve_command(command)
    if command:find("/", 1, true) then
        return command
    end
    local search = {}
    local env_path = os.getenv("PATH") or ""
    for p in env_path:gmatch("[^:]+") do table.insert(search, p) end
    for _, p in ipairs({"/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"}) do
        local seen = false
        for _, s in ipairs(search) do if s == p then seen = true; break end end
        if not seen then table.insert(search, p) end
    end
    for _, dir in ipairs(search) do
        local full = dir .. "/" .. command
        local attr = lfs.attributes(full)
        if attr and attr.mode == "file" then
            return full
        end
    end
    return nil
end

function M.format_notifications(queue)
    local parts = {}
    for _, msg in ipairs(queue) do
        local meta = "slug=" .. (msg.slug or "unknown") .. ", type=" .. (msg.type or "notify")
        if msg.task_id then meta = meta .. ", task_id=" .. msg.task_id end
        local body = msg.summary or ""
        if msg.type == "task_complete" or msg.type == "task_error" then
            body = "Result: " .. body
        end
        table.insert(parts, meta .. "\n" .. body)
    end
    return "[task_notification]\n" .. table.concat(parts, "\n---\n")
end

function M.match_provider(p, sel)
    if sel.id and sel.id ~= "" and p.id == sel.id then return true end
    if (not sel.id or sel.id == "") and sel.name and p.name == sel.name then return true end
    return false
end

function M.sanitize_providers(providers, mark_global)
    local safe = {}
    -- Build name→provider index for group member resolution
    local by_name = {}
    for _, p in ipairs(providers or {}) do if p.name then by_name[p.name] = p end end
    for _, p in ipairs(providers or {}) do
        local ctx = p.context_length
        local mt = p.max_tokens
        local mi = p.max_items
        -- For provider_group without explicit values, take min from members
        if p.type == "provider_group" and (not ctx or not mt or not mi) then
            for _, mname in ipairs(p.providers or {}) do
                local m = by_name[mname]
                if m and not m.disabled then
                    local cl = tonumber(m.context_length)
                    if cl and cl > 0 then ctx = ctx and math.min(ctx, cl) or cl end
                    local mmt = tonumber(m.max_tokens)
                    if mmt and mmt > 0 then mt = mt and math.min(mt, mmt) or mmt end
                    local mmi = tonumber(m.max_items)
                    if mmi and mmi > 0 then mi = mi and math.min(mi, mmi) or mmi end
                end
            end
        end
        local entry = {
            id = p.id,
            name = p.name,
            type = p.type,
            model = p.model,
            deployments = p.deployments,
            context_length = ctx,
            max_tokens = mt,
            max_items = mi,
            disabled = p.disabled or nil,
            fail_count = p.fail_count or nil,
        }
        if type(p.modalities) == "table" then entry.modalities = p.modalities end
        if type(p.models) == "table" then entry.models = p.models end
        if type(p.custom_models) == "table" then entry.custom_models = p.custom_models end
        if mark_global then entry.global = true end
        table.insert(safe, entry)
    end
    return safe
end

function M.parse_api_path(path)
    local rest = path:match("^/_api/(.+)$")
    if not rest then return nil end

    if rest == "process_memory" then return "process_memory" end
    if rest == "lua_console" then return "lua_console" end
    if rest == "auth/register" then return "auth_register" end
    if rest == "auth/login" then return "auth_login" end
    if rest == "auth/logout" then return "auth_logout" end
    if rest == "auth/change-password" then return "auth_change_password" end
    if rest == "auth/root-info" then return "auth_root_info" end
    if rest == "auth/me" then return "auth_me" end
    if rest == "auth/status" then return "auth_status" end

    local user_id = rest:match("^users/(%d+)$")
    if user_id then return "user", user_id end
    if rest == "users" then return "users" end

    local slug = rest:match("^sites/([^/]+)/skills$")
    if slug then return "skills", slug end
    slug = rest:match("^sites/([^/]+)/execution%-access$")
    if slug then return "execution_access", slug end
    local ws, wid = rest:match("^sites/([^/]+)/widgets/(.+)/open$")
    if ws then return "widget_open", ws, url_decode(wid) end
    ws, wid = rest:match("^sites/([^/]+)/widgets/(.+)/event$")
    if ws then return "widget_event", ws, url_decode(wid) end
    slug = rest:match("^sites/([^/]+)/widgets/live$")
    if slug then return "widgets_live", slug end
    ws, wid = rest:match("^sites/([^/]+)/widgets/(.+)$")
    if ws then return "widget_item", ws, url_decode(wid) end
    slug = rest:match("^sites/([^/]+)/widgets$")
    if slug then return "widgets", slug end
    slug = rest:match("^sites/([^/]+)/tool%-process/kill$")
    if slug then return "tool_process_kill", slug end

    slug = rest:match("^sites/([^/]+)/process%-manager$")
    if slug then return "process_manager_list", slug end
    slug = rest:match("^sites/([^/]+)/process%-manager/kill$")
    if slug then return "process_manager_kill", slug end
    local process_slug, process_id = rest:match("^sites/([^/]+)/process/(%d+)/log/download$")
    if process_slug then return "process_log_download", process_slug, process_id end

    slug = rest:match("^sites/([^/]+)/chat/stop$")
    if slug then
        return "chat_stop", slug
    end

    slug = rest:match("^sites/([^/]+)/chat/tool_result$")
    if slug then
        return "chat_tool_result", slug
    end

    slug = rest:match("^sites/([^/]+)/exec_module$")
    if slug then
        return "exec_module", slug
    end

    -- CI / diagnostics: run one agent tool under the live HTTP event loop.
    slug = rest:match("^sites/([^/]+)/execute_tool$")
    if slug then
        return "execute_tool", slug
    end

    slug = rest:match("^sites/([^/]+)/chat$")
    if slug then
        return "chat", slug
    end

    -- Site agent memory: /sites/:slug/memory[/:id|/budget]
    local mem_slug, mem_id = rest:match("^sites/([^/]+)/memory/([^/]+)$")
    if mem_slug and mem_id then
        if mem_id == "budget" then
            return "site_memory_budget", mem_slug
        end
        return "site_memory_item", mem_slug, mem_id
    end
    slug = rest:match("^sites/([^/]+)/memory$")
    if slug then
        return "site_memory", slug
    end

    local slug2, job_id = rest:match("^sites/([^/]+)/cron/([^/]+)/run$")
    if slug2 then
        return "cron_run", slug2, job_id
    end

    slug = rest:match("^sites/([^/]+)/cron/logs$")
    if slug then
        return "cron_logs", slug
    end

    slug = rest:match("^sites/([^/]+)/logs$")
    if slug then
        return "site_logs", slug
    end

    -- %- : literal hyphen (bare "-" is a non-greedy quantifier in Lua patterns)
    local stats_slug, stats_model = rest:match("^sites/([^/]+)/agent%-stats/model/(.+)$")
    if stats_slug and stats_model then
        return "site_agent_stats_model", stats_slug, url_decode(stats_model)
    end
    slug = rest:match("^sites/([^/]+)/agent%-stats$")
    if slug then
        return "site_agent_stats", slug
    end

    slug2, job_id = rest:match("^sites/([^/]+)/cron/([^/]+)$")
    if slug2 then
        return "cron_job", slug2, job_id
    end

    slug = rest:match("^sites/([^/]+)/cron$")
    if slug then
        return "cron_jobs", slug
    end

    slug = rest:match("^sites/([^/]+)/files/(.+)/rename$")
    if slug then
        local _, file_path = rest:match("^sites/([^/]+)/files/(.+)/rename$")
        return "file_rename", slug, url_decode(file_path)
    end

    slug = rest:match("^sites/([^/]+)/files/(.+)/extract/preview$")
    if slug then
        local _, file_path = rest:match("^sites/([^/]+)/files/(.+)/extract/preview$")
        return "file_extract_preview", slug, url_decode(file_path)
    end

    slug = rest:match("^sites/([^/]+)/files/(.+)/extract$")
    if slug then
        local _, file_path = rest:match("^sites/([^/]+)/files/(.+)/extract$")
        return "file_extract", slug, url_decode(file_path)
    end

    slug = rest:match("^sites/([^/]+)/files/(.+)/realpath$")
    if slug then
        local _, file_path = rest:match("^sites/([^/]+)/files/(.+)/realpath$")
        return "file_realpath", slug, url_decode(file_path)
    end

    slug = rest:match("^sites/([^/]+)/database/compact$")
    if slug then return "database_compact", slug end
    slug = rest:match("^sites/([^/]+)/file%-history/clear$")
    if slug then return "file_history_clear", slug end
    slug = rest:match("^sites/([^/]+)/trash/clear$")
    if slug then return "trash_clear", slug end

    slug = rest:match("^sites/([^/]+)/files/(.+)/reveal$")
    if slug then
        local _, file_path = rest:match("^sites/([^/]+)/files/(.+)/reveal$")
        return "file_reveal", slug, url_decode(file_path)
    end

    slug = rest:match("^sites/([^/]+)/files/(.+)$")
    if slug then
        local _, file_path = rest:match("^sites/([^/]+)/files/(.+)$")
        return "file", slug, url_decode(file_path)
    end

    slug = rest:match("^sites/([^/]+)/shared/files$")
    if slug then
        return "shared_files", slug
    end

    slug = rest:match("^sites/([^/]+)/files$")
    if slug then
        return "files", slug
    end

    slug = rest:match("^sites/([^/]+)/download$")
    if slug then
        return "site_download", slug
    end

    if rest == "sites/upload" then
        return "site_upload"
    end

    if rest == "sites/clone" then
        return "sites_clone"
    end

    local clone_id = rest:match("^sites/clone/([^/]+)/cancel$")
    if clone_id then return "sites_clone_cancel", clone_id end
    clone_id = rest:match("^sites/clone/([^/]+)$")
    if clone_id then return "sites_clone_status", clone_id end

    if rest == "sites/reorder" then
        return "sites_reorder"
    end

    slug = rest:match("^sites/([^/]+)$")
    if slug then
        return "site", slug
    end

    if rest == "sites" then
        return "sites"
    end

    local trash_name = rest:match("^trash/([^/]+)/restore$")
    if trash_name then return "trash_restore", trash_name end
    trash_name = rest:match("^trash/([^/]+)$")
    if trash_name then return "trash_item", trash_name end
    if rest == "trash" then return "trash" end

    if rest == "shared/files" then
        return "shared_files"
    end
    if rest == "skills" then
        return "skills"
    end

    if rest == "caches" then return "caches" end
    if rest == "caches/clear" then return "caches_clear" end
    if rest == "config" then
        return "config"
    end
    local access_slug = rest:match("^slugs/([^/]+)/access$")
    if access_slug then return "slug_access", access_slug end
    if rest == "service-connections" then return "service_connections" end
    local service_connection_id = rest:match("^service%-connections/(%d+)/test$")
    if service_connection_id then return "service_connection_test", service_connection_id end
    service_connection_id = rest:match("^service%-connections/(%d+)$")
    if service_connection_id then return "service_connection", service_connection_id end
    if rest == "ui/config" then return "ui_config" end
    if rest == "config/providers" then return "config_providers" end
    if rest == "config/mcp-servers" then return "config_mcp_servers" end
    if rest == "config/benchmark" then return "benchmark" end
    local model_price_id = rest:match("^model%-prices/(%d+)$")
    if model_price_id then return "model_price", model_price_id end
    if rest == "model-prices/export" then return "model_prices_export" end
    if rest == "model-prices/import" then return "model_prices_import" end
    if rest == "model-prices/reset" then return "model_prices_reset" end
    if rest == "model-prices" then return "model_prices" end
    if rest == "llm-traces" then return "llm_traces" end
    local llm_trace_id = rest:match("^llm%-traces/(%d+)$")
    if llm_trace_id then return "llm_trace", llm_trace_id end
    if rest == "token-usage" then return "token_usage" end
    if rest == "my-usage" then return "my_usage" end
    if rest == "instruction-usage" then return "instruction_usage" end
    local slug_usage_uid = rest:match("^slug%-usage/(%d+)$")
    if slug_usage_uid then return "slug_usage", slug_usage_uid end
    if rest == "func-tracker" then return "func_tracker" end
    if rest == "lua-memory" then return "lua_memory" end
    if rest == "func-tracker/gc" then return "func_tracker_gc" end
    if rest == "user/prefs" then return "user_prefs" end
    if rest == "user/chat-provider" then return "user_chat_provider" end
    if rest == "user/quick-replies" then return "user_quick_replies" end
    if rest == "tokens" then return "api_tokens" end
    local token_id = rest:match("^tokens/(%d+)$")
    if token_id then return "api_token_item", token_id end
    if rest == "config/ssl-ca" then return "config_ssl_ca" end
    if rest == "config/test-global-http-proxy" then return "config_test_global_http_proxy" end
    if rest == "config/test-provider" then return "test_provider" end
    if rest == "config/test-mcp-server" then return "test_mcp_server" end
    if rest == "config/restart-mcp-server" then return "restart_mcp_server" end
    if rest == "config/fetch-models" then return "fetch_models" end
    if rest == "copilot/device_code" then return "copilot_device_code" end
    if rest == "copilot/poll" then return "copilot_poll" end
    if rest == "copilot/status" then return "copilot_status" end
    if rest == "copilot/quota" then return "copilot_quota" end
    if rest == "copilot/logout" then return "copilot_logout" end
    if rest == "copilot/discard" then return "copilot_discard" end

    if rest == "backup" then return "backup" end
    if rest == "restore" then return "restore" end

    -- Root-only active process observe/terminate (in-memory registry).
    if rest == "processes" then return "global_process_list" end
    local global_id = rest:match("^processes/([^/]+)$")
    if global_id then return "global_process_get", global_id end
    global_id = rest:match("^processes/([^/]+)/log$")
    if global_id then return "global_process_log", global_id end
    global_id = rest:match("^processes/([^/]+)/kill$")
    if global_id then return "global_process_kill", global_id end
    if rest == "process-manager" then return "process_manager_list" end
    if rest == "process-manager/kill" then return "process_manager_kill" end

    -- Remote hands / proxy slug bind (device-code). Paths use literal hyphens in equality checks.
    if rest == "remote-hands/bind/request" then return "rh_bind_request" end
    if rest == "remote-hands/bind/approve" then return "rh_bind_approve" end
    if rest == "remote-hands/bind/poll" then return "rh_bind_poll" end
    if rest == "remote-hands/bind/peek" then return "rh_bind_peek" end
    if rest == "remote-hands/unbind" then return "rh_unbind" end
    if rest == "remote-hands/unbind-device" then return "rh_unbind_device" end
    if rest == "remote-hands/token/rotate" then return "rh_token_rotate" end
    if rest == "remote-hands/status" then return "rh_status" end
    if rest == "remote-hands/worker/start" then return "rh_worker_start" end
    if rest == "remote-hands/worker/stop" then return "rh_worker_stop" end
    if rest == "remote-hands/worker/status" then return "rh_worker_status" end
    -- Local backend relay (browser same-origin): server-to-server call to remote bind endpoints.
    if rest == "remote-hands/client/bind/request" then return "rh_client_bind_request" end
    if rest == "remote-hands/client/bind/poll" then return "rh_client_bind_poll" end
    if rest == "remote-hands/client/unbind" then return "rh_client_unbind" end

    if rest == "workspace-agent/workspace" then return "ws_agent_workspace" end
    if rest == "workspace-agent/background" then return "ws_agent_background" end
    if rest:match("^workspace%-agent/assets/") then return "ws_agent_assets" end
    -- Cross-site widget catalog for workspace Library
    if rest == "workspace-agent/widget-catalog" then return "ws_agent_widget_catalog" end
    -- Persistent workspace-agent widgets (UI seed for canvas placements)
    local ws_widget_id = rest:match("^workspace%-agent/widgets/(.+)$")
    if ws_widget_id then return "ws_agent_widget", url_decode(ws_widget_id) end
    if rest == "workspace-agent/widgets" then return "ws_agent_widgets" end
    -- Site widget browser: GET /widgets?slug=, /widgets/live?slug=, /widgets/:slug/:id
    -- POST /widgets/:slug/:id/open (mount+patch), /widgets/:slug/:id/event (ui_event_batch)
    if rest == "widgets" then return "widgets" end
    if rest == "widgets/live" then return "widgets_live" end
    local wslug_open, wid_open = rest:match("^widgets/([^/]+)/(.+)/open$")
    if wslug_open then return "widget_open", wslug_open, url_decode(wid_open) end
    local wslug_ev, wid_ev = rest:match("^widgets/([^/]+)/(.+)/event$")
    if wslug_ev then return "widget_event", wslug_ev, url_decode(wid_ev) end
    local wslug, wid = rest:match("^widgets/([^/]+)/(.+)$")
    if wslug then return "widget_item", wslug, url_decode(wid) end
    -- Chat unified under sites/__workspace_agent__/chat (no workspace-agent/chat dual route).
    if rest == "workspace-agent/memory/budget" then return "ws_memory_budget" end
    local ws_mem_id = rest:match("^workspace%-agent/memory/([^/]+)$")
    if ws_mem_id then return "ws_memory_item", ws_mem_id end
    if rest == "workspace-agent/memory" then return "ws_memory" end

    -- IM bridge (Settings Messaging + channel webhooks). Literal hyphens in equality checks.
    if rest == "im/bindings" then return "im_bindings" end
    if rest == "im/bindings/code" then return "im_bind_code" end
    if rest == "im/bindings/complete" then return "im_bind_complete" end
    if rest == "im/bindings/link" then return "im_bind_link" end
    if rest == "im/bindings/revoke" then return "im_bind_revoke" end
    if rest == "im/bindings/target" then return "im_bind_target" end
    if rest == "im/accounts" then return "im_accounts" end
    local im_acct = rest:match("^im/accounts/(.+)$")
    if im_acct then return "im_account_item", url_decode(im_acct) end
    if rest == "im/status" then return "im_status" end
    if rest == "im/weixin/login/start" then return "im_weixin_login_start" end
    if rest == "im/weixin/login/status" then return "im_weixin_login_status" end
    if rest == "im/telegram/set-webhook" then return "im_telegram_set_webhook" end
    if rest == "im/telegram/webhook-info" then return "im_telegram_webhook_info" end
    if rest == "im/telegram/start-poll" then return "im_telegram_start_poll" end
    local im_tg_hook = rest:match("^im/telegram/webhook/(.+)$")
    if im_tg_hook then return "im_telegram_webhook", url_decode(im_tg_hook) end

    if rest == "maintenance/status" then return "maint_status" end
    if rest == "maintenance/enter" then return "maint_enter" end
    if rest == "maintenance/leave" then return "maint_leave" end
    if rest == "maintenance/backup" then return "maint_backup" end
    if rest == "maintenance/restore" then return "maint_restore" end
    if rest == "maintenance/db/switch" then return "maint_db_switch" end

    return nil
end

return M
