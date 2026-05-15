-- agent_todo.lua
-- Site-agent session todo list (not durable memory).
--
-- Storage: SAME SQLite file as chat history:
--   workspaces/<uid>/<slug>/.chat.db  table agent_todo
--
-- chat_history.clear / replace_all only touch chat_message — todos survive
-- compact, but clear conversation deletes them explicitly via M.clear().
--
-- Status:
--   pending | in_progress | done
-- done items stay for DONE_KEEP_SECS so the UI can show a brief "done" style,
-- then are hard-deleted on subsequent list/snapshot calls.
--
-- prompt_block / slug_prompt_block: inject only the current task into system so
-- mid-loop / post-compact continuation sees what to work on next (not the full queue).

local sqlite3 = require "sqlite_compat"
local json    = require "fan.json"
local utils   = require "fan.utils"
local chat_history = require "chat_history"

local M = {}
local DEFAULT_THREAD_ID = (chat_history and chat_history.DEFAULT_THREAD_ID) or "main"

local function resolve_thread_id(opts)
    opts = opts or {}
    local tid = opts.thread_id
    if chat_history and chat_history.normalize_thread_id then
        local n = chat_history.normalize_thread_id(tid)
        if n then return n end
    end
    if tid == nil or tid == "" then return DEFAULT_THREAD_ID end
    if type(tid) == "string" then return tid end
    return DEFAULT_THREAD_ID
end

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local DONE_KEEP_SECS = 10
local MAX_TITLE_LEN = 200
local MAX_DETAILS_LEN = 4000
local MAX_ITEMS = 50

-- ---------------------------------------------------------------------------
-- path / open via chat_history (shared .chat.db)
-- ---------------------------------------------------------------------------

function M.slug_dir(user_id, slug)
    if user_id and user_id ~= 0 then
        return WORKSPACES .. "/" .. tostring(user_id) .. "/" .. tostring(slug)
    end
    return WORKSPACES .. "/" .. tostring(slug)
end

local function strip_err(msg)
    msg = tostring(msg or "error")
    return msg:match(":%d+:%s*(.*)$") or msg
end

local function get_handle(user_id, slug)
    if not slug or slug == "" then
        return nil, "slug required for site todo"
    end
    return chat_history.open_slug(M.slug_dir(user_id, slug))
end

-- Idempotent: existing open handles (pre-upgrade) may lack agent_todo / thread_id.
local function ensure_table(db)
    local rc = db:exec([[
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
    ]])
    if rc ~= sqlite3.OK then
        error(db:errmsg() or "agent_todo table failed")
    end
    local has_thread = false
    for row in db:nrows("PRAGMA table_info(agent_todo)") do
        if row.name == "thread_id" then has_thread = true; break end
    end
    if not has_thread then
        local arc = db:exec("ALTER TABLE agent_todo ADD COLUMN thread_id TEXT NOT NULL DEFAULT 'main'")
        if arc ~= sqlite3.OK then
            error(db:errmsg() or "agent_todo add thread_id failed")
        end
    end
    db:exec("UPDATE agent_todo SET thread_id = 'main' WHERE thread_id IS NULL OR thread_id = ''")
    db:exec([[
        CREATE INDEX IF NOT EXISTS idx_agent_todo_thread_status
            ON agent_todo(thread_id, status, sort_order ASC, created_at ASC)
    ]])
end

--- Run fn(db). If opts.db / opts.ch provided, borrow without refcount change.
local function with_db(opts, fn)
    opts = opts or {}
    local owned_ch = nil
    local db
    if opts.db then
        db = opts.db
    elseif opts.ch and opts.ch.db then
        db = opts.ch.db
    else
        local ok_h, ch_or_err, herr = pcall(get_handle, opts.user_id, opts.slug)
        if not ok_h then
            return nil, strip_err(ch_or_err)
        end
        if not ch_or_err then
            return nil, herr or "cannot open todo db"
        end
        owned_ch = ch_or_err
        db = owned_ch.db
    end
    local ok, a, b, c = pcall(function()
        ensure_table(db)
        return fn(db)
    end)
    if owned_ch then
        pcall(function() owned_ch:close() end)
    end
    if not ok then
        return nil, strip_err(a)
    end
    return a, b, c
