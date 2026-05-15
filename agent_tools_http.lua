-- agent_tools_http.lua: http_request handler (split from agent_tools.execute_tool).

local json = require "fan.json"
local http = require "http_compat"
local idn = require "idn"
local utf8u = require "utf8_util"
local sanitize_utf8 = utf8u.sanitize_utf8
local is_valid_utf8 = utf8u.is_valid_utf8

-- ssl_verify is per-request; omitted defaults to false for compatibility.

local DEFAULT_TOOL_RESULT_INLINE = 4096
local HTTP_ERROR_INLINE_LIMIT = 512

local M = {}

-- http_request: 2xx keeps normal tool inline budget; anything else uses a small
-- cap so error HTML/bodies do not burn context_length/3.
local function http_request_inline_limit(status, base_limit)
    local limit = tonumber(base_limit) or DEFAULT_TOOL_RESULT_INLINE
    if limit < 1 then limit = DEFAULT_TOOL_RESULT_INLINE end
    local code = tonumber(status)
    if code and code >= 200 and code < 300 then
        return limit
    end
    if limit < HTTP_ERROR_INLINE_LIMIT then
        return limit
    end
    return HTTP_ERROR_INLINE_LIMIT
end

local function convert_to_utf8(s, charset)
    if not s then return "" end
    if not charset or charset == "" or charset:lower():match("^utf%-?8$") then
        return sanitize_utf8(s)
    end
    charset = charset:upper()
    local iconv = require "iconv"
    local cd = iconv.new("UTF-8//IGNORE", charset)
    if not cd then return sanitize_utf8(s) end
    return cd:iconv(s) or sanitize_utf8(s)
end

local function detect_charset(headers, body)
    local is_html = false
    if headers then
        for k, v in pairs(headers) do
            if k:lower() == "content-type" and type(v) == "string" then
                local cs = v:match("[Cc][Hh][Aa][Rr][Ss][Ee][Tt]%s*=%s*([%w%-_]+)")
                if cs then return cs end
                if v:lower():find("text/html") then is_html = true end
            end
        end
    end
    if is_html and body and #body > 0 then
        local head = body:sub(1, 4096)
        local meta_cs = head:match('<meta[^>]+charset%s*=%s*"?([%w%-_]+)')
            or head:match("<meta[^>]+charset%s*=%s*'?([%w%-_]+)")
        if meta_cs then return meta_cs end
    end
    return nil
end

local function is_binary(data)
    if not data or #data == 0 then return false end
    return data:sub(1, 8192):find("\0") ~= nil
end

--- Extract lowercased Content-Type (without parameters) from headers table.
local function get_content_type(headers)
    if type(headers) ~= "table" then return nil end
    for k, v in pairs(headers) do
        if type(k) == "string" and type(v) == "string" and k:lower() == "content-type" then
            local ct = v:match("^%s*([^;%s]+)")
            if ct then return ct:lower() end
            return nil
        end
    end
    return nil
end

-- Textual Content-Type allowlist. Anything not matching is treated as
-- opaque bytes: no iconv, no sanitize; body is either returned as-is
-- (when already valid UTF-8) or spilled to tmp/.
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

