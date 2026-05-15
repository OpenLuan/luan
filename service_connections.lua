-- service_connections.lua: admin-managed external service connections.
-- P0 supports SSH password authentication. Secrets are never serialized.

local ctxpool = require "ctxpool"
local json = require "fan.json"
local H = require "api_helpers"

local M = {}
local MAX_NAME = 128
local MAX_HOST = 255
local MAX_USER = 128
local MAX_SECRET = 4096
local MAX_PATH = 4096
local SUPPORTED_TYPES = {ssh = true}
local SUPPORTED_AUTH = {password = true, key = true, password_key = true}

local function trim(v)
    if type(v) ~= "string" then return "" end
    return v:match("^%s*(.-)%s*$") or ""
end

local function now()
    return os.time()
end

local function decode_slugs(value)
    if type(value) ~= "string" or value == "" then return json.array() end
    local ok, decoded = pcall(json.decode, value)
    if not ok or type(decoded) ~= "table" then return json.array() end
    local out = json.array()
    local seen = {}
    for _, slug in ipairs(decoded) do
        if type(slug) == "string" and (slug == "*" or H.valid_slug(slug)) and not seen[slug] then
            seen[slug] = true
            table.insert(out, slug)
        end
    end
    return out
end

local function normalize_slugs(value)
    if type(value) ~= "table" then return nil, "allowed_slugs must be an array" end
    local out = json.array()
    local seen = {}
    for _, slug in ipairs(value) do
        if type(slug) ~= "string" or (slug ~= "*" and not H.valid_slug(slug)) then
            return nil, "invalid allowed slug"
        end
        if not seen[slug] then
            seen[slug] = true
            table.insert(out, slug)
        end
    end
    return out
end

local function valid_secret(value)
    if value == nil then return true end
    if type(value) ~= "string" then return nil, "password must be a string" end
    if #value > MAX_SECRET then return nil, "password is too long" end
    if value:find("\0", 1, true) or value:find("[\r\n]") then
        return nil, "password must be a single line without NUL"
    end
    return true
end

local function valid_path(value, field)
    if value == nil then return true end
    if type(value) ~= "string" then return nil, field .. " must be a string" end
    if #value > MAX_PATH or value == "" or value:sub(1, 1) ~= "/"
        or value:find("[%z\r\n]") then
        return nil, field .. " must be an absolute system path"
    end
    return true
end

