-- agent_memory.lua
-- Durable agent memory (survives chat clear / compact).
--
-- Storage: SAME SQLite file as chat history (one open connection path):
--   business slug → workspaces/<uid>/<slug>/.chat.db       table agent_memory
--   __workspace_agent__ → workspaces/<uid>/.chat.db         (WA L0; open_slug migrates legacy)
-- Legacy scope "workspace"/"ws" is an alias for slug=__workspace_agent__.
--
-- chat_history.clear / replace_all only touch chat_message — memory is safe.
--
-- Budget (1% of provider context_length) applies to panel write warnings only:
--   - Stored memory is NEVER auto-shrunk when switching to a smaller provider.
--   - prompt_block() injects ALL entries (no omit / truncate); keep entries short.
--   - Panel content edits over budget require user-confirmed compressed text.
-- Stable `key` enables upsert of the same logical fact.

local sqlite3 = require "sqlite_compat"
local json    = require "fan.json"
local utils   = require "fan.utils"
local chat_history = require "chat_history"

local M = {}

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local RESERVED_WA_SLUG = "__workspace_agent__"

local CATEGORIES = {
    preference = true,
    constraint = true,
    fact = true,
    decision = true,
    todo = true,
    note = true,
}

local KEY_RE = "^[%w][%w%._%-/]*$"
local MAX_CONTENT_CHARS = 128
local MAX_KEY_LEN = 128
local MAX_TAGS = 16
local MAX_TAG_LEN = 64
local DEFAULT_BUDGET = 512
local MIN_BUDGET = 256

M.RESERVED_WA_SLUG = RESERVED_WA_SLUG

-- ---------------------------------------------------------------------------
-- path / open via chat_history (shared chat DB file)
-- ---------------------------------------------------------------------------

function M.slug_dir(user_id, slug)
    -- WA reserved slug: user workspace root (same as workspace_base L0).
    if tostring(slug) == RESERVED_WA_SLUG then
        return M.ws_dir(user_id)
    end
    if user_id and user_id ~= 0 then
        return WORKSPACES .. "/" .. tostring(user_id) .. "/" .. tostring(slug)
    end
    return WORKSPACES .. "/" .. tostring(slug)
end

function M.ws_dir(user_id)
    if user_id and user_id ~= 0 then
        return WORKSPACES .. "/" .. tostring(user_id)
    end
    return WORKSPACES
end

--- Normalize opts: legacy scope workspace/ws → slug=__workspace_agent__, scope=slug.
function M.normalize_scope_opts(opts)
    opts = type(opts) == "table" and opts or {}
    local scope = opts.scope or "slug"
    local slug = opts.slug
    if scope == "workspace" or scope == "ws" then
        scope = "slug"
        if type(slug) ~= "string" or slug == "" then
            slug = RESERVED_WA_SLUG
        end
    end
    if tostring(slug) == RESERVED_WA_SLUG then
        scope = "slug"
    end
    opts.scope = scope
    opts.slug = slug
    return opts
end

-- chat_history.open_slug reuses live handles by db_path (refcount).
local function get_handle(scope, user_id, slug)
    -- Legacy callers may still pass scope=workspace without slug.
    if scope == "workspace" or scope == "ws" then
        slug = RESERVED_WA_SLUG
        scope = "slug"
    end
    if not slug or slug == "" then
        return nil, "slug required for site memory"
    end
    return chat_history.open_slug(M.slug_dir(user_id, slug))
end

local function strip_err(msg)
    msg = tostring(msg or "error")
    return msg:match(":%d+:%s*(.*)$") or msg
end

--- Run fn(db). If opts.db / opts.ch provided, borrow without refcount change.
local function with_db(opts, fn)
    opts = M.normalize_scope_opts(opts or {})
    local owned_ch = nil
    local db
    if opts.db then
        db = opts.db
    elseif opts.ch and opts.ch.db then
        db = opts.ch.db
    else
        local ok_h, ch_or_err, herr = pcall(get_handle, opts.scope or "slug", opts.user_id, opts.slug)
        if not ok_h then
            return nil, strip_err(ch_or_err)
        end
        if not ch_or_err then
            return nil, herr or "cannot open memory db"
        end
        owned_ch = ch_or_err
        db = owned_ch.db
    end
    local ok, a, b, c = pcall(fn, db)
    if owned_ch then
        pcall(function() owned_ch:close() end)
    end
    if not ok then
        return nil, strip_err(a)
    end
    return a, b, c
