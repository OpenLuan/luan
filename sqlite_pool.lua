local sqlite3 = require "fan.sqlite3"
local sqlite_compat = require "sqlite_compat"
local orm = require "fan.orm"

local WORKSPACES = (documentRoot or "") .. "workspaces"
local DB_PATH = WORKSPACES .. "/.system.db"

local pool_mt = {}
pool_mt.__index = pool_mt

local function convert_model_for_sqlite(models)
    local sqlite_models = {}
    for tname, model in pairs(models) do
        local smodel = {}
        for k, v in pairs(model) do
            if type(k) == "string" and type(v) == "string" then
                local sv = v:lower()
                if sv:match("^varchar") or sv:match("^text") then
                    smodel[k] = v:gsub("[Vv][Aa][Rr][Cc][Hh][Aa][Rr]%(%d+%)", "TEXT")
                elseif sv:match("^bigint") or sv:match("^tinyint") or sv:match("^int") then
                    smodel[k] = v:gsub("[Bb][Ii][Gg][Ii][Nn][Tt]", "INTEGER")
                        :gsub("[Tt][Ii][Nn][Yy][Ii][Nn][Tt]", "INTEGER")
                        :gsub("[Ii][Nn][Tt]", "INTEGER")
                else
                    smodel[k] = v
                end
            end
        end
        smodel.pk = "id"
        sqlite_models[tname] = smodel
    end
    return sqlite_models
end

local function attach_active_row(row, model)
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

local function attach_active_rows(rows, model)
    if rows then
        for _, row in ipairs(rows) do attach_active_row(row, model) end
    end
    return rows
end

local function create_indexes(db, models)
    for tname, model in pairs(models) do
        local defined_indexes = {}
        for i, v in ipairs(model) do
            if type(v) == "string" then
                if v:match("^UNIQUE") then
                    local cols = v:match("%((.+)%)")
                    local idx_name = v:match("`([^`]*)`")
                    if cols and idx_name then
                        defined_indexes[idx_name] = true
                        local clean_cols = cols:gsub("`", "")
                        db:exec(string.format("CREATE UNIQUE INDEX IF NOT EXISTS `%s` ON `%s` (%s)", idx_name, tname, clean_cols))
                    end
                elseif v:match("^INDEX") then
                    local cols = v:match("%((.+)%)")
                    local idx_name = v:match("`([^`]*)`")
                    if cols and idx_name then
                        defined_indexes[idx_name] = true
                        local clean_cols = cols:gsub("`", "")
                        db:exec(string.format("CREATE INDEX IF NOT EXISTS `%s` ON `%s` (%s)", idx_name, tname, clean_cols))
                    end
                end
            end
        end
        -- Collect indexes before issuing DROP statements; do not mutate while iterating.
        local to_drop = {}
        local index_rows, index_err = db:query(string.format("PRAGMA index_list(`%s`)", tname))
        if not index_rows then
            error("[sqlite_pool] list indexes " .. tname .. ": " .. tostring(index_err))
        end
        for _, row in ipairs(index_rows) do
            if row.origin == "c" and not defined_indexes[row.name] then
                table.insert(to_drop, row.name)
            end
        end
        for _, idx_name in ipairs(to_drop) do
            db:exec(string.format("DROP INDEX IF EXISTS `%s`", idx_name))
        end
    end
end

function pool_mt:safe(func, ...)
    if not self.ctx then
        return nil
    end
    local st, msg = xpcall(func, debug.traceback, self.ctx, ...)
    if not st then
        print("[sqlite_pool] " .. msg)
        return nil, msg
    else
        return msg
    end
end

function pool_mt:close()
    if self.db then
        self.db:close()
        self.db = nil
        self.ctx = nil
    end
end


local function new(models)
    local db = sqlite3.open(DB_PATH)
    if not db then
        error("[sqlite_pool] cannot open " .. DB_PATH)
    end
    -- CI and local test workers may briefly contend on the shared SQLite file.
    -- Wait for short-lived writers instead of failing immediately with SQLITE_BUSY.
    db:exec("PRAGMA busy_timeout=5000")
    sqlite_compat.apply_journal_mode(db)
    db:exec("PRAGMA foreign_keys=ON")

    local sqlite_models = convert_model_for_sqlite(models)
    local driver = orm.sqlite_driver(db)
    local orm_ctx = orm.new_context(driver)
    for tname, schema in pairs(sqlite_models) do
        local ok, err = orm_ctx:define(tname, schema)
        if not ok and sqlite_compat.fallback_to_delete_if_wal_io_error(db, err) then
            ok, err = orm_ctx:define(tname, schema)
        end
        if not ok then error("[sqlite_pool] define " .. tname .. ": " .. tostring(err)) end
    end
    create_indexes(db, models)

    local ctx = setmetatable({
        _orm = orm_ctx,
        _db = db,
        _driver = driver,
    }, {
        __index = function(self, tname)
            if tname == "select" or tname == "query" then
                return function(_, sql, ...)
                    return self._driver:query(sql, ...)
                end
            end
            if tname == "exec" then
                return function(_, sql, ...)
                    return self._driver:exec_with_args(sql, {...})
                end
            end
            if tname == "update" or tname == "delete" then
                return function(_, sql, ...)
                    local method = tname == "update" and "exec_with_args" or "exec_with_args"
                    return self._driver[method](self._driver, sql, {...})
                end
            end
            local model = self._orm.models[tname]
            if not model then return nil end
            return function(op, where, ...)
                if type(op) == "function" then
                    for _, row in ipairs(model.list()) do
                        if op(row) == true then break end
                    end
                    return nil
                end
                if op == "one" then
                    local sql = "SELECT * FROM `" .. tname .. "` " .. (where or "") .. " LIMIT 1"
                    local rows = self._driver:query(sql, ...)
                    return rows and attach_active_row(rows[1], model) or nil
                elseif op == "select" or op == "list" then
                    local sql = "SELECT * FROM `" .. tname .. "` " .. (where or "")
                    return attach_active_rows(self._driver:query(sql, ...), model)
                elseif op == "new" or op == "insert" then
                    return model.insert(where or {})
                elseif op == "delete" then
                    local sql = "DELETE FROM `" .. tname .. "` " .. (where or "")
                    return self._driver:exec_with_args(sql, {...})
                end
                return nil
            end
        end,
    })

    local obj = {
        db = db,
        ctx = ctx,
    }
    setmetatable(obj, pool_mt)
    return obj
end

return {
    new = new,
}
