-- api_service_connections.lua: root-admin CRUD for service connections.

local Auth = require "api_auth"
local H = require "api_helpers"
local json = require "fan.json"
local connections = require "service_connections"

local M = {}

local function root(req, resp)
    return Auth.require_root(req, resp)
end

local function id_from_path(path)
    return tonumber(path:match("^/_api/service%-connections/(%d+)$"))
end

function M.list(req, resp)
    if not root(req, resp) then return end
    H.json_resp(resp, connections.list())
end

function M.get(req, resp, id)
    if not root(req, resp) then return end
    local row = connections.get(id)
    if not row then return H.error_resp(resp, 404, "service connection not found") end
    H.json_resp(resp, connections.public(row))
end

function M.create(req, resp)
    local user = root(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local result, err = connections.create(data, user.id)
    if not result then return H.error_resp(resp, 400, err or "cannot create service connection") end
    H.json_resp(resp, result, 201)
end

function M.update(req, resp, id)
    if not root(req, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local result, err = connections.update(id, data)
    if not result then
        local code = err == "service connection not found" and 404 or 400
        return H.error_resp(resp, code, err or "cannot update service connection")
    end
    H.json_resp(resp, result)
end

function M.delete(req, resp, id)
    if not root(req, resp) then return end
    local ok, err = connections.delete(id)
    if not ok then
        return H.error_resp(resp, err == "service connection not found" and 404 or 400,
            err or "cannot delete service connection")
    end
    H.json_resp(resp, {ok = true})
end

function M.test(req, resp, id)
    if not root(req, resp) then return end
    local row = connections.get(id)
    if not row then return H.error_resp(resp, 404, "service connection not found") end
    if row.type ~= "ssh" or tonumber(row.enabled) == 0 then
        connections.mark_test(id, "failed")
        return H.error_resp(resp, 400, "service connection is disabled or unsupported")
    end
    local ssh = require "mcp_client_ssh"
    local ok, err = ssh.test_connection({
        host = row.host,
        user = row.username,
        port = row.port,
        auth_type = row.auth_type,
        legacy_ssh_algorithms = row.legacy_ssh_algorithms,
        password = row.password,
        identity_file = row.identity_file,
        passphrase = row.passphrase,
        known_hosts = row.known_hosts,
        strict_host_key_checking = row.strict_host_key_checking,
    })
    connections.mark_test(id, ok and "ok" or "failed")
    if not ok then return H.error_resp(resp, 502, err or "SSH connection test failed") end
    H.json_resp(resp, {ok = true})
end

M.id_from_path = id_from_path
return M
