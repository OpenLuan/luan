-- Real local static HTTP regression. All fixture files contain generated data.
return function()
    local http, json = require "fan.http", require "fan.json"
    local base = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
    local slug = "range_fixture_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
    local token, count
    count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local function call(method, path, body, extra)
        local headers = { ["Accept-Encoding"] = "identity" }
        if token then headers.Cookie = "luan_token=" .. token end
        for k, v in pairs(extra or {}) do headers[k] = v end
        if body then headers["Content-Type"] = "application/json; charset=utf-8" end
        local r = assert(http[method]({url = base .. path, headers = headers,
            body = body and json.encode(body), timeout = 20, follow_redirects = false}))
        assert(not r.error, r.error)
        return r
    end
    local function h(r, name)
        for k, v in pairs(r.headers or {}) do if k:lower() == name then return v end end
    end
    local login = call("post", "/_api/auth/login", {
        username = os.getenv("TEST_ADMIN_USER") or "test", password = os.getenv("TEST_ADMIN_PASSWORD") or "test"})
    token = assert(json.decode(login.body).token)
    local created = call("post", "/_api/sites", {slug = slug, name = "Range fixture"})
    assert(created.responseCode == 201, created.body)
    local ok, err = pcall(function()
        local payload = string.rep("0123456789\000", 18000)
        local write = call("post", "/_api/sites/" .. slug .. "/files", {path = "static/data.bin", content = payload})
        assert(write.responseCode == 200 or write.responseCode == 201, write.body)
        local path = "/" .. slug .. "/data.bin"
        local full = call("get", path)
        check("HTTP complete binary file", full.responseCode == 200 and full.body == payload)
        check("HTTP chunked framing without length", h(full, "transfer-encoding") == "chunked" and not h(full, "content-length"))
        local r = call("get", path, nil, {Range = "bytes=0-15"})
        check("HTTP 206 exact bytes and headers", r.responseCode == 206 and r.body == payload:sub(1, 16)
            and h(r, "content-range") == "bytes 0-15/198000" and h(r, "content-length") == "16")
        r = call("get", path, nil, {Range = "bytes=16-"})
        check("HTTP large partial stream", r.responseCode == 206 and r.body == payload:sub(17)
            and h(r, "transfer-encoding") == "chunked")
        r = call("get", path, nil, {Range = "bytes=-16"})
        check("HTTP suffix", r.responseCode == 206 and r.body == payload:sub(-16))
        r = call("get", path, nil, {Range = "bytes=198000-"})
        check("HTTP 416", r.responseCode == 416 and r.body == "" and h(r, "content-range") == "bytes */198000")
        r = call("head", path, nil, {Range = "bytes=0-15"})
        check("HTTP HEAD ignores Range and has no body", r.responseCode == 200 and (r.body or "") == ""
            and not h(r, "content-range") and not h(r, "content-length"))
        r = call("get", path, nil, {Range = "bytes=0-15", ["If-Range"] = '"unknown"'})
        check("HTTP If-Range fallback", r.responseCode == 200 and r.body == payload)
        -- Exercise the other local entry directly without changing user preferences.
        local routes = assert(require("service").get("site_routes"))
        local uid = json.decode(call("get", "/_api/auth/me").body).id
        if not uid then
            local me = json.decode(call("get", "/_api/auth/me").body)
            uid = me.user and me.user.id
        end
        assert(uid, "authenticated fixture user id")
        local resp = {headers = {}}
        function resp:addheader(k, v) self.headers[k] = v end
        function resp:reply(status, _, body) self.status, self.body = status, body; return true end
        routes.serve_site(uid, slug, "data.bin", {method = "GET", params = {}, headers = {range = "bytes=0-15"}}, resp)
        check("serve_site alternate entry supports range", resp.status == 206 and resp.body == payload:sub(1, 16))
        local data = string.format("# Fixture %d\n\nGenerated data.\n", os.time())
        call("post", "/_api/sites/" .. slug .. "/files", {path = "static/data.md", content = data})
        r = call("get", "/" .. slug .. "/data.md", nil, {Range = "bytes=0-3"})
        check("Markdown viewer remains complete HTML", r.responseCode == 200 and h(r, "accept-ranges") == "none"
            and r.body:find("<!doctype html>", 1, true))
        r = call("get", "/" .. slug .. "/data.md?raw=1", nil, {Range = "bytes=0-3"})
        check("raw Markdown supports range", r.responseCode == 206 and r.body == data:sub(1, 4))
    end)
    local cleanup = call("delete", "/_api/sites/" .. slug)
    assert(cleanup.responseCode == 200, cleanup.body)
    assert(ok, err)
    print(string.format("summary total=%d passed=%d failed=0", count, count))
    return true
end
