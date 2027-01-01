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

local VALID_JOURNAL_MODES = {
    WAL = true,
    DELETE = true,
    TRUNCATE = true,
    PERSIST = true,
    MEMORY = true,
    OFF = true,
}

--- Resolve configured SQLite journal mode from override or LUAN_SQLITE_JOURNAL_MODE.
-- Returns normalized_mode, is_explicit.
function M.resolve_journal_mode(override)
    local raw = override
    if raw == nil then
        raw = os.getenv("LUAN_SQLITE_JOURNAL_MODE")
    end
    if type(raw) == "string" then
        local trimmed = raw:match("^%s*(.-)%s*$")
        if trimmed and trimmed ~= "" then
            local upper = string.upper(trimmed)
            if VALID_JOURNAL_MODES[upper] then
                return upper, true
            end
            print("[sqlite_compat] ignoring invalid LUAN_SQLITE_JOURNAL_MODE=" .. tostring(raw) .. "; defaulting to WAL")
        end
    end
    return "WAL", false
end

local db_meta = setmetatable({}, {__mode = "k"})

local function exec_succeeded(rc)
    return rc ~= nil and rc ~= false
end

local function query_journal_mode(db)
    local ok, rows = pcall(function() return db:query("PRAGMA journal_mode") end)
    if ok and type(rows) == "table" and type(rows[1]) == "table" then
        local v = rows[1].journal_mode or rows[1].JOURNAL_MODE
        if type(v) == "string" and v ~= "" then
            return string.upper(v)
        end
    end
    return nil
end

function M.get_journal_mode(db)
    local meta = db and db_meta[db]
    return meta and meta.journal_mode or query_journal_mode(db)
end

--- Apply configured PRAGMA journal_mode to a sqlite_compat or fan.sqlite3 db handle.
-- When WAL is used by default (not explicitly configured) and fails to activate,
-- automatically falls back to DELETE for filesystems without WAL mmap (e.g. JFFS2).
function M.apply_journal_mode(db, override)
    local mode, explicit = M.resolve_journal_mode(override)
    local rc, err = db:exec("PRAGMA journal_mode=" .. mode)
    local actual = query_journal_mode(db)
    if not explicit and mode == "WAL" and (not exec_succeeded(rc) or (actual and actual ~= "WAL")) then
        print("[sqlite_compat] WAL journal_mode unavailable (" .. tostring(err or actual or "unknown") .. "); falling back to DELETE")
        db:exec("PRAGMA journal_mode=DELETE")
        actual = query_journal_mode(db) or "DELETE"
    end
    local final_mode = actual or mode
    db_meta[db] = {journal_mode = final_mode, explicit = explicit}
    return final_mode
end

--- If a default-WAL database hits a disk I/O error on first write/schema init
-- (e.g. JFFS2 lacking shared writable mmap for -shm), switch to DELETE once.
function M.fallback_to_delete_if_wal_io_error(db, err)
    local meta = db and db_meta[db]
    if not meta or meta.explicit or meta.journal_mode ~= "WAL" then
        return false
    end
    local msg = string.lower(tostring(err or (db.errmsg and db:errmsg()) or ""))
    if not msg:find("disk i/o error", 1, true) then
        return false
    end
    print("[sqlite_compat] WAL hit disk I/O error during init; falling back to DELETE journal_mode")
    db:exec("PRAGMA journal_mode=DELETE")
    meta.journal_mode = query_journal_mode(db) or "DELETE"
    return true
end

--- Run PRAGMA wal_checkpoint only when the handle is in WAL mode.
function M.wal_checkpoint(db, checkpoint_mode)
    if not db then return M.OK end
    local current = M.get_journal_mode(db)
    if current ~= "WAL" then
        return M.OK
    end
    return db:exec("PRAGMA wal_checkpoint(" .. tostring(checkpoint_mode or "TRUNCATE") .. ")")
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
