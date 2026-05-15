-- Isolated regression coverage for cache adapters; all network and filesystem effects are mocked.
local json = require "fan.json"

local function repo_root()
    if WORKDIR and WORKDIR ~= "" then return WORKDIR:gsub("/*$", "/") end
    local source = debug.getinfo(1, "S").source
    local file = source:sub(1, 1) == "@" and source:sub(2) or source
    local root = file:match("^(.*)/luan/tests/[^/]+$")
    if root then return root .. "/runtime/" end
    if file:match("^tests/") then return "../runtime/" end
    error("cannot locate runtime from test source: " .. tostring(file))
end

local function load_isolated(path, require_map, extra_globals)
    local env = {}
    for key, value in pairs(extra_globals or {}) do env[key] = value end
    env.require = function(name)
        local value = require_map[name]
        if value == nil then error("unexpected isolated require: " .. tostring(name), 2) end
        return value
    end
    setmetatable(env, {__index = _G})

    local chunk, err
    if _VERSION == "Lua 5.1" then
        chunk, err = loadfile(path)
        if chunk then setfenv(chunk, env) end
    else
        chunk, err = loadfile(path, "t", env)
    end
    assert(chunk, err)
    return chunk()
end

local function fake_md5()
    return {
        new = function()
            local value = ""
            local digest = {}
            function digest:update(part) value = value .. (part or ""); return digest end
            function digest:digest_raw() return value end
            function digest:digest() return value end
            return digest
        end,
    }
end