local function validate_input(data, existing)
    if type(data) ~= "table" then return nil, "request body must be an object" end
    local name = trim(data.name ~= nil and data.name or (existing and existing.name))
    if name == "" or #name > MAX_NAME then return nil, "name is required and must be at most 128 characters" end
    if name:find("[\r\n]") then return nil, "invalid name" end

    local typ = data.type ~= nil and trim(data.type) or (existing and existing.type) or "ssh"
    if not SUPPORTED_TYPES[typ] then return nil, "unsupported service connection type" end

    local host = trim(data.host ~= nil and data.host or (existing and existing.host))
    if host == "" or #host > MAX_HOST or host:match("[\r\n%z%s;|&`$(){}\"':]") or host:match("^%-") then
        return nil, "invalid host"
    end
    local port = tonumber(data.port ~= nil and data.port or (existing and existing.port) or 22)
    if not port or port < 1 or port > 65535 or port ~= math.floor(port) then return nil, "invalid port" end

    local username = trim(data.username ~= nil and data.username or (existing and existing.username) or "")
    if #username > MAX_USER or (username ~= "" and not username:match("^[%w._%-]+$")) then
        return nil, "invalid username"
    end

    local auth_type = trim(data.auth_type ~= nil and data.auth_type
        or (existing and existing.auth_type) or "password"):lower()
    if not SUPPORTED_AUTH[auth_type] then return nil, "unsupported SSH authentication type" end

    local legacy_ssh_algorithms = trim(data.legacy_ssh_algorithms ~= nil and data.legacy_ssh_algorithms
        or (existing and existing.legacy_ssh_algorithms) or "default"):lower()
    if legacy_ssh_algorithms ~= "default" and legacy_ssh_algorithms ~= "rsa"
        and legacy_ssh_algorithms ~= "rsa_dss" then
        return nil, "legacy_ssh_algorithms must be default|rsa|rsa_dss"
    end

    local identity_file = trim(data.identity_file ~= nil and data.identity_file
        or (existing and existing.identity_file) or "")
    if identity_file ~= "" then
        local ok, err = valid_path(identity_file, "identity_file")
        if not ok then return nil, err end
    end
    if (auth_type == "key" or auth_type == "password_key") and identity_file == "" then
        return nil, "identity_file is required for key authentication"
    end

    local strict = trim(data.strict_host_key_checking ~= nil and data.strict_host_key_checking
        or (existing and existing.strict_host_key_checking) or "accept-new"):lower()
    if strict ~= "yes" and strict ~= "no" and strict ~= "accept-new" then
        return nil, "strict_host_key_checking must be yes|no|accept-new"
    end

    local known_hosts = trim(data.known_hosts ~= nil and data.known_hosts
        or (existing and existing.known_hosts) or "")
    if known_hosts ~= "" then
        local ok, err = valid_path(known_hosts, "known_hosts")
        if not ok then return nil, err end
    end

    local slugs
    if data.allowed_slugs ~= nil then
        slugs = normalize_slugs(data.allowed_slugs)
        if not slugs then return nil, "invalid allowed_slugs" end
    else
        slugs = decode_slugs(existing and existing.allowed_slugs_json)
    end

    local password = nil
    local cleared_password = false
    if data.clear_password then
        if not existing then return nil, "password is required" end
        password = ""
        cleared_password = true
    elseif data.password ~= nil then
        local ok, err = valid_secret(data.password)
        if not ok then return nil, err end
        password = data.password
    elseif existing then
        password = existing.password or ""
    else
        password = ""
    end
    if (auth_type == "password" or auth_type == "password_key")
        and password == "" and not cleared_password then
        return nil, "password is required"
    end

    local passphrase = nil
    if data.clear_passphrase then
        if not existing then return nil, "passphrase cannot be cleared before it is configured" end
        passphrase = ""
    elseif data.passphrase ~= nil then
        local ok, err = valid_secret(data.passphrase)
        if not ok then return nil, err end
        passphrase = data.passphrase
    elseif existing then
        passphrase = existing.passphrase or ""
    else
        passphrase = ""
    end

    local enabled = data.enabled
    if enabled == nil then
        if existing then
            enabled = existing.enabled ~= 0
        else
            enabled = true
        end
    end
    enabled = enabled and 1 or 0
    if cleared_password then enabled = 0 end

    return {
        name = name,
        type = typ,
        enabled = enabled,
        host = host,
        port = port,
        username = username,
        auth_type = auth_type,
        legacy_ssh_algorithms = legacy_ssh_algorithms,
        password = password,
        identity_file = identity_file,
        passphrase = passphrase,
        known_hosts = known_hosts,
        strict_host_key_checking = strict,
        allowed_slugs_json = json.encode(slugs),
        allowed_slugs = slugs,
    }
end

local function public_row(row)
    if not row then return nil end
    return {
        id = row.id,
        name = row.name,
        type = row.type,
        enabled = tonumber(row.enabled) ~= 0,
        host = row.host,
        port = tonumber(row.port) or 22,
        username = row.username or "",
        auth_type = row.auth_type or "password",
        legacy_ssh_algorithms = row.legacy_ssh_algorithms or "default",
        password_configured = type(row.password) == "string" and row.password ~= "",
        identity_file = row.identity_file or "",
        passphrase_configured = type(row.passphrase) == "string" and row.passphrase ~= "",
        known_hosts = row.known_hosts or "",
        strict_host_key_checking = row.strict_host_key_checking or "accept-new",
        allowed_slugs = decode_slugs(row.allowed_slugs_json),
        created_by = row.created_by,
        created_at = row.created_at,
        updated_at = row.updated_at,
        last_tested_at = row.last_tested_at,
        last_test_status = row.last_test_status or "",
    }
end

function M.public(row)
    return public_row(row)
end

function M.list()
    return ctxpool:safe(function(ctx)
        local rows = ctx.service_connection("select") or json.array()
        local out = json.array()
        for _, row in ipairs(rows) do table.insert(out, public_row(row)) end
        return out
    end) or json.array()
end

function M.get(id)
    return ctxpool:safe(function(ctx)
        return ctx.service_connection("one", "where id=?", tonumber(id) or -1)
    end)
end

function M.list_for_slug(slug)
    if type(slug) ~= "string" or not H.valid_slug(slug) then return json.array() end
    return ctxpool:safe(function(ctx)
        local rows = ctx.service_connection("select", "where type=? and enabled<>0", "ssh") or json.array()
        local out = json.array()
        for _, row in ipairs(rows) do
            local allowed = decode_slugs(row.allowed_slugs_json)
            for _, item in ipairs(allowed) do
                if item == "*" or item == slug then
                    table.insert(out, public_row(row))
                    break
                end
            end
        end
        return out
    end) or json.array()
end

