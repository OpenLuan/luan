-- Static range regression with bounded in-memory file fixtures; no disk writes.
return function()
    local count, reads, closed, limit, fail_send = 0, 0, 0, 0, false
    local payload = string.rep("0123456789\000", 18000)
    local env = setmetatable({io = {open = function(path)
        if path == "missing" then return nil end
        local data, pos = path == "empty" and "" or payload, 0
        return {seek = function(_, mode, offset)
            pos = mode == "end" and #data or offset; return pos
        end, read = function(_, n)
            reads = reads + 1
            if n == "*a" then pos = #data; return data end
            limit = math.max(limit, n)
            local chunk = data:sub(pos + 1, pos + n); pos = pos + #chunk
            return chunk ~= "" and chunk or nil
        end, close = function() closed = closed + 1 end}
    end}}, {__index = _G})
    local static = assert(loadfile((WORKDIR or "") .. "site_static.lua", "t", env))()
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local attr = {modification = os.time() - 3600}
    local function request(range, method, if_range, path, transform)
        local resp = {headers = {}, chunks = {}}
        function resp:addheader(k, v) self.headers[k] = v end
        function resp:reply(status, _, body) self.status, self.body = status, body; return true end
        function resp:reply_start(status) self.status, self.streaming = status, true; return true end
        function resp:reply_chunk(chunk)
            if fail_send then error("fixture disconnected") end
            self.chunks[#self.chunks + 1] = chunk; return true
        end
        function resp:reply_end() self.ended = true; return true end
        local headers = {Range = range, ["If-Range"] = if_range}
        resp.found = static.serve({method = method or "GET", headers = headers}, resp,
            path or "fixture", attr, "video/mp4", "true", transform)
        resp.body = resp.body or table.concat(resp.chunks)
        return resp
    end
    local full = request()
    check("full GET streams exact binary bytes", full.status == 200 and full.body == payload and full.ended)
    check("bounded reads and cache policy", limit <= 65536 and full.headers["Cache-Control"] == "max-age=3600")
    check("advertises bytes and Last-Modified", full.headers["Accept-Ranges"] == "bytes" and full.headers["Last-Modified"])
    local r = request("bytes=0-15")
    check("closed range", r.status == 206 and r.body == payload:sub(1, 16)
        and r.headers["Content-Range"] == "bytes 0-15/198000" and r.headers["Content-Length"] == "16")
    r = request("bytes=16-")
    check("open range streams", r.status == 206 and r.body == payload:sub(17) and r.ended)
    r = request("bytes=-15")
    check("suffix range", r.status == 206 and r.body == payload:sub(-15))
    r = request("bytes=-999999")
    check("oversized suffix", r.status == 206 and r.body == payload)
    r = request("bytes=197990-999999")
    check("end clamped", r.status == 206 and r.body == payload:sub(197991))
    for _, value in ipairs({"bytes=198000-", "bytes=-0"}) do
        local before = reads; r = request(value)
        check("unsatisfiable " .. value, r.status == 416 and r.body == ""
            and r.headers["Content-Range"] == "bytes */198000" and reads == before)
    end
    for _, value in ipairs({"bytes=9-2", "bytes=foo", "bytes=-", "bytes=0-1,4-5", "items=0-1"}) do
        r = request(value); check("ignored unsupported " .. value, r.status == 200 and r.body == payload)
    end
    local before = reads; r = request("bytes=0-15", "HEAD")
    check("HEAD ignores range without reading or body", r.status == 200 and r.body == "" and reads == before
        and r.ended and not r.headers["Content-Range"] and not r.headers["Content-Length"])
    r = request("bytes=0-15", "GET", full.headers["Last-Modified"])
    check("matching strong date If-Range", r.status == 206)
    for _, value in ipairs({"invalid", '"unknown"', 'W/"weak"', "Thu, 01 Jan 1970 00:00:00 GMT"}) do
        check("mismatching If-Range " .. value, request("bytes=0-15", "GET", value).status == 200)
    end
    local prior_modified = attr.modification
    attr.modification = os.time()
    local fresh_date = request().headers["Last-Modified"]
    check("recent date is not a strong If-Range validator", request("bytes=0-15", "GET", fresh_date).status == 200)
    attr.modification = prior_modified
    check("Range ignored for non-GET", request("bytes=0-15", "POST").status == 200)
    local lua_head = {conn = true, headers = {}}
    function lua_head:addheader(k, v) self.headers[k] = v end
    function lua_head:reply(status, _, body) self.status, self.body = status, body end
    static.serve({method = "HEAD", headers = {range = "bytes=0-15"}}, lua_head, "fixture", attr, "video/mp4")
    check("Lua backend HEAD preserves length without body", lua_head.status == 200 and lua_head.body == ""
        and lua_head.headers["Content-Length"] == "198000")
    r = request("bytes=0-0", "GET", nil, "empty")
    check("empty file range", r.status == 416 and r.headers["Content-Range"] == "bytes */0")
    r = request(nil, "GET", nil, "empty")
    check("empty full file", r.status == 200 and r.body == "")
    local transform = function(data) return "converted:" .. data end
    r = request("bytes=0-15", "GET", nil, nil, transform)
    check("generated representation ignores disk range", r.status == 200 and r.body == "converted:" .. payload
        and r.headers["Accept-Ranges"] == "none" and not r.headers["Last-Modified"])
    r = request(nil, "HEAD", nil, nil, transform)
    check("generated HEAD has no body", r.status == 200 and r.body == "")
    check("unreadable file remains not found", request(nil, nil, nil, "missing").found == false)
    fail_send = true; local before_close = closed
    local ok = pcall(request)
    check("disconnect closes file", not ok and closed == before_close + 1)
    print(string.format("summary total=%d passed=%d failed=0", count, count))
    return true
end