return function()
    local root = repo_root()
    local checks = 0
    local function check(name, condition)
        assert(condition, "FAIL " .. name)
        checks = checks + 1
        print("PASS " .. name)
    end

    local function new_manager(clock)
        return load_isolated(root .. "cache_manager.lua", {
            ["fan.json"] = json,
        }, clock and {os = {time = clock}} or nil)
    end

    -- Static files retain compressed output only; filesystem and compression are isolated.
    local manager = new_manager()
    local file_data = {
        ["/mock-web/alpha.txt"] = "alpha static payload",
        ["/mock-web/beta.txt"] = "beta static payload",
    }
    local reads, gzip_calls, gzip_failure = 0, 0, false
    local fake_fan = {
        posix = {
            stat = function(path)
                if path == "/mock-web" then return {mode = "directory", size = 0, mtime = 1} end
                if file_data[path] then return {mode = "file", size = #file_data[path], mtime = 1} end
            end,
            readdir = function() return {"alpha.txt", "beta.txt", '<unsafe>.txt'} end,
        },
        crypto = {md5 = function(body) return "etag:" .. body end},
        zlib = {gzip_compress = function(body)
            gzip_calls = gzip_calls + 1
            if gzip_failure then error("compression failed") end
            return "mock-gzip:" .. body
        end},
    }
    local fake_io = {
        open = function(path, mode)
            assert(mode == "rb", "webfile must read binary bytes")
            local body = file_data[path]
            if not body then return nil end
            return {read = function() reads = reads + 1; return body end, close = function() end}
        end,
    }
    local lru = load_isolated(root .. "lru.lua", {})
    local webfile = load_isolated(root .. "webfile.lua", {
        fan = fake_fan, lru = lru, mimetypes = {txt = "text/plain; charset=utf-8"},
        config = {webroot = "/mock-web", directory_index = "index.html"}, cache_manager = manager,
    }, {io = fake_io})
    local items = manager.snapshot().items
    check("static registry retains gzip only", #items == 1 and items[1].id == "webfile.gzip_cache"
        and items[1].count == 0 and webfile.stats().body_cache == nil)
    local function request(path, encoding, validator, method)
        local headers = {}
        if encoding then headers["Accept-Encoding"] = encoding end
        if validator then headers["If-None-Match"] = validator end
        local response = {headers = {}, chunks = {}}
        function response:addheader(name, value) self.headers[name] = value end
        function response:reply(status, reason, body)
            self.status, self.reason, self.body = status, reason, body; return self
        end
        function response:reply_start(status, reason) self.status, self.reason = status, reason end
        function response:reply_chunk(body) self.chunks[#self.chunks + 1] = body end
        function response:reply_end() return self end
        webfile.web({path = path, method = method or "GET", headers = headers}, response)
        return response
    end
    local identity = request("/alpha.txt")
    check("identity serves current bytes and MIME", identity.status == 200
        and identity.body == file_data["/mock-web/alpha.txt"]
        and identity.headers["Content-Encoding"] == nil
        and identity.headers["Content-Type"] == "text/plain; charset=utf-8")
    request("/alpha.txt")
    check("identity does not retain source body", reads == 2 and webfile.stats().gzip_cache.size == 0)
    local zipped = request("/alpha.txt", "gzip")
    check("gzip serves encoded bytes and length", zipped.body == "mock-gzip:" .. identity.body
        and zipped.headers["Content-Encoding"] == "gzip" and zipped.headers["Content-Length"] == #zipped.body)
    check("gzip reuses compression but rereads source", request("/alpha.txt", "gzip").body == zipped.body
        and gzip_calls == 1 and reads == 4)
    check("unversioned resources revalidate with Vary", zipped.headers["Cache-Control"] == "no-cache"
        and zipped.headers.Vary == "Accept-Encoding" and zipped.headers.ETag == identity.headers.ETag)
    file_data["/mock-web/alpha.txt"] = "ALPHA static payload"
    local changed = request("/alpha.txt", "gzip", zipped.headers.ETag)
    check("same size and mtime mutation invalidates gzip and ETag", changed.status == 200
        and changed.body == "mock-gzip:ALPHA static payload" and gzip_calls == 2
        and changed.headers.ETag ~= zipped.headers.ETag)
    local fresh = request("/alpha.txt", nil, changed.headers.ETag)
    check("current weak validator returns empty 304", fresh.status == 304 and fresh.body == ""
        and fresh.headers.Vary == "Accept-Encoding")
    check("validator list and wildcard supported", request("/alpha.txt", nil, '"other", ' .. changed.headers.ETag).status == 304
        and request("/alpha.txt", nil, "*").status == 304)
    local head = request("/alpha.txt", "gzip", nil, "HEAD")
    check("HEAD preserves GET representation headers", head.status == 200 and head.body == ""
        and head.headers["Content-Length"] == #changed.body and head.headers["Content-Encoding"] == "gzip")
    check("q zero and token boundaries disable gzip", request("/alpha.txt", "gzip;q=0, *;q=1").body == file_data["/mock-web/alpha.txt"]
        and request("/alpha.txt", "xgzip").headers["Content-Encoding"] == nil)
    check("wildcard accepts gzip", request("/alpha.txt", "*;q=0.5").headers["Content-Encoding"] == "gzip")
    check("unacceptable encodings return 406", request("/alpha.txt", "identity;q=0, gzip;q=0").status == 406
        and request("/alpha.txt", "*;q=0").status == 406)
    check("explicit gzip overrides wildcard rejection", request("/alpha.txt", "*;q=0, gzip;q=1").headers["Content-Encoding"] == "gzip")
    file_data["/mock-web/alpha.txt"] = nil
    check("deleted file never serves cached gzip or 304", request("/alpha.txt", "gzip", changed.headers.ETag).status == 404
        and webfile.stats().gzip_cache.size == 0)
    file_data["/mock-web/alpha.txt"] = "created after missing"
    check("creation after 404 is immediately visible", request("/alpha.txt").body == "created after missing")
    request("/alpha.txt", "gzip"); request("/beta.txt", "gzip")
    check("gzip shrink applies immediately", manager.configure({["webfile.gzip_cache"] = 1})
        and webfile.stats().gzip_cache.size == 1)
    manager.configure({["webfile.gzip_cache"] = 0})
    local before = gzip_calls
    request("/alpha.txt", "gzip"); request("/alpha.txt", "gzip")
    check("zero disables retention not compression", webfile.stats().gzip_cache.size == 0 and gzip_calls == before + 2)
    gzip_failure = true
    check("compression error falls back to identity", request("/alpha.txt", "gzip").body == file_data["/mock-web/alpha.txt"])
    check("compression failure respects forbidden identity", request("/alpha.txt", "gzip, identity;q=0").status == 406)
    gzip_failure = false
    manager.configure({["webfile.gzip_cache"] = 8}); request("/alpha.txt", "gzip")
    check("individual gzip clear preserves source", manager.clear("webfile.gzip_cache").ok
        and webfile.stats().gzip_cache.size == 0 and request("/alpha.txt").status == 200)
    request("/alpha.txt", "gzip")
    check("clear all preserves source", manager.clear("all").ok and webfile.stats().gzip_cache.size == 0
        and request("/alpha.txt").body == file_data["/mock-web/alpha.txt"])
    check("traversal and encoded separators rejected", request("/../alpha.txt").status == 400
        and request("/%00.txt").status == 400 and request("/%2Falpha.txt").status == 400)
    file_data["/mock-web/index.html"] = "index v1"
    local index = request("/")
    file_data["/mock-web/index.html"] = "index v2"
    check("directory index revalidates actual file", request("/", nil, index.headers.ETag).body == "index v2")
    file_data["/mock-web/index.html"] = nil
    local directory = request("/")
    local listing = directory.body
    check("directory listing escapes names and URLs", listing:find("&lt;unsafe&gt;.txt", 1, true)
        and listing:find("%3Cunsafe%3E.txt", 1, true) and not listing:find('<unsafe>', 1, true))
    local directory_head = request("/", nil, nil, "HEAD")
    check("directory HEAD matches GET representation length", directory_head.body == ""
        and directory_head.headers["Content-Length"] == #listing
        and directory.headers["Content-Length"] == #listing)
    check("directory rejects forbidden identity", request("/", "identity;q=0").status == 406)
    -- Exercise exact-fit byte accounting using a small isolated LRU budget.
    local tiny_manager = new_manager()
    local tiny_lru = {new = function(size) return lru.new(size, 4) end}
    local tiny_webfile = load_isolated(root .. "webfile.lua", {
        fan = fake_fan, lru = tiny_lru, mimetypes = {},
        config = {webroot = "/mock-web"}, cache_manager = tiny_manager,
    }, {io = fake_io})
    -- This fixture checks exact-fit accounting, not the 100 MiB bypass threshold.
    local original_compressor = fake_fan.zlib.gzip_compress
    fake_fan.zlib.gzip_compress = function() return "tiny" end
    local tiny_response = {headers = {}}
    function tiny_response:addheader(name, value) self.headers[name] = value end
    function tiny_response:reply(status, _, body) self.status, self.body = status, body; return self end
    tiny_webfile.web({path = "/alpha.txt", method = "GET", headers = {["Accept-Encoding"] = "gzip"}}, tiny_response)
    check("compressed byte budget permits exact-fit payload", tiny_response.body == "tiny" and tiny_webfile.stats().gzip_cache.size == 1)
    fake_fan.zlib.gzip_compress = original_compressor

    -- Responses upload adapter: isolated provider module, local HTTP mock only.
    local responses_manager = new_manager()
    local upload_requests = {}
    local fake_http = {
        post = function(options)
            assert(type(options) == "table" and options.url:match("^https://responses%.invalid/[%w]+/files$"),
                "unexpected HTTP request in Responses test")
            upload_requests[#upload_requests + 1] = options
            return {responseCode = 200, body = json.encode({id = "file-" .. #upload_requests})}
        end,
    }
    local fake_base64 = {decode = function(encoded) return "decoded:" .. encoded end}
    local request_options = {apply = function() end}
    local multimodal = {
        to_responses_content = function(parts)
            local out = json.array()
            for _, part in ipairs(parts) do
                if part.type == "file_ref" then
                    out[#out + 1] = {type = "input_file", file_id = part.file_id}
                elseif part.type == "document" then
                    out[#out + 1] = {type = "input_text", text = "document placeholder"}
                else
                    out[#out + 1] = part
                end
            end
            return out
        end,
    }
    local responses = load_isolated(root .. "providers/openai-responses.lua", {
        ["fan.json"] = json,
        ["providers.error_utils"] = {},
        ["providers.request_options"] = request_options,
        ["fan.http"] = fake_http,
        base64 = fake_base64,
        md5 = fake_md5(),
        cache_manager = responses_manager,
        multimodal = multimodal,
        ["providers.openai"] = {},
    })
    local pdf = "application/pdf"
    local docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    local function responses_build(auth, mime, url, data)
        return responses.build_request({
            ai_base_url = url or "https://responses.invalid/v1",
            ai_api_key = auth,
            ai_model = "cache-test-model",
            ai_max_tokens = 32,
        }, {{role = "user", content = {{type = "document", mime = mime, data = data or "same-b64-payload"}}}}, nil, false)
    end
    local _, first_headers, first_body = responses_build("auth-A", pdf)
    local _, repeat_headers, repeat_body = responses_build("auth-A", pdf)
    check("Responses same auth/MIME/content reuses uploaded file ID",
        #upload_requests == 1 and first_headers.Authorization == repeat_headers.Authorization
        and first_body.input[1].content[1].file_id == repeat_body.input[1].content[1].file_id)
    responses_build("auth-B", pdf)
    check("Responses upload cache isolates Authorization values", #upload_requests == 2
        and upload_requests[2].headers.Authorization == "Bearer auth-B")
    responses_build("auth-A", docx)
    check("Responses upload cache isolates MIME values", #upload_requests == 3
        and upload_requests[3].headers.Authorization == "Bearer auth-A"
        and upload_requests[3].body:find("Content-Type: " .. docx, 1, true) ~= nil)
    check("Responses cache is registered and reports file ID usage",
        responses_manager.snapshot().items[1].id == "responses.file_ids"
        and responses_manager.snapshot().items[1].count == 3)

    responses_build("auth-A", pdf, "https://responses.invalid/other")
    responses_build("auth-A", pdf, nil, "different-payload")
    check("Responses upload IDs isolate base URL and content", #upload_requests == 5)
    responses_manager.configure({["responses.file_ids"] = 1})
    check("Responses shrink is immediate", responses_manager.snapshot().items[1].count == 1)
    responses_manager.configure({["responses.file_ids"] = 0})
    local upload_before = #upload_requests
    responses_build("auth-A", pdf); responses_build("auth-A", pdf)
    check("Responses zero does not retain upload IDs", #upload_requests == upload_before + 2
        and responses_manager.snapshot().items[1].count == 0)
    responses_manager.configure({["responses.file_ids"] = 8}); responses_build("auth-A", pdf)
    check("Responses clear removes only local references", responses_manager.clear("responses.file_ids").ok
        and responses_manager.snapshot().items[1].count == 0)

    -- SAP token adapter: all auth HTTP is an explicit mock with URL assertions.
    local token_now, token_lifetime = 1000, 3600
    local sap_manager = new_manager(function() return token_now end)
    local token_requests = {}
    local fake_http_compat = {
        post = function(options)
            assert(type(options) == "table" and options.url:match("^https://auth[%w%.%-]+/oauth/token$"),
                "unexpected HTTP request in SAP token test")
            token_requests[#token_requests + 1] = options
            return {responseCode = 200, body = json.encode({
                access_token = "sap-token-" .. #token_requests, expires_in = token_lifetime,
            })}
        end,
        get = function() error("unexpected SAP HTTP GET; network is disabled in this test") end,
    }
    local sap = load_isolated(root .. "providers/sap_ai_core.lua", {
        ["fan.json"] = json,
        ["providers.error_utils"] = {},
        http_compat = fake_http_compat,
        cache_manager = sap_manager,
        md5 = fake_md5(),
        multimodal = {to_openai_chat_content = function(content) return content end},
    }, {os = {time = function() return token_now end, getenv = function() return nil end}})
    local function sap_build(auth_url, secret, client_id)
        local config = {
            ai_base_url = "https://sap.invalid",
            ai_auth_url = auth_url,
            ai_client_id = client_id or "cache-test-client",
            ai_client_secret = secret,
            ai_model = "cache-test-model",
            ai_deployments = { ["cache-test-model"] = "deployment-1" },
        }
        local url, headers = sap.build_request(config, {{role = "user", content = "hello"}}, nil, false)
        return url, headers
    end
    local sap_url1, sap_headers1 = sap_build("https://auth-one.invalid", "secret-one")
    local _, sap_headers_repeat = sap_build("https://auth-one.invalid", "secret-one")
    check("SAP same auth URL/client ID/secret reuses access token", #token_requests == 1
        and sap_url1 == "https://sap.invalid/v2/inference/deployments/deployment-1/chat/completions?api-version=2024-02-01"
        and sap_headers1.Authorization == sap_headers_repeat.Authorization)
    sap_build("https://auth-two.invalid", "secret-one")
    check("SAP token cache isolates auth URL", #token_requests == 2
        and token_requests[2].url == "https://auth-two.invalid/oauth/token")
    sap_build("https://auth-one.invalid", "secret-two")
    check("SAP token cache isolates client secret", #token_requests == 3
        and token_requests[3].url == "https://auth-one.invalid/oauth/token"
        and token_requests[3].body:find("client_secret=secret%-two") ~= nil)
    sap_build("https://auth-one.invalid", "secret-one", "other-client")
    check("SAP token cache isolates client ID", #token_requests == 4)
    local sap_stats = sap_manager.snapshot().items[1]
    check("SAP cache registration reports independent token entries",
        sap_stats.id == "sap.tokens" and sap_stats.count == 4)
    token_now = token_now + 3540
    local token_before = #token_requests
    sap_build("https://auth-one.invalid", "secret-one")
    check("SAP expiry margin refreshes cached token", #token_requests == token_before + 1)
    sap_manager.configure({["sap.tokens"] = 1})
    check("SAP shrink is immediate", sap_manager.snapshot().items[1].count <= 1)
    sap_manager.configure({["sap.tokens"] = 0})
    token_before = #token_requests
    sap_build("https://auth-one.invalid", "secret-one"); sap_build("https://auth-one.invalid", "secret-one")
    check("SAP zero disables token retention", #token_requests == token_before + 2 and sap_manager.snapshot().items[1].count == 0)
    sap_manager.configure({["sap.tokens"] = 8})
    token_lifetime = 30
    token_before = #token_requests
    sap_build("https://auth-one.invalid", "short"); sap_build("https://auth-one.invalid", "short")
    check("SAP short lifetime token is served but not retained", #token_requests == token_before + 2
        and sap_manager.snapshot().items[1].count == 0)
    token_lifetime = 3600
    sap_build("https://auth-one.invalid", "secret-one")
    check("SAP clear removes temporary tokens only", sap_manager.clear("sap.tokens").ok and sap_manager.snapshot().items[1].count == 0)

    print("cache adapter checks=" .. checks)
    return true
end
