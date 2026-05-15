-- QA HTTP integration for runtime-wide process management and Root MCP.
local json = require "fan.json"
local http = require "fan.http"
local background = require "background_process"
local manager = require "process_manager"
local base64 = require "base64"

return function()
    local base = os.getenv("BASE_URL") or "http://127.0.0.1:8081"
    local checks, jobs, tokens = 0, {}, {}
    local function check(ok, name)
        assert(ok, name)
        checks = checks + 1
        print("PASS " .. name)
    end
    local function api(method, path, token, body)
        local headers = {["Content-Type"]="application/json; charset=utf-8"}
        if token then headers.Authorization = "Bearer " .. token end
        local response = http[method:lower()]({url=base .. path, headers=headers,
            body=body and json.encode(body) or nil, timeout=10})
        assert(response and not response.error, "HTTP transport failed")
        local ok, decoded = pcall(json.decode, response.body or "")
        return response.responseCode, ok and decoded or nil
    end
    local code, login = api("POST", "/_api/auth/login", nil,
        {username=os.getenv("TEST_ADMIN_USER") or "test", password=os.getenv("TEST_ADMIN_PASSWORD") or "test"})
    check(code == 200 and login.token, "root login")
    local root = login.token
    local uid = math.floor(require("fan").gettime() * 1000000)
    local test_user_id
    local function start(owner, command)
        local job, err = background.start({owner=owner, command={"/bin/sh", "-c", command}, timeout_ms=15000})
        assert(job, err)
        jobs[#jobs + 1] = job
        return job
    end
    local ok, err = xpcall(function()
        local first = start({user_id=uid, slug="global-test-a", thread_id="test"}, "printf abcdef; printf err123 >&2")
        check(background.wait(first).exit_code == 0, "fixture completes")
        local second = start({user_id=uid + 1, slug="global-test-b", thread_id="test"}, "sleep 12")
        local direct = assert(manager.spawn({command={"/bin/sh", "-c", "sleep 12"},
            capture_stderr=true, owner={user_id=uid + 2, slug="global-test-c"}}))
        jobs[#jobs + 1] = direct
        local c, data = api("GET", "/_api/processes", root)
        check(c == 200 and data.scope == "runtime", "global list needs no slug")
        local found = {}
        for _, item in ipairs(data.processes) do found[item.id] = (found[item.id] or 0) + 1 end
        check(found[first.id] == 1 and found[second.id] == 1 and found[direct.id] == 1,
            "cross-user/site list merges registries without duplicates")
        c, data = api("GET", "/_api/processes?user_id=" .. uid .. "&limit=1", root)
        check(c == 200 and data.total == 1 and data.processes[1].id == first.id, "owner filter")
        c, data = api("GET", "/_api/processes?user_id=" .. (uid + 1) .. "&slug=global-test-b&status=running", root)
        check(c == 200 and data.total == 1 and data.processes[1].id == second.id, "slug/status filter")
        c, data = api("GET", "/_api/processes?limit=1&offset=0", root)
        check(c == 200 and #data.processes == 1 and data.has_more, "pagination")
        c, data = api("GET", "/_api/processes/" .. first.id, root)
        check(c == 200 and data.process.stdout_bytes == 6 and data.process.stderr_bytes == 6
            and data.process.stdout == nil and data.process.log_complete, "metadata has counts not inline logs")
        c, data = api("GET", "/_api/processes/" .. first.id .. "/log?stream=stdout&limit=3", root)
        check(c == 200 and base64.decode(data.data_b64) == "abc" and data.next_offset == 3
            and not data.eof and data.log_complete, "bounded first stdout chunk")
        c, data = api("GET", "/_api/processes/" .. first.id .. "/log?stream=stdout&offset=3", root)
        check(c == 200 and base64.decode(data.data_b64) == "def" and data.eof, "continuation chunk")
        c, data = api("GET", "/_api/processes/" .. first.id .. "/log?stream=stderr", root)
        check(c == 200 and base64.decode(data.data_b64) == "err123", "stderr remains separate")
        c, data = api("GET", "/_api/processes/" .. second.id .. "/log?stream=stderr", root)
        check(c == 200 and data.bytes == 0 and data.eof and not data.log_complete,
            "empty running stream EOF does not mean process completion")
        local binary = start({user_id=uid + 3, slug="global-test-binary", thread_id="test"}, "printf '\\000\\377X'")
        check(background.wait(binary).exit_code == 0, "binary fixture completes")
        c, data = api("GET", "/_api/processes/" .. binary.id .. "/log", root)
        check(c == 200 and base64.decode(data.data_b64) == string.char(0,255) .. "X",
            "raw binary bytes round-trip through Base64")
        c, data = api("GET", "/_api/processes/" .. binary.id .. "/log?stream=stderr", root)
        check(c == 200 and data.data_b64 == "" and data.total_bytes == 0 and data.log_complete,
            "empty completed stderr is readable")
        check(api("GET", "/_api/processes/" .. first.id .. "/log?offset=7", root) == 400, "invalid offset")
        check(api("GET", "/_api/processes/" .. first.id .. "/log?limit=65537", root) == 400, "bounded limit validation")
        check(api("GET", "/_api/processes?limit=0", root) == 400, "invalid pagination")
        check(api("GET", "/_api/processes/nope", root) == 400, "invalid id")
        check(api("GET", "/_api/processes/9007199254740991", root) == 404, "unknown id")
        check(api("GET", "/_api/processes/" .. direct.id .. "/log", root) == 503, "unspooled logs explicit unavailable")
        local denied = api("GET", "/_api/processes", nil)
        check(denied == 401 or denied == 403, "unauthenticated denied")
        local username = "process_test_" .. tostring(uid)
        local uc, user = api("POST", "/_api/users", root, {username=username, password="process-test-only", role="user"})
        check(uc == 201, "create non-root test identity")
        test_user_id = user.id
        local lc, normal = api("POST", "/_api/auth/login", nil, {username=username, password="process-test-only"})
        check(lc == 200 and api("GET", "/_api/processes", normal.token) == 403,
            "authenticated non-root cannot read global processes")
        check(api("POST", "/_api/processes/" .. second.id .. "/kill", normal.token) == 403,
            "authenticated non-root cannot kill global processes")
        local oc, old_token = api("POST", "/_api/tokens", root,
            {name="global-process-generic-test", permissions={api=true, scopes=json.array({"logs:read", "tools:execute"})}})
        check(oc == 200 or oc == 201, "create generic scopes token")
        tokens[#tokens + 1] = old_token.id
        check(api("GET", "/_api/processes", old_token.token) == 403, "logs read does not grant process read")
        check(api("GET", "/_api/processes/" .. first.id, old_token.token) == 403, "generic scopes cannot get process")
        check(api("GET", "/_api/processes/" .. first.id .. "/log", old_token.token) == 403,
            "generic scopes cannot read process log")
        check(api("POST", "/_api/processes/" .. second.id .. "/kill", old_token.token) == 403,
            "tools execute does not grant process kill")
        local tc, read_token = api("POST", "/_api/tokens", root,
            {name="global-process-test", permissions={api=true, scopes=json.array({"process:read"})}})
        check(tc == 201 or tc == 200, "create scoped token")
        tokens[#tokens + 1] = read_token.id
        check(api("GET", "/_api/processes/" .. first.id, read_token.token) == 200, "read scope works globally")
        check(api("POST", "/_api/processes/" .. second.id .. "/kill", read_token.token) == 403,
            "read scope cannot kill")
        local client = assert(require("mcp_client_root").connect({user_id=read_token.user_id or login.user.id, token_id=read_token.id}))
        local catalog = {}
        for _, tool in ipairs(client:list_tools()) do catalog[tool.name] = tool end
        check(catalog.list_processes and #catalog.list_processes.inputSchema.required == 0
            and catalog.get_process and catalog.kill_process and catalog.read_process_log,
            "MCP catalog exposes explicit global tools")
        local result = assert(client:call_tool("get_process", {id=first.id}))
        check(not result.isError and json.decode(result.content[1].text).process.id == first.id,
            "MCP read uses formal scoped API")
        result = assert(client:call_tool("list_processes", {user_id=uid}))
        check(not result.isError and json.decode(result.content[1].text).total == 1,
            "MCP list filter maps to global API")
        result = assert(client:call_tool("read_process_log", {id=first.id, stream="stderr", limit=2}))
        check(not result.isError and base64.decode(json.decode(result.content[1].text).data_b64) == "er",
            "MCP log preserves stream and byte limit")
        result = assert(client:call_tool("kill_process", {id=second.id}))
        check(result.isError, "MCP preserves kill permission denial")
        check(api("PUT", "/_api/tokens/" .. read_token.id, root,
            {permissions={api=true, scopes=json.array({"process:kill"})}}) == 200, "edit token to independent kill scope")
        check(api("GET", "/_api/processes/" .. first.id, read_token.token) == 403,
            "edited token loses process read access immediately")
        c, data = api("POST", "/_api/processes/" .. second.id .. "/kill", read_token.token)
        check(c == 200 and data.process.status == "killed" and data.process.owner.user_id == uid + 1,
            "root kills across owner/site by id")
        check(api("POST", "/_api/processes/" .. second.id .. "/kill", root) == 409, "repeat kill conflicts")
        check(api("POST", "/_api/processes/" .. first.id .. "/kill", root) == 409, "completed kill conflicts")
        local kc, kill_token = api("POST", "/_api/tokens", root,
            {name="global-process-kill-test", permissions={api=true, scopes=json.array({"process:kill"})}})
        check(kc == 200 or kc == 201, "create execute-only token")
        tokens[#tokens + 1] = kill_token.id
        check(api("GET", "/_api/processes", kill_token.token) == 403, "execute scope cannot read logs")
        local killer = assert(require("mcp_client_root").connect({user_id=login.user.id, token_id=kill_token.id}))
        result = assert(killer:call_tool("kill_process", {id=direct.id}))
        check(not result.isError and json.decode(result.content[1].text).process.killed,
            "MCP terminates unspooled active process via API")
    end, debug.traceback)
    for _, job in ipairs(jobs) do manager.close_by_id(job.id, "test_cleanup") end
    for _, id in ipairs(tokens) do api("DELETE", "/_api/tokens/" .. id, root) end
    if test_user_id then api("DELETE", "/_api/users/" .. test_user_id, root) end
    assert(ok, err)
    print("Global process: " .. checks .. " checks passed")
    return true
end
