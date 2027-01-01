-- chat_history.lua
-- Single-store chat history: SQLite only (no L1/L2 read caches).
--
-- Write: append / append_all / replace_all / clear → chat_message rows
-- Read:  load_for_ai (model context), each_message / load_messages (UI, with id),
--        build_json_array (archive / one-shot HTTP snapshot)
--
-- Threads: chat_message.thread_id (default "main") + chat_thread metadata.
-- Memory/widgets stay site-scoped; messages/todos are per-thread.
-- Concurrent forks share one DB handle — always pass thread_id (do not stash
-- "current thread" on the handle).
--
-- History transport hot path: splice SQL TEXT blobs (tool_calls, multimodal)
-- and only C-json-encode scalar strings. Avoid per-row decode→table→encode.

local sqlite3 = require "sqlite_compat"
local json    = require "fan.json"
local lfs     = require "lfs"

local DEFAULT_THREAD_ID = "main"
local MAX_THREAD_ID_LEN = 64

-- Normalize / validate thread_id. Empty/nil → "main".
local function normalize_thread_id(tid)
    if tid == nil or tid == "" then
        return DEFAULT_THREAD_ID
    end
    if type(tid) ~= "string" then
        return nil, "thread_id must be a string"
    end
    if #tid > MAX_THREAD_ID_LEN then
        return nil, "thread_id too long"
    end
    if not tid:match("^[%w_%-]+$") then
        return nil, "thread_id has invalid characters"
    end
    return tid
end

-- Multimodal user content is stored as a JSON array string in the TEXT column.
-- Prefix avoids colliding with ordinary tool/JSON text payloads that happen to
-- start with "[".
local MM_PREFIX = "\x1emm:"

local function encode_content_for_storage(content)
    if type(content) == "string" then
        return content
    end
    if type(content) ~= "table" then
        return nil
    end
    local ok, encoded = pcall(json.encode, content)
    if not ok or type(encoded) ~= "string" then
        return nil
    end
    return MM_PREFIX .. encoded
end