--- Decide whether the response body should be transcoded to UTF-8.
-- Returns true for text/* and known textual application types (plus
-- RFC 6838 structured suffixes +json/+xml/+yaml). Returns false for
-- image/audio/video/binary application types, unknown types, and when
-- Content-Type is missing entirely (conservative default).
local function should_transcode(ct)
    if not ct then return false end
    if ct:sub(1, 5) == "text/" then return true end
    if TEXT_TYPE_EXACT[ct] then return true end
    -- RFC 6838 structured syntax suffixes.
    if ct:match("%+json$") or ct:match("%+xml$") or ct:match("%+yaml$") or ct:match("%+text$") then
        return true
    end
    return false
end

--- Spill response to tmp/ with header/body split.
-- body: raw bytes (binary or text, saved as-is). meta: JSON-serializable table.
-- Returns pointer table for the agent, or nil on write failure.
local function spill_http_response(base, resp_body, meta)
    if type(base) ~= "string" or base == "" then return nil end
    local fs = require "fs_utils"
    local tmp_dir = fs.ensure_tmp_dir(base) or (base .. "/tmp")
    local stem = "http_" .. tostring(os.time()) .. "_" .. tostring(math.random(99999))
    local body_filename = stem .. ".body"
    local meta_filename = stem .. ".json"

    -- Write raw body (binary-safe, complete content)
    local bf = io.open(tmp_dir .. "/" .. body_filename, "wb")
    if not bf then return nil end
    bf:write(resp_body)
    bf:close()

    -- Write meta JSON (status, headers, redirects — no body)
    local mf = io.open(tmp_dir .. "/" .. meta_filename, "wb")
    if mf then
        local ok_enc, encoded = pcall(json.encode, meta)
        if ok_enc then mf:write(encoded) end
        mf:close()
    end

    return {
        type = "path",
        body_path = "tmp/" .. body_filename,
        meta_path = "tmp/" .. meta_filename,
        body_size = #resp_body,
        status = meta.status,
    }
end

local function headers_map_to_lines(headers)
    local out = json.array()
    if type(headers) ~= "table" then return out end
    for k, v in pairs(headers) do
        if type(k) == "string" and type(v) == "string" then
            table.insert(out, k .. ": " .. v)
        end
    end
    return out
end

local function parse_curlimp_headers(raw)
    local out = json.object()
    if type(raw) ~= "string" or raw == "" then return out, false end
    local normalized = raw:gsub("\r\n", "\n")
    local last = nil
    for block in (normalized .. "\n\n"):gmatch("(.-)\n\n") do
        if block:match("%S") then last = block end
    end
    if not last then return out, false end
    local has = false
    for line in (last .. "\n"):gmatch("([^\n]*)\n") do
        local k, v = line:match("^([^:]+):%s*(.*)$")
        if k and v then
            out[k] = v
            has = true
        end
    end
    return out, has
end

local function first_fingerprint_arg(args)
    local keys = {"fingerprint", "impersonate", "target"}
    for _, key in ipairs(keys) do
        local value = args[key]
        if type(value) == "string" then
            if not value:match("^%s*$") then return value end
        elseif value ~= nil then
            return value
        end
    end
    return nil
end

--- Shared ctx fields:
--   err, encode_and_maybe_spill, slug, opts, base, inline_limit
function M.http_request(ctx, args)
    local err = ctx.err
    local encode_and_maybe_spill = ctx.encode_and_maybe_spill
    local slug = ctx.slug
    local opts = ctx.opts
    local base = ctx.base
    local inline_limit = ctx.inline_limit

    local url = args.url
    if not url or url == "" then return err("url required") end
    local ssl_verify = args.ssl_verify
    if ssl_verify == nil then
        ssl_verify = false
    elseif type(ssl_verify) ~= "boolean" then
        return err("ssl_verify must be a boolean")
    end
    local is_local = url:sub(1, 1) == "/" or url:match("^http://127%.0%.0%.1")
    if url:sub(1, 1) == "/" then
        local port = os.getenv("SERVICE_PORT") or "8080"
        url = "http://127.0.0.1:" .. port .. url
    end
    local normalized_url, normalize_err = idn.normalize_url(url)
    if not normalized_url then return err("invalid URL hostname: " .. tostring(normalize_err)) end
    url = normalized_url
    local method = (args.method or "GET"):upper()
    local req_headers = (type(args.headers) == "table") and args.headers or {}
    local methods = {GET = http.get, POST = http.post, PUT = http.put, DELETE = http.delete, HEAD = http.head}
    local fn = methods[method]
    if not fn then return err("unsupported method: " .. method) end
    local flat_headers = {["Accept-Charset"] = "utf-8"}
    if is_local then
        -- Inject internal token for local requests so they bypass login
        if opts.user_id then
            local svc = (function()
                local ok2, service = pcall(require, "service")
                if not ok2 then return nil end
                return service.get("site_routes")
            end)()
            if svc and svc.get_internal_secret then
                flat_headers["X-Internal-Token"] = tostring(opts.user_id) .. ":" .. svc.get_internal_secret()
            end
        end
        -- Also inject cookie for same-slug requests (backward compat).
        -- Port-scoped name so the session belongs to this service's port.
        if opts.user_token and not req_headers["Cookie"] and not req_headers["cookie"] then
            local req_path = url:match("^https?://[^/]+(/.*)$") or "/"
            local slug_prefix = "/" .. slug .. "/"
            if req_path:sub(1, #slug_prefix) == slug_prefix or req_path == "/" .. slug then
                local H2 = require "api_helpers"
                flat_headers["Cookie"] = H2.session_cookie_name() .. "=" .. opts.user_token
            end
        end
    end
    for k, v in pairs(req_headers) do
        if type(k) == "string" and type(v) == "string" then flat_headers[k] = v end
    end
    local follow = args.follow_redirects or false
    local max_redir = args.max_redirects or 5
    local redirects = json.array()
    local current_url = url

    local fingerprint = first_fingerprint_arg(args)
    if fingerprint ~= nil and type(fingerprint) ~= "string" then return err("fingerprint must be a string") end
    if fingerprint == "chrome-latest" then fingerprint = "chrome150" end
    local curlimp_mod = nil
    if fingerprint then
        local ok_ci, ci = pcall(require, "curlimp_facade")
        if not ok_ci or not ci or type(ci.request) ~= "function" then
            return err("curlimp not available")
        end
        curlimp_mod = ci
        -- curlimp follows redirects internally; avoid the fan.http manual redirect loop.
        max_redir = 0
    end

    local max_timeout = tonumber(ctx.tool_timeout) or 290
    local timeout = tonumber(args.timeout) or 60
    if timeout < 1 then timeout = 1 end
    if timeout > max_timeout then timeout = max_timeout end

    for i = 1, max_redir + 1 do
        local r
        local code
        local location = nil
        if curlimp_mod then
            local ci_args = {
                url = current_url,
                method = method,
                headers = flat_headers,
                timeout = timeout,
                fingerprint = fingerprint,
                target = fingerprint,
                ssl_verify = ssl_verify,
                verify = ssl_verify,
            }
            local proxy_opts, proxy_err = require("global_http_proxy").apply_http_options(ci_args, "curlimp")
            if not proxy_opts then return err(tostring(proxy_err or "HTTP proxy request failed")) end
            ci_args = proxy_opts
            if ci_args.proxytunnel ~= nil then ci_args.proxytunnel = ci_args.proxytunnel ~= 0 and ci_args.proxytunnel ~= false end
            if args.body and (method == "POST" or method == "PUT") and i == 1 then ci_args.body = args.body end
            local ci_resp, ci_err = curlimp_mod.request(ci_args)
            if not ci_resp then
                return err(tostring(ci_err or "curlimp request failed"))
            end
            if type(ci_resp) ~= "table" then return err("curlimp request returned invalid response") end
            local resp_headers = type(ci_resp.headers) == "table" and ci_resp.headers or nil
            if not resp_headers then
                local parsed, has_ci_headers = parse_curlimp_headers(ci_resp.headers)
                resp_headers = has_ci_headers and parsed or nil
            end
            r = {
                responseCode = ci_resp.responseCode or ci_resp.status,
                headers = resp_headers,
                body = ci_resp.body or "",
                total_time = ci_resp.total_time,
            }
        else
            local req_opts = {url = current_url, headers = flat_headers, timeout = timeout, cookiejar = "/dev/null", ssl_verifypeer = ssl_verify and 1 or 0, ssl_verifyhost = ssl_verify and 2 or 0}
            if args.body and (method == "POST" or method == "PUT") and i == 1 then req_opts.body = args.body end
            r = fn(req_opts)
        end
        code = r.responseCode
        if r.headers then
            for k, v in pairs(r.headers) do
                if type(k) == "string" and k:lower() == "location" then location = v; break end
            end
        end

        if follow and code and code >= 300 and code < 400 and location then
            table.insert(redirects, {status = code, url = current_url, location = location})
            if location:sub(1, 1) == "/" then
                local port = os.getenv("SERVICE_PORT") or "8080"
                location = "http://127.0.0.1:" .. port .. location
            end
            local normalized_location, location_err = idn.normalize_url(location)
            if not normalized_location then
                return err("invalid redirect URL hostname: " .. tostring(location_err))
            end
            current_url = normalized_location
            fn = methods["GET"]
        else
            local resp_body = r.body or ""
            -- Decompress gzip/deflate content-encoding
            if r.headers and #resp_body > 0 then
                local ce
                for k, v in pairs(r.headers) do
                    if type(k) == "string" and k:lower() == "content-encoding" then ce = v:lower(); break end
                end
                if ce == "gzip" then
                    local zlib_mod = require "zlib"
                    local ok_d, decoded = pcall(zlib_mod.decompress, resp_body, 31)
                    if ok_d and decoded then resp_body = decoded end
                elseif ce == "deflate" then
                    local zlib_mod = require "zlib"
                    local ok_d, decoded = pcall(zlib_mod.decompress, resp_body, -15)
                    if ok_d and decoded then resp_body = decoded end
                end
            end

            -- Build response headers table
            local resp_headers = json.object()
            local has_headers = false
            if r.headers then
                for k, v in pairs(r.headers) do
                    if type(k) == "string" and type(v) == "string" then
                        resp_headers[k] = v
                        has_headers = true
                    end
                end
            end

            -- Determine transcoding policy for this response.
            local ct = get_content_type(r.headers)
            local no_convert = args.no_charset_convert == true
            local transcode = (not no_convert) and should_transcode(ct)

            -- Determine if body is binary or exceeds inline budget.
            local binary = is_binary(resp_body)
            local http_limit = http_request_inline_limit(code, inline_limit)

            -- Bodies we cannot transcode (opaque CT or explicit no_charset_convert)
            -- must be valid UTF-8 to survive JSON encode. Otherwise spill.
            local force_spill_reason = nil
            if not binary and #resp_body > 0 and not transcode then
                if not is_valid_utf8(resp_body) then
                    if no_convert then
                        force_spill_reason = "no-charset-convert-forced"
                    else
                        force_spill_reason = "content-type-not-text"
                    end
                end
            end

            if binary or force_spill_reason or #resp_body > http_limit then
                -- Spill: save raw body + meta separately to tmp/.
                local meta = {status = code}
                if fingerprint then
                    meta.transport = "curlimp"
                    meta.fingerprint = fingerprint
                    if r.total_time then meta.total_time = r.total_time end
                end
                if has_headers then meta.headers = resp_headers end
                if location then meta.location = location end
                if #redirects > 0 then meta.redirects = redirects end
                if r.error then meta.error = r.error end
                if binary then meta.binary = true end
                if force_spill_reason then meta.reason = force_spill_reason end

                local pointer = spill_http_response(base, resp_body, meta)
                if pointer then
                    if fingerprint then
                        pointer.transport = "curlimp"
                        pointer.fingerprint = fingerprint
                    end
                    if force_spill_reason then
                        pointer.reason = force_spill_reason
                    end
                    if binary then
                        pointer.hint = "Binary response saved to body_path. Use exec_lua with io.open to process."
                    elseif force_spill_reason == "no-charset-convert-forced" then
                        pointer.hint = "Raw body saved to body_path (no_charset_convert=true and body is not valid UTF-8). Use exec_lua with io.open to process."
                    elseif force_spill_reason == "content-type-not-text" then
                        pointer.hint = "Non-text Content-Type with non-UTF-8 body saved to body_path. Use exec_lua with io.open to process."
                    else
                        pointer.hint = "Response body saved to body_path. Use read_file to view content."
                    end
                    local ok_enc, encoded = pcall(json.encode, pointer)
                    if ok_enc then return encoded end
                end
                -- Fallback: if spill failed, continue to inline path (may truncate via encode_and_maybe_spill).
            end

            -- Inline path.
            local result = {status = code}
            if r.error then
                result.error = r.error
                result.hint = "For complex HTTP requests (custom encoding, binary data, non-UTF-8), use exec_module instead."
            end
            result.type = "data"
            if fingerprint then
                result.transport = "curlimp"
                result.fingerprint = fingerprint
                if r.total_time then result.total_time = r.total_time end
            end
            if transcode then
                -- Textual CT: run detect_charset + iconv/sanitize as before.
                local charset = detect_charset(r.headers, resp_body)
                result.body = convert_to_utf8(resp_body, charset)
            else
                -- Opaque CT or no_charset_convert=true: body is either valid
                -- UTF-8 (inline as-is) or already spilled above.
                result.body = resp_body
            end
            if location then result.location = location end
            if #redirects > 0 then result.redirects = redirects end
            if has_headers then result.headers = resp_headers end
            return encode_and_maybe_spill(result, base, "http", nil, http_limit, {
                status = code,
            })
        end
    end
    return encode_and_maybe_spill({
        error = "too many redirects",
        redirects = redirects,
        hint = "For complex HTTP requests, use exec_module instead.",
    }, base, "http", nil, http_request_inline_limit(nil, inline_limit))
end

return M
