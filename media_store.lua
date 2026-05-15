-- media_store.lua: chat image persistence on the filesystem.
--
-- chat_message stores image parts as {type="image", mime, path="media/<hash><ext>"}
-- references instead of inline base64. Base64 is reassembled only when sending
-- to the LLM (agent_runtime hydration via multimodal.prepare_for_ai).
--
-- Storage layout (per workspace):
--   <workspace_base>/media/<md5hex><ext>   -- deduplicated by content hash
--   <workspace_base>/media/.tmp/           -- write staging (atomic rename)
--   <workspace_base>/media/.trash/         -- GC two-phase deletion (7-day hold)
--   <workspace_base>/media/.gc_state       -- last GC timestamp (JSON)
--
-- Growth control: content-hash dedup + orphan GC (files referenced by no
-- chat_message row). GC is lazy (triggered after saves when the media dir
-- exceeds a file-count threshold and the last run is older than 24h) and is
-- idempotent; it can also be invoked manually / by cron.

local json = require "fan.json"
local lfs = require "lfs"
local base64 = require "base64"
local md5 = require "md5"
local fs_util = require "agent_tools_fs_util"
local multimodal = require "multimodal"

local M = {}

local WORKSPACES = (type(documentRoot) == "string" and documentRoot or "/root/") .. "workspaces"

local EXT_BY_MIME = {
    ["image/png"] = ".png",
    ["image/jpeg"] = ".jpg",
    ["image/webp"] = ".webp",
    ["image/gif"] = ".gif",
    ["application/pdf"] = ".pdf",
    ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"] = ".docx",
    ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"] = ".xlsx",
}

-- Confirmed param: lazy GC triggers when the media dir holds > 50 files.
local GC_FILE_COUNT_THRESHOLD = 50
-- Defaults (confirmed "use defaults"): min 24h between GC runs, 24h orphan age
-- floor (files newer than this are never collected), 7-day trash retention.
local GC_MIN_INTERVAL = 24 * 3600
local ORPHAN_MIN_AGE = 24 * 3600
local TRASH_RETENTION = 7 * 24 * 3600

local GC_STATE_FILE = ".gc_state"
local MM_LIKE_PATTERN = "\x1emm:%"

-- md5 module differs across runtimes: some return hex from digest(), others
-- return raw bytes. Detect and normalize to a 32-char lowercase hex string.
local function md5_hex(bin)
    local d = md5.new():update(bin):digest()
    if type(d) == "string" then
        if #d == 32 and d:match("^[%x]+$") then return d end
        if #d == 16 then
            return (d:gsub(".", function(c) return string.format("%02x", c:byte()) end))
        end
    end
    return nil
end

local function workspace_base(user_id, slug)
    return fs_util.workspace_base(WORKSPACES, user_id, slug)
end

local function media_dir(user_id, slug)
    return workspace_base(user_id, slug) .. "/media"
end

-- Recursive mkdir (media/.tmp, media/.trash). No-op when already a dir.
local function ensure_dir_recursive(p)
    if type(p) ~= "string" or p == "" then return false end
    if lfs.attributes(p, "mode") == "directory" then return true end
    local parent = p:match("^(.*)/[^/]+$")
    if parent and parent ~= p then
        if not ensure_dir_recursive(parent) then return false end
    end
    local ok, err = lfs.mkdir(p)
    if ok then return true end
    -- Race: another request may have created it in between.
    if lfs.attributes(p, "mode") == "directory" then return true end
    return false, err
end

-- Persist decoded bytes under media/ (dedup by content hash). Returns {mime, path} or nil, err.
local function persist_binary(user_id, slug, mime, data, default_ext, ctx)
    local ok_dec, bin = pcall(base64.decode, data)
    if not ok_dec or type(bin) ~= "string" or bin == "" then
        return nil, ctx .. " data decode failed"
    end
    local hash = md5_hex(bin)
    if not hash then
        return nil, "media hash failed"
    end
    local ext = EXT_BY_MIME[mime] or default_ext
    local fname = hash .. ext
    local dir = media_dir(user_id, slug)
    if not ensure_dir_recursive(dir) then
        return nil, "media storage unavailable"
    end
    local target = dir .. "/" .. fname
    if lfs.attributes(target, "mode") ~= "file" then
        local tmp_dir = dir .. "/.tmp"
        if not ensure_dir_recursive(tmp_dir) then
            return nil, "media storage unavailable"
        end
        local tmp = tmp_dir .. "/" .. fname
        local fh, ferr = io.open(tmp, "wb")
        if not fh then
            return nil, "cannot write media: " .. tostring(ferr or "open failed")
        end
        fh:write(bin)
        fh:close()
        local ok_r, rerr = os.rename(tmp, target)
        if not ok_r then
            -- Concurrent request may have written the target first; fine.
            if lfs.attributes(target, "mode") ~= "file" then
                pcall(os.remove, tmp)
                return nil, "cannot store media: " .. tostring(rerr or "rename failed")
            end
        end
    end
    return { mime = mime, path = "media/" .. fname }