local function decode_content_from_storage(content)
    if type(content) ~= "string" or content == "" then
        return content
    end
    if content:sub(1, #MM_PREFIX) ~= MM_PREFIX then
        return content
    end
    local raw = content:sub(#MM_PREFIX + 1)
    local ok, parts = pcall(json.decode, raw)
    if ok and type(parts) == "table" then
        return parts
    end
    return content
end

-- C json.encode for a Lua string → quoted JSON string (or '""' on failure).
local function json_quote(s)
    local ok, enc = pcall(json.encode, s)
    if ok and type(enc) == "string" then return enc end
    return '""'
end

-- Append common chat_message fields into parts[] for transport JSON.
-- with_type: include "type":"message" (SSE events).
-- Multimodal content and tool_calls are already JSON text → splice as-is.
local function append_row_json_fields(parts, row, with_id, with_type)
    if with_type then
        parts[#parts + 1] = '"type":"message"'
    end
    if with_id and row.id ~= nil then
        parts[#parts + 1] = '"id":' .. tostring(math.floor(tonumber(row.id) or 0))
    end
    parts[#parts + 1] = '"role":' .. json_quote(row.role or "")
    if row.model and row.model ~= "" then
        parts[#parts + 1] = '"model":' .. json_quote(row.model)
    end

    if row.content and row.content ~= "" then
        if row.content:sub(1, #MM_PREFIX) == MM_PREFIX then
            parts[#parts + 1] = '"content":' .. row.content:sub(#MM_PREFIX + 1)
        else
            parts[#parts + 1] = '"content":' .. json_quote(row.content)
        end
    elseif row.role ~= "assistant" and row.role ~= "tool" then
        parts[#parts + 1] = '"content":""'
    end

    if row.reasoning and row.reasoning ~= "" then
        parts[#parts + 1] = '"reasoning":' .. json_quote(row.reasoning)
    end

    if row.tool_calls and row.tool_calls ~= "" then
        parts[#parts + 1] = '"tool_calls":' .. row.tool_calls
    end

    if row.tool_call_id and row.tool_call_id ~= "" then
        parts[#parts + 1] = '"tool_call_id":' .. json_quote(row.tool_call_id)
    end

    if with_id and row.duration_ms ~= nil then
        local n = tonumber(row.duration_ms)
        if n then
            parts[#parts + 1] = '"duration_ms":' .. tostring(math.floor(n))
        end
    end

    -- Unix seconds when the row was persisted (send/receive time for UI).
    if with_id and row.created_at ~= nil then
        local n = tonumber(row.created_at)
        if n then
            parts[#parts + 1] = '"created_at":' .. tostring(math.floor(n))
        end
    end

    -- Per-iteration usage (already JSON text from DB; pass through).
    if with_id and row.usage and row.usage ~= "" then
        parts[#parts + 1] = '"usage":' .. row.usage
    end
end

-- type=message event object as JSON text (no per-row tool_calls decode).
local function row_to_message_event_json(row)
    local parts = {}
    append_row_json_fields(parts, row, true, true)
    return "{" .. table.concat(parts, ",") .. "}"
end

-- Archive / snapshot object JSON (no type field).
local function row_to_json(row)
    local parts = {}
    append_row_json_fields(parts, row, true, false)
    return "{" .. table.concat(parts, ",") .. "}"
end

local function clean_tool_calls(tc)
    if type(tc) == "string" then
        local ok, arr = pcall(json.decode, tc)
        if not ok or type(arr) ~= "table" then return tc end
        tc = arr
    end
    if type(tc) ~= "table" then return nil end
    local cleaned = {}
    for _, item in ipairs(tc) do
        local c = {}
        for k, v in pairs(item) do
            if k ~= "_el" then c[k] = v end
        end
        -- Persist function.arguments as a JSON string; missing/null breaks strict
        -- chat/completions gateways on later rounds ("function.arguments must be defined").
        if type(c["function"]) == "table" then
            local fn = c["function"]
            local args = fn.arguments
            if type(args) ~= "string" or args == "" then
                if type(args) == "table" then
                    local ok_a, enc = pcall(json.encode, args)
                    fn.arguments = (ok_a and type(enc) == "string" and enc ~= "") and enc or "{}"
                else
                    fn.arguments = "{}"
                end
            end
        end
        table.insert(cleaned, c)
    end
    local ok2, s = pcall(json.encode, cleaned)
    return ok2 and s or nil
end

local function normalize_duration_ms(v)
    if v == nil then return nil end
    local n = tonumber(v)
    if not n then return nil end
    n = math.floor(n)
    if n < 0 then n = 0 end
    return n
end

local function normalize_msg(msg)
    if type(msg) ~= "table" or type(msg.role) ~= "string" then return nil end
    local content = nil
    if type(msg.content) == "string" then
        content = msg.content
    elseif type(msg.content) == "table" then
        content = encode_content_for_storage(msg.content)
    end
    local reasoning = type(msg.reasoning) == "string" and msg.reasoning or nil
    local tool_calls = msg.tool_calls and clean_tool_calls(msg.tool_calls) or nil
    -- Drop assistant messages with no content and no tool_calls. Strict
    -- gateways reject them with "content or tool_calls must be set"; reasoning
    -- alone is not accepted by openai-compatible upstreams, so a reasoning-only
    -- assistant is unusable and must not be stored either. Usage rows are a
    -- separate durable message type and intentionally have no content.
    -- Covers append / append_all / replace_all (rollback) at the single
    -- storage entry point.
    if msg.role == "assistant"
        and (content == nil or content == "")
        and (tool_calls == nil or tool_calls == "" or tool_calls == "[]") then
        return nil
    end
    -- Serialize per-iteration usage as JSON text (not sent to AI).
    local usage_str = nil
    if type(msg.usage) == "table" then
        local ok_u, u = pcall(json.encode, msg.usage)
        if ok_u and type(u) == "string" then usage_str = u end
    end
    return {
        role         = msg.role,
        content      = content,
        reasoning    = reasoning,
        reasoning_opaque = (type(msg.reasoning_opaque) == "string" and msg.reasoning_opaque ~= "")
            and msg.reasoning_opaque or nil,
        model        = type(msg.model) == "string" and msg.model or nil,
        tool_calls   = tool_calls,
        tool_call_id = type(msg.tool_call_id) == "string" and msg.tool_call_id or nil,
        duration_ms  = normalize_duration_ms(msg.duration_ms),
        usage        = usage_str,
    }
end

local function bind_and_insert(stmt, row, created_at, thread_id)
    stmt:bind_values(
        row.role, row.content, row.reasoning, row.model, row.tool_calls, row.tool_call_id,
        row.duration_ms, row.usage, thread_id or DEFAULT_THREAD_ID, created_at, row.reasoning_opaque
    )
    local ok, result = pcall(stmt.step, stmt)
    local reset_ok, reset_err = pcall(stmt.reset, stmt)
    if not ok then error(result, 0) end
    if not reset_ok then error(reset_err, 0) end
end

local function row_to_msg(row, with_id)
    local msg = { role = row.role }
    if with_id and row.id ~= nil then
        msg.id = tonumber(row.id) or row.id
    end
    if row.content and row.content ~= "" then
        msg.content = decode_content_from_storage(row.content)
    end
    if row.reasoning and row.reasoning ~= "" then
        msg.reasoning = row.reasoning
    end
    if row.reasoning_opaque and row.reasoning_opaque ~= "" then
        msg.reasoning_opaque = row.reasoning_opaque
    end
    if row.model and row.model ~= "" then
        msg.model = row.model
    end
    if row.tool_calls and row.tool_calls ~= "" then
        local ok, tc = pcall(json.decode, row.tool_calls)
        if ok then msg.tool_calls = tc end
    end
    if row.tool_call_id and row.tool_call_id ~= "" then
        msg.tool_call_id = row.tool_call_id
    end
    if with_id and row.duration_ms ~= nil then
        local n = tonumber(row.duration_ms)
        if n then msg.duration_ms = math.floor(n) end
    end
    if with_id and row.created_at ~= nil then
        local n = tonumber(row.created_at)
        if n then msg.created_at = math.floor(n) end
    end
    if row.thread_id and row.thread_id ~= "" then
        msg.thread_id = row.thread_id
    end
    if with_id and row.usage and row.usage ~= "" then
        local ok_u, u = pcall(json.decode, row.usage)
        if ok_u and type(u) == "table" then msg.usage = u end
    end
    return msg
end

local function table_has_column(db, table_name, col)
    for row in db:nrows("PRAGMA table_info(" .. table_name .. ")") do
        if row.name == col then return true end
    end
    return false
end

-- CREATE TABLE IF NOT EXISTS is a no-op when chat_message already exists without
-- thread_id. Do NOT create thread_id indexes here — ensure_thread_schema ALTERs
-- the column first, then creates indexes. New DBs still get thread_id via the
-- CREATE TABLE below; legacy DBs get it via ALTER in ensure_thread_schema.
local SCHEMA_SQL = [[
CREATE TABLE IF NOT EXISTS chat_message (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    role        TEXT    NOT NULL,
    content     TEXT,
    reasoning   TEXT,
    model       TEXT,
    tool_calls  TEXT,
    tool_call_id TEXT,
    duration_ms INTEGER,
    usage       TEXT,
    thread_id   TEXT    NOT NULL DEFAULT 'main',
    created_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS chat_thread (
    id                 TEXT PRIMARY KEY,
    title              TEXT,
    parent_thread_id   TEXT,
    forked_from_msg_id INTEGER,
    ui_hidden          INTEGER NOT NULL DEFAULT 0,
    archived           INTEGER NOT NULL DEFAULT 0,
    ephemeral          INTEGER NOT NULL DEFAULT 0,
    last_system_prompt TEXT,
    created_at         INTEGER NOT NULL,
    updated_at         INTEGER NOT NULL
);
]]

local AGENT_LIVE_USAGE_TABLE_SQL = [[
CREATE TABLE IF NOT EXISTS agent_live_usage (
    thread_id   TEXT PRIMARY KEY,
    usage_json  TEXT NOT NULL,
    updated_at  INTEGER NOT NULL
);
]]

local AGENT_MEMORY_TABLE_SQL = [[
CREATE TABLE IF NOT EXISTS agent_memory (
    id          TEXT PRIMARY KEY,
    key         TEXT,
    category    TEXT NOT NULL DEFAULT 'note',
    content     TEXT NOT NULL,
    tags        TEXT,
    importance  INTEGER NOT NULL DEFAULT 3,
    source      TEXT NOT NULL DEFAULT 'agent',
    created_at  REAL NOT NULL,
    updated_at  REAL NOT NULL
);
]]

local AGENT_MEMORY_UNIQUE_KEY_SQL = [[
CREATE UNIQUE INDEX IF NOT EXISTS idx_agent_memory_key
    ON agent_memory(key) WHERE key IS NOT NULL AND key != ''
]]
local AGENT_MEMORY_RANK_INDEX_SQL = [[
CREATE INDEX IF NOT EXISTS idx_agent_memory_rank
    ON agent_memory(importance DESC, updated_at DESC)
]]

local AGENT_TODO_TABLE_SQL = [[
CREATE TABLE IF NOT EXISTS agent_todo (
    id           TEXT PRIMARY KEY,
    title        TEXT NOT NULL,
    details      TEXT,
    status       TEXT NOT NULL DEFAULT 'pending',
    sort_order   INTEGER NOT NULL DEFAULT 0,
    completed_at REAL,
    thread_id    TEXT NOT NULL DEFAULT 'main',
    created_at   REAL NOT NULL,
    updated_at   REAL NOT NULL
);
]]
local AGENT_TODO_STATUS_INDEX_SQL = [[
CREATE INDEX IF NOT EXISTS idx_agent_todo_status_order
    ON agent_todo(status, sort_order ASC, created_at ASC)
]]

local WIDGETS_TABLE_SQL = [[
CREATE TABLE IF NOT EXISTS widgets (
    widget_id   TEXT PRIMARY KEY,
    strip_json  TEXT,
    body_json   TEXT,
    runtime_ref TEXT,
    model_json  TEXT,
    source_slug TEXT,
    updated_at  REAL NOT NULL,
    created_at  REAL NOT NULL
);
]]
local WIDGETS_UPDATED_INDEX_SQL = [[
CREATE INDEX IF NOT EXISTS idx_widgets_updated
    ON widgets(updated_at DESC)
]]

local handle_mt = {}
handle_mt.__index = handle_mt

local function ensure_duration_ms_column(db)
    if not table_has_column(db, "chat_message", "duration_ms") then
        local rc = db:exec("ALTER TABLE chat_message ADD COLUMN duration_ms INTEGER")
        if rc ~= sqlite3.OK then
            error("[chat_history] add duration_ms failed: " .. db:errmsg())
        end
    end
end

local function ensure_usage_column(db)
    if not table_has_column(db, "chat_message", "usage") then
        db:exec("ALTER TABLE chat_message ADD COLUMN usage TEXT")
    end
end

local function ensure_model_column(db)
    if not table_has_column(db, "chat_message", "model") then
        db:exec("ALTER TABLE chat_message ADD COLUMN model TEXT")
    end
end

-- Encrypted thinking signature (Copilot reasoning_opaque) replayed to the API.
local function ensure_reasoning_opaque_column(db)
    if not table_has_column(db, "chat_message", "reasoning_opaque") then
        db:exec("ALTER TABLE chat_message ADD COLUMN reasoning_opaque TEXT")
    end
end

-- Existing DBs created before threads: add column + backfill + ensure main thread row.
local function ensure_thread_schema(db)
    if not table_has_column(db, "chat_message", "thread_id") then
        local rc = db:exec("ALTER TABLE chat_message ADD COLUMN thread_id TEXT NOT NULL DEFAULT 'main'")
        if rc ~= sqlite3.OK then
            error("[chat_history] add thread_id failed: " .. (db:errmsg() or "unknown"))
        end
    end
    db:exec("UPDATE chat_message SET thread_id = 'main' WHERE thread_id IS NULL OR thread_id = ''")
    db:exec([[
        CREATE INDEX IF NOT EXISTS idx_chat_message_thread_id
            ON chat_message(thread_id, id)
    ]])
    db:exec([[
        CREATE TABLE IF NOT EXISTS chat_thread (
            id                 TEXT PRIMARY KEY,
            title              TEXT,
            parent_thread_id   TEXT,
            forked_from_msg_id INTEGER,
            ui_hidden          INTEGER NOT NULL DEFAULT 0,
            archived           INTEGER NOT NULL DEFAULT 0,
            ephemeral          INTEGER NOT NULL DEFAULT 0,
            last_system_prompt TEXT,
            created_at         INTEGER NOT NULL,
            updated_at         INTEGER NOT NULL
        )
    ]])
    -- Legacy DBs: add newer thread metadata columns.
    if not table_has_column(db, "chat_thread", "ephemeral") then
        local erc = db:exec("ALTER TABLE chat_thread ADD COLUMN ephemeral INTEGER NOT NULL DEFAULT 0")
        if erc ~= sqlite3.OK then
            error("[chat_history] add chat_thread.ephemeral failed: " .. (db:errmsg() or "unknown"))
        end
    end
    if not table_has_column(db, "chat_thread", "last_system_prompt") then
        local prc = db:exec("ALTER TABLE chat_thread ADD COLUMN last_system_prompt TEXT")
        if prc ~= sqlite3.OK then
            error("[chat_history] add chat_thread.last_system_prompt failed: " .. (db:errmsg() or "unknown"))
        end
    end
    db:exec("UPDATE chat_thread SET ephemeral = 0 WHERE ephemeral IS NULL")
    local now = os.time()
    local has_main = false
    for _ in db:nrows("SELECT 1 AS n FROM chat_thread WHERE id = 'main' LIMIT 1") do
        has_main = true
    end
    if not has_main then
        local stmt = db:prepare([[
            INSERT INTO chat_thread (id, title, parent_thread_id, forked_from_msg_id, ui_hidden, archived, ephemeral, created_at, updated_at)
            VALUES ('main', 'Main', NULL, NULL, 0, 0, 0, ?, ?)
        ]])
        if stmt then
            stmt:bind_values(now, now)
            stmt:step()
            stmt:finalize()
        end
    end
end

local function ensure_agent_memory_schema(db)
    local rc = db:exec(AGENT_MEMORY_TABLE_SQL)
    if rc ~= sqlite3.OK then
        error("[chat_history] agent_memory table failed: " .. (db:errmsg() or "unknown"))
    end
    local urc = db:exec(AGENT_MEMORY_UNIQUE_KEY_SQL)
    if urc ~= sqlite3.OK then
        error("[chat_history] agent_memory unique key index failed: " .. (db:errmsg() or "unknown"))
    end
    local rrc = db:exec(AGENT_MEMORY_RANK_INDEX_SQL)
    if rrc ~= sqlite3.OK then
        print("[chat_history] agent_memory rank index warning: " .. (db:errmsg() or "unknown"))
    end
end

local function ensure_agent_live_usage_schema(db)
    local rc = db:exec(AGENT_LIVE_USAGE_TABLE_SQL)
    if rc ~= sqlite3.OK then
        error("[chat_history] agent_live_usage table failed: " .. (db:errmsg() or "unknown"))
    end
end

local function ensure_agent_todo_schema(db)
    local rc = db:exec(AGENT_TODO_TABLE_SQL)
    if rc ~= sqlite3.OK then
        error("[chat_history] agent_todo table failed: " .. (db:errmsg() or "unknown"))
    end
    if not table_has_column(db, "agent_todo", "thread_id") then
        local arc = db:exec("ALTER TABLE agent_todo ADD COLUMN thread_id TEXT NOT NULL DEFAULT 'main'")
        if arc ~= sqlite3.OK then
            error("[chat_history] add agent_todo.thread_id failed: " .. (db:errmsg() or "unknown"))
        end
    end
    db:exec("UPDATE agent_todo SET thread_id = 'main' WHERE thread_id IS NULL OR thread_id = ''")
    db:exec([[
        CREATE INDEX IF NOT EXISTS idx_agent_todo_thread_status
            ON agent_todo(thread_id, status, sort_order ASC, created_at ASC)
    ]])
    local irc = db:exec(AGENT_TODO_STATUS_INDEX_SQL)
    if irc ~= sqlite3.OK then
        print("[chat_history] agent_todo status index warning: " .. (db:errmsg() or "unknown"))
    end
end

local function ensure_widgets_schema(db)
    local rc = db:exec(WIDGETS_TABLE_SQL)
    if rc ~= sqlite3.OK then
        error("[chat_history] widgets table failed: " .. (db:errmsg() or "unknown"))
    end
    if not table_has_column(db, "widgets", "source_slug") then
        local arc = db:exec("ALTER TABLE widgets ADD COLUMN source_slug TEXT")
        if arc ~= sqlite3.OK then
            error("[chat_history] add widgets.source_slug failed: " .. (db:errmsg() or "unknown"))
        end
    end
    local irc = db:exec(WIDGETS_UPDATED_INDEX_SQL)
    if irc ~= sqlite3.OK then
        print("[chat_history] widgets updated index warning: " .. (db:errmsg() or "unknown"))
    end
end

local open_handles = {}

local function hard_close(self)
    if self.stmt_insert then
        pcall(function() self.stmt_insert:finalize() end)
        self.stmt_insert = nil
    end
    if self.db then
        pcall(function() self.db:close() end)
        self.db = nil
    end
    self.refcount = 0
    if self.db_path and open_handles[self.db_path] == self then
        open_handles[self.db_path] = nil
    end
end

local function resolve_thread_arg(thread_id)
    local tid = normalize_thread_id(thread_id)
    if not tid then return DEFAULT_THREAD_ID end
    return tid
end

local function touch_thread_updated(db, thread_id, ts)
    local stmt = db:prepare("UPDATE chat_thread SET updated_at = ? WHERE id = ?")
    if not stmt then return end
    stmt:bind_values(ts or os.time(), thread_id)
    stmt:step()
    stmt:finalize()
end

local function open(db_path)
    local existing = open_handles[db_path]
    if existing and existing.db then
        existing.refcount = (existing.refcount or 1) + 1
        return existing
    end

    local db = sqlite3.open(db_path)
    if not db then
        error("[chat_history] cannot open " .. db_path)
    end
    sqlite3.apply_journal_mode(db)
    db:exec("PRAGMA synchronous=NORMAL")
    db:exec("PRAGMA foreign_keys=ON")
    -- Do NOT VACUUM on open: cost scales with DB size and blocked WS accept when
    -- get_slug_chat_db ran before websocket_accept (large history → multi-second openMs).
    -- auto_vacuum FULL is also set-once / schema concern; leave default for hot open.
    local src, serr = db:exec(SCHEMA_SQL)
    if src ~= sqlite3.OK and sqlite3.fallback_to_delete_if_wal_io_error(db, serr or db:errmsg()) then
        src, serr = db:exec(SCHEMA_SQL)
    end
    if src ~= sqlite3.OK then
        local em = db:errmsg() or serr
        pcall(function() db:close() end)
        error("[chat_history] schema failed: " .. (em or "unknown"))
    end
    ensure_duration_ms_column(db)
    ensure_usage_column(db)
    ensure_model_column(db)
    ensure_reasoning_opaque_column(db)
    ensure_thread_schema(db)
    ensure_agent_memory_schema(db)
    ensure_agent_live_usage_schema(db)
    ensure_agent_todo_schema(db)
    ensure_widgets_schema(db)

    local stmt_insert = db:prepare([[
        INSERT INTO chat_message (role, content, reasoning, model, tool_calls, tool_call_id, duration_ms, usage, thread_id, created_at, reasoning_opaque)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ]])
    if not stmt_insert then
        local em = db:errmsg()
        pcall(function() db:close() end)
        error("[chat_history] prepare insert failed: " .. (em or "unknown"))
    end

    local h = setmetatable({
        db          = db,
        stmt_insert = stmt_insert,
        db_path     = db_path,
        refcount    = 1,
    }, handle_mt)

    -- Drop legacy L2 file cache if present (no longer used).
    pcall(os.remove, db_path:gsub("%.db$", "_cache"))

    open_handles[db_path] = h
    return h
end

function handle_mt:ensure_thread(thread_id, meta)
    local tid = resolve_thread_arg(thread_id)
    meta = meta or {}
    local now = os.time()
    local exists = false
    local stmt = self.db:prepare("SELECT 1 AS n FROM chat_thread WHERE id = ? LIMIT 1")
    if stmt then
        stmt:bind_values(tid)
        if stmt:step() == sqlite3.ROW then exists = true end
        stmt:finalize()
    end
    if exists then return tid end
    local ins = self.db:prepare([[
        INSERT INTO chat_thread (id, title, parent_thread_id, forked_from_msg_id, ui_hidden, archived, ephemeral, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    ]])
    if not ins then return nil, self.db:errmsg() end
    local title = meta.title
    if type(title) ~= "string" or title == "" then
        title = (tid == DEFAULT_THREAD_ID) and "Main" or tid
    end
    ins:bind_values(
        tid,
        title,
        type(meta.parent_thread_id) == "string" and meta.parent_thread_id or nil,
        tonumber(meta.forked_from_msg_id),
        meta.ui_hidden and 1 or 0,
        meta.archived and 1 or 0,
        meta.ephemeral and 1 or 0,
        now,
        now
    )
    local rc = ins:step()
    ins:finalize()
    if rc ~= sqlite3.DONE then return nil, self.db:errmsg() end
    return tid
end

-- Dispatch threads are durable, visible conversation history. This also
-- repairs metadata on threads created by older dispatch implementations.
function handle_mt:make_thread_visible(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare(
        "UPDATE chat_thread SET ui_hidden = 0, ephemeral = 0, updated_at = ? WHERE id = ?"
    )
    if not stmt then return false, self.db:errmsg() end
    stmt:bind_values(os.time(), tid)
    local rc = stmt:step()
    stmt:finalize()
    return rc == sqlite3.DONE
end

-- Persist the exact system prompt used for the latest model request on a thread.
-- Manual/pre-turn compact reuses this snapshot so dynamic memory/todo changes do
-- not invalidate the cached conversation prefix before the expensive summary call.
function handle_mt:set_last_system_prompt(thread_id, prompt)
    if type(prompt) ~= "string" or prompt == "" then return nil, "prompt required" end
    local tid = resolve_thread_arg(thread_id)
    self:ensure_thread(tid)
    local stmt = self.db:prepare([[
        UPDATE chat_thread SET last_system_prompt = ?, updated_at = ?
        WHERE id = ? AND IFNULL(last_system_prompt, '') != ?
    ]])
    if not stmt then return nil, self.db:errmsg() or "prepare failed" end
    stmt:bind_values(prompt, os.time(), tid, prompt)
    local rc = stmt:step()
    stmt:finalize()
    if rc ~= sqlite3.DONE then return nil, self.db:errmsg() or "update failed" end
    return true
end

function handle_mt:get_last_system_prompt(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("SELECT last_system_prompt FROM chat_thread WHERE id = ?")
    if not stmt then return nil end
    stmt:bind_values(tid)
    local prompt
    if stmt:step() == sqlite3.ROW then prompt = stmt:get_value(0) end
    stmt:finalize()
    if type(prompt) ~= "string" or prompt == "" then return nil end
    return prompt
end

function handle_mt:clear_last_system_prompt(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare(
        "UPDATE chat_thread SET last_system_prompt = NULL, updated_at = ? WHERE id = ?")
    if not stmt then return nil, self.db:errmsg() or "prepare failed" end
    stmt:bind_values(os.time(), tid)
    local rc = stmt:step()
    stmt:finalize()
    if rc ~= sqlite3.DONE then return nil, self.db:errmsg() or "update failed" end
    return true
end

-- Returns new row id, or nil if msg invalid. thread_id optional (default main).
-- On success, stamps msg.id path via caller and msg.created_at for live events.
function handle_mt:append(msg, thread_id)
    local row = normalize_msg(msg)
    if not row then return nil end
    local tid = resolve_thread_arg(thread_id or (msg and msg.thread_id))
    self:ensure_thread(tid)
    local now = os.time()
    bind_and_insert(self.stmt_insert, row, now, tid)
    local id = self.db:last_insert_rowid()
    touch_thread_updated(self.db, tid, now)
    if type(msg) == "table" then
        msg.created_at = now
    end
    return id
end

function handle_mt:append_all(msgs, thread_id)
    if not msgs or #msgs == 0 then return end
    local tid = resolve_thread_arg(thread_id)
    self:ensure_thread(tid)
    self.db:exec("BEGIN")
    local now = os.time()
    for i, msg in ipairs(msgs) do
        local row = normalize_msg(msg)
        if row then
            local mt = resolve_thread_arg((msg and msg.thread_id) or tid)
            bind_and_insert(self.stmt_insert, row, now + i, mt)
        end
    end
    self.db:exec("COMMIT")
    touch_thread_updated(self.db, tid, now)
end

-- Replace messages in one thread only (default main).
function handle_mt:replace_all(msgs, thread_id)
    local tid = resolve_thread_arg(thread_id)
    self:ensure_thread(tid)
    self.db:exec("BEGIN")
    local del = self.db:prepare("DELETE FROM chat_message WHERE thread_id = ?")
    if del then
        del:bind_values(tid)
        del:step()
        del:finalize()
    end
    if msgs and #msgs > 0 then
        local now = os.time()
        for i, msg in ipairs(msgs) do
            local row = normalize_msg(msg)
            if row then
                bind_and_insert(self.stmt_insert, row, now + i, tid)
            end
        end
    end
    self.db:exec("COMMIT")
    touch_thread_updated(self.db, tid, os.time())
    sqlite3.wal_checkpoint(self.db, "TRUNCATE")
end

function handle_mt:update_user_content(message_id, content, thread_id)
    local mid = tonumber(message_id)
    if not mid then return nil, "invalid message id" end
    local encoded = nil
    if type(content) == "string" then
        encoded = content
    elseif type(content) == "table" then
        encoded = encode_content_for_storage(content)
    end
    if encoded == nil then return nil, "invalid content" end
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("UPDATE chat_message SET content = ? WHERE id = ? AND thread_id = ? AND role = 'user'")
    if not stmt then return nil, self.db:errmsg() or "prepare failed" end
    stmt:bind_values(encoded, mid, tid)
    stmt:step()
    local changed = self.db:changes()
    stmt:finalize()
    if not changed or changed <= 0 then return nil, "message not found" end
    touch_thread_updated(self.db, tid, os.time())
    sqlite3.wal_checkpoint(self.db, "TRUNCATE")
    return true
end

function handle_mt:clear(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local del = self.db:prepare("DELETE FROM chat_message WHERE thread_id = ?")
    if del then
        del:bind_values(tid)
        del:step()
        del:finalize()
    end
    touch_thread_updated(self.db, tid, os.time())
end

function handle_mt:load_for_ai(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local msgs = json.array()
    local stmt = self.db:prepare("SELECT * FROM chat_message WHERE thread_id = ? ORDER BY id")
    if not stmt then return msgs end
    stmt:bind_values(tid)
    for row in stmt:nrows() do
        local msg = row_to_msg(row, false)
        if msg.role ~= "usage"
            and not (msg.role == "notification" and msg.content == "__stream_incomplete__") then
            table.insert(msgs, msg)
        end
    end
    stmt:finalize()
    return msgs
end

function handle_mt:load_messages(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local msgs = json.array()
    local stmt = self.db:prepare("SELECT * FROM chat_message WHERE thread_id = ? ORDER BY id")
    if not stmt then return msgs end
    stmt:bind_values(tid)
    for row in stmt:nrows() do
        table.insert(msgs, row_to_msg(row, true))
    end
    stmt:finalize()
    return msgs
end

function handle_mt:each_message(fn, thread_id)
    if type(fn) ~= "function" then return end
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("SELECT * FROM chat_message WHERE thread_id = ? ORDER BY id")
    if not stmt then return end
    stmt:bind_values(tid)
    for row in stmt:nrows() do
        if fn(row_to_msg(row, true)) == false then
            stmt:finalize()
            return
        end
    end
    stmt:finalize()
end

function handle_mt:each_message_event_json(fn, thread_id)
    if type(fn) ~= "function" then return end
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("SELECT * FROM chat_message WHERE thread_id = ? ORDER BY id")
    if not stmt then return end
    stmt:bind_values(tid)
    for row in stmt:nrows() do
        if fn(row_to_message_event_json(row)) == false then
            stmt:finalize()
            return
        end
    end
    stmt:finalize()
end

-- Prefer (batch_size, fn, thread_id). Also accepts (fn, thread_id).
function handle_mt:each_history_messages_batch_sse(batch_size, fn, thread_id)
    if type(batch_size) == "function" then
        thread_id = fn
        fn = batch_size
        batch_size = 40
    end
    if type(fn) ~= "function" then return 0 end
    batch_size = tonumber(batch_size) or 40
    if batch_size < 1 then batch_size = 40 end
    local tid = resolve_thread_arg(thread_id)
    local objs = {}
    local total = 0
    local function flush()
        if #objs == 0 then return end
        local n = #objs
        -- Include thread_id so shared-bus clients can ignore other fork tabs.
        fn('data: {"type":"history_messages","thread_id":'
            .. json.encode(tid) .. ',"messages":['
            .. table.concat(objs, ",") .. "]}\n\n", n)
        total = total + n
        objs = {}
    end
    local stmt = self.db:prepare("SELECT * FROM chat_message WHERE thread_id = ? ORDER BY id")
    if not stmt then return 0 end
    stmt:bind_values(tid)
    for row in stmt:nrows() do
        objs[#objs + 1] = row_to_message_event_json(row)
        if #objs >= batch_size then flush() end
    end
    stmt:finalize()
    flush()
    return total
end

function handle_mt:each_message_for_ui_remount(fn, thread_id)
    if type(fn) ~= "function" then return end
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare(
        "SELECT id, role, content, tool_call_id FROM chat_message WHERE thread_id = ? AND role IN ('assistant','tool') ORDER BY id"
    )
    if not stmt then return end
    stmt:bind_values(tid)
    for row in stmt:nrows() do
        if type(row.content) == "string" and row.content ~= "" then
            local msg = { role = row.role, content = row.content }
            if row.id ~= nil then msg.id = tonumber(row.id) or row.id end
            if row.tool_call_id and row.tool_call_id ~= "" then
                msg.tool_call_id = row.tool_call_id
            end
            if fn(msg) == false then
                stmt:finalize()
                return
            end
        end
    end
    stmt:finalize()
end

function handle_mt:last_id(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare(
        "SELECT id FROM chat_message WHERE thread_id = ? ORDER BY id DESC LIMIT 1"
    )
    if not stmt then return 0 end
    stmt:bind_values(tid)
    local id = 0
    if stmt:step() == sqlite3.ROW then
        id = tonumber(stmt:get_value(0)) or 0
    end
    stmt:finalize()
    return id
end

function handle_mt:build_json_array(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local parts = {}
    local stmt = self.db:prepare("SELECT * FROM chat_message WHERE thread_id = ? ORDER BY id")
    if not stmt then return "[]" end
    stmt:bind_values(tid)
    for row in stmt:nrows() do
        parts[#parts + 1] = row_to_json(row)
    end
    stmt:finalize()
    if #parts == 0 then return "[]" end
    return "[" .. table.concat(parts, ",") .. "]"
end

function handle_mt:count(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("SELECT COUNT(*) AS n FROM chat_message WHERE thread_id = ?")
    if not stmt then return 0 end
    stmt:bind_values(tid)
    local n = 0
    if stmt:step() == sqlite3.ROW then
        n = tonumber(stmt:get_value(0)) or 0
    end
    stmt:finalize()
    return n
end

function handle_mt:fork_thread(opts)
    opts = opts or {}
    local src = resolve_thread_arg(opts.from_thread_id or opts.parent_thread_id)
    -- Inclusive cut (UI / API): id <= bound. Optional exclusive cut for tool forks:
    -- before_msg_id → id < bound (excludes current-turn assistant tool_calls).
    local from_msg_id = tonumber(opts.from_msg_id or opts.forked_from_msg_id)
    if from_msg_id and from_msg_id < 1 then from_msg_id = nil end
    local before_msg_id = tonumber(opts.before_msg_id or opts.exclusive_before)
    if before_msg_id and before_msg_id < 1 then before_msg_id = nil end
    -- Empty fork: no history copy (tool keep_history=false).
    local copy_history = opts.copy_history
    if copy_history == nil then copy_history = true end
    local new_id = opts.thread_id or opts.id
    if type(new_id) ~= "string" or new_id == "" then
        new_id = "t_" .. tostring(os.time()) .. "_" .. string.format("%04x", math.random(0, 0xffff))
    end
    local tid, nerr = normalize_thread_id(new_id)
    if not tid then return nil, nerr end
    if tid == DEFAULT_THREAD_ID then
        return nil, "cannot fork onto main"
    end
    local exists = false
    local chk = self.db:prepare("SELECT 1 FROM chat_thread WHERE id = ? LIMIT 1")
    if chk then
        chk:bind_values(tid)
        if chk:step() == sqlite3.ROW then exists = true end
        chk:finalize()
    end
    if exists then return nil, "thread already exists" end

    -- Record cut tip for metadata. Prefer exclusive bound when set.
    local tip_meta = before_msg_id or from_msg_id
    if copy_history and not tip_meta then
        local tip = self:last_id(src)
        if tip and tip > 0 then
            from_msg_id = tip
            tip_meta = tip
        end
    end

    local title = opts.title
    if type(title) ~= "string" or title == "" then title = "Fork" end
    local ephemeral = opts.ephemeral and 1 or 0
    local now = os.time()
    self.db:exec("BEGIN")
    local source_system_prompt = nil
    do
        local prompt_stmt = self.db:prepare(
            "SELECT last_system_prompt FROM chat_thread WHERE id = ?")
        if prompt_stmt then
            prompt_stmt:bind_values(src)
            if prompt_stmt:step() == sqlite3.ROW then
                source_system_prompt = prompt_stmt:get_value(0)
            end
            prompt_stmt:finalize()
        end
    end
    local ins = self.db:prepare([[
        INSERT INTO chat_thread (id, title, parent_thread_id, forked_from_msg_id, ui_hidden, archived, ephemeral, last_system_prompt, created_at, updated_at)
        VALUES (?, ?, ?, ?, 0, 0, ?, ?, ?, ?)
    ]])
    if not ins then
        self.db:exec("ROLLBACK")
        return nil, self.db:errmsg()
    end
    ins:bind_values(tid, title, src, tip_meta, ephemeral, source_system_prompt, now, now)
    if ins:step() ~= sqlite3.DONE then
        local em = self.db:errmsg()
        ins:finalize()
        self.db:exec("ROLLBACK")
        return nil, em
    end
    ins:finalize()

    local n_copy = 0
    if copy_history then
        local sel
        if before_msg_id then
            -- Tool keep_history: strict less-than cut (exclude current tool_calls row).
            sel = self.db:prepare(
                "SELECT role, content, reasoning, reasoning_opaque, model, tool_calls, tool_call_id, duration_ms, usage, created_at FROM chat_message WHERE thread_id = ? AND id < ? ORDER BY id"
            )
            if not sel then
                self.db:exec("ROLLBACK")
                return nil, self.db:errmsg()
            end
            sel:bind_values(src, before_msg_id)
        elseif from_msg_id then
            -- tip or explicit cut → same id <= bound (full copy when tip is last id).
            sel = self.db:prepare(
                "SELECT role, content, reasoning, reasoning_opaque, model, tool_calls, tool_call_id, duration_ms, usage, created_at FROM chat_message WHERE thread_id = ? AND id <= ? ORDER BY id"
            )
            if not sel then
                self.db:exec("ROLLBACK")
                return nil, self.db:errmsg()
            end
            sel:bind_values(src, from_msg_id)
        else
            -- Empty source thread.
            sel = self.db:prepare(
                "SELECT role, content, reasoning, reasoning_opaque, model, tool_calls, tool_call_id, duration_ms, usage, created_at FROM chat_message WHERE thread_id = ? ORDER BY id"
            )
            if not sel then
                self.db:exec("ROLLBACK")
                return nil, self.db:errmsg()
            end
            sel:bind_values(src)
        end
        for row in sel:nrows() do
            self.stmt_insert:bind_values(
                row.role, row.content, row.reasoning, row.model, row.tool_calls, row.tool_call_id,
                row.duration_ms, row.usage, tid, row.created_at or now, row.reasoning_opaque
            )
            self.stmt_insert:step()
            self.stmt_insert:reset()
            n_copy = n_copy + 1
        end
        sel:finalize()
    end
    self.db:exec("COMMIT")
    return tid, nil, n_copy
end

function handle_mt:list_threads(opts)
    opts = opts or {}
    -- Do not repair visibility here: close_thread intentionally persists
    -- ui_hidden=1, including for reusable dispatch tabs. Creation, explicit
    -- open_thread and new Cron turns are responsible for restoring visibility.
    -- Tab bar: Main leftmost; other forks left→right by creation time so the
    -- newest tab sits just left of the dashed "Fork" button (not after Main).
    local sql
    if opts.include_hidden then
        sql = "SELECT * FROM chat_thread ORDER BY CASE id WHEN 'main' THEN 0 ELSE 1 END, created_at ASC, id ASC"
    else
        sql = "SELECT * FROM chat_thread WHERE ui_hidden = 0 AND archived = 0 ORDER BY CASE id WHEN 'main' THEN 0 ELSE 1 END, created_at ASC, id ASC"
    end
    local out = json.array()
    for row in self.db:nrows(sql) do
        local item = {
            id = row.id,
            title = row.title or row.id,
            ui_hidden = (tonumber(row.ui_hidden) or 0) ~= 0,
            archived = (tonumber(row.archived) or 0) ~= 0,
            ephemeral = (tonumber(row.ephemeral) or 0) ~= 0,
            created_at = tonumber(row.created_at) or 0,
            updated_at = tonumber(row.updated_at) or 0,
        }
        if row.parent_thread_id and row.parent_thread_id ~= "" then
            item.parent_thread_id = row.parent_thread_id
        end
        if row.forked_from_msg_id then
            item.forked_from_msg_id = tonumber(row.forked_from_msg_id)
        end
        out[#out + 1] = item
    end
    return out
end

-- Count tool-created ephemeral forks (for soft cap before create).
function handle_mt:count_ephemeral_threads()
    local n = 0
    local stmt = self.db:prepare(
        "SELECT COUNT(*) AS n FROM chat_thread WHERE ephemeral = 1 AND id != ?"
    )
    if not stmt then return 0 end
    stmt:bind_values(DEFAULT_THREAD_ID)
    if stmt:step() == sqlite3.ROW then
        n = tonumber(stmt:get_value(0)) or 0
    end
    stmt:finalize()
    return n
end

-- Load one thread metadata row (or nil). Uses prepared bind (no SQL string concat).
function handle_mt:get_thread(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("SELECT * FROM chat_thread WHERE id = ? LIMIT 1")
    if not stmt then return nil end
    stmt:bind_values(tid)
    local item = nil
    for row in stmt:nrows() do
        item = {
            id = row.id,
            title = row.title or row.id,
            ui_hidden = (tonumber(row.ui_hidden) or 0) ~= 0,
            archived = (tonumber(row.archived) or 0) ~= 0,
            ephemeral = (tonumber(row.ephemeral) or 0) ~= 0,
            created_at = tonumber(row.created_at) or 0,
            updated_at = tonumber(row.updated_at) or 0,
        }
        if row.parent_thread_id and row.parent_thread_id ~= "" then
            item.parent_thread_id = row.parent_thread_id
        end
        if row.forked_from_msg_id then
            item.forked_from_msg_id = tonumber(row.forked_from_msg_id)
        end
        break
    end
    stmt:finalize()
    return item
end

function handle_mt:set_thread_hidden(thread_id, hidden)
    local tid = resolve_thread_arg(thread_id)
    if tid == DEFAULT_THREAD_ID and hidden then
        return false, "cannot hide main"
    end
    local stmt = self.db:prepare("UPDATE chat_thread SET ui_hidden = ?, updated_at = ? WHERE id = ?")
    if not stmt then return false, self.db:errmsg() end
    stmt:bind_values(hidden and 1 or 0, os.time(), tid)
    local rc = stmt:step()
    stmt:finalize()
    return rc == sqlite3.DONE
end

function handle_mt:set_thread_title(thread_id, title)
    local tid = resolve_thread_arg(thread_id)
    if type(title) ~= "string" or title == "" then
        return false, "title required"
    end
    local stmt = self.db:prepare("UPDATE chat_thread SET title = ?, updated_at = ? WHERE id = ?")
    if not stmt then return false, self.db:errmsg() end
    stmt:bind_values(title, os.time(), tid)
    local rc = stmt:step()
    stmt:finalize()
    return rc == sqlite3.DONE
end

function handle_mt:delete_thread(thread_id)
    local tid, err = normalize_thread_id(thread_id)
    if not tid then return false, err end
    if tid == DEFAULT_THREAD_ID then
        return false, "cannot delete main"
    end
    self.db:exec("BEGIN")
    local d1 = self.db:prepare("DELETE FROM chat_message WHERE thread_id = ?")
    if d1 then d1:bind_values(tid); d1:step(); d1:finalize() end
    local d2 = self.db:prepare("DELETE FROM agent_todo WHERE thread_id = ?")
    if d2 then d2:bind_values(tid); d2:step(); d2:finalize() end
    local d_live = self.db:prepare("DELETE FROM agent_live_usage WHERE thread_id = ?")
    if d_live then d_live:bind_values(tid); d_live:step(); d_live:finalize() end
    local d3 = self.db:prepare("DELETE FROM chat_thread WHERE id = ?")
    if d3 then d3:bind_values(tid); d3:step(); d3:finalize() end
    self.db:exec("COMMIT")
    return true
end

function handle_mt:read_live_usage(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("SELECT usage_json FROM agent_live_usage WHERE thread_id = ? LIMIT 1")
    if not stmt then return nil end
    stmt:bind_values(tid)
    local value = nil
    for row in stmt:nrows() do
        value = row.usage_json
        break
    end
    stmt:finalize()
    if type(value) ~= "string" or value == "" then return nil end
    local ok, data = pcall(json.decode, value)
    return ok and type(data) == "table" and data or nil
end

function handle_mt:write_live_usage(thread_id, data)
    local tid = resolve_thread_arg(thread_id)
    if type(data) ~= "table" then return false, "usage must be a table" end
    local ok, encoded = pcall(json.encode, data)
    if not ok or type(encoded) ~= "string" then return false, "usage encode failed" end
    local stmt = self.db:prepare([[
        INSERT INTO agent_live_usage (thread_id, usage_json, updated_at) VALUES (?, ?, ?)
        ON CONFLICT(thread_id) DO UPDATE SET usage_json=excluded.usage_json, updated_at=excluded.updated_at
    ]])
    if not stmt then return false, self.db:errmsg() end
    stmt:bind_values(tid, encoded, os.time())
    local rc = stmt:step()
    stmt:finalize()
    return rc == sqlite3.DONE, rc == sqlite3.DONE and nil or self.db:errmsg()
end

function handle_mt:clear_live_usage(thread_id)
    local tid = resolve_thread_arg(thread_id)
    local stmt = self.db:prepare("DELETE FROM agent_live_usage WHERE thread_id = ?")
    if not stmt then return false, self.db:errmsg() end
    stmt:bind_values(tid)
    local rc = stmt:step()
    stmt:finalize()
    return rc == sqlite3.DONE, rc == sqlite3.DONE and nil or self.db:errmsg()
end

function handle_mt:widget_upsert(row)
    if not self.db or type(row) ~= "table" then return false, "invalid" end
    local id = row.widget_id or row.id
    if type(id) ~= "string" or id == "" then return false, "widget_id required" end
    if id:sub(1, 5) == "auto:" then return false, "auto ids are not durable" end
    local now = os.time()
    local strip_json = row.strip_json
    local body_json = row.body_json
    local runtime_ref = row.runtime_ref
    -- Treat "" like omit: SQL COALESCE only skips NULL, so empty string would
    -- erase a previously saved runtime script on model-only / event-path saves.
    if type(runtime_ref) == "string" and runtime_ref == "" then
        runtime_ref = nil
    end
    local model_json = row.model_json
    local source_slug = row.source_slug
    if type(row.strip) == "table" then
        local ok, enc = pcall(json.encode, row.strip)
        if not ok then return false, "invalid strip: " .. tostring(enc) end
        strip_json = enc
    end
    if type(row.body) == "table" then
        local ok, enc = pcall(json.encode, row.body)
        if not ok then return false, "invalid body: " .. tostring(enc) end
        body_json = enc
    end
    if type(row.model) == "table" then
        local ok, enc = pcall(json.encode, row.model)
        if not ok then return false, "invalid model: " .. tostring(enc) end
        model_json = enc
    end
    local created = row.created_at or now
    local updated = row.updated_at or now
    -- Explicit tool saves replace every persisted field; runtime/event saves keep
    -- the historical COALESCE merge semantics.
    local sql
    if row.replace == true then
        sql = [[
            INSERT INTO widgets (widget_id, strip_json, body_json, runtime_ref, model_json, source_slug, updated_at, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(widget_id) DO UPDATE SET
                strip_json=excluded.strip_json,
                body_json=excluded.body_json,
                runtime_ref=excluded.runtime_ref,
                model_json=excluded.model_json,
                source_slug=source_slug,
                updated_at=excluded.updated_at
        ]]
    else
        -- Preserve existing runtime_ref when caller omits it (nil): event-path
        -- upserts historically only passed model/strip/body and wiped the script.
        -- source_slug locks on first insert: keep the original owning slug, so a
        -- save from the WA canvas session cannot steal ownership of a site widget.
        sql = [[
            INSERT INTO widgets (widget_id, strip_json, body_json, runtime_ref, model_json, source_slug, updated_at, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(widget_id) DO UPDATE SET
                strip_json=COALESCE(excluded.strip_json, strip_json),
                body_json=COALESCE(excluded.body_json, body_json),
                runtime_ref=COALESCE(excluded.runtime_ref, runtime_ref),
                model_json=COALESCE(excluded.model_json, model_json),
                source_slug=COALESCE(source_slug, excluded.source_slug),
                updated_at=excluded.updated_at
        ]]
    end
    local stmt = self.db:prepare(sql)
    if not stmt then return false, self.db:errmsg() end
    stmt:bind_values(id, strip_json, body_json, runtime_ref, model_json, source_slug, updated, created)
    local rc = stmt:step()
    stmt:finalize()
    if rc ~= sqlite3.DONE then return false, self.db:errmsg() end
    return true
end

function handle_mt:widget_get(widget_id)
    if not self.db or not widget_id then return nil end
    local stmt = self.db:prepare(
        "SELECT widget_id, strip_json, body_json, runtime_ref, model_json, source_slug, updated_at, created_at FROM widgets WHERE widget_id = ?")
    if not stmt then return nil end
    stmt:bind_values(tostring(widget_id))
    local row = nil
    if stmt:step() == sqlite3.ROW then
        row = {
            widget_id = stmt:get_value(0),
            strip_json = stmt:get_value(1),
            body_json = stmt:get_value(2),
            runtime_ref = stmt:get_value(3),
            model_json = stmt:get_value(4),
            source_slug = stmt:get_value(5),
            updated_at = stmt:get_value(6),
            created_at = stmt:get_value(7),
        }
    end
    stmt:finalize()
    return row
end

function handle_mt:widget_delete(widget_id)
    if not self.db or not widget_id then return false end
    local stmt = self.db:prepare("DELETE FROM widgets WHERE widget_id = ?")
    if not stmt then return false end
    stmt:bind_values(tostring(widget_id))
    local rc = stmt:step()
    stmt:finalize()
    return rc == sqlite3.DONE
end

function handle_mt:widget_list(opts)
    opts = opts or {}
    local limit = tonumber(opts.limit) or 50
    if limit < 1 then limit = 1 end
    if limit > 200 then limit = 200 end
    local offset = tonumber(opts.offset) or 0
    if offset < 0 then offset = 0 end
    local sort = opts.sort == "id" and "widget_id ASC" or "updated_at DESC"
    local q = opts.q
    local sql, stmt
    if type(q) == "string" and q ~= "" then
        local like = "%" .. q:gsub("%%", "") .. "%"
        sql = "SELECT widget_id, strip_json, source_slug, updated_at, created_at FROM widgets WHERE widget_id LIKE ? OR IFNULL(strip_json,'') LIKE ? ORDER BY " .. sort .. " LIMIT ? OFFSET ?"
        stmt = self.db:prepare(sql)
        if not stmt then return json.array() end
        stmt:bind_values(like, like, limit, offset)
    else
        sql = "SELECT widget_id, strip_json, source_slug, updated_at, created_at FROM widgets ORDER BY " .. sort .. " LIMIT ? OFFSET ?"
        stmt = self.db:prepare(sql)
        if not stmt then return json.array() end
        stmt:bind_values(limit, offset)
    end
    local out = json.array()
    while stmt:step() == sqlite3.ROW do
        local item = {
            id = stmt:get_value(0),
            source_slug = stmt:get_value(2),
            updated_at = stmt:get_value(3),
            created_at = stmt:get_value(4),
        }
        local sj = stmt:get_value(1)
        if type(sj) == "string" and sj ~= "" then
            local ok, dec = pcall(json.decode, sj)
            if ok and type(dec) == "table" then item.strip = dec end
        end
        out[#out + 1] = item
    end
    stmt:finalize()
    return out
end

function handle_mt:close()
    if not self.db then
        self.refcount = 0
        return
    end
    local n = (self.refcount or 1) - 1
    if n > 0 then
        self.refcount = n
        return
    end
    hard_close(self)
end

function handle_mt:release()
    hard_close(self)
    if self.db_path then
        open_handles[self.db_path] = nil
    end
end

local M = {}

M.open = open
M.DEFAULT_THREAD_ID = DEFAULT_THREAD_ID
M.normalize_thread_id = normalize_thread_id

function M.open_slug(db_dir)
    lfs.mkdir(db_dir)
    local db_path = db_dir .. "/.chat.db"
    -- One-way migrate: historical WA file was .ws_agent_chat.db under user root.
    -- Prefer canonical .chat.db for every slug including __workspace_agent__.
    local legacy = db_dir .. "/.ws_agent_chat.db"
    local new_mode = lfs.attributes(db_path, "mode")
    local leg_mode = lfs.attributes(legacy, "mode")
    if new_mode ~= "file" and leg_mode == "file" then
        local ok_mv = os.rename(legacy, db_path)
        if ok_mv then
            pcall(os.rename, legacy:gsub("%.db$", "_cache"), db_path:gsub("%.db$", "_cache"))
        end
        -- If rename failed (e.g. cross-device), open will create empty .chat.db;
        -- leave legacy in place so a later attempt or manual move can recover.
    end
    return open(db_path)
end

function M.evict(db_path)
    if db_path then
        local h = open_handles[db_path]
        if h then
            pcall(function() h:release() end)
        end
        open_handles[db_path] = nil
        pcall(os.remove, db_path:gsub("%.db$", "_cache"))
    end
end

-- No process-level message cache anymore. Keep the diagnostic shape explicit so
-- generic LRU renderers never display missing fields for this SQLite-only store.
function M.stats()
    return {
        storage_only = true,
        size = 0,
        max_size = 0,
        bytes_used = 0,
        hits = 0,
        misses = 0,
        evictions = 0,
        note = "SQLite-only",
    }
end

-- Build a transport event for one persisted message (type=message).
function M.message_event(msg)
    if type(msg) ~= "table" or type(msg.role) ~= "string" then return nil end
    local e = { type = "message", role = msg.role }
    if msg.id ~= nil then e.id = msg.id end
    if msg.content ~= nil then e.content = msg.content end
    if msg.reasoning ~= nil then e.reasoning = msg.reasoning end
    if type(msg.model) == "string" and msg.model ~= "" then e.model = msg.model end
    if msg.tool_calls ~= nil then e.tool_calls = msg.tool_calls end
    if msg.tool_call_id ~= nil then e.tool_call_id = msg.tool_call_id end
    if msg.duration_ms ~= nil then e.duration_ms = msg.duration_ms end
    if msg.created_at ~= nil then
        local n = tonumber(msg.created_at)
        if n then e.created_at = math.floor(n) end
    end
    if type(msg.usage) == "table" then e.usage = msg.usage end
    -- Fork tabs share one site bus; clients filter on thread_id.
    if type(msg.thread_id) == "string" and msg.thread_id ~= "" then
        e.thread_id = msg.thread_id
    end
    return e
end

-- SSE frame for history_begin (C json.encode). Nested tables may fail strict
-- encode; retry without optional nested fields so the frame still ships.
function M.sse_history_begin(envelope, last_id)
    local e = {
        type = "history_begin",
        last_id = math.floor(tonumber(last_id) or 0),
    }
    if type(envelope) == "table" then
        if envelope.active then e.active = true end
        if type(envelope.session_id) == "string" and envelope.session_id ~= "" then
            e.session_id = envelope.session_id
        end
        if envelope.last_seq ~= nil then
            local n = tonumber(envelope.last_seq)
            if n then e.last_seq = math.floor(n) end
        end
        if type(envelope.pending) == "string" then
            e.pending = envelope.pending
        end
        if envelope.compact then e.compact = true end
        if envelope.usage ~= nil then e.usage = envelope.usage end
        if envelope.tasks ~= nil then e.tasks = envelope.tasks end
        if envelope.running_slugs ~= nil then e.running_slugs = envelope.running_slugs end
        if envelope.active_tool ~= nil then e.active_tool = envelope.active_tool end
        -- Fork tabs: client filters shared-bus / stale frames by thread_id.
        if type(envelope.thread_id) == "string" and envelope.thread_id ~= "" then
            e.thread_id = envelope.thread_id
        end
    end
    local ok, payload = pcall(json.encode, e)
    if not ok or type(payload) ~= "string" then
        e.usage, e.tasks, e.running_slugs = nil, nil, nil
        ok, payload = pcall(json.encode, e)
    end
    if ok and type(payload) == "string" then
        return "data: " .. payload .. "\n\n"
    end
    return nil
end

function M.sse_history_end(last_id, envelope)
    local e = {
        type = "history_end",
        last_id = math.floor(tonumber(last_id) or 0),
    }
    if type(envelope) == "table" then
        if envelope.active then e.active = true end
        if type(envelope.session_id) == "string" and envelope.session_id ~= "" then
            e.session_id = envelope.session_id
        end
        if type(envelope.thread_id) == "string" and envelope.thread_id ~= "" then
            e.thread_id = envelope.thread_id
        end
    end
    local ok, payload = pcall(json.encode, e)
    if ok and type(payload) == "string" then
        return "data: " .. payload .. "\n\n"
    end
    return nil
end

return M