-- Return authorization status without exposing credentials. Host metadata is
-- safe to show so agents can identify which connection needs grant access.
function M.access_summary_for_slug(slug)
    local summary = json.object()
    summary.enabled_ssh = 0
    summary.authorized_ssh = 0
    if type(slug) ~= "string" or not H.valid_slug(slug) then return summary end
    return ctxpool:safe(function(ctx)
        local rows = ctx.service_connection("select", "where type=? and enabled<>0", "ssh") or json.array()
        local enabled = 0
        local authorized = 0
        local pending = json.array()
        for _, row in ipairs(rows) do
            enabled = enabled + 1
            local allowed = decode_slugs(row.allowed_slugs_json)
            local is_authorized = false
            for _, item in ipairs(allowed) do
                if item == "*" or item == slug then
                    is_authorized = true
                    break
                end
            end
            if is_authorized then
                authorized = authorized + 1
            else
                table.insert(pending, {id = row.id, name = row.name, host = row.host, username = row.username or ""})
            end
        end
        local out = json.object()
        out.enabled_ssh = enabled
        out.authorized_ssh = authorized
        out.pending = pending
        return out
    end) or summary
end

function M.resolve_for_slug(id, slug)
    if type(slug) ~= "string" or not H.valid_slug(slug) then return nil, "service connection unavailable" end
    local row = M.get(id)
    if not row or row.type ~= "ssh" or tonumber(row.enabled) == 0 then return nil, "service connection unavailable" end
    local allowed = decode_slugs(row.allowed_slugs_json)
    for _, item in ipairs(allowed) do
        if item == "*" or item == slug then
            return {
                id = row.id,
                name = row.name,
                type = row.type,
                host = row.host,
                port = tonumber(row.port) or 22,
                user = row.username or "",
                auth_type = row.auth_type or "password",
                legacy_ssh_algorithms = row.legacy_ssh_algorithms or "default",
                password = row.password or "",
                identity_file = row.identity_file or "",
                passphrase = row.passphrase or "",
                known_hosts = row.known_hosts or "",
                strict_host_key_checking = row.strict_host_key_checking or "accept-new",
            }
        end
    end
    return nil, "service connection unavailable"
end

function M.create(data, user_id)
    local clean, err = validate_input(data)
    if not clean then return nil, err end
    local duplicate = ctxpool:safe(function(ctx)
        return ctx.service_connection("one", "where name=?", clean.name)
    end)
    if duplicate then return nil, "service connection name already exists" end
    local ts = now()
    local row = ctxpool:safe(function(ctx)
        return ctx.service_connection("new", {
            name = clean.name, type = clean.type, enabled = clean.enabled,
            host = clean.host, port = clean.port, username = clean.username,
            auth_type = clean.auth_type, legacy_ssh_algorithms = clean.legacy_ssh_algorithms,
            password = clean.password,
            identity_file = clean.identity_file, passphrase = clean.passphrase,
            known_hosts = clean.known_hosts,
            strict_host_key_checking = clean.strict_host_key_checking,
            allowed_slugs_json = clean.allowed_slugs_json,
            created_by = user_id or 0, created_at = ts, updated_at = ts,
        })
    end)
    return row and public_row(row) or nil, row and nil or "cannot create service connection"
end

function M.update(id, data)
    local row = M.get(id)
    if not row then return nil, "service connection not found" end
    local clean, err = validate_input(data, row)
    if not clean then return nil, err end
    local duplicate = ctxpool:safe(function(ctx)
        return ctx.service_connection("one", "where name=? and id<>?", clean.name, row.id)
    end)
    if duplicate then return nil, "service connection name already exists" end
    row.name = clean.name
    row.type = clean.type
    row.enabled = clean.enabled
    row.host = clean.host
    row.port = clean.port
    row.username = clean.username
    row.auth_type = clean.auth_type
    row.legacy_ssh_algorithms = clean.legacy_ssh_algorithms
    row.password = clean.password
    row.identity_file = clean.identity_file
    row.passphrase = clean.passphrase
    row.known_hosts = clean.known_hosts
    row.strict_host_key_checking = clean.strict_host_key_checking
    row.allowed_slugs_json = clean.allowed_slugs_json
    row.updated_at = now()
    local ok = ctxpool:safe(function() row:update(); return true end)
    return ok and public_row(row) or nil, ok and nil or "cannot update service connection"
end

function M.delete(id)
    local row = M.get(id)
    if not row then return false, "service connection not found" end
    local ok = ctxpool:safe(function(ctx)
        ctx.service_connection("delete", "where id=?", row.id)
        return true
    end)
    return ok and true or false, ok and nil or "cannot delete service connection"
end

function M.mark_test(id, status)
    local row = M.get(id)
    if not row then return nil end
    row.last_tested_at = now()
    row.last_test_status = status == "ok" and "ok" or "failed"
    ctxpool:safe(function() row:update() end)
    return public_row(row)
end

return M
