-- api_maint.lua: maintenance mode HTTP handlers (split from handle/api.lua).
-- Uses WORKSPACES / TMP_DIR from env of documentRoot (same as api.lua).

local H = require "api_helpers"
local Auth = require "api_auth"
local json = require "fan.json"
local ctxpool = require "ctxpool"

local M = {}
local get_current_user = Auth.get_current_user

local WORKSPACES = (documentRoot or "/root/") .. "workspaces"
local TMP_DIR = (documentRoot or "/root/") .. "tmp"

function M.status(req, resp)
    local maint = H.get_maintenance_service()
    local maria_host = os.getenv("MARIA_HOST") or os.getenv("MYSQL_PORT_3306_TCP_ADDR") or os.getenv("MARIADB_PORT_3306_TCP_ADDR")
    local has_maria = false
    if maria_host and maria_host ~= "" then
        local ok_maria, mariadb = pcall(require, "fan.mariadb")
        if ok_maria and mariadb then
            local port = tonumber(os.getenv("MARIA_PORT") or os.getenv("MYSQL_PORT_3306_TCP_PORT") or "3306")
            local db = os.getenv("MARIA_DATABASE") or "luan"
            local user = os.getenv("MARIA_USER") or "root"
            local passwd = os.getenv("MARIA_PASSWORD") or os.getenv("MARIA_PASSWD") or ""
            local conn, _ = mariadb.connect(db, user, passwd, maria_host, port)
            if conn then
                has_maria = true
                pcall(function() conn:close() end)
            end
        end
    end
    H.json_resp(resp, {
        active = maint and maint.is_active() or false,
        db_type = ctxpool:get_db_type(),
        has_mariadb = has_maria,
    })
end

function M.enter(req, resp)
    local maint = H.get_maintenance_service()
    if not maint then return H.error_resp(resp, 500, "maintenance service unavailable") end
    if maint.is_active() then return H.error_resp(resp, 400, "already in maintenance mode") end

    local user = get_current_user(req, resp)
    if not user or user.role ~= "root" then
        return H.error_resp(resp, 403, "root required")
    end

    local token = H.generate_uuid()
    maint.enter(token)
    resp:addheader("Set-Cookie", "luan_maint_token=" .. token .. "; Path=/; HttpOnly; SameSite=Strict")
    H.json_resp(resp, {ok = true, token = token})
end

function M.leave(req, resp)
    if not H.check_maint_auth(req) then return H.error_resp(resp, 403, "maintenance auth required") end
    local maint = H.get_maintenance_service()
    maint.leave()
    ctxpool:reconnect()
    resp:addheader("Set-Cookie", "luan_maint_token=; Path=/; HttpOnly; Max-Age=0")
    H.json_resp(resp, {ok = true})
end

function M.backup(req, resp)
    if not H.check_maint_auth(req) then return H.error_resp(resp, 403, "maintenance auth required") end

    local db_data = ctxpool:export_all_data()
    local db_json = json.encode(db_data)
    local db_tmp = "/tmp/luan_db_dump.json"
    local f = io.open(db_tmp, "w")
    if not f then return H.error_resp(resp, 500, "cannot write db dump") end
    f:write(db_json)
    f:close()

    local backup_path = "/tmp/luan_backup.tar.gz"
    os.remove(backup_path)
    local cmd = string.format(
        "tar czf %s -C %s . -C /tmp luan_db_dump.json 2>/dev/null",
        backup_path, WORKSPACES
    )
    local _, berr = H.run_shell(cmd, {timeout = 300})
    os.remove(db_tmp)
    if berr then return H.error_resp(resp, 500, "backup failed: " .. tostring(berr)) end

    local bf = io.open(backup_path, "rb")
    if not bf then return H.error_resp(resp, 500, "backup failed") end
    local tar_data = bf:read("*a")
    bf:close()
    os.remove(backup_path)

    local filename = "luan-backup-" .. os.date("%Y%m%d-%H%M%S") .. ".tar.gz"
    resp:addheader("Content-Type", "application/gzip")
    resp:addheader("Content-Disposition", "attachment; filename=" .. filename)
    resp:reply(200, "OK", tar_data)
end

