-- Integration: proxy uploads must land in the client's workspace, not the server's.
local http = require "fan.http"
local json = require "fan.json"
local fan = require "fan"

return function()
    local base = assert(os.getenv("BASE_URL"), "BASE_URL required")
    local admin_user = assert(os.getenv("TEST_ADMIN_USER"), "TEST_ADMIN_USER required")
    local admin_password = assert(os.getenv("TEST_ADMIN_PASSWORD"), "TEST_ADMIN_PASSWORD required")
    local id = tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
    local local_slug, remote_slug = "upload_client_" .. id, "upload_remote_" .. id
    local filename = "upload_" .. id .. ".bin"
    local bytes = "proxy upload\000\255\128\r\n" .. string.rep("payload", 190000)
    local admin_token, client_token, remote_token, client_id, remote_id, management_token_id
    local uploaded = json.array()
    local function request(method, path, token, body, content_type)
        local headers = json.object()
        if token then headers.Authorization = "Bearer " .. token end
        if body ~= nil then
            headers["Content-Type"] = content_type or "application/json; charset=utf-8"
            if not content_type then body = json.encode(body) end
        end
        local r = http[method:lower()]({url = base .. path, headers = headers,
            body = body, timeout = 30, conntimeout = 5})
        assert(r and not r.error, "HTTP transport failed: " .. path)
        return r
    end
    local function object(r, expected)
        assert(r.responseCode == expected, "unexpected HTTP " .. tostring(r.responseCode))
        return json.decode(r.body)
    end
    local function multipart()
        local boundary = "upload_boundary_" .. id
        local body = "--" .. boundary .. '\r\nContent-Disposition: form-data; name="file"; filename="'
            .. filename .. '"\r\nContent-Type: application/octet-stream\r\n\r\n' .. bytes
            .. "\r\n--" .. boundary .. '\r\nContent-Disposition: form-data; name="no_overwrite"\r\n\r\n1'
            .. "\r\n--" .. boundary .. "--\r\n"
        return body, "multipart/form-data; boundary=" .. boundary .. "; charset=utf-8"
    end
    local function cleanup()
        if client_token then
            pcall(request, "POST", "/_api/remote-hands/worker/stop", client_token, {local_slug = local_slug})
            for _, path in ipairs(uploaded) do
                pcall(request, "DELETE", "/_api/sites/" .. local_slug .. "/files/.shared/" .. path, client_token)
            end
            pcall(request, "DELETE", "/_api/sites/" .. local_slug, client_token)
        end
        if remote_token then
            if management_token_id then pcall(request, "DELETE", "/_api/tokens/" .. management_token_id, remote_token) end
            pcall(request, "POST", "/_api/remote-hands/unbind", remote_token, {remote_slug = remote_slug})
            pcall(request, "DELETE", "/_api/sites/" .. remote_slug, remote_token)
        end
        if admin_token then
            if client_id then pcall(request, "DELETE", "/_api/users/" .. client_id, admin_token) end
            if remote_id then pcall(request, "DELETE", "/_api/users/" .. remote_id, admin_token) end
        end
        -- Stop has pause semantics; explicitly discard only this fixture's durable worker.
        require("remote_hands_client").clear_binding_local(local_slug)
    end
    local ok, err = pcall(function()
        admin_token = object(request("POST", "/_api/auth/login", nil,
            {username = admin_user, password = admin_password}), 200).token
        local password = "fixture_" .. id
        local cn, rn = "upload_c_" .. id, "upload_r_" .. id
        client_id = object(request("POST", "/_api/users", admin_token,
            {username = cn, password = password, role = "user"}), 201).id
        remote_id = object(request("POST", "/_api/users", admin_token,
            {username = rn, password = password, role = "user"}), 201).id
        client_token = object(request("POST", "/_api/auth/login", nil,
            {username = cn, password = password}), 200).token
        remote_token = object(request("POST", "/_api/auth/login", nil,
            {username = rn, password = password}), 200).token
        object(request("POST", "/_api/sites", client_token,
            {slug = local_slug, name = "Upload client fixture"}), 201)
        local pending = object(request("POST", "/_api/remote-hands/bind/request", client_token,
            {local_slug = local_slug}), 200)
        local approved = object(request("POST", "/_api/remote-hands/bind/approve", remote_token,
            {binding_code = pending.binding_code, remote_slug = remote_slug}), 200)
        remote_slug = approved.remote_slug
        local binding = object(request("POST", "/_api/remote-hands/bind/poll", nil,
            {device_code = pending.device_code}), 200)
        object(request("POST", "/_api/remote-hands/worker/start", client_token, {
            local_slug = local_slug, remote_slug = remote_slug, remote_base_url = base,
            device_token = binding.device_token, binding_id = binding.binding_id,
        }), 200)
        local ready = false
        for _ = 1, 100 do
            local status = object(request("GET", "/_api/remote-hands/worker/status?slug=" .. local_slug, client_token), 200)
            if status.ready then ready = true; break end
            fan.sleep(0.1)
        end
        assert(ready, "fixture hands connection did not become ready")
        -- Knowing the local slug must not grant another user's worker access.
        for _, route in ipairs({"worker/stop", "client/unbind", "worker/start"}) do
            local denied = request("POST", "/_api/remote-hands/" .. route, remote_token, {
                local_slug = local_slug, remote_slug = remote_slug, remote_base_url = base,
                device_token = binding.device_token, binding_id = binding.binding_id,
            })
            assert(denied.responseCode == 403, "cross-user worker action must be denied: " .. route)
        end
        assert(request("GET", "/_api/remote-hands/worker/status?slug=" .. local_slug, remote_token).responseCode == 403,
            "cross-user status must be denied")
        local other_workers = object(request("GET", "/_api/remote-hands/worker/status", remote_token), 200)
        assert(#other_workers.workers == 0, "worker list must be filtered by user")
        local ui_runtime = require "ui_runtime"
        local card_id = "fixture_card_" .. id
        local handle, mount_err = ui_runtime.mount_from_ui(client_id, local_slug, {
            version = 1, id = card_id, source_slug = local_slug,
            body = {type = "vbox", children = {
                {type = "label", id = "fixture_status", text = "before"},
                {type = "button", id = "fixture_button", text = "test"},
            }},
            runtime = 'fixture_button.onclick = function() fixture_status.text = "after" end',
        })
        assert(handle, mount_err)
        local opened = object(request("POST", "/_api/widgets/" .. remote_slug .. "/" .. card_id .. "/open",
            remote_token, {live = true}), 200)
        assert(opened.slug == remote_slug and opened.ui.source_slug == remote_slug,
            "widget response identity must map back to remote slug")
        local clicked = object(request("POST", "/_api/widgets/" .. remote_slug .. "/" .. card_id .. "/event",
            remote_token, {events = {{node_id = "fixture_button", event = "click"}}}), 200)
        assert(clicked.ok == true, "widget click must execute client runtime")
        assert(handle.model.fixture_status.text == "after", "widget handler must mutate client model")
        ui_runtime.dispose(client_id, local_slug, card_id)
        local client_skills = object(request("GET", "/_api/sites/" .. local_slug .. "/skills", client_token), 200)
        local proxy_skills = object(request("GET", "/_api/skills?slug=" .. remote_slug, remote_token), 200)
        assert(json.encode(client_skills) == json.encode(proxy_skills), "proxy skills must come from client")
        local widgets = object(request("GET", "/_api/widgets?slug=" .. remote_slug, remote_token), 200)
        assert(widgets.slug == remote_slug and widgets.name == "Upload client fixture",
            "widget list must come from client with proxy identity")
        local live = object(request("GET", "/_api/widgets/live?slug=" .. remote_slug, remote_token), 200)
        assert(live.slug == remote_slug and live.name == "Upload client fixture", "live widgets must come from client")
        local access = object(request("GET", "/_api/sites/" .. remote_slug .. "/execution-access", remote_token), 200)
        assert(access.execution_host == "client" and #access.api_tokens == 0 and access.can_manage_tokens == false,
            "client execution permissions must not expose host token permissions")
        assert(request("PUT", "/_api/sites/" .. remote_slug .. "/execution-access", remote_token,
            {api_tokens = json.array()}).responseCode == 400, "client endpoint must reject remote token changes")
        local management = object(request("POST", "/_api/tokens", remote_token, {
            name = "proxy_access_" .. id,
            permissions = {api = true, sites = {remote_slug}, scopes = {"sites:read", "sites:write"}},
        }), 200)
        management_token_id = assert(management.id)
        object(request("GET", "/_api/sites/" .. remote_slug .. "/execution-access", management.token), 200)
        local denied_access = request("PUT", "/_api/sites/" .. remote_slug .. "/execution-access",
            management.token, {skills = json.array()})
        assert(denied_access.responseCode == 403
            and object(denied_access, 403).error == "Execution permissions require a browser login",
            "management token must be rejected before hands converts it to client JWT")
        object(request("PUT", "/_api/sites/" .. remote_slug .. "/execution-access", remote_token,
            {skills = json.array()}), 200)
        assert(request("PUT", "/_api/slugs/" .. remote_slug .. "/access", remote_token,
            {skills = json.array()}).responseCode == 400, "remote access must reject client execution changes")
        object(request("PUT", "/_api/slugs/" .. remote_slug .. "/access", remote_token,
            {api_tokens = json.array()}), 200)
        local body, ct = multipart()
        local forbidden = request("POST", "/_api/sites/" .. local_slug .. "/shared/files", remote_token, body, ct)
        assert(forbidden.responseCode == 404, "another user's site must not accept uploads")
        local absent = request("POST", "/_api/sites/missing_" .. id .. "/shared/files", client_token, body, ct)
        assert(absent.responseCode == 404, "missing site must not accept shared uploads")
        for _ = 1, 2 do
            local saved = object(request("POST", "/_api/sites/" .. remote_slug .. "/shared/files", remote_token, body, ct), 201)
            table.insert(uploaded, saved.path)
            local read = request("GET", "/_api/sites/" .. local_slug .. "/files/.shared/" .. saved.path .. "?raw=1", client_token)
            assert(read.responseCode == 200 and read.body == bytes, "client binary upload differs")
            local missing = request("GET", "/_api/sites/__workspace_agent__/files/.shared/" .. saved.path .. "?raw=1", remote_token)
            assert(missing.responseCode == 404, "upload leaked into remote shared storage")
        end
        assert(uploaded[1] ~= uploaded[2], "no_overwrite must rename on client")
        local regular = object(request("POST", "/_api/sites/" .. remote_slug .. "/files", remote_token, body, ct), 201)
        local direct = request("GET", "/_api/sites/" .. local_slug .. "/files/" .. regular.path .. "?raw=1", client_token)
        assert(direct.responseCode == 200 and direct.body == bytes, "file-panel proxy upload differs")
        object(request("POST", "/_api/remote-hands/worker/stop", client_token, {local_slug = local_slug}), 200)
        fan.sleep(0.2)
        local offline = request("POST", "/_api/sites/" .. remote_slug .. "/shared/files", remote_token, body, ct)
        assert(offline.responseCode >= 400, "offline proxy must not fall back to remote storage")
        object(request("POST", "/_api/remote-hands/client/unbind", client_token, {local_slug = local_slug}), 200)
        assert(require("remote_hands").find_binding_by_device_token(binding.device_token) == nil,
            "owner unbind must revoke the old device token")
        local stopped = object(request("GET", "/_api/remote-hands/worker/status?slug=" .. local_slug, client_token), 200)
        assert(stopped.running == false, "owner unbind must discard worker")
    end)
    cleanup()
    assert(ok, err)
    print("PASS proxy shared uploads: client storage, binary integrity, rename, file panel, offline rejection")
    return true
end
