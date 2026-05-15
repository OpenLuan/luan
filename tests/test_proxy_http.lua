-- Service-runtime regression for static proxy HTTP semantics and header safety.
return function()
    local proxy = require "remote_hands_proxy"
    local client = require "remote_hands_client"
    local http = require "fan.http"
    local json = require "fan.json"
    local original_reply, original_patch = proxy.reply_proxy_stream, http.patch
    local captured, request_args
    local ok, err = pcall(function()
        proxy.reply_proxy_stream = function(_, _, _, method, path, headers, body, _, scope)
            captured = {method = method, path = path, headers = headers, body = body, scope = scope}
        end
        proxy.handle_proxy_static({method = "PATCH", body = "binary\000payload", query = "x=1",
            headers = {["content-type"] = "application/octet-stream", ["if-none-match"] = "fixture-etag"}},
            {fixture = true}, {id = -1}, "remote_fixture", "submit")
        assert(captured.body == "binary\000payload" and captured.headers["content-type"] == "application/octet-stream",
            "static proxy must preserve body and Content-Type")
        assert(captured.method == "PATCH" and captured.path == "/submit?x=1" and captured.scope == "static",
            "static proxy must preserve method and query")
        assert(captured.headers["if-none-match"] == "fixture-etag", "conditional request headers must survive")
        http.patch = function(args)
            request_args = args
            return {responseCode = 307, body = "", headers = {
                ["Content-Type"] = "text/plain", Location = "/local_fixture/next",
                ETag = "fixture-etag", ["Content-Range"] = "bytes 0-1/2",
                ["Set-Cookie"] = "luan_token=must-not-leak", Connection = "keep-alive",
            }}
        end
        local frames = client.execute_slug_proxy({local_slug = "local_fixture", remote_slug = "remote_fixture",
            user_token = "fixture-token"}, {id = "fixture", method = "PATCH", scope = "static",
            path = "/submit", body = "binary\000payload", headers = captured.headers})
        assert(request_args.body == "binary\000payload" and request_args.follow_redirects == false,
            "client must retain payload and never follow authenticated redirects")
        local frame = assert(frames[1])
        assert(frame.status == 307, "redirect status must survive")
        assert(frame.headers.location == "/remote_fixture/next", "redirect must use proxy slug")
        assert(frame.headers.etag == "fixture-etag" and frame.headers["content-range"] == "bytes 0-1/2",
            "cache and range response headers must survive")
        assert(frame.headers["set-cookie"] == nil and frame.headers.connection == nil,
            "management cookies and hop headers must not leak")
    end)
    proxy.reply_proxy_stream, http.patch = original_reply, original_patch
    assert(ok, err)
    local auth = require "api_auth"
    local rh = require "remote_hands"
    local manager = require "process_manager"
    local api = require "api_process_manager"
    local old_auth, old_site, old_list, old_close = auth.require_root, rh.get_site_kind, manager.list, manager.close_by_id
    local killed = json.array()
    local kill_ok, kill_err = pcall(function()
        auth.require_root = function() return {id = -1, role = "root"} end
        rh.get_site_kind = function() return "local", {slug = "fixture"} end
        manager.list = function() return {
            {id = 1, owner = {user_id = -1, slug = "fixture", tool_call_id = "same"}},
            {id = 2, owner = {user_id = -2, slug = "fixture", tool_call_id = "same"}},
            {id = 3, owner = {user_id = -1, slug = "other", tool_call_id = "same"}},
        } end
        manager.close_by_id = function(id) table.insert(killed, id); return true end
        local resp = {addheader = function() end, reply = function(_, status) assert(status == 200) end}
        api.kill_tool({body = json.encode({tool_call_id = "same"})}, resp, "fixture")
        assert(#killed == 1 and killed[1] == 1, "tool process kill must match user and slug")
        rh.get_site_kind = function() error("WA must not require an ordinary site row") end
        manager.list = function() return {
            {id = 4, owner = {user_id = -1, slug = "__workspace_agent__", tool_call_id = "same"}},
            {id = 5, owner = {user_id = -2, slug = "__workspace_agent__", tool_call_id = "same"}},
        } end
        api.kill_tool({body = json.encode({tool_call_id = "same"})}, resp, "__workspace_agent__")
        assert(#killed == 2 and killed[2] == 4, "WA kill must remain user scoped")
    end)
    auth.require_root, rh.get_site_kind, manager.list, manager.close_by_id = old_auth, old_site, old_list, old_close
    assert(kill_ok, kill_err)
    local original_open, original_post, original_clear = io.open, http.post, client.clear_binding_local
    local fixture_slug = "unbind_review_fixture"
    local fixture = {version = 1, workers = json.object()}
    fixture.workers[fixture_slug] = {device_token = "fixture-old", remote_base_url = "http://fixture.invalid",
        remote_slug = "fixture_remote", local_slug = fixture_slug, desired = false}
    local clears = 0
    local unbind_ok, unbind_err = pcall(function()
        io.open = function(path, mode)
            if path:match("/%.remote_hands_workers%.json$") then
                if mode ~= "r" then return nil, "fixture write denied" end
                return {read = function() return json.encode(fixture) end, close = function() return true end}
            end
            return original_open(path, mode)
        end
        client.clear_binding_local = function() clears = clears + 1; return {ok = true} end
        http.post = function(args)
            assert(args.follow_redirects == false and args.headers.Authorization == "Device fixture-old")
            return {responseCode = 200, body = '{"ok":false}'}
        end
        local result, message = client.unbind(fixture_slug)
        assert(result == nil and message == "remote unbind was not confirmed" and clears == 0)
        http.post = function()
            fixture.workers[fixture_slug].device_token = "fixture-new"
            return {responseCode = 200, body = '{"ok":true}'}
        end
        result, message = client.unbind(fixture_slug)
        assert(result == nil and message == "Binding changed during disconnect; local credentials were retained"
            and clears == 0, "disconnect must not clear replacement credentials")
        fixture.workers[fixture_slug].device_token = "fixture-old"
        client.clear_binding_local = original_clear
        http.post = function() return {responseCode = 200, body = '{"ok":true}'} end
        result, message = client.unbind(fixture_slug)
        assert(result == nil and message == "Remote binding revoked, but local credentials could not be removed",
            "durable deletion failure must not report success")
        for _, failure in ipairs({"write", "close"}) do
            io.open = function(path, mode)
                if path:match("/%.remote_hands_workers%.json$") then
                    if mode == "r" then
                        return {read = function() return json.encode(fixture) end, close = function() return true end}
                    end
                    return {write = function() if failure == "write" then return nil end; return true end,
                        close = function() if failure == "close" then return nil end; return true end}
                end
                return original_open(path, mode)
            end
            result, message = client.unbind(fixture_slug)
            assert(result == nil and message == "Remote binding revoked, but local credentials could not be removed",
                "persist " .. failure .. " failure must not report success")
        end
    end)
    io.open, http.post, client.clear_binding_local = original_open, original_post, original_clear
    assert(unbind_ok, unbind_err)
    print("PASS proxy HTTP semantics, scoped/WA process kill, unbind confirmation, replacement and cleanup failure")
    return true
end
