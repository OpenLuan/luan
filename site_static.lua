-- Local slug static responses. No source-body cache; file reads are bounded.
local M = {}
local CHUNK_SIZE = 64 * 1024

local function header(req, name)
    for key, value in pairs(req.headers or {}) do
        if tostring(key):lower() == name then
            return type(value) == "string" and value or nil
        end
    end
end

-- Invalid/unsupported ranges are ignored; valid but unsatisfiable ranges are 416.
function M.range(value, size)
    if type(value) ~= "string" then return nil end
    local spec = value:match("^%s*bytes%s*=%s*(.-)%s*$")
    if not spec or spec:find(",", 1, true) then return nil end
    local first, last = spec:match("^(%d*)%-(%d*)$")
    if not first or (first == "" and last == "") then return nil end
    local a, b = tonumber(first), tonumber(last)
    if first == "" then
        if b == 0 or size == 0 then return false end
        return math.max(0, size - b), size - 1
    end
    if last ~= "" and b < a then return nil end
    if a >= size then return false end
    return a, math.min(b or (size - 1), size - 1)
end

local function http_date(timestamp)
    -- English HTTP dates must not depend on the process locale.
    local t = os.date("!*t", timestamp)
    local days = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
    local months = {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
    return string.format("%s, %02d %s %04d %02d:%02d:%02d GMT", days[t.wday], t.day,
        months[t.month], t.year, t.hour, t.min, t.sec)
end

local function reply_head(resp, size)
    if type(resp) == "table" and resp.conn then
        -- Pure-Lua backend preserves explicit lengths and sends no chunk terminator.
        resp:addheader("Content-Length", tostring(size))
        resp:reply(200, "OK", "")
    else
        -- Native backend discards supplied lengths. HEAD permits omission; libevent
        -- suppresses the body. Avoid a one-shot reply incorrectly advertising zero.
        resp:reply_start(200, "OK")
        resp:reply_end()
    end
end

function M.serve(req, resp, path, attr, mime, cache_static, transform)
    local f = io.open(path, "rb")
    if not f then return false end
    local ok, err = pcall(function()
        local size = assert(f:seek("end"))
        assert(f:seek("set", 0))
        resp:addheader("Content-Type", mime)
        resp:addheader("Cache-Control", (cache_static == "1" or cache_static == "true")
            and "max-age=3600" or "no-cache, no-store, must-revalidate")
        if transform then
            -- Generated representations do not advertise disk-byte ranges/validators.
            local content = transform(assert(f:read("*a")))
            resp:addheader("Accept-Ranges", "none")
            if req.method == "HEAD" then
                reply_head(resp, #content)
            else
                resp:addheader("Content-Length", tostring(#content))
                resp:reply(200, "OK", content)
            end
            return
        end
        resp:addheader("Accept-Ranges", "bytes")
        local modified = attr.modification and http_date(attr.modification)
        if modified then resp:addheader("Last-Modified", modified) end
        -- Range is defined for GET only; HEAD never reads ordinary file bodies.
        if req.method == "HEAD" then
            reply_head(resp, size)
            return
        end
        local first, last
        if req.method == "GET" then
            local if_range = header(req, "if-range")
            -- No strong ETag is available. Accept only an exact stable HTTP date;
            -- recent Last-Modified values are not strong validators (RFC 9110).
            if not if_range or (modified and if_range == modified
                and attr.modification <= os.time() - 60) then
                first, last = M.range(header(req, "range"), size)
            end
        end
        if first == false then
            resp:addheader("Content-Range", "bytes */" .. tostring(size))
            resp:reply(416, "Range Not Satisfiable", "")
            return
        end
        local status = first ~= nil and 206 or 200
        first, last = first or 0, last or (size - 1)
        local remaining = last - first + 1
        if status == 206 then
            resp:addheader("Content-Range", string.format("bytes %.0f-%.0f/%.0f", first, last, size))
        end
        assert(f:seek("set", first))
        if remaining <= CHUNK_SIZE then
            local content = remaining > 0 and assert(f:read(remaining)) or ""
            assert(#content == remaining, "static file changed during read")
            resp:addheader("Content-Length", tostring(remaining))
            resp:reply(status, "OK", content)
            return
        end
        assert(resp:reply_start(status, "OK"))
        while remaining > 0 do
            local content = assert(f:read(math.min(CHUNK_SIZE, remaining)), "static file truncated during read")
            assert(#content > 0, "static file truncated during read")
            assert(resp:reply_chunk(content))
            remaining = remaining - #content
        end
        assert(resp:reply_end())
    end)
    f:close()
    if not ok then error(err, 0) end
    return true
end

return M
