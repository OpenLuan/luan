local json = require "fan.json"
local lfs = require "lfs"

local MODULE_EXT = MODULE_EXT or ".lua"
local MODULE_LOAD_MODE = MODULE_LOAD_MODE or "bt"

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local DB_TYPE_FILE = WORKSPACES .. "/.db_type"

local list = {}

local function load_path(path)
    local attr = lfs.attributes(path)
    if attr then
        if attr.mode == "directory" then
            for name in lfs.dir(path) do
                if name:sub(1,1) ~= "." and name:sub(-#MODULE_EXT) == MODULE_EXT then
                    load_path(string.format("%s/%s", path, name))
                end
            end
        else
            local chunk, load_err = loadfile(path, MODULE_LOAD_MODE, setmetatable({}, { __index = _G }))
            if not chunk then
                print("[ctxpool] load error: " .. path .. ": " .. tostring(load_err))
            else
                local ok, ret = pcall(chunk)
                if not ok then
                    print("[ctxpool] exec error: " .. path .. ": " .. tostring(ret))
                elseif ret then
                    for k, v in pairs(ret) do
                        list[k] = v
                    end
                end
            end
        end
    end
end

if _DATABASE_REGISTRY then
    -- Optional in-memory database map; otherwise scan WORKDIR/database on disk.
    for modname, bytecode in pairs(_DATABASE_REGISTRY) do
        local m = setmetatable({}, { __index = _G })
        local chunk, load_err = load(bytecode, "@" .. modname, "b", m)
        if not chunk then
            print("[ctxpool] bundle load error: " .. modname .. ": " .. tostring(load_err))
        else
            local ok, ret = pcall(chunk)
            if not ok then
                print("[ctxpool] bundle exec error: " .. modname .. ": " .. tostring(ret))
            elseif ret then
                for k, v in pairs(ret) do
                    list[k] = v
                end
            end
        end
    end
else
    load_path((WORKDIR or "") .. "database")
end

local function read_db_type()
    local f = io.open(DB_TYPE_FILE, "r")
    if not f then return "sqlite" end
    local t = f:read("*l")
    f:close()
    if t and t:match("^mariadb") then return "mariadb" end
    return "sqlite"
end

local function write_db_type(dtype)
    local f = io.open(DB_TYPE_FILE, "w")
    if not f then return false end
    f:write(dtype)
    f:close()
    return true
end

local db_type = read_db_type()
local active_pool = nil

local function init_mariadb_pool()
    local pool = require "fan.mariadb.pool"
    return pool.new(list)
end

local function init_sqlite_pool()
    local sqlite_pool = require "sqlite_pool"
    return sqlite_pool.new(list)
end

local function init_pool()
    if active_pool and active_pool.close then
        active_pool:close()
    end
    active_pool = nil
    if db_type == "sqlite" then
        print("[ctxpool] using SQLite backend")
        active_pool = init_sqlite_pool()
    else
        print("[ctxpool] using MariaDB backend")
        active_pool = init_mariadb_pool()
    end
end

init_pool()

local wrapper = {}

function wrapper:safe(func, ...)
    return active_pool:safe(func, ...)
end

function wrapper:get_db_type()
    return db_type
end

function wrapper:switch_to(new_type)
    if new_type ~= "mariadb" and new_type ~= "sqlite" then
        return false, "invalid db type"
    end
    if new_type == db_type then
        return false, "already using " .. db_type
    end
    write_db_type(new_type)
    db_type = new_type
    init_pool()
    return true
end

function wrapper:close()
    if active_pool and active_pool.close then
        active_pool:close()
    end
end

function wrapper:reconnect()
    init_pool()
end

function wrapper:export_all_data()
    local data = {}
    active_pool:safe(function(ctx)
        data.sites = ctx.site("list") or {}
        data.users = ctx.user("list") or {}
    end)
    local result = {sites = json.array(), users = json.array()}
    for _, row in ipairs(data.sites or {}) do
        table.insert(result.sites, {
            id = row.id,
            name = row.name,
            slug = row.slug,
            user_id = row.user_id,
            sort_order = tonumber(row.sort_order) or 0,
            created_at = row.created_at,
            updated_at = row.updated_at,
        })
    end
    for _, row in ipairs(data.users or {}) do
        table.insert(result.users, {id = row.id, username = row.username, password_hash = row.password_hash, role = row.role, disabled = row.disabled, identity_uuid = row.identity_uuid})
    end
    return result
end

function wrapper:clear_all_data()
    active_pool:safe(function(ctx)
        ctx.site("delete", "where 1=1")
        ctx.user("delete", "where 1=1")
    end)
end

function wrapper:import_all_data(data)
    active_pool:safe(function(ctx)
        for _, s in ipairs(data.sites or {}) do
            ctx.site("new", {
                name = s.name,
                slug = s.slug,
                user_id = s.user_id,
                sort_order = tonumber(s.sort_order) or 0,
                created_at = s.created_at,
                updated_at = s.updated_at,
            })
        end
        for _, u in ipairs(data.users or {}) do
            ctx.user("new", {username = u.username, password_hash = u.password_hash, role = u.role, disabled = u.disabled, identity_uuid = u.identity_uuid})
        end
    end)
end

return wrapper
