-- test_mcp_ssh_sync.lua: covers the new ssh_sync MCP tool + the new 'ssh'
-- slug-level Unrestricted scope (destructive --delete gate).
--
-- Non-destructive scope checks go through /_api/slugs/<slug>/access.
-- Tool-schema check goes through /_api/sites/<slug>/execute_tool list_mcp_tools.
-- Real rsync push/pull against a live remote host is deliberately NOT part of
-- this file because it needs a real credentialed SSH service_connection; that
-- end-to-end run lives in docs/ssh-sync-mcp.md as the manual reproduction and
-- is driven by the ssh MCP tools directly (see arm1 regression recipe).

local fan_http = require "fan.http"
local json = require "fan.json"

local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local run_id = (os.getenv("TEST_RUN_ID") or tostring(os.time())):gsub("[^%w_]", "_")
local slug = "ssh_sync_" .. run_id
local token
local passed, failed = 0, 0

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function request(method, path, body, auth)
    local headers = {}
    if auth ~= false and token then headers["Authorization"] = "Bearer " .. token end
    if body ~= nil then headers["Content-Type"] = "application/json; charset=utf-8" end
    local options = {url = base_url .. path, timeout = 40, headers = headers}
    if body ~= nil then options.body = json.encode(body) end
    local ok, response = pcall(fan_http[string.lower(method)], options)
    if not ok then return nil, response end
    return response
end