end

function M.evict(user_id, slug)
    local dir = M.slug_dir(user_id, slug)
    chat_history.evict(dir .. "/.chat.db")
end

-- ---------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------

local function now()
    return utils.gettime()
end

local function gen_id()
    local t = math.floor(now() * 1000)
    local r = math.random(0, 0xFFFFFF)
    return string.format("t%013d%06x", t % 10000000000000, r)
end

local function normalize_text(s, max_len, field)
    if s == nil then return nil end
    if type(s) ~= "string" then
        return nil, field .. " must be a string"
    end
    s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
    s = s:match("^%s*(.-)%s*$") or ""
    if s == "" then return nil end
    if #s > max_len then s = s:sub(1, max_len) end
    return s
end

local function row_to_item(row)
    -- Never store nil fields: strict json.encode on SSE todo_update is not pcall'd.
    local item = {
        id = row.id,
        title = row.title or "",
        status = row.status or "pending",
        sort_order = tonumber(row.sort_order) or 0,
        created_at = tonumber(row.created_at) or 0,
        updated_at = tonumber(row.updated_at) or 0,
    }
    if row.details and row.details ~= "" then
        item.details = row.details
    end
    local ca = tonumber(row.completed_at)
    if ca and ca > 0 then item.completed_at = ca end
    return item
end

local function purge_expired_done(db, thread_id)
    local cutoff = now() - DONE_KEEP_SECS
    local tid = thread_id or DEFAULT_THREAD_ID
    local stmt = db:prepare(
        "DELETE FROM agent_todo WHERE thread_id = ? AND status = 'done' AND completed_at IS NOT NULL AND completed_at < ?"
    )
    if not stmt then return end
    stmt:bind(1, tid)
    stmt:bind(2, cutoff)
    stmt:step()
    stmt:finalize()
end

local function fetch_by_id(db, id)
    local stmt = db:prepare("SELECT * FROM agent_todo WHERE id = ?")
    if not stmt then error(db:errmsg() or "prepare failed") end
    stmt:bind(1, id)
    local row
    for r in stmt:nrows() do row = r end
    stmt:finalize()
    return row
end

local function next_sort_order(db, thread_id)
    local n = 0
    local tid = thread_id or DEFAULT_THREAD_ID
    local stmt = db:prepare("SELECT COALESCE(MAX(sort_order), 0) AS n FROM agent_todo WHERE thread_id = ?")
    if stmt then
        stmt:bind(1, tid)
        for row in stmt:nrows() do
            n = tonumber(row.n) or 0
        end
        stmt:finalize()
    end
    return n + 1
end

local function list_rows(db, include_done, thread_id)
    local tid = thread_id or DEFAULT_THREAD_ID
    purge_expired_done(db, tid)
    local sql
    if include_done then
        sql = [[SELECT * FROM agent_todo WHERE thread_id = ?
                ORDER BY CASE status
                    WHEN 'in_progress' THEN 0
                    WHEN 'pending' THEN 1
                    WHEN 'done' THEN 2
                    ELSE 3 END,
                    sort_order ASC, created_at ASC]]
    else
        sql = [[SELECT * FROM agent_todo WHERE thread_id = ? AND status != 'done'
                ORDER BY CASE status WHEN 'in_progress' THEN 0 ELSE 1 END,
                    sort_order ASC, created_at ASC]]
    end
    local items = json.array()
    local stmt = db:prepare(sql)
    if not stmt then return items end
    stmt:bind(1, tid)
    for row in stmt:nrows() do
        table.insert(items, row_to_item(row))
    end
    stmt:finalize()
    return items
end

local function first_pending(db, thread_id)
    local tid = thread_id or DEFAULT_THREAD_ID
    local stmt = db:prepare([[
        SELECT * FROM agent_todo WHERE thread_id = ? AND status = 'pending'
        ORDER BY sort_order ASC, created_at ASC LIMIT 1
    ]])
    if not stmt then error(db:errmsg() or "prepare failed") end
    stmt:bind(1, tid)
    local row
    for r in stmt:nrows() do row = r end
    stmt:finalize()
    return row
end

