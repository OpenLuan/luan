local json = require "fan.json"
local trace_db = require "llm_trace_db"
local utils = require "fan.utils"

local M = {}
local DEFAULT_RETENTION = 100
local MIN_RETENTION = 1
local MAX_RETENTION = 10000
local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local CONFIG_FILE = WORKSPACES .. "/.config.json"

local function now_ms()
    return math.floor(utils.gettime() * 1000)
end

local function read_retention()
    local f = io.open(CONFIG_FILE, "r")
    if not f then return DEFAULT_RETENTION end
    local raw = f:read("*a")
    f:close()
    local ok, data = pcall(json.decode, raw or "")
    local value = ok and type(data) == "table" and tonumber(data.llm_trace_retention) or nil
    value = math.floor(value or DEFAULT_RETENTION)
    return math.max(MIN_RETENTION, math.min(MAX_RETENTION, value))
end

local function enabled()
    local f = io.open(CONFIG_FILE, "r")
    if not f then return false end
    local raw = f:read("*a")
    f:close()
    local ok, data = pcall(json.decode, raw or "")
    return ok and type(data) == "table" and data.llm_trace_enabled == true
end

local function encode(value)
    if value == nil then return "" end
    if type(value) == "string" then return value end
    local ok, out = pcall(json.encode, value)
    return ok and out or tostring(value)
end

function M.enabled()
    return enabled()
end

function M.start(meta)
    if not enabled() then return nil end
    meta = meta or {}
    local id
    local _, db_err = trace_db.safe(function(ctx)
        local row = ctx.llm_trace("new", {
            user_id = tonumber(meta.user_id) or 0,
            context = tostring(meta.context or ""),
            provider = tostring(meta.provider or ""),
            model = tostring(meta.model or ""),
            request_url = tostring(meta.url or ""),
            request_headers = encode(meta.headers),
            request_body = tostring(meta.body or ""),
            started_at = now_ms(),
            finished_at = 0,
            response_status = 0,
            response_headers = "",
            response_body = "",
            error = "",
            chunk_count = 0,
        })
        id = row and row.id or nil
    end)
    if db_err then print("[llm-trace] start failed: " .. tostring(db_err)) end
    if id then
        local _, trim_err = trace_db.trim(read_retention())
        if trim_err then print("[llm-trace] trim failed: " .. tostring(trim_err)) end
    end
    if not id then print("[llm-trace] start returned no row id") end
    return id
end

function M.chunk(id, seq, direction, data)
    if not id then return end
    trace_db.safe(function(ctx)
        ctx.llm_trace_chunk("new", {
            trace_id = id,
            seq = tonumber(seq) or 0,
            direction = tostring(direction or "response"),
            created_at = now_ms(),
            bytes = type(data) == "string" and #data or 0,
            data = type(data) == "string" and data or encode(data),
        })
    end)
end

function M.finish(id, meta)
    if not id then return end
    meta = meta or {}
    trace_db.safe(function(ctx)
        local row = ctx.llm_trace("one", "where id=?", id)
        if not row then return end
        row.finished_at = now_ms()
        row.response_status = tonumber(meta.status) or 0
        row.response_headers = encode(meta.headers)
        row.response_body = tostring(meta.body or "")
        row.error = tostring(meta.error or "")
        row.chunk_count = tonumber(meta.chunk_count) or 0
        row:update()
    end)
end

local function timestamp_ms(value)
    local n = tonumber(value) or 0
    if n <= 0 then return nil end
    return n < 100000000000 and math.floor(n * 1000) or math.floor(n)
end

local function public_time(value)
    local n = timestamp_ms(value)
    if not n then return nil end
    return math.floor(n / 1000)
end

local function duration_ms(started_at, finished_at)
    local started = timestamp_ms(started_at)
    local finished = timestamp_ms(finished_at)
    if not started or not finished or finished <= started then return nil end
    return finished - started
end

function M.list(user_id, limit, offset)
    limit = math.max(1, math.min(200, tonumber(limit) or 50))
    offset = math.max(0, tonumber(offset) or 0)
    local rows = json.array()
    local _, db_err = trace_db.safe(function(ctx)
        for _, row in ipairs(ctx.llm_trace("select", "where 1=1 order by id desc limit ? offset ?", limit, offset) or json.array()) do
            table.insert(rows, {
                id = row.id, user_id = row.user_id, context = row.context,
                provider = row.provider, model = row.model, url = row.request_url,
                started_at = row.started_at, finished_at = row.finished_at,
                created_at = public_time(row.started_at),
                duration_ms = duration_ms(row.started_at, row.finished_at),
                status = tonumber(row.response_status) or 0, error = row.error,
                chunk_count = tonumber(row.chunk_count) or 0,
                request_bytes = #(row.request_body or ""), response_bytes = #(row.response_body or ""),
            })
        end
    end)
    if db_err then print("[llm-trace] list failed: " .. tostring(db_err)) end
    return rows
end

function M.get(user_id, id)
    local result
    trace_db.safe(function(ctx)
        local row = ctx.llm_trace("one", "where id=?", tonumber(id))
        if not row then return end
        local chunks = json.array()
        for _, chunk in ipairs(ctx.llm_trace_chunk("select", "where trace_id=? order by seq", row.id) or json.array()) do
            table.insert(chunks, {seq = chunk.seq, direction = chunk.direction, created_at = public_time(chunk.created_at), bytes = tonumber(chunk.bytes) or 0, data = chunk.data})
        end
        result = {
            id = row.id, user_id = row.user_id, context = row.context,
            provider = row.provider, model = row.model, url = row.request_url,
            created_at = public_time(row.started_at), started_at = row.started_at,
            finished_at = row.finished_at, duration_ms = duration_ms(row.started_at, row.finished_at),
            status = tonumber(row.response_status) or 0,
            request_headers = row.request_headers, request_body = row.request_body,
            request_bytes = #(row.request_body or ""),
            response_status = tonumber(row.response_status) or 0, response_headers = row.response_headers,
            response_body = row.response_body, response_bytes = #(row.response_body or ""),
            error = row.error, chunk_count = tonumber(row.chunk_count) or 0,
            chunks = chunks,
        }
    end)
    return result
end

function M.clear(user_id)
    local ok, err = trace_db.reset()
    if err then print("[llm-trace] reset failed: " .. tostring(err)) end
    return ok == true
end

return M