local function decode(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function text(value)
    if type(value) == "string" then return value end
    if type(value) ~= "table" then return tostring(value or "") end
    local out = {}
    for _, item in pairs(value) do table.insert(out, text(item)) end
    return table.concat(out, " ")
end

local function contains(value, needle)
    return text(value):find(needle, 1, true) ~= nil
end

local function find_scope(names, name)
    if type(names) ~= "table" then return nil end
    for _, entry in ipairs(names) do
        if entry == name then return true end
    end
    return nil
end

return function()
    print("=== Lua ssh_sync MCP + ssh Unrestricted scope Tests ===")

    -- Pure client configuration checks: no remote connections are opened.
    local ssh_client = require "mcp_client_ssh"
    for _, fixture in ipairs({
        {name = "default", expected = 3},
        {name = "above former cap", value = 64, expected = 64},
        {name = "larger quota", value = 1024, expected = 1024},
        {name = "safe integer maximum", value = 9007199254740991, expected = 9007199254740991},
        {name = "unsafe precision rejected", value = 9007199254740992, expected = 3},
        {name = "fraction rejected", value = 1.5, expected = 3},
        {name = "zero rejected", value = 0, expected = 3},
        {name = "infinity rejected", value = math.huge, expected = 3},
    }) do
        local config = json.object()
        config.max_sessions = fixture.value
        local client, err = ssh_client.connect({cwd = documentRoot, config = config})
        check("SSH quota " .. fixture.name, client and client._ssh_max_sessions == fixture.expected, err)
        if client then
            client._sessions[1] = {target = "synthetic", started_at = 0, last_used = 0}
            local listed = client:call_tool("ssh_list", json.object())
            check("SSH list shows configured quota " .. fixture.name,
                contains(listed, "1/" .. tostring(fixture.expected) .. " session(s):"))
            client._sessions = json.object()
            client:close()
        end
    end

    local login = request("POST", "/_api/auth/login", {
        username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "test",
        password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "test",
    }, false)
    local login_data = decode(login)
    token = login_data and login_data.token or nil
    check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)

    local created = request("POST", "/_api/sites", {name = "ssh_sync test", slug = slug})
    check("create isolated site", created and (created.responseCode == 201 or created.responseCode == 409), created and created.body)

    -- Exercise API validation and cached-client updates with a temporary service.
    local original_servers = decode(request("GET", "/_api/config/mcp-servers"))
    local quota_server_name = "ssh_quota_" .. run_id
    local pool = require "agent_tools_mcp"
    local quota_ok, quota_err = xpcall(function()
        assert(type(original_servers) == "table", "MCP config snapshot unavailable")
        local servers = json.decode(json.encode(original_servers))
        table.insert(servers, {name = quota_server_name, transport = "ssh", max_sessions = 64,
            allowed_slugs = json.array({slug})})
        local saved = request("PUT", "/_api/config", {mcp_servers = servers})
        check("SSH API accepts quota above 32", saved and saved.responseCode == 200, saved and saved.body)
        local context = {cwd = documentRoot, slug = slug, user_id = login_data.user and login_data.user.id or 1}
        local client, err = pool.get_mcp_client(quota_server_name, context)
        assert(client, err)
        check("SSH cached client receives quota", client._ssh_max_sessions == 64)
        client._sessions[1] = {target = "synthetic", started_at = 0, last_used = 0}
        servers[#servers].max_sessions = 1
        saved = request("PUT", "/_api/config", {mcp_servers = servers})
        check("SSH API applies quota reduction", saved and saved.responseCode == 200)
        check("SSH reconciliation updates quota without closing sessions",
            client._ssh_max_sessions == 1 and client._sessions[1] ~= nil and client._initialized)
        local reused = pool.get_mcp_client(quota_server_name, context)
        check("SSH quota update reuses cached client", reused == client)
        check("SSH list reflects reduced quota", contains(client:call_tool("ssh_list", json.object()), "1/1 session(s):"))
        client._sessions = json.object()
        for _, value in ipairs({0, -1, 1.5, 9007199254740992}) do
            servers[#servers].max_sessions = value
            local rejected = request("PUT", "/_api/config", {mcp_servers = servers})
            check("SSH API rejects invalid quota " .. tostring(value), rejected and rejected.responseCode == 400)
        end
    end, debug.traceback)
    if type(original_servers) == "table" then
        local restored = request("PUT", "/_api/config", {mcp_servers = original_servers})
        check("SSH quota test restores MCP config", restored and restored.responseCode == 200)
    end
    check("SSH API quota regression completes", quota_ok, quota_err)

    -- 1. GET /slugs/<slug>/access must list "ssh" in unrestricted_scope_names.
    local access = request("GET", "/_api/slugs/" .. slug .. "/access")
    local access_data = decode(access) or {}
    check("access GET succeeds", access and access.responseCode == 200, access and access.body)
    check("unrestricted_scope_names includes ssh",
        find_scope(access_data.unrestricted_scope_names, "ssh") == true,
        json.encode(access_data.unrestricted_scope_names or json.array()))
    check("unrestricted_scopes map has ssh=false by default",
        type(access_data.unrestricted_scopes) == "table"
            and access_data.unrestricted_scopes.ssh == false,
        json.encode(access_data.unrestricted_scopes or json.object()))

    -- 2. Enable ssh scope via PUT.
    local grant_scope = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        unrestricted_scopes = {ssh = true},
    })
    check("grant ssh scope succeeds",
        grant_scope and grant_scope.responseCode == 200,
        grant_scope and grant_scope.body)
    local after_grant = decode(request("GET", "/_api/slugs/" .. slug .. "/access")) or {}
    check("ssh scope is enabled after grant",
        type(after_grant.unrestricted_scopes) == "table"
            and after_grant.unrestricted_scopes.ssh == true,
        json.encode(after_grant.unrestricted_scopes or json.object()))

    -- 3. Revoke it back.
    local revoke_scope = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        unrestricted_scopes = {ssh = false},
    })
    check("revoke ssh scope succeeds",
        revoke_scope and revoke_scope.responseCode == 200,
        revoke_scope and revoke_scope.body)
    local after_revoke = decode(request("GET", "/_api/slugs/" .. slug .. "/access")) or {}
    check("ssh scope is disabled after revoke",
        type(after_revoke.unrestricted_scopes) == "table"
            and after_revoke.unrestricted_scopes.ssh == false,
        json.encode(after_revoke.unrestricted_scopes or json.object()))

    -- 4. ssh_sync must be exposed by the builtin ssh MCP tool list.
    --    First grant the builtin ssh MCP transport to this slug.
    local mcp_grant = request("PUT", "/_api/slugs/" .. slug .. "/access", {
        mcp_servers = {{name = "ssh", allowed = true}},
    })
    check("grant builtin ssh MCP transport",
        mcp_grant and mcp_grant.responseCode == 200,
        mcp_grant and mcp_grant.body)

    local listed = request("POST", "/_api/sites/" .. slug .. "/execute_tool", {
        name = "list_mcp_tools",
        args = {server = "ssh"},
        context_length = 200000,
    })
    local listed_data = decode(listed) or {}
    check("list_mcp_tools(ssh) succeeds",
        listed and listed.responseCode == 200,
        listed and listed.body)
    check("ssh MCP exposes ssh_sync tool",
        contains(listed_data, "ssh_sync"),
        listed and listed.body)
    -- Spot-check that the schema advertises the key new params and the
    -- scope requirement so AI callers can see it from schema alone.
    -- Use the raw response body (JSON string) rather than contains() on the
    -- decoded table, because pairs() over schema properties can skip keys in
    -- some Lua versions.
    local listed_body = (listed and listed.body) or ""
    for _, needle in ipairs({"direction", "contents", "delete", "dry_run",
                             "preserve", "Unrestricted scope"}) do
        check("ssh_sync schema advertises " .. needle,
            listed_body:find(needle, 1, true) ~= nil,
            listed_body)
    end

    -- 5. Call ssh_sync with delete=true, no service_connection — must reject.
    --    We do not need credentials to reach the delete-scope gate because the
    --    handler checks scope BEFORE opening a session when delete=true. The
    --    tool call therefore fails with a scope error, not a connect error.
    local scope_pending = request("POST", "/_api/sites/" .. slug .. "/execute_tool", {
        name = "call_mcp_tool",
        args = {
            server = "ssh",
            tool_name = "ssh_sync",
            arguments = {
                direction = "push",
                local_path = "nonexistent",
                remote_path = "/tmp/x",
                delete = true,
            },
        },
    })
    -- The response body wraps the MCP error text; look for our scope hint.
    local scope_body = scope_pending and scope_pending.body or ""
    check("ssh_sync delete=true without scope mentions Permission and status",
        contains(scope_body, "Permission and status")
            or contains(scope_body, "`ssh` Unrestricted scope"),
        scope_body)

    -- 6. Re-enable scope so a subsequent delete=true at least passes the gate
    --    (it will then fail further down because there is no real session —
    --    but that is a different error path, which proves the gate is open).
    request("PUT", "/_api/slugs/" .. slug .. "/access", {
        unrestricted_scopes = {ssh = true},
    })
    local scope_open = request("POST", "/_api/sites/" .. slug .. "/execute_tool", {
        name = "call_mcp_tool",
        args = {
            server = "ssh",
            tool_name = "ssh_sync",
            arguments = {
                direction = "push",
                local_path = "nonexistent",
                remote_path = "/tmp/x",
                delete = true,
            },
        },
    })
    local open_body = scope_open and scope_open.body or ""
    check("ssh_sync delete=true with scope passes the gate (fails later for other reason)",
        not contains(open_body, "Permission and status")
            and not contains(open_body, "`ssh` Unrestricted scope"),
        open_body)

    -- 7. Argument validation: invalid direction.
    local bad_dir = request("POST", "/_api/sites/" .. slug .. "/execute_tool", {
        name = "call_mcp_tool",
        args = {
            server = "ssh",
            tool_name = "ssh_sync",
            arguments = {
                direction = "sideways",
                local_path = "x",
                remote_path = "/tmp/x",
            },
        },
    })
    check("ssh_sync rejects invalid direction",
        bad_dir and contains(bad_dir.body or "", "direction must be"),
        bad_dir and bad_dir.body)

    -- 8. ssh_upload must still exist (we did not touch it).
    check("ssh MCP still exposes ssh_upload (back-compat)",
        contains(listed_data, "ssh_upload"),
        listed and listed.body)

    request("DELETE", "/_api/sites/" .. slug)
    print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
    return failed == 0
end
