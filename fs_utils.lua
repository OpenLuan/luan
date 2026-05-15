local lfs = require "lfs"

local M = {}

function M.safe_path(path)
    if not path or path == "" then return nil end
    if path:find("%.%./") or path:find("/%.%.") or path == ".." then return nil end
    if path:sub(1, 1) == "/" then return nil end
    return path
end

function M.ensure_dir(path)
    local attr = lfs.attributes(path)
    if not attr then lfs.mkdir(path) end
end

-- Parse KEY=VALUE .env file (same rules as site_routes load_site_env).
function M.read_env_map(env_path)
    local env_map = {}
    if not env_path or env_path == "" then return env_map end
    local f = io.open(env_path, "r")
    if not f then return env_map end
    for line in f:lines() do
        local key, value = line:match("^([^#][^=]*)=(.*)$")
        if key then
            env_map[key:match("^%s*(.-)%s*$")] = value:match("^%s*(.-)%s*$")
        end
    end
    f:close()
    return env_map
end

function M.env_truthy(v)
    if v == nil then return false end
    local s = tostring(v):lower()
    return s == "1" or s == "true" or s == "yes" or s == "on"
end

-- True if full is base or a path under base that crosses a symlink segment.
-- Linked trees are exempt from dotfile hiding (SHOW_DOTFILES=false).
function M.path_under_symlink(base, full)
    if type(base) ~= "string" or type(full) ~= "string" or base == "" or full == "" then
        return false
    end
    if full == base then return false end
    local prefix = base:sub(-1) == "/" and base or (base .. "/")
    if full:sub(1, #prefix) ~= prefix then return false end
    local cur = base
    for part in full:sub(#prefix + 1):gmatch("[^/]+") do
        cur = cur .. "/" .. part
        local sattr = lfs.symlinkattributes(cur)
        if sattr and sattr.mode == "link" then return true end
    end
    return false
end

-- Whether a directory entry name should appear in list_files.
-- Always hide "." / "..". With show_dotfiles=false (default): hide other dot
-- names except .env, .shared, and .im_media (IM inbound under slug sandbox).
-- Symlink entries and anything under a linked path are always shown.
function M.list_entry_visible(name, opts)
    if not name or name == "." or name == ".." then return false end
    opts = opts or {}
    if opts.show_dotfiles or opts.under_link or opts.is_link then return true end
    if name:sub(1, 1) ~= "." then return true end
    return name == ".env" or name == ".shared" or name == ".skills" or name == ".im_media"
end

-- Ensure all parent directories of filepath exist.
-- base: if set, only the trailing relative segments of filepath (or filepath
-- itself when relative) are joined under base. If nil, filepath is used as-is
-- and absolute paths keep their leading "/".
function M.ensure_parent_dirs(filepath, base)
    if not filepath or filepath == "" then return end
    local parts = {}
    for part in filepath:gmatch("([^/]+)") do table.insert(parts, part) end
    if #parts == 0 then return end
    table.remove(parts)
    if base then
        local current = base
        for _, part in ipairs(parts) do
            current = current .. "/" .. part
            M.ensure_dir(current)
        end
        return
    end
    if #parts == 0 then return end
    local is_abs = filepath:sub(1, 1) == "/"
    local current = is_abs and "" or nil
    for _, part in ipairs(parts) do
        if current == nil then
            current = part
        else
            current = current .. "/" .. part
        end
        M.ensure_dir(current)
    end
end

function M.rmdir_recursive(path)
    local sattr = lfs.symlinkattributes(path)
    if sattr and sattr.mode == "link" then
        os.remove(path)
        return
    end
    local attr = lfs.attributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for item in lfs.dir(path) do
            if item ~= "." and item ~= ".." then
                M.rmdir_recursive(path .. "/" .. item)
            end
        end
        os.remove(path)
    else
        os.remove(path)
    end
end
--- Ensure base/tmp exists as a healthy symlink to a real tmp directory.
-- Layout: {TMPDIR}/luan_ws/{uid}/{slug}/ (or {uid}/ for WA slug).
-- Idempotent + self-healing:
--   - Plain dir / regular file at base/tmp: leave as-is.
--   - Healthy symlink (target exists): no-op.
--   - Broken symlink (target missing, e.g. /tmp cleared on reboot): remove and rebuild.
--   - Missing: create symlink to real_dir; fallback to plain mkdir if link fails.
function M.ensure_tmp_dir(base)
    if type(base) ~= "string" or base == "" then return end
    local tmp_path = base .. "/tmp"

    -- symlinkattributes: does NOT follow the link → tells us if the entry
    -- is a link vs dir vs missing.
    local link_attr = lfs.symlinkattributes(tmp_path)
    if link_attr then
        if link_attr.mode == "link" then
            -- Verify target is reachable. attributes() follows the link;
            -- nil means the target is gone (broken symlink).
            if lfs.attributes(tmp_path) then
                return tmp_path  -- healthy link
            end
            -- Broken symlink → remove and rebuild below.
            os.remove(tmp_path)
        else
            -- Plain directory or file: honor it.
            return tmp_path
        end
    end

    -- Derive real tmp root.
    local tmp_root = os.getenv("TMPDIR") or "/tmp"

    -- Extract uid/slug from base path (last 1 or 2 components).
    -- WA: .../workspaces/{uid}  →  uid
    -- Slug: .../workspaces/{uid}/{slug}  →  uid/slug
    local uid_slug = base:match("/([^/]+/[^/]+)$") or base:match("/([^/]+)$") or "unknown"
    local real_dir = tmp_root .. "/luan_ws/" .. uid_slug

    -- Ensure real_dir exists (recursive mkdir up to 3 levels).
    lfs.mkdir(tmp_root .. "/luan_ws")
    local parts = {}
    for seg in uid_slug:gmatch("[^/]+") do table.insert(parts, seg) end
    local cur = tmp_root .. "/luan_ws"
    for _, seg in ipairs(parts) do
        cur = cur .. "/" .. seg
        lfs.mkdir(cur)
    end

    -- Create symlink base/tmp → real_dir.
    local ok_link = lfs.link(real_dir, tmp_path, true)
    if not ok_link then
        -- Fallback: plain directory (works but won't be on tmpfs).
        lfs.mkdir(tmp_path)
    end
    return tmp_path
end

return M