end

function M.evict(user_id, slug, scope)
    local dir
    if scope == "workspace" or scope == "ws" or tostring(slug) == RESERVED_WA_SLUG or not slug then
        dir = M.ws_dir(user_id)
    else
        dir = M.slug_dir(user_id, slug)
    end
    chat_history.evict(dir .. "/.chat.db")
    -- Drop any still-open legacy path handle after migrate.
    chat_history.evict(dir .. "/.ws_agent_chat.db")
end

-- ---------------------------------------------------------------------------
-- validation / normalize
-- ---------------------------------------------------------------------------

local function now()
    return utils.gettime()
end

local function gen_id()
    local t = math.floor(now() * 1000)
    local r = math.random(0, 0xFFFFFF)
    return string.format("m%013d%06x", t % 10000000000000, r)
end

local function clamp_int(v, lo, hi, default)
    local n = tonumber(v)
    if not n then return default end
    n = math.floor(n)
    if n < lo then return lo end
    if n > hi then return hi end
    return n
end

local function normalize_category(c)
    if type(c) ~= "string" or c == "" then return "note" end
    c = c:lower():gsub("%s+", "")
    if CATEGORIES[c] then return c end
    return "note"
end

local function normalize_key(key)
    if key == nil or key == "" then return nil end
    if type(key) ~= "string" then return nil, "key must be a string" end
    key = key:match("^%s*(.-)%s*$") or ""
    if key == "" then return nil end
    if #key > MAX_KEY_LEN then
        return nil, "key too long (max " .. MAX_KEY_LEN .. ")"
    end
    if not key:match(KEY_RE) then
        return nil, "key must match [A-Za-z0-9][A-Za-z0-9._/-]*"
    end
    return key
end

local function content_char_count(content)
    content = tostring(content or "")
    local n = utf8 and utf8.len and utf8.len(content)
    return n or #content
end

local function normalize_content(content)
    if type(content) ~= "string" then
        return nil, "content must be a string"
    end
    content = content:gsub("\r\n", "\n"):gsub("\r", "\n")
    content = content:match("^%s*(.-)%s*$") or ""
    if content == "" then
        return nil, "content is required"
    end
    local char_count = utf8 and utf8.len and utf8.len(content)
    if not char_count then
        return nil, "content must be valid UTF-8"
    end
    if char_count > MAX_CONTENT_CHARS then
        return nil, "content must not exceed 128 characters"
    end
    return content
end

M.validate_content = normalize_content

local function normalize_tags(tags)
    local out = {}
    local seen = {}
    if type(tags) == "string" then
        if tags:sub(1, 1) == "[" then
            local ok, arr = pcall(json.decode, tags)
            if ok and type(arr) == "table" then tags = arr else tags = {tags} end
        else
            tags = {tags}
        end
    end
    if type(tags) ~= "table" then
        return "[]"
    end
    for _, t in ipairs(tags) do
        if type(t) == "string" then
            local s = t:match("^%s*(.-)%s*$") or ""
            if s ~= "" and #s <= MAX_TAG_LEN and not seen[s] then
                seen[s] = true
                table.insert(out, s)
                if #out >= MAX_TAGS then break end
            end
        end
    end
    local ok, encoded = pcall(json.encode, json.array(out))
    return ok and encoded or "[]"
end

local function tags_to_array(tags_json)
    if not tags_json or tags_json == "" then return json.array() end
    local ok, arr = pcall(json.decode, tags_json)
    if not ok or type(arr) ~= "table" then return json.array() end
    local out = json.array()
    for _, t in ipairs(arr) do
        if type(t) == "string" then table.insert(out, t) end
    end
    return out
end

local function normalize_source(s)
    if s == "user" or s == "agent" or s == "import" or s == "compact" then
        return s
    end
    return "agent"
end

