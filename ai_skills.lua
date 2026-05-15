-- ai_skills.lua: shared AI skill storage, references, and safe reads.
local lfs = require "lfs"
local yaml = require "yaml"

local M = {}

local function valid_name(name)
    return type(name) == "string"
        and #name > 0 and #name <= 96
        and name:match("^[A-Za-z0-9][A-Za-z0-9_.%-]*$") ~= nil
end

local function valid_skill_part(part)
    return part == ".skills" or valid_name(part)
end

local function valid_skill_path(path)
    if type(path) ~= "string" or #path == 0 or #path > 240 then return false end
    if path:sub(1, 1) == "/" or path:sub(-1) == "/" or path:find("//", 1, true) then return false end
    for part in path:gmatch("[^/]+") do
        if not valid_skill_part(part) or part == "." or part == ".." then return false end
    end
    return path:find("/", 1, true) ~= nil or valid_skill_part(path)
end

local LIST_CACHE_TTL = 60
local list_cache = require("cache_manager").new("skills.list", {
    label = "AI skill lists", default = 256, ttl = LIST_CACHE_TTL,
    description = "Skill metadata indexes; skill files are not deleted.",
})

local function normalize_path(path)
    if type(path) ~= "string" or path == "" then return path end
    local absolute = path:sub(1, 1) == "/"
    local parts = {}
    for part in path:gmatch("[^/]+") do
        if part == ".." then
            if #parts > 0 then parts[#parts] = nil end
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    local result = table.concat(parts, "/")
    return absolute and ("/" .. result) or result
end