local function current_in_progress(db, thread_id)
    local tid = thread_id or DEFAULT_THREAD_ID
    local stmt = db:prepare(
        "SELECT * FROM agent_todo WHERE thread_id = ? AND status = 'in_progress' LIMIT 1"
    )
    if not stmt then error(db:errmsg() or "prepare failed") end
    stmt:bind(1, tid)
    local row
    for r in stmt:nrows() do row = r end
    stmt:finalize()
    return row
end

function M.current(opts)
    opts = opts or {}
    local tid = resolve_thread_id(opts)
    return with_db(opts, function(db)
        local row = current_in_progress(db, tid)
        if not row then return nil end
        return row_to_item(row)
    end)
end

-- Snapshot for UI / tool results: active items + recent done (within keep window).
function M.snapshot(opts)
    opts = opts or {}
    local tid = resolve_thread_id(opts)
    return with_db(opts, function(db)
        local items = list_rows(db, true, tid)
        return { items = items, done_keep_secs = DONE_KEEP_SECS, thread_id = tid }
    end)
end

function M.list(opts)
    return M.snapshot(opts)
end

-- ---------------------------------------------------------------------------
-- System injection: current task only (done omitted; queue tail not injected)
-- ---------------------------------------------------------------------------

-- Keep status + id so the model can call todo_update (including status=done).
local function render_prompt_line(item)
    local title = (item.title or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    title = title:gsub("\n+", " "):match("^%s*(.-)%s*$") or ""
    local line = string.format("- [%s] id=%s | %s",
        item.status or "pending",
        item.id or "?",
        title)
    if item.details and item.details ~= "" then
        local d = item.details:gsub("\r\n", "\n"):gsub("\r", "\n")
        d = d:gsub("\n+", " "):match("^%s*(.-)%s*$") or ""
        if d ~= "" then
            line = line .. " | " .. d
        end
    end
    return line
end

--- Build a system-prompt block for the current task only.
--- opts may include thread_id (default main).
function M.prompt_block(opts)
    opts = opts or {}
    local tid = resolve_thread_id(opts)
    local res = with_db(opts, function(db)
        return list_rows(db, false, tid)
    end)
    if not res or type(res) ~= "table" or #res == 0 then
        return ""
    end

    local current = res[1]
    local line = render_prompt_line(current)
    if not line or line == "" then
        return ""
    end

    return "\n\n## Current Task\n"
        .. "Work on this task (use id with `todo action=\"update\"`; on complete continue `next` if returned):\n"
        .. line
end

-- slug_prompt_block(user_id, slug, db_or_ch?, thread_id?)
function M.slug_prompt_block(user_id, slug, db_or_ch, thread_id)
    local opts = { user_id = user_id, slug = slug, thread_id = thread_id }
    if db_or_ch then
        if type(db_or_ch) == "table" and db_or_ch.db then
            opts.ch = db_or_ch
        else
            opts.db = db_or_ch
        end
    end
    return M.prompt_block(opts)
end

-- opts.prioritize=true: insert at front (min sort_order - 1), demote any
-- current in_progress to pending, and mark this item in_progress.
-- Used by pre-turn compact to park the user's latest message as Current Task.
function M.add(opts)
    opts = opts or {}
    local title, terr = normalize_text(opts.title, MAX_TITLE_LEN, "title")
    if not title then return nil, terr or "title is required" end
    local details = normalize_text(opts.details, MAX_DETAILS_LEN, "details")
    local tid = resolve_thread_id(opts)
    -- details optional; normalize_text returns nil for empty — keep nil

    return with_db(opts, function(db)
        purge_expired_done(db, tid)
        local count = 0
        local cstmt = db:prepare(
            "SELECT COUNT(*) AS n FROM agent_todo WHERE thread_id = ? AND status != 'done'"
        )
        if cstmt then
            cstmt:bind(1, tid)
            for row in cstmt:nrows() do
                count = tonumber(row.n) or 0
            end
            cstmt:finalize()
        end
        if count >= MAX_ITEMS then
            error("todo list full (max " .. MAX_ITEMS .. " active items)")
        end

        local id = opts.id
        if type(id) ~= "string" or id == "" then id = gen_id() end
        local ts = now()
        local prioritize = opts.prioritize == true
        local order
        local status
        if prioritize then
            -- Front of the active queue so prompt_block / list_rows pick it first.
            local min_order = 1
            local mstmt = db:prepare(
                "SELECT COALESCE(MIN(sort_order), 1) AS n FROM agent_todo WHERE thread_id = ? AND status != 'done'"
            )
            if mstmt then
                mstmt:bind(1, tid)
                for row in mstmt:nrows() do
                    min_order = tonumber(row.n) or 1
                end
                mstmt:finalize()
            end
            order = min_order - 1
            local cur = current_in_progress(db, tid)
            if cur then
                local dem = db:prepare(
                    "UPDATE agent_todo SET status='pending', updated_at=? WHERE id=?"
                )
                if dem then
                    dem:bind(1, ts)
                    dem:bind(2, cur.id)
                    dem:step()
                    dem:finalize()
                end
            end
            status = "in_progress"
        else
            order = next_sort_order(db, tid)
            status = "pending"
            -- Auto-start if nothing is in progress and this is the first active item.
            if not current_in_progress(db, tid) and count == 0 then
                status = "in_progress"
            end
        end

        local stmt = db:prepare([[
            INSERT INTO agent_todo (id, title, details, status, sort_order, completed_at, thread_id, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?)
        ]])
        if not stmt then error(db:errmsg() or "prepare failed") end
        stmt:bind(1, id)
        stmt:bind(2, title)
        stmt:bind(3, details) -- nil → SQL NULL (same as agent_memory key bind)
        stmt:bind(4, status)
        stmt:bind(5, order)
        stmt:bind(6, tid)
        stmt:bind(7, ts)
        stmt:bind(8, ts)
        local rc = stmt:step()
        stmt:finalize()
        if rc ~= sqlite3.DONE then
            error(db:errmsg() or "insert failed")
        end

        local items = list_rows(db, true, tid)
        local item = row_to_item({
            id = id, title = title, details = details, status = status,
            sort_order = order, created_at = ts, updated_at = ts,
        })
        return { ok = true, item = item, items = items, done_keep_secs = DONE_KEEP_SECS, thread_id = tid }
    end)
end

local function promote_next_pending(db, tid, ts)
    local next_row = first_pending(db, tid)
    if not next_row then return nil end
    local up = db:prepare("UPDATE agent_todo SET status='in_progress', updated_at=? WHERE id=?")
    if up then
        up:bind(1, ts)
        up:bind(2, next_row.id)
        up:step()
        up:finalize()
    end
    next_row.status = "in_progress"
    next_row.updated_at = ts
    return row_to_item(next_row)
end

-- Normalize status aliases: complete/completed → done.
local function normalize_todo_status(raw)
    if raw == nil then return nil end
    local s = tostring(raw)
    if s == "complete" or s == "completed" then
        s = "done"
    end
    if s ~= "pending" and s ~= "in_progress" and s ~= "done" then
        return nil, "status must be pending, in_progress, or done (aliases: complete, completed)"
    end
    return s
end

local function todo_not_found()
    return "todo item not found in current thread; call todo action=\"list\" to refresh ids"
end

function M.update(opts)
    opts = opts or {}
    local id = opts.id
    if type(id) ~= "string" or id == "" then
        return nil, "id is required"
    end
    local call_tid = resolve_thread_id(opts)

    return with_db(opts, function(db)
        local row = fetch_by_id(db, id)
        if not row then error(todo_not_found()) end
        -- Isolate boards: id is globally unique but must belong to caller's thread.
        local tid = row.thread_id or DEFAULT_THREAD_ID
        if tid ~= call_tid then error(todo_not_found()) end
        purge_expired_done(db, tid)

        local want_status = nil
        if opts.status ~= nil then
            local s, serr = normalize_todo_status(opts.status)
            if not s then error(serr or "invalid status") end
            want_status = s
        end

        -- Mark done (replaces former todo_complete). Idempotent if already done.
        if want_status == "done" then
            local ts = now()
            if row.status ~= "done" then
                if opts.title ~= nil or opts.details ~= nil then
                    -- Allow last-minute title/details tweak before closing.
                    local title = row.title
                    local details = row.details
                    if opts.title ~= nil then
                        local t, err = normalize_text(opts.title, MAX_TITLE_LEN, "title")
                        if not t then error(err or "title is required") end
                        title = t
                    end
                    if opts.details ~= nil then
                        if opts.details == "" then
                            details = nil
                        else
                            local d, err = normalize_text(opts.details, MAX_DETAILS_LEN, "details")
                            if err then error(err) end
                            details = d
                        end
                    end
                    local ust = db:prepare([[
                        UPDATE agent_todo SET title=?, details=?, status='done', completed_at=?, updated_at=? WHERE id=?
                    ]])
                    if not ust then error(db:errmsg() or "prepare failed") end
                    ust:bind(1, title)
                    ust:bind(2, details)
                    ust:bind(3, ts)
                    ust:bind(4, ts)
                    ust:bind(5, id)
                    local rc = ust:step()
                    ust:finalize()
                    if rc ~= sqlite3.DONE then
                        error(db:errmsg() or "update failed")
                    end
                else
                    local stmt = db:prepare([[
                        UPDATE agent_todo SET status='done', completed_at=?, updated_at=? WHERE id=?
                    ]])
                    if not stmt then error(db:errmsg() or "prepare failed") end
                    stmt:bind(1, ts)
                    stmt:bind(2, ts)
                    stmt:bind(3, id)
                    local rc = stmt:step()
                    stmt:finalize()
                    if rc ~= sqlite3.DONE then
                        error(db:errmsg() or "complete failed")
                    end
                end
            end

            -- Auto-promote next pending (same as former todo_complete).
            local next_item = promote_next_pending(db, tid, ts)

            return {
                ok = true,
                id = id,
                next = next_item,
                items = list_rows(db, true, tid),
                done_keep_secs = DONE_KEEP_SECS,
                thread_id = tid,
            }
        end

        if row.status == "done" then error("cannot update a done todo") end

        local title = row.title
        local details = row.details
        if opts.title ~= nil then
            local t, err = normalize_text(opts.title, MAX_TITLE_LEN, "title")
            if not t then error(err or "title is required") end
            title = t
        end
        if opts.details ~= nil then
            if opts.details == "" then
                details = nil
            else
                local d, err = normalize_text(opts.details, MAX_DETAILS_LEN, "details")
                if err then error(err) end
                details = d
            end
        end

        local status = row.status
        if want_status ~= nil then
            if want_status == "in_progress" then
                -- Only one in_progress per thread: demote the current one.
                local cur = current_in_progress(db, tid)
                if cur and cur.id ~= id then
                    local dem = db:prepare("UPDATE agent_todo SET status='pending', updated_at=? WHERE id=?")
                    if dem then
                        dem:bind(1, now())
                        dem:bind(2, cur.id)
                        dem:step()
                        dem:finalize()
                    end
                end
            end
            status = want_status
        end

        local ts = now()
        local stmt = db:prepare([[
            UPDATE agent_todo SET title=?, details=?, status=?, updated_at=? WHERE id=?
        ]])
        if not stmt then error(db:errmsg() or "prepare failed") end
        stmt:bind(1, title)
        stmt:bind(2, details)
        stmt:bind(3, status)
        stmt:bind(4, ts)
        stmt:bind(5, id)
        local rc = stmt:step()
        stmt:finalize()
        if rc ~= sqlite3.DONE then
            error(db:errmsg() or "update failed")
        end

        local items = list_rows(db, true, tid)
        return {
            ok = true,
            item = row_to_item({
                id = id, title = title, details = details, status = status,
                sort_order = row.sort_order, completed_at = row.completed_at,
                created_at = row.created_at, updated_at = ts,
            }),
            items = items,
            done_keep_secs = DONE_KEEP_SECS,
            thread_id = tid,
        }
    end)
end

-- Backward-compatible alias (no longer exposed as a tool).
function M.complete(opts)
    opts = opts or {}
    opts.status = "done"
    return M.update(opts)
end

function M.remove(opts)
    opts = opts or {}
    local id = opts.id
    if type(id) ~= "string" or id == "" then
        return nil, "id is required"
    end
    local call_tid = resolve_thread_id(opts)

    return with_db(opts, function(db)
        local row = fetch_by_id(db, id)
        if not row then error(todo_not_found()) end
        -- Isolate boards: id is globally unique but must belong to caller's thread.
        local tid = row.thread_id or DEFAULT_THREAD_ID
        if tid ~= call_tid then error(todo_not_found()) end
        purge_expired_done(db, tid)

        local was_in_progress = (row.status == "in_progress")
        local stmt = db:prepare("DELETE FROM agent_todo WHERE id = ?")
        if not stmt then error(db:errmsg() or "prepare failed") end
        stmt:bind(1, id)
        stmt:step()
        local changes = db:changes()
        stmt:finalize()
        if changes == 0 then error(todo_not_found()) end

        local next_item = nil
        if was_in_progress then
            local next_row = first_pending(db, tid)
            if next_row then
                local ts = now()
                local up = db:prepare("UPDATE agent_todo SET status='in_progress', updated_at=? WHERE id=?")
                if up then
                    up:bind(1, ts)
                    up:bind(2, next_row.id)
                    up:step()
                    up:finalize()
                end
                next_row.status = "in_progress"
                next_row.updated_at = ts
                next_item = row_to_item(next_row)
            end
        end

        return {
            ok = true,
            id = id,
            next = next_item,
            items = list_rows(db, true, tid),
            done_keep_secs = DONE_KEEP_SECS,
            thread_id = tid,
        }
    end)
end

function M.clear(opts)
    opts = opts or {}
    local tid = resolve_thread_id(opts)
    return with_db(opts, function(db)
        local stmt = db:prepare("DELETE FROM agent_todo WHERE thread_id = ?")
        if stmt then
            stmt:bind(1, tid)
            stmt:step()
            stmt:finalize()
        end
        return { ok = true, items = json.array(), done_keep_secs = DONE_KEEP_SECS, thread_id = tid }
    end)
end

function M.tool_dispatch(name, args, opts)
    opts = opts or {}
    args = args or {}
    local base = {
        user_id = opts.user_id,
        slug = opts.slug,
        db = opts.db,
        ch = opts.ch,
        thread_id = opts.thread_id or args.thread_id,
    }

    -- Tool results for the model are slim (like memory_add/update → ok+id).
    -- UI gets the full list via SSE todo_update (api re-snapshots after tools).
    if name == "todo_list" then
        local res, err = M.list(base)
        if not res then return nil, err end
        return res
    elseif name == "todo_add" then
        local res, err = M.add({
            user_id = base.user_id, slug = base.slug, db = base.db, ch = base.ch,
            title = args.title, details = args.details, id = args.id,
            thread_id = base.thread_id,
        })
        if not res then return nil, err end
        local id = res.item and res.item.id or nil
        return { ok = true, id = id }
    elseif name == "todo_update" then
        if not args.id or args.id == "" then
            return nil, "id is required for todo_update"
        end
        if args.title == nil and args.details == nil and args.status == nil then
            return nil, "nothing to update"
        end
        local res, err = M.update({
            user_id = base.user_id, slug = base.slug, db = base.db, ch = base.ch,
            id = args.id, title = args.title, details = args.details, status = args.status,
            thread_id = base.thread_id,
        })
        if not res then return nil, err end
        local id = (res.item and res.item.id) or res.id or args.id
        local out = { ok = true, id = id }
        if res.next then
            out.next = res.next
            out.message = "Please continue: fetch and process the next todo (see `next`)."
        end
        return out
    elseif name == "todo_remove" then
        if not args.id or args.id == "" then
            return nil, "id is required for todo_remove"
        end
        local res, err = M.remove({
            user_id = base.user_id, slug = base.slug, db = base.db, ch = base.ch,
            id = args.id,
            thread_id = base.thread_id,
        })
        if not res then return nil, err end
        local out = { ok = true, id = res.id }
        if res.next then
            out.next = res.next
            out.message = "Please continue: fetch and process the next todo (see `next`)."
        end
        return out
    elseif name == "todo_complete" then
        -- Removed as a tool; keep a clear error if an old prompt still calls it.
        return nil, "todo_complete was removed; use todo_update with status=\"done\" (or \"complete\")"
    end
    return nil, "unknown todo tool: " .. tostring(name)
end

M.DONE_KEEP_SECS = DONE_KEEP_SECS

return M