local function row_to_item(row)
    return {
        id = row.id,
        key = (row.key and row.key ~= "") and row.key or nil,
        category = row.category or "note",
        content = row.content or "",
        tags = tags_to_array(row.tags),
        importance = clamp_int(row.importance, 1, 5, 3),
        source = row.source or "agent",
        created_at = tonumber(row.created_at) or 0,
        updated_at = tonumber(row.updated_at) or 0,
    }
end

-- ---------------------------------------------------------------------------
-- CRUD (table: agent_memory)
-- ---------------------------------------------------------------------------

local function fetch_row_by_id(db, id)
    local stmt = db:prepare("SELECT * FROM agent_memory WHERE id = ?")
    if not stmt then
        error(db:errmsg() or "prepare failed")
    end
    stmt:bind(1, id)
    local row
    for r in stmt:nrows() do row = r end
    stmt:finalize()
    return row
end

local function fetch_row_by_key(db, key)
    local stmt = db:prepare("SELECT * FROM agent_memory WHERE key = ?")
    if not stmt then
        error(db:errmsg() or "prepare failed")
    end
    stmt:bind(1, key)
    local row
    for r in stmt:nrows() do row = r end
    stmt:finalize()
    return row
end

function M.list(opts)
    opts = opts or {}
    return with_db(opts, function(db)
        local where = {"1=1"}
        local binds = {}

        if opts.category and opts.category ~= "" then
            table.insert(where, "category = ?")
            table.insert(binds, normalize_category(opts.category))
        end
        if opts.key and opts.key ~= "" then
            table.insert(where, "key = ?")
            table.insert(binds, opts.key)
        end
        if opts.tag and opts.tag ~= "" then
            table.insert(where, "tags LIKE ?")
            table.insert(binds, "%\"" .. opts.tag:gsub("([%%_])", "%%%1") .. "\"%")
        end
        if opts.q and opts.q ~= "" then
            -- Whitespace-split tokens; any one token matching content/key/tags is enough.
            local token_clauses = {}
            for token in tostring(opts.q):gmatch("%S+") do
                local like = "%" .. token:gsub("([%%_])", "%%%1") .. "%"
                table.insert(token_clauses, "(content LIKE ? OR IFNULL(key,'') LIKE ? OR tags LIKE ?)")
                table.insert(binds, like)
                table.insert(binds, like)
                table.insert(binds, like)
            end
            if #token_clauses > 0 then
                table.insert(where, "(" .. table.concat(token_clauses, " OR ") .. ")")
            end
        end

        local limit = clamp_int(opts.limit, 1, 500, 100)
        local offset = clamp_int(opts.offset, 0, 1000000, 0)

        local sql = "SELECT * FROM agent_memory WHERE " .. table.concat(where, " AND ")
            .. " ORDER BY importance DESC, updated_at DESC LIMIT ? OFFSET ?"
        table.insert(binds, limit)
        table.insert(binds, offset)

        local stmt = db:prepare(sql)
        if not stmt then error(db:errmsg() or "prepare failed") end
        for i, v in ipairs(binds) do
            stmt:bind(i, v)
        end

        local items = json.array()
        for row in stmt:nrows() do
            table.insert(items, row_to_item(row))
        end
        stmt:finalize()

        local count_sql = "SELECT COUNT(*) AS n FROM agent_memory WHERE " .. table.concat(where, " AND ")
        local cstmt = db:prepare(count_sql)
        local total = #items
        if cstmt then
            for i = 1, #binds - 2 do
                cstmt:bind(i, binds[i])
            end
            for row in cstmt:nrows() do
                total = tonumber(row.n) or total
            end
            cstmt:finalize()
        end

        return {
            items = items,
            total = total,
            limit = limit,
            offset = offset,
        }
    end)
end

function M.get(opts)
    opts = opts or {}
    return with_db(opts, function(db)
        local row
        if opts.id and opts.id ~= "" then
            row = fetch_row_by_id(db, opts.id)
        elseif opts.key and opts.key ~= "" then
            local key, kerr = normalize_key(opts.key)
            if not key then error(kerr or "invalid key") end
            row = fetch_row_by_key(db, key)
        else
            error("id or key required")
        end
        if not row then error("not found") end
        return row_to_item(row)
    end)
end