end

-- Validate + persist a single image spec. Returns {mime, path} or nil, err.
local function save_one(user_id, slug, img)
    local mime, data, err = multimodal.normalize_image(img)
    if not mime then
        return nil, err or "invalid image"
    end
    return persist_binary(user_id, slug, mime, data, ".png", "image")
end

-- Save images to the filesystem. Returns {items=[{mime, path}]} or nil, err.
-- Skips invalid entries (same semantics as multimodal.build_user_content);
-- errors only when every image failed.
function M.save_images(user_id, slug, images)
    if type(images) ~= "table" then
        return nil, "images required"
    end
    local items = json.array()
    local last_err = nil
    for _, img in ipairs(images) do
        if type(img) == "table" then
            local item, err = save_one(user_id, slug, img)
            if item then
                table.insert(items, item)
            else
                last_err = err
            end
        end
    end
    if #items == 0 then
        return nil, last_err or "no valid images"
    end
    M.schedule_lazy_gc(user_id, slug)
    return { items = items }
end

-- Save documents (pdf/docx/xlsx) to the same media/ store. Returns
-- {items=[{mime, path}]} or nil, err. Skips invalid entries; errors only when
-- every document failed.
function M.save_documents(user_id, slug, docs)
    if type(docs) ~= "table" then
        return nil, "documents required"
    end
    local items = json.array()
    local last_err = nil
    for _, doc in ipairs(docs) do
        if type(doc) == "table" then
            local mime, data, err = multimodal.normalize_document(doc)
            if mime and data then
                local item, perr = persist_binary(user_id, slug, mime, data, ".pdf", "document")
                if item then
                    table.insert(items, item)
                else
                    last_err = perr or err
                end
            else
                last_err = err or "invalid document"
            end
        end
    end
    if #items == 0 then
        return nil, last_err or "no valid documents"
    end
    M.schedule_lazy_gc(user_id, slug)
    return { items = items }
end

-- Read a stored image back as base64. path must look like "media/<fname>".
-- Returns base64 string or nil (file missing / read failure).
function M.read_base64(user_id, slug, path)
    if type(path) ~= "string" then return nil end
    local fname = path:match("^media/([%w%-]+%.[%w]+)$")
    if not fname then return nil end
    local fpath = media_dir(user_id, slug) .. "/" .. fname
    local fh = io.open(fpath, "rb")
    if not fh then return nil end
    local bin = fh:read("*a")
    fh:close()
    if type(bin) ~= "string" or bin == "" then return nil end
    local ok, b64 = pcall(base64.encode, bin)
    if not ok or type(b64) ~= "string" then return nil end
    return b64
end

-- Return a loader function(path)->base64 bound to this user/slug.
function M.loader(user_id, slug)
    return function(path)
        return M.read_base64(user_id, slug, path)
    end
end

local function has_path_media(content)
    if type(content) ~= "table" then return false end
    for _, p in ipairs(content) do
        if type(p) == "table" and (p.type == "image" or p.type == "document")
           and type(p.path) == "string" and type(p.data) ~= "string" and p.ignored ~= true then
            return true
        end
    end
    return false
end

local function copy_msg(msg)
    local copy = {}
    for k, v in pairs(msg) do
        if k ~= "content" then copy[k] = v end
    end
    return copy
end

-- Hydrate path-image parts with base64 for AI transport.
-- Returns a NEW messages array when any part needed hydration (the original
-- array and its message tables are never mutated), or nil when nothing to do.
function M.hydrate_messages(msgs, user_id, slug)
    if type(msgs) ~= "table" then return nil end
    local loader = M.loader(user_id, slug)
    local out = nil
    for i, msg in ipairs(msgs) do
        local c = msg and msg.content
        if type(c) == "table" and has_path_media(c) then
            local newc = multimodal.prepare_for_ai(c, loader)
            if newc ~= c then
                out = out or {}
                for j = 1, i - 1 do out[j] = msgs[j] end
                local copy = copy_msg(msg)
                copy.content = newc
                out[i] = copy
            elseif out then
                out[i] = msgs[i]
            end
        elseif out then
            out[i] = msgs[i]
        end
    end
    return out
end

