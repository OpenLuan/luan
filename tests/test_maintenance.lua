local json = require "fan.json"
local http = require "fan.http"
local zlib = require "zlib"

local passed, failed = 0, 0
local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local token
local maint_token

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function decode(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function request(method, path, body, cookie)
    local headers = {}
    if cookie then headers.Cookie = cookie end
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    local options = {url = base_url .. path, timeout = 30, headers = headers}
    if body ~= nil then options.body = json.encode(body) end
    local ok, response = pcall(http[string.lower(method)], options)
    if not ok then return nil, response end
    return response
end

-- Raw variant: body is passed through as-is, caller supplies content-type.
-- Used for backup/restore endpoints that speak application/gzip binary payloads.
local function raw_request(method, path, raw_body, content_type, cookie)
    local headers = {}
    if cookie then headers.Cookie = cookie end
    if content_type then headers["Content-Type"] = content_type end
    local options = {url = base_url .. path, timeout = 60, headers = headers}
    if raw_body ~= nil then options.body = raw_body end
    local ok, response = pcall(http[string.lower(method)], options)
    if not ok then return nil, response end
    return response
end

return function()
    print("=== Lua Maintenance Integration Tests ===")

    local login = request("POST", "/_api/auth/login", {
        username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin",
        password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123",
    })
    local login_data = decode(login)
    token = login_data and login_data.token or nil
    check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)
    if not token then
        print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
        return false
    end

    local auth_cookie = "luan_token=" .. token
    local status = request("GET", "/_api/maintenance/status", nil, auth_cookie)
    local status_data = decode(status)
    check("initial maintenance status is inactive", status and status.responseCode == 200 and status_data and status_data.active == false, status and status.body)
    check("maintenance status reports database type", status_data and (status_data.db_type == "sqlite" or status_data.db_type == "mariadb"), status and status.body)
    local initial_db_type = status_data and status_data.db_type or nil

    local entered = request("POST", "/_api/maintenance/enter", nil, auth_cookie)
    local entered_data = decode(entered)
    maint_token = entered_data and entered_data.token or nil
    check("enter maintenance returns ok", entered and entered.responseCode == 200 and entered_data and entered_data.ok == true, entered and entered.body)
    check("enter maintenance returns token", maint_token ~= nil, entered and entered.body)

    local maint_cookie = maint_token and ("luan_maint_token=" .. maint_token) or ""
    local blocked_api = request("GET", "/_api/sites", nil, auth_cookie)
    check("sites API is blocked during maintenance", blocked_api and blocked_api.responseCode == 503, blocked_api and blocked_api.body)

    local blocked_site = request("GET", "/test_site/")
    check("site route is blocked during maintenance", blocked_site and blocked_site.responseCode == 503, blocked_site and blocked_site.body)

    local active_status = request("GET", "/_api/maintenance/status")
    local active_data = decode(active_status)
    check("maintenance status remains accessible", active_status and active_status.responseCode == 200 and active_data and active_data.active == true, active_status and active_status.body)

    -- Backup: expect a gzip-encoded tar containing luan_db_dump.json.
    local backup_resp = raw_request("POST", "/_api/maintenance/backup", nil, nil, maint_cookie)
    check("backup returns 200", backup_resp and backup_resp.responseCode == 200, backup_resp and tostring(backup_resp.responseCode))
    local backup_body = backup_resp and backup_resp.body or ""
    local gzip_magic = string.char(0x1f, 0x8b)
    check("backup body is gzip-magic-prefixed", backup_body:sub(1, 2) == gzip_magic, "first bytes: " .. string.format("%02x %02x", backup_body:byte(1) or 0, backup_body:byte(2) or 0))
    local plain_tar
    if backup_body:sub(1, 2) == gzip_magic then
        local ok, decompressed = pcall(zlib.decompress, backup_body, 31)
        plain_tar = ok and decompressed or nil
    end
    check("backup archive lists luan_db_dump.json", plain_tar and plain_tar:find("luan_db_dump.json", 1, true) ~= nil, plain_tar and ("decoded bytes=" .. #plain_tar) or "gzip decode failed")

    -- Restore: no maintenance cookie -> 403; invalid payload -> descriptive
    -- error; valid backup round-trip -> ok.
    local restore_noauth = raw_request("POST", "/_api/maintenance/restore", backup_body, "application/gzip", nil)
    check("restore without maintenance auth is forbidden", restore_noauth and restore_noauth.responseCode == 403, restore_noauth and tostring(restore_noauth.responseCode))

    local restore_invalid = raw_request("POST", "/_api/maintenance/restore", "not a valid tar.gz", "application/gzip", maint_cookie)
    local restore_invalid_data = decode(restore_invalid)
    local invalid_err = restore_invalid_data and tostring(restore_invalid_data.error or "") or ""
    check("restore with invalid payload returns error",
        restore_invalid_data and invalid_err ~= "" and (invalid_err:find("invalid backup", 1, true) or invalid_err:find("luan_db_dump", 1, true)),
        restore_invalid and restore_invalid.body)

    local restore_valid = raw_request("POST", "/_api/maintenance/restore", backup_body, "application/gzip", maint_cookie)
    local restore_valid_data = decode(restore_valid)
    check("restore with valid backup returns ok",
        restore_valid and restore_valid.responseCode == 200 and restore_valid_data and restore_valid_data.ok == true,
        restore_valid and restore_valid.body)

    local noauth_backup = request("POST", "/_api/maintenance/backup")
    check("backup without maintenance auth is forbidden", noauth_backup and noauth_backup.responseCode == 403, noauth_backup and noauth_backup.body)

    local invalid_switch = request("POST", "/_api/maintenance/db/switch", {target = "postgres"}, maint_cookie)
    check("invalid database target returns 400", invalid_switch and invalid_switch.responseCode == 400, invalid_switch and invalid_switch.body)

    -- Database round-trip: only when currently on sqlite, mirror the shell
    -- suite so mariadb-primary environments do not attempt to downgrade.
    if initial_db_type == "sqlite" then
        local to_maria = request("POST", "/_api/maintenance/db/switch", {target = "mariadb"}, maint_cookie)
        local to_maria_data = decode(to_maria)
        local to_maria_err = to_maria_data and tostring(to_maria_data.error or "") or ""
        -- Hosts without a mariadb driver (e.g. macOS qa runner) cannot
        -- exercise the round-trip; skip in that case instead of hard-failing so
        -- the suite matches run.sh's exit-77 semantics.
        if to_maria and to_maria.responseCode ~= 200 and to_maria_err:find("mariadb driver not available", 1, true) then
            print("SKIP  database round-trip (mariadb driver not available on host)")
        else
            check("database switch to mariadb succeeds", to_maria and to_maria.responseCode == 200, to_maria and to_maria.body)
            local back_to_sqlite = request("POST", "/_api/maintenance/db/switch", {target = "sqlite"}, maint_cookie)
            check("database switch back to sqlite succeeds", back_to_sqlite and back_to_sqlite.responseCode == 200, back_to_sqlite and back_to_sqlite.body)
        end
    else
        print("SKIP  database round-trip (initial db_type=" .. tostring(initial_db_type) .. ", not sqlite)")
    end

    local left = request("POST", "/_api/maintenance/leave", nil, maint_cookie)
    local left_data = decode(left)
    check("leave maintenance returns ok", left and left.responseCode == 200 and left_data and left_data.ok == true, left and left.body)

    local unblocked = request("GET", "/_api/sites", nil, auth_cookie)
    check("sites API is restored after leaving", unblocked and unblocked.responseCode == 200, unblocked and unblocked.body)

    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
