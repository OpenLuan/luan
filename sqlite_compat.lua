-- sqlite_compat.lua: legacy Luan SQLite surface backed by luafan2 fan.sqlite3.
-- This is a project adapter, not a second SQLite implementation.

local sqlite = require "fan.sqlite3"

local M = {}
-- SQLite result codes used by luafan2 M16.1 and the legacy lsqlite3 surface.
M.OK = 0
M.ERROR = 1
M.ROW = 100
M.DONE = 101

local function wrap_stmt(raw, sql)
    local stmt = {}
    local last_row
    local row_iter
    local column_order = {}
    local projection = sql:match("^[%s%(]*SELECT%s+(.+)%s+FROM%s+")
    if projection and projection ~= "*" then
        for item in projection:gmatch("([^,]+)") do
            local name = item:match('[%s`"]+([%w_]+)[%s`"]*$') or item:match('([%w_]+)%s*$')
            if name then column_order[#column_order + 1] = name end
        end
    end
    local function reset_iterator()
        row_iter = raw:nrows()
    end
    local function step()
        local row = row_iter()
        if row then
            last_row = row
            return M.ROW
        end
        last_row = nil
        return M.DONE
    end
    reset_iterator()
    function stmt:bind(index, value) return raw:bind(index, value) end
    function stmt:bind_values(...) return raw:bind_values(...) end
    function stmt:bind_all(...) return raw:bind_all(...) end
    function stmt:step() return step() end
    function stmt:reset()
        last_row = nil
        local result = raw:reset()
        reset_iterator()
        return result
    end
    function stmt:finalize() return raw:finalize() end
    function stmt:columns()
        if #column_order > 0 then return #column_order end
        local names = raw:get_names()
        return names and #names or 0
    end
    function stmt:get_value(index)
        if not last_row then return nil end
        local name = column_order[index + 1]
        if name then return last_row[name] end
        local names = raw:get_names()
        name = names and names[index + 1]
        return name and last_row[name] or nil
    end
    function stmt:nrows()
        return function()
            if step() == M.ROW then return last_row end
            return nil
        end
    end
    return stmt
end

local function wrap_db(raw)
    local db = {}
    function db:exec(sql)
        local result, err = raw:exec(sql)
        if result == nil then return nil, err end
        return M.OK
    end
    function db:execute(sql) return self:exec(sql) end
    function db:query(sql, ...) return raw:query(sql, ...) end
    function db:busy_timeout(ms) return raw:busy_timeout(ms) end
    function db:total_changes() return raw:total_changes() end
    function db:isopen() return raw:isopen() end
    function db:errcode() return raw:errcode() end
    function db:errmsg() return raw:errmsg() end
    function db:get_autocommit() return raw:get_autocommit() end
    function db:interrupt() return raw:interrupt() end
    function db:prepare(sql)
        local stmt, err = raw:prepare(sql)
        if not stmt then return nil, err end
        return wrap_stmt(stmt, sql)
    end
    function db:nrows(sql)
        local rows, err = raw:query(sql)
        if not rows then return function() return nil end, err end
        local i = 0
        return function()
            i = i + 1
            return rows[i]
        end
    end
    function db:last_insert_rowid() return raw:last_insert_rowid() end
    function db:changes() return raw:changes() end
    function db:begin() return raw:begin() end
    function db:commit() return raw:commit() end
    function db:rollback() return raw:rollback() end
    function db:close() return raw:close() end
    return db
end

function M.open(path, flags)
    local raw, err = sqlite.open(path, flags)
    if not raw then return nil, err end
    return wrap_db(raw)
end

function M.open_memory()
    local raw, err = sqlite.open(":memory:")
    if not raw then return nil, err end
    return wrap_db(raw)
end

return M

-- Compatibility note: this adapter uses fan.sqlite3's M16.1 iterator API
-- while preserving the legacy lsqlite3 calls used by Luan.
