-- test_sqlite_journal_mode.lua: unit tests for LUAN_SQLITE_JOURNAL_MODE,
-- PRAGMA journal_mode helper, conditional wal_checkpoint, and WAL->DELETE fallback.

local lfs = require "lfs"
local sqlite3 = require "sqlite_compat"

return function()
    local failures = 0
    local function check(name, cond, detail)
        if cond then
            print("PASS " .. name)
        else
            failures = failures + 1
            print("FAIL " .. name .. (detail ~= nil and (" :: " .. tostring(detail)) or ""))
        end
    end

    -- 1. resolve_journal_mode whitelist and normalization
    local mode, explicit = sqlite3.resolve_journal_mode("delete")
    check("resolve_journal_mode accepts lowercase delete", mode == "DELETE" and explicit == true)

    mode, explicit = sqlite3.resolve_journal_mode("  Truncate  ")
    check("resolve_journal_mode trims whitespace and uppercases", mode == "TRUNCATE" and explicit == true)

    for _, valid in ipairs({"WAL", "DELETE", "TRUNCATE", "PERSIST", "MEMORY", "OFF"}) do
        local m, exp = sqlite3.resolve_journal_mode(valid)
        check("resolve_journal_mode accepts " .. valid, m == valid and exp == true)
    end

    mode, explicit = sqlite3.resolve_journal_mode("")
    check("resolve_journal_mode defaults empty string to WAL", mode == "WAL" and explicit == false)

    mode, explicit = sqlite3.resolve_journal_mode("INVALID_MODE")
    check("resolve_journal_mode rejects invalid value and defaults to WAL", mode == "WAL" and explicit == false)

    -- 2. apply_journal_mode + wal_checkpoint on real SQLite file
    local tmp_dir = "/tmp/luan-test-sqlite-jm-" .. tostring(os.time()) .. "-" .. tostring(math.random(10000, 99999))
    assert(lfs.mkdir(tmp_dir))
    local db_path = tmp_dir .. "/test.db"
    local db = assert(sqlite3.open(db_path))

    local applied = sqlite3.apply_journal_mode(db, "DELETE")
    check("apply_journal_mode sets DELETE on file DB", applied == "DELETE" and sqlite3.get_journal_mode(db) == "DELETE")
    check("wal_checkpoint is a no-op returning OK in DELETE mode",
        sqlite3.wal_checkpoint(db, "TRUNCATE") == sqlite3.OK)

    applied = sqlite3.apply_journal_mode(db, "WAL")
    check("apply_journal_mode sets WAL on file DB", applied == "WAL" and sqlite3.get_journal_mode(db) == "WAL")
    check("wal_checkpoint succeeds in WAL mode",
        sqlite3.wal_checkpoint(db, "TRUNCATE") == sqlite3.OK)

    db:close()

    -- 2b. Native fan.sqlite3 userdata handle compatibility
    local raw_db = assert(require("fan.sqlite3").open(tmp_dir .. "/raw.db"))
    local raw_mode = sqlite3.apply_journal_mode(raw_db, "DELETE")
    check("apply_journal_mode works on native fan.sqlite3 userdata",
        raw_mode == "DELETE" and sqlite3.get_journal_mode(raw_db) == "DELETE")
    raw_db:close()

    -- 3. Automatic WAL -> DELETE fallback on disk I/O error (mocked handle)
    local executed = {}
    local fake_mode = "wal"
    local fake_db = {
        exec = function(_, sql)
            executed[#executed + 1] = sql
            if sql == "PRAGMA journal_mode=DELETE" then fake_mode = "delete" end
            return sqlite3.OK
        end,
        query = function()
            return {{journal_mode = fake_mode}}
        end,
    }
    sqlite3.apply_journal_mode(fake_db, "")
    local fell_back = sqlite3.fallback_to_delete_if_wal_io_error(fake_db, "sqlite3: exec: disk I/O error")
    check("default WAL falls back to DELETE on disk I/O error",
        fell_back == true and sqlite3.get_journal_mode(fake_db) == "DELETE"
            and executed[2] == "PRAGMA journal_mode=DELETE")

    local explicit_db = {
        exec = function() return sqlite3.OK end,
        query = function() return {{journal_mode = "wal"}} end,
    }
    sqlite3.apply_journal_mode(explicit_db, "WAL")
    check("explicit WAL does not silently fall back on disk I/O error",
        sqlite3.fallback_to_delete_if_wal_io_error(explicit_db, "disk I/O error") == false)

    local non_io_db = {
        exec = function() return sqlite3.OK end,
        query = function() return {{journal_mode = "wal"}} end,
    }
    sqlite3.apply_journal_mode(non_io_db, "")
    check("non-IO error does not trigger WAL fallback",
        sqlite3.fallback_to_delete_if_wal_io_error(non_io_db, "syntax error") == false)

    -- 4. apply_journal_mode auto-fallback when PRAGMA journal_mode=WAL fails
    local fail_wal_cmds = {}
    local fail_wal_db = {
        exec = function(_, sql)
            fail_wal_cmds[#fail_wal_cmds + 1] = sql
            if sql == "PRAGMA journal_mode=WAL" then
                return nil, "disk I/O error"
            end
            return sqlite3.OK
        end,
        query = function()
            return {{journal_mode = "delete"}}
        end,
    }
    local fallback_mode = sqlite3.apply_journal_mode(fail_wal_db, "")
    check("apply_journal_mode falls back to DELETE when default WAL fails",
        fallback_mode == "DELETE"
            and fail_wal_cmds[1] == "PRAGMA journal_mode=WAL"
            and fail_wal_cmds[2] == "PRAGMA journal_mode=DELETE")

    -- Cleanup
    for entry in lfs.dir(tmp_dir) do
        if entry ~= "." and entry ~= ".." then
            os.remove(tmp_dir .. "/" .. entry)
        end
    end
    lfs.rmdir(tmp_dir)

    if failures > 0 then
        error("sqlite_journal_mode checks failed: " .. tostring(failures))
    end
    return true
end