function M.upsert(opts)
    opts = opts or {}
    return with_db(opts, function(db)
        local content, cerr = normalize_content(opts.content)
        if not content then error(cerr or "content required") end

        local key_provided = (opts.key ~= nil)
        local key, kerr = normalize_key(opts.key)
        if kerr then error(kerr) end

        local category = normalize_category(opts.category)
        local tags = normalize_tags(opts.tags)
        local importance = clamp_int(opts.importance, 1, 5, 3)
        local source = normalize_source(opts.source)
        local ts = now()

        local existing
        if opts.id and opts.id ~= "" then
            existing = fetch_row_by_id(db, opts.id)
            if not existing then error("not found") end
        elseif key then
            existing = fetch_row_by_key(db, key)
        end

        if existing then
            local id = existing.id
            local new_key = key
            if not key_provided then
                new_key = (existing.key and existing.key ~= "") and existing.key or nil
            end
            if opts.category == nil then category = existing.category or "note" end
            if opts.tags == nil then tags = existing.tags or "[]" end
            if opts.importance == nil then importance = clamp_int(existing.importance, 1, 5, 3) end
            if opts.source == nil then source = existing.source or "agent" end
            if opts.content == nil then content = existing.content end

            if new_key and new_key ~= existing.key then
                local chk = db:prepare("SELECT id FROM agent_memory WHERE key = ? AND id != ?")
                if not chk then error(db:errmsg() or "prepare failed") end
                chk:bind(1, new_key)
                chk:bind(2, id)
                local clash
                for r in chk:nrows() do clash = r end
                chk:finalize()
                if clash then error("key already exists: " .. new_key) end
            end

            local stmt = db:prepare([[
                UPDATE agent_memory SET key=?, category=?, content=?, tags=?,
                                  importance=?, source=?, updated_at=?
                WHERE id=?
            ]])
            if not stmt then error(db:errmsg() or "prepare failed") end
            stmt:bind(1, new_key)
            stmt:bind(2, category)
            stmt:bind(3, content)
            stmt:bind(4, tags)
            stmt:bind(5, importance)
            stmt:bind(6, source)
            stmt:bind(7, ts)
            stmt:bind(8, id)
            local rc = stmt:step()
            stmt:finalize()
            if rc ~= sqlite3.DONE then
                local msg = db:errmsg() or "update failed"
                if tostring(msg):find("UNIQUE") then
                    error("key already exists: " .. tostring(new_key))
                end
                error(msg)
            end
            return row_to_item({
                id = id, key = new_key, category = category, content = content,
                tags = tags, importance = importance, source = source,
                created_at = existing.created_at, updated_at = ts,
            })
        end

        local id = opts.id
        if type(id) ~= "string" or id == "" then id = gen_id() end
        local stmt = db:prepare([[
            INSERT INTO agent_memory (id, key, category, content, tags, importance, source, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ]])
        if not stmt then error(db:errmsg() or "prepare failed") end
        stmt:bind(1, id)
        stmt:bind(2, key)
        stmt:bind(3, category)
        stmt:bind(4, content)
        stmt:bind(5, tags)
        stmt:bind(6, importance)
        stmt:bind(7, source)
        stmt:bind(8, ts)
        stmt:bind(9, ts)
        local rc = stmt:step()
        stmt:finalize()
        if rc ~= sqlite3.DONE then
            local msg = db:errmsg() or "insert failed"
            if tostring(msg):find("UNIQUE") then
                error("key already exists: " .. tostring(key))
            end
            error(msg)
        end
        return row_to_item({
            id = id, key = key, category = category, content = content,
            tags = tags, importance = importance, source = source,
            created_at = ts, updated_at = ts,
        })
    end)
end

function M.delete(opts)
    opts = opts or {}
    return with_db(opts, function(db)
        local id = opts.id
        if (not id or id == "") and opts.key and opts.key ~= "" then
            local key, kerr = normalize_key(opts.key)
            if not key then error(kerr or "invalid key") end
            local stmt = db:prepare("SELECT id FROM agent_memory WHERE key = ?")
            if not stmt then error(db:errmsg() or "prepare failed") end
            stmt:bind(1, key)
            for r in stmt:nrows() do id = r.id end
            stmt:finalize()
        end
        if not id or id == "" then error("id or key required") end

        local stmt = db:prepare("DELETE FROM agent_memory WHERE id = ?")
        if not stmt then error(db:errmsg() or "prepare failed") end
        stmt:bind(1, id)
        stmt:step()
        local changes = db:changes()
        stmt:finalize()
        if changes == 0 then error("not found") end
        return {ok = true, id = id}
    end)
end

function M.budget_chars(context_length)
    local ctx = tonumber(context_length)
    if not ctx or ctx <= 0 then
        return DEFAULT_BUDGET
    end
    local b = math.floor(ctx * 0.01)
    if b < MIN_BUDGET then b = MIN_BUDGET end
    return b
end

function M.total_content_chars(opts)
    opts = opts or {}
    return with_db(opts, function(db)
        local total = 0
        for row in db:nrows("SELECT COALESCE(SUM(LENGTH(content)), 0) AS n FROM agent_memory") do
            total = tonumber(row.n) or 0
        end
        return total
    end)
end

function M.budget_check(opts)
    opts = opts or {}
    local budget = M.budget_chars(opts.context_length)
    local total, err = M.total_content_chars({
        scope = opts.scope or "slug",
        user_id = opts.user_id,
        slug = opts.slug,
        db = opts.db,
        ch = opts.ch,
    })
    if total == nil then return nil, err end

    -- Adjust projected total for a pending write/delete without loading all rows.
    local pending = opts.pending
    if pending then
        local existing
        if pending.id or pending.key then
            existing = M.get({
                scope = opts.scope or "slug",
                user_id = opts.user_id,
                slug = opts.slug,
                db = opts.db,
                ch = opts.ch,
                id = pending.id,
                key = pending.key,
            })
        end
        if pending.delete then
            if existing then
                total = total - content_char_count(existing.content)
            end
        elseif pending.content then
            if existing then
                total = total - content_char_count(existing.content) + content_char_count(pending.content)
            else
                total = total + content_char_count(pending.content)
            end
        end
        if total < 0 then total = 0 end
    end

    return {
        budget = budget,
        total = total,
        over = total > budget,
        context_length = tonumber(opts.context_length) or nil,
    }
end

-- System-prompt line: content only (no category/key/importance metadata).
local function render_line(item, index)
    local content = (item.content or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    content = content:gsub("\n+", " "):match("^%s*(.-)%s*$") or ""
    return string.format("%d. %s", index, content)
end

function M.prompt_block(opts)
    opts = opts or {}
    -- Inject every entry (no budget omit/truncate). Panel writes still use budget_check.
    local res = M.list({
        scope = opts.scope or "slug",
        user_id = opts.user_id,
        slug = opts.slug,
        db = opts.db,
        ch = opts.ch,
        limit = 500,
        offset = 0,
    })
    if not res or not res.items or #res.items == 0 then
        return ""
    end

    local header = "## Agent Memory\n"
        .. "Standing facts for this session (manage with `memory action=...`):\n"

    local lines = {}
    for i, item in ipairs(res.items) do
        table.insert(lines, render_line(item, i))
    end

    return "\n\n" .. header .. table.concat(lines, "\n")
end

function M.slug_prompt_block(user_id, slug, context_length, db_or_ch)
    local opts = {
        scope = "slug",
        user_id = user_id,
        slug = slug,
        context_length = context_length,
    }
    if db_or_ch then
        if type(db_or_ch) == "table" and db_or_ch.db then
            opts.ch = db_or_ch
        else
            opts.db = db_or_ch
        end
    end
    return M.prompt_block(opts)
end

-- Alias: WA memory is slug=__workspace_agent__ (same DB as classic workspace scope).
function M.ws_prompt_block(user_id, context_length, db_or_ch)
    return M.slug_prompt_block(user_id, RESERVED_WA_SLUG, context_length, db_or_ch)
end

function M.tool_dispatch(name, args, opts)
    opts = opts or {}
    args = type(args) == "table" and args or {}
    local user_id = opts.user_id
    local slug = opts.slug
    -- Legacy args.scope=workspace → reserved WA slug; otherwise site/WA slug memory only.
    local scope = args.scope
    if scope == "workspace" or scope == "ws" then
        if not opts.allow_workspace and tostring(slug) ~= RESERVED_WA_SLUG then
            return nil, "workspace memory not available in this agent; use site memory"
        end
        slug = RESERVED_WA_SLUG
    end
    if type(slug) ~= "string" or slug == "" then
        if opts.allow_workspace then
            slug = RESERVED_WA_SLUG
        else
            return nil, "slug required for memory"
        end
    end

    local base = {
        scope = "slug",
        user_id = user_id,
        slug = slug,
        db = opts.db,
        ch = opts.ch,
    }

    if name == "memory_list" then
        local res, err = M.list({
            scope = base.scope, user_id = base.user_id, slug = base.slug,
            db = base.db, ch = base.ch,
            category = args.category, tag = args.tag,
            key = args.key, q = args.q, limit = args.limit, offset = args.offset,
        })
        if not res then return nil, err end
        return res
    elseif name == "memory_search" then
        local q = args.q or args.query
        if type(q) ~= "string" or q == "" then
            return nil, "q is required"
        end
        local res, err = M.list({
            scope = base.scope, user_id = base.user_id, slug = base.slug,
            db = base.db, ch = base.ch,
            q = q, category = args.category,
            limit = args.limit or 50, offset = args.offset or 0,
        })
        if not res then return nil, err end
        return res
    elseif name == "memory_get" then
        local res, err = M.get({
            scope = base.scope, user_id = base.user_id, slug = base.slug,
            db = base.db, ch = base.ch,
            id = args.id, key = args.key,
        })
        if not res then return nil, err end
        return res
    elseif name == "memory_add" or name == "memory_update" then
        if name == "memory_update" and not args.id and not args.key then
            return nil, "id or key required for memory_update"
        end
        if name == "memory_add" and (args.content == nil or args.content == "") then
            return nil, "content is required"
        end
        if name == "memory_update" and args.content == nil
            and args.importance == nil and args.tags == nil and args.category == nil
            and args.key == nil then
            return nil, "nothing to update"
        end
        local content_in_args = (args.content ~= nil and args.content ~= "")
        if content_in_args then
            local normalized, nerr = normalize_content(args.content)
            if not normalized then return nil, nerr end
            args.content = normalized
        end
        if name == "memory_update" and not content_in_args then
            local cur, gerr = M.get({
                scope = base.scope, user_id = base.user_id, slug = base.slug,
                db = base.db, ch = base.ch,
                id = args.id, key = args.key,
            })
            if not cur then return nil, gerr end
            args.content = cur.content
            if args.id == nil then args.id = cur.id end
            if args.importance == nil then args.importance = cur.importance end
            if args.category == nil then args.category = cur.category end
            if args.tags == nil then args.tags = cur.tags end
            if args.key == nil then args.key = cur.key end
        end
        -- Metadata-only updates skip the content budget check so metadata edits remain available.
        if content_in_args then
            local check = M.budget_check({
                scope = base.scope, user_id = base.user_id, slug = base.slug,
                db = base.db, ch = base.ch,
                context_length = args.context_length,
                pending = {
                    id = args.id, key = args.key,
                    content = args.content,
                },
            })
            if check and check.over then
                return nil, string.format(
                    "over budget: total=%d budget=%d over_by=%d",
                    check.total or 0, check.budget or 0,
                    (check.total or 0) - (check.budget or 0))
            end
        end
        local res, uerr = M.upsert({
            scope = base.scope, user_id = base.user_id, slug = base.slug,
            db = base.db, ch = base.ch,
            id = args.id, key = args.key, content = args.content,
            category = args.category, tags = args.tags,
            importance = args.importance,
            source = args.source or "agent",
        })
        if not res then return nil, uerr end
        -- add/update/delete tools: only ok+id for the model (full row is noisy)
        return { ok = true, id = res.id }
    elseif name == "memory_delete" then
        local res, derr = M.delete({
            scope = base.scope, user_id = base.user_id, slug = base.slug,
            db = base.db, ch = base.ch,
            id = args.id, key = args.key,
        })
        if not res then return nil, derr end
        return res
    end
    return nil, "unknown memory tool: " .. tostring(name)
end

return M