local function path_contains(root, path)
    root = normalize_path(root)
    path = normalize_path(path)
    if type(root) ~= "string" or type(path) ~= "string" then return false end
    if path == root then return true end
    local prefix = root:sub(-1) == "/" and root or (root .. "/")
    if path:sub(1, #prefix) == prefix then return true end
    -- A slug workspace exposes the user's shared tree through `.shared`.
    -- Match the logical shared suffix even when the cache key uses the real root.
    local shared_suffix = path:match("(/%.shared/%.skills/.*)$")
    return shared_suffix ~= nil and root:sub(-#shared_suffix) == shared_suffix
end

function M.invalidate(base, changed_path)
    if type(base) ~= "string" or base == "" or type(changed_path) ~= "string" then
        return 0
    end
    local changed = changed_path
    if changed:sub(1, 1) ~= "/" then changed = base .. "/" .. changed end
    changed = normalize_path(changed)
    return list_cache:invalidate(function(cache_key)
        for root in cache_key:gmatch("[^|]+") do
            if path_contains(root, changed) then return true end
        end
        return false
    end)
end

function M.valid_name(name)
    return valid_name(name)
end

function M.valid_skill_path(path)
    return valid_skill_path(path)
end

local function is_symlink(path)
    local link = lfs.symlinkattributes and lfs.symlinkattributes(path)
    return (link and link.mode == "link") or lfs.attributes(path, "mode") == "link"
end

local function ensure_dir(path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    return lfs.mkdir(path) or lfs.attributes(path, "mode") == "directory"
end

local function merge_tree(source, target)
    if lfs.attributes(source, "mode") ~= "directory" then return false end
    if not ensure_dir(target) then return false end
    for entry in lfs.dir(source) do
        if entry ~= "." and entry ~= ".." then
            local from = source .. "/" .. entry
            local to = target .. "/" .. entry
            local mode = lfs.attributes(from, "mode")
            if mode == "directory" then
                if not merge_tree(from, to) then return false end
                lfs.rmdir(from)
            elseif mode == "file" then
                if not lfs.attributes(to) then
                    if not os.rename(from, to) then return false end
                else
                    os.remove(from)
                end
            end
        end
    end
    return true
end

local function ensure_shared(base)
    local shared = base .. "/.shared"
    local shared_skills = shared .. "/.skills"
    if not ensure_dir(shared) or not ensure_dir(shared_skills) then
        return nil, "cannot create shared AI skills directory"
    end

    local legacy = base .. "/.skills"
    if is_symlink(legacy) then
        os.remove(legacy)
    elseif lfs.attributes(legacy, "mode") == "directory" then
        if not lfs.attributes(shared_skills) then
            if not os.rename(legacy, shared_skills) then
                return nil, "cannot migrate legacy AI skills directory"
            end
        elseif not merge_tree(legacy, shared_skills) then
            return nil, "cannot merge legacy AI skills directory"
        else
            lfs.rmdir(legacy)
        end
    end
    return shared_skills
end

local function ensure_slug(base, slug)
    if type(slug) ~= "string" or slug == ""
        or (slug ~= "__workspace_agent__" and slug:match("^[A-Za-z0-9][A-Za-z0-9_%-]*$") == nil) then
        return nil, "invalid slug"
    end
    local shared, shared_err = ensure_shared(base)
    if not shared then return nil, shared_err end
    local local_root = base .. "/" .. slug .. "/.skills"
    local local_link = lfs.symlinkattributes and lfs.symlinkattributes(local_root)
    if local_link and local_link.mode == "link" then
        if not os.remove(local_root) then
            return nil, "cannot replace legacy AI skills link"
        end
    end
    if not ensure_dir(local_root) then
        return nil, "cannot create slug AI skills directory"
    end
    return local_root, shared
end

function M.ensure_shared(base)
    return ensure_shared(base)
end

local function read_skill_metadata(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local lines = {}
    for line in f:lines() do table.insert(lines, line) end
    f:close()
    if lines[1] ~= "---" then return nil end

    local closing
    for i = 2, #lines do
        if lines[i] == "---" then
            closing = i
            break
        end
    end
    if not closing then return nil end

    local front_matter = table.concat(lines, "\n", 2, closing - 1)
    local metadata = yaml.decode(front_matter)
    if type(metadata) ~= "table"
        or type(metadata.name) ~= "string" or metadata.name == ""
        or type(metadata.description) ~= "string" or metadata.description == "" then
        return nil
    end
    return {name = metadata.name, description = metadata.description:match("^%s*(.-)%s*$")}
end

local function roots_for(base, slug)
    local local_root, shared_or_err = ensure_slug(base, slug)
    if not local_root then return nil, shared_or_err end
    local roots = {local_root, shared_or_err}
    for _, root in ipairs({local_root, shared_or_err}) do
        local claude = root .. "/.claude"
        if is_symlink(claude)
            and lfs.attributes(claude .. "/skills", "mode") == "directory" then
            table.insert(roots, claude .. "/skills")
        end
    end
    return roots
end

local MAX_SYMLINK_DEPTH = 5

local function discover(root, relative, entries, link_depth)
    local dir = relative == "" and root or (root .. "/" .. relative)
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    if relative ~= "" and lfs.attributes(dir .. "/SKILL.md", "mode") == "file" then
        local metadata = read_skill_metadata(dir .. "/SKILL.md")
        if metadata then
            metadata.path = relative
            table.insert(entries, metadata)
        end
    end
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." and entry ~= ".git"
            and entry ~= ".claude"
            and (entry == ".skills" or valid_name(entry)) then
            local child_path = dir .. "/" .. entry
            local is_link = is_symlink(child_path)
            local next_depth = (link_depth or 0) + (is_link and 1 or 0)
            if (not is_link or next_depth <= MAX_SYMLINK_DEPTH)
                and lfs.attributes(child_path, "mode") == "directory" then
                local child = relative == "" and entry or (relative .. "/" .. entry)
                discover(root, child, entries, next_depth)
            end
        end
    end
end

local function add_discovered(root, entries, seen)
    local found = {}
    discover(root, "", found)
    for _, entry in ipairs(found) do
        if not seen[entry.path] then
            seen[entry.path] = true
            table.insert(entries, entry)
        end
    end
end

function M.list(base, slug)
    local roots, err = roots_for(base, slug)
    if not roots then return nil, err end
    local cache_key = table.concat(roots, "|")
    local cached = list_cache:get(cache_key)
    if cached ~= nil then return cached end
    local entries = {}
    local seen = {}
    for _, root in ipairs(roots) do
        add_discovered(root, entries, seen)
    end
    table.sort(entries, function(a, b) return a.path < b.path end)
    list_cache:set(cache_key, entries, nil, LIST_CACHE_TTL)
    return entries
end

function M.ensure_link(base, slug)
    local local_root, shared_or_err = ensure_slug(base, slug)
    if not local_root then return nil, shared_or_err end
    return local_root, shared_or_err
end

local function skill_roots(base, slug)
    local roots, err = roots_for(base, slug)
    if not roots then return nil, err end
    return roots
end

local function find_skill_dir(base, slug, name)
    local roots, err = skill_roots(base, slug)
    if not roots then return nil, err end
    for _, root in ipairs(roots) do
        local dir = root .. "/" .. name
        if lfs.attributes(dir, "mode") == "directory"
            and lfs.attributes(dir .. "/SKILL.md", "mode") == "file" then
            return dir
        end
    end
    return nil, "skill not found: " .. name
end

function M.parse_references(text, base, slug)
    local refs = {}
    local seen = {}
    if type(text) ~= "string" then return refs end
    local first = text:match("^/([A-Za-z0-9_.%-%/]+)")
    if first and valid_skill_path(first) and not seen[first] then
        local dir = find_skill_dir(base, slug, first)
        if dir then
            seen[first] = true
            table.insert(refs, first)
        end
    end
    return refs
end

function M.annotate_message(text, base, slug)
    if type(text) ~= "string" or text == "" then
        return text, {}
    end
    local body = text:gsub("^%[AI skill references:[^\n]*%]\n", "")
    local refs = M.parse_references(body, base, slug)
    if #refs == 0 then return body, refs end
    local names = table.concat(refs, ", ")
    return "[AI skill references: " .. names .. "]\n" .. body, refs
end

local function valid_file_path(path)
    if type(path) ~= "string" or #path == 0 or #path > 160 then return false end
    if path:sub(1, 1) == "/" or path:sub(-1) == "/"
        or path:find("//", 1, true) or path:find("\\", 1, true) then
        return false
    end
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." or part:sub(1, 1) == "."
            or not valid_name(part) then
            return false
        end
    end
    return path:find("/", 1, true) ~= nil or valid_name(path)
end

local function resolve_skill_file(dir, path)
    if not valid_file_path(path) then return nil, "invalid skill file path" end
    local current = dir
    for part in path:gmatch("[^/]+") do
        current = current .. "/" .. part
        -- Keep referenced files inside the selected Skill tree.
        local link = lfs.symlinkattributes and lfs.symlinkattributes(current)
        if link and link.mode == "link" then
            return nil, "skill file path crosses a symbolic link"
        end
    end
    if lfs.attributes(current, "mode") ~= "file" then return nil end
    return current
end

function M.read(base, slug, name, path)
    if not valid_skill_path(name) then return nil, "invalid skill name" end
    local dir, dir_err = find_skill_dir(base, slug, name)
    if not dir then return nil, dir_err end
    path = path or "SKILL.md"
    local full_path, path_err = resolve_skill_file(dir, path)
    if not full_path then
        if path_err then return nil, path_err end
        return nil, "skill file not found: " .. name .. "/" .. path
    end
    local f, open_err = io.open(full_path, "r")
    if not f then return nil, open_err or "cannot read skill file" end
    local content = f:read("*a") or ""
    f:close()
    return "--- " .. name .. "/" .. path .. " ---\n" .. content
end

return M
