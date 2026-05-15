-- manifest.lua: site manifest paths and one-time legacy directory migration.
local lfs = require "lfs"

local M = {}

local function join(base, name)
    return base .. "/" .. name
end

local function is_dir(path)
    return lfs.attributes(path, "mode") == "directory"
end

local function is_file(path)
    return lfs.attributes(path, "mode") == "file"
end

local function move_legacy_files(old_dir, new_dir)
    local names = {}
    for name in lfs.dir(old_dir) do
        if name ~= "." and name ~= ".." then
            table.insert(names, name)
        end
    end
    for _, name in ipairs(names) do
        local source = join(old_dir, name)
        local target_name = name == "SKILL.md" and "MANIFEST.md" or name
        local target = join(new_dir, target_name)
        if not lfs.attributes(target) then
            os.rename(source, target)
        elseif name == "SKILL.md" then
            os.remove(source)
        end
    end
end

function M.ensure(workspace_path)
    local manifest_dir = join(workspace_path, "manifest")
    local legacy_dir = join(workspace_path, "skills")

    if not is_dir(manifest_dir) and is_dir(legacy_dir) then
        os.rename(legacy_dir, manifest_dir)
    elseif is_dir(manifest_dir) and is_dir(legacy_dir) then
        move_legacy_files(legacy_dir, manifest_dir)
        pcall(lfs.rmdir, legacy_dir)
    end

    local legacy_index = join(manifest_dir, "SKILL.md")
    local manifest_index = join(manifest_dir, "MANIFEST.md")
    if is_file(legacy_index) and not is_file(manifest_index) then
        os.rename(legacy_index, manifest_index)
    end

    return manifest_dir
end

function M.path(workspace_path)
    return join(M.ensure(workspace_path), "MANIFEST.md")
end

return M