-- Referenced paths set ("media/<fname>") from chat_message storage rows.
-- Returns nil when references cannot be determined (chat db unavailable) so
-- callers can skip collection instead of treating everything as orphaned.
local function collect_referenced_paths(user_id, slug)
    local ok_cs, cs = pcall(require, "chat_session")
    if not ok_cs or type(cs) ~= "table" or type(cs.get_slug_chat_db) ~= "function" then
        return nil
    end
    local ok_ch, ch = pcall(cs.get_slug_chat_db, user_id, slug)
    if not ok_ch or type(ch) ~= "table" or not ch.db then
        return nil
    end
    local ok_p, stmt = pcall(function()
        return ch.db:prepare("SELECT content FROM chat_message WHERE content LIKE ?")
    end)
    if not ok_p or not stmt then return nil end
    local refs = {}
    stmt:bind_values(MM_LIKE_PATTERN)
    for row in stmt:nrows() do
        local content = row and row.content
        if type(content) == "string" then
            -- Lightweight path extraction: no full JSON decode needed.
            for p in content:gmatch('"path":"(media/[^"]+)"') do
                refs[p] = true
            end
        end
    end
    stmt:finalize()
    return refs
end

local function write_gc_state(user_id, slug, ts)
    local fh = io.open(media_dir(user_id, slug) .. "/" .. GC_STATE_FILE, "wb")
    if not fh then return end
    fh:write(json.encode(json.object({ last_gc = ts })))
    fh:close()
end

-- Two-phase orphan GC. Returns stats table; idempotent, safe to re-run.
function M.gc(user_id, slug)
    local dir = media_dir(user_id, slug)
    local stats = { scanned = 0, orphaned = 0, moved = 0, purged = 0, bytes = 0 }
    if lfs.attributes(dir, "mode") ~= "directory" then
        return stats
    end
    local refs = collect_referenced_paths(user_id, slug)
    if refs == nil then
        -- References unknown (chat db unavailable): skip collection rather than
        -- risk deleting media that history still references.
        return stats
    end
    local now = os.time()
    local trash_dir = dir .. "/.trash"
    if not ensure_dir_recursive(trash_dir) then
        return stats
    end
    for f in lfs.dir(dir) do
        if f ~= "." and f ~= ".." and f ~= ".tmp" and f ~= ".trash" and f ~= GC_STATE_FILE then
            local path = "media/" .. f
            if not refs[path] then
                local attr = lfs.attributes(dir .. "/" .. f)
                if attr and attr.mode == "file"
                   and attr.mtime and now - attr.mtime > ORPHAN_MIN_AGE then
                    stats.scanned = stats.scanned + 1
                    stats.orphaned = stats.orphaned + 1
                    if os.rename(dir .. "/" .. f, trash_dir .. "/" .. f) then
                        stats.moved = stats.moved + 1
                        stats.bytes = stats.bytes + (attr.size or 0)
                    end
                end
            end
        end
    end
    -- Purge trash older than retention.
    for f in lfs.dir(trash_dir) do
        if f ~= "." and f ~= ".." then
            local attr = lfs.attributes(trash_dir .. "/" .. f)
            if attr and attr.mode == "file"
               and attr.mtime and now - attr.mtime > TRASH_RETENTION then
                if os.remove(trash_dir .. "/" .. f) then
                    stats.purged = stats.purged + 1
                end
            end
        end
    end
    write_gc_state(user_id, slug, now)
    return stats
end

local function read_gc_state(user_id, slug)
    local fh = io.open(media_dir(user_id, slug) .. "/" .. GC_STATE_FILE, "rb")
    if not fh then return 0 end
    local s = fh:read("*a") or ""
    fh:close()
    local ok, data = pcall(json.decode, s)
    if ok and type(data) == "table" and data.last_gc then
        return tonumber(data.last_gc) or 0
    end
    return 0
end

local function media_file_count(user_id, slug)
    local dir = media_dir(user_id, slug)
    if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local n = 0
    for f in lfs.dir(dir) do
        if f ~= "." and f ~= ".." and f ~= ".tmp" and f ~= ".trash" and f ~= GC_STATE_FILE then
            n = n + 1
        end
    end
    return n
end

-- Lazy GC: called after successful saves. Runs synchronously but is gated by
-- the file-count threshold and a 24h minimum interval, so it never runs on a
-- hot path more than once a day per user/slug. (No coroutine scheduler is
-- available in this runtime, so "async" is approximated by rarity + the
-- 24h orphan-age floor that keeps fresh files immune.)
function M.schedule_lazy_gc(user_id, slug)
    local ok, n = pcall(media_file_count, user_id, slug)
    if not ok or n < GC_FILE_COUNT_THRESHOLD then return end
    local ok_s, last = pcall(read_gc_state, user_id, slug)
    if not ok_s or os.time() - (last or 0) < GC_MIN_INTERVAL then return end
    pcall(M.gc, user_id, slug)
end

return M
