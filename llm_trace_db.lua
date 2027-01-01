local sqlite3 = require "fan.sqlite3"
local sqlite_compat = require "sqlite_compat"
local orm = require "fan.orm"

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local DB_PATH = WORKSPACES .. "/.llm-trace.db"
local DB_WAL = DB_PATH .. "-wal"
local DB_SHM = DB_PATH .. "-shm"

local DEFAULT_MAX_TRACES = 100

local MODELS = {
    llm_trace = {
        user_id = "INTEGER NOT NULL",
        context = "TEXT DEFAULT ''",
        provider = "TEXT DEFAULT ''",
        model = "TEXT DEFAULT ''",
        request_url = "TEXT DEFAULT ''",
        request_headers = "TEXT DEFAULT ''",
        request_body = "TEXT",
        started_at = "INTEGER DEFAULT 0",
        finished_at = "INTEGER DEFAULT 0",
        response_status = "INTEGER DEFAULT 0",
        response_headers = "TEXT DEFAULT ''",
        response_body = "TEXT",
        error = "TEXT DEFAULT ''",
        chunk_count = "INTEGER DEFAULT 0",
    },
    llm_trace_chunk = {
        trace_id = "INTEGER NOT NULL",
        seq = "INTEGER NOT NULL",
        direction = "TEXT DEFAULT 'response'",
        created_at = "INTEGER DEFAULT 0",
        bytes = "INTEGER DEFAULT 0",
        data = "TEXT",
    },
}

local _S = _S or {}
local state = _S.llm_trace_db_state
if not state then
    state = { pool = nil }
    _S.llm_trace_db_state = state
end

local function attach_row(row, model)
    if type(row) ~= "table" or not model or not model._row_mt then return row end
    local attr = {}
    local schema = model._schema or {}
    local pk = schema.pk or "id"
    for field, _ in pairs(schema) do
        if field ~= "pk" then attr[field] = row[field] end
    end
    attr[pk] = row[pk]
    model._row_mt.__attr_map[row] = attr
    setmetatable(row, model._row_mt)
    return row
end

local function open_pool()
    local db = sqlite3.open(DB_PATH)
    if not db then error("[llm-trace-db] cannot open " .. DB_PATH) end
    db:exec("PRAGMA busy_timeout=5000")
    sqlite_compat.apply_journal_mode(db)
    db:exec("PRAGMA foreign_keys=ON")
    local driver = orm.sqlite_driver(db)
    local orm_ctx = orm.new_context(driver)
    for name, schema in pairs(MODELS) do
        local ok, err = orm_ctx:define(name, schema)
        if not ok and sqlite_compat.fallback_to_delete_if_wal_io_error(db, err) then
            ok, err = orm_ctx:define(name, schema)
        end
        if not ok then
            db:close()
            error("[llm-trace-db] define " .. name .. ": " .. tostring(err))
        end
    end
    local ctx = setmetatable({
        _orm = orm_ctx,
        _db = db,
        _driver = driver,
    }, {
        __index = function(self, name)
            local model = self._orm.models[name]
            if not model then return nil end
            return function(op, where, ...)
                if op == "one" then
                    local rows = self._driver:query("SELECT * FROM `" .. name .. "` " .. (where or "") .. " LIMIT 1", ...)
                    return rows and rows[1] and attach_row(rows[1], model) or nil
                elseif op == "select" or op == "list" then
                    local rows = self._driver:query("SELECT * FROM `" .. name .. "` " .. (where or ""), ...)
                    if rows then
                        for _, row in ipairs(rows) do attach_row(row, model) end
                    end
                    return rows
                elseif op == "new" or op == "insert" then
                    return model.insert(where or {})
                end
                return nil
            end
        end,
    })
    local ok, err = db:exec("DROP INDEX IF EXISTS user_started")
    if not ok then db:close(); error("[llm-trace-db] drop user_started: " .. tostring(err)) end
    ok, err = db:exec("DROP INDEX IF EXISTS trace_seq")
    if not ok then db:close(); error("[llm-trace-db] drop trace_seq: " .. tostring(err)) end
    state.pool = {db = db, ctx = ctx}
end

local function ensure_pool()
    if not state.pool or not state.pool.db or not state.pool.db:isopen() then
        open_pool()
    end
    return state.pool
end

local M = {}

function M.safe(func, ...)
    local pool = ensure_pool()
    local args = {...}
    local ok, a, b = xpcall(function() return func(pool.ctx, table.unpack(args)) end, debug.traceback)
    if not ok then
        print("[llm-trace-db] " .. tostring(a))
        return nil, a
    end
    return a, b
end

function M.trim(limit)
    limit = math.floor(tonumber(limit) or DEFAULT_MAX_TRACES)
    if limit < 1 then limit = DEFAULT_MAX_TRACES end
    if limit > 10000 then limit = 10000 end
    local pool = ensure_pool()
    local ok, err = pool.db:exec("DELETE FROM llm_trace_chunk WHERE trace_id NOT IN (SELECT id FROM llm_trace WHERE id IN (SELECT id FROM llm_trace ORDER BY id DESC LIMIT " .. tostring(limit) .. "))")
    if not ok then return nil, err end
    ok, err = pool.db:exec("DELETE FROM llm_trace WHERE id NOT IN (SELECT id FROM llm_trace ORDER BY id DESC LIMIT " .. tostring(limit) .. ")")
    if not ok then return nil, err end
    return true
end

function M.reset()
    local pool = ensure_pool()
    if pool.db and pool.db:isopen() then pool.db:close() end
    state.pool = nil
    os.remove(DB_PATH)
    os.remove(DB_WAL)
    os.remove(DB_SHM)
    open_pool()
    return true
end

return M