function M.restore(req, resp)
    if not H.check_maint_auth(req) then return H.error_resp(resp, 403, "maintenance auth required") end

    local body = req.body
    if not body or #body == 0 then return H.error_resp(resp, 400, "empty body") end

    local tmp_path = TMP_DIR .. "/luan_restore.tar.gz"
    H.ensure_dir(TMP_DIR)
    local f = io.open(tmp_path, "wb")
    if not f then return H.error_resp(resp, 500, "cannot write temp file") end
    f:write(body)
    f:close()

    local listing = H.run_shell("tar tzf " .. tmp_path .. " 2>/dev/null", {timeout = 120})
    if not listing or not listing:find("luan_db_dump%.json") then
        os.remove(tmp_path)
        return H.error_resp(resp, 400, "invalid backup: luan_db_dump.json not found")
    end

    -- Prefer shell via fan.popen (non-blocking); WORKSPACES is server-controlled.
    H.run_shell("rm -rf " .. WORKSPACES .. "/*", {timeout = 120})
    local _, xerr = H.run_shell("tar xzf " .. tmp_path .. " -C " .. WORKSPACES .. "/", {timeout = 300})
    os.remove(tmp_path)
    if xerr then return H.error_resp(resp, 500, "extract failed: " .. tostring(xerr)) end

    local db_path = WORKSPACES .. "/luan_db_dump.json"
    local df = io.open(db_path, "r")
    if not df then return H.error_resp(resp, 500, "backup missing db dump after extraction") end
    local db_json = df:read("*a")
    df:close()
    os.remove(db_path)

    local ok, db_data = pcall(json.decode, db_json)
    if not ok or type(db_data) ~= "table" then
        return H.error_resp(resp, 500, "invalid db dump json")
    end

    ctxpool:clear_all_data()
    ctxpool:import_all_data(db_data)

    local svc = H.get_site_routes_service()
    if svc and svc.reload_config then
        svc.reload_config()
    end

    H.json_resp(resp, {ok = true})
end

function M.db_switch(req, resp)
    if not H.check_maint_auth(req) then return H.error_resp(resp, 403, "maintenance auth required") end

    local body = req.body
    local data = H.parse_json_body(req, resp)
    if not data then return end

    local target = data.target
    if target ~= "mariadb" and target ~= "sqlite" then
        return H.error_resp(resp, 400, "target must be 'mariadb' or 'sqlite'")
    end

    local current_type = ctxpool:get_db_type()
    if target == current_type then
        return H.error_resp(resp, 400, "already using " .. current_type)
    end

    -- Test mariadb connectivity before switching
    if target == "mariadb" then
        local ok_maria, mariadb = pcall(require, "fan.mariadb")
        if not ok_maria or not mariadb then
            return H.error_resp(resp, 400, "mariadb driver not available")
        end
        local maria_host = os.getenv("MARIA_HOST") or os.getenv("MYSQL_PORT_3306_TCP_ADDR") or os.getenv("MARIADB_PORT_3306_TCP_ADDR") or "127.0.0.1"
        local maria_port = tonumber(os.getenv("MARIA_PORT") or os.getenv("MYSQL_PORT_3306_TCP_PORT") or "3306")
        local maria_db = os.getenv("MARIA_DATABASE") or "luan"
        local maria_user = os.getenv("MARIA_USER") or "root"
        local maria_passwd = os.getenv("MARIA_PASSWORD") or os.getenv("MARIA_PASSWD") or ""
        local test_conn, test_err = mariadb.connect(maria_db, maria_user, maria_passwd, maria_host, maria_port)
        if not test_conn then
            return H.error_resp(resp, 400, "mariadb connection failed: " .. tostring(test_err))
        end
        pcall(function() test_conn:close() end)
    end

    local source_data = ctxpool:export_all_data()
    local switch_ok, switch_err = ctxpool:switch_to(target)
    if not switch_ok then
        return H.error_resp(resp, 500, "switch failed: " .. (switch_err or "unknown"))
    end

    local has_data = ctxpool:safe(function(ctx)
        return ctx.site("one", "where 1=1") ~= nil
    end)

    if not has_data and #(source_data.sites or {}) > 0 then
        ctxpool:import_all_data(source_data)
        H.json_resp(resp, {ok = true, migrated = true, db_type = target})
    else
        H.json_resp(resp, {ok = true, migrated = false, db_type = target})
    end
end

return M
