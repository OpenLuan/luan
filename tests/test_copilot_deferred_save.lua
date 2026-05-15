-- Dedicated deferred-save regression. No real GitHub requests or persistence.
local providers = require "providers"
local http = require "http_compat"
local json = require "fan.json"
local save = require "copilot_save"
local cop = require "providers.github-copilot"

return function()
    local old_get, old_post, old_exchange = providers.get, http.post, cop._exchange_copilot_token
    local key, uid = "user:deferred-save-regression", "deferred-save-regression"
    local ok, err = pcall(function()
        local pending = {oauth_token = "fake-new-oauth"}
        local consumed = 0
        local fake = {
            resolve_authorized_session = function(user_id, session_key)
                assert(user_id == uid and session_key == key)
                return pending
            end,
            consume_authorized_session = function(user_id, session_key, snapshot)
                assert(user_id == uid and session_key == key)
                assert(snapshot == pending, "commit must use the resolved snapshot")
                pending = nil
                consumed = consumed + 1
            end,
        }
        providers.get = function(name)
            if name == "github-copilot" then return fake end
            return old_get(name)
        end
        local old = {{id = "deferred-save-regression", type = "github-copilot",
            oauth_token = "fake-old-oauth", copilot_token = "fake-old-bearer", copilot_expires_at = 42}}
        local rows = {{id = "deferred-save-regression", type = "github-copilot"}}
        local commit = save.resolve("user", old, rows, uid)
        assert(consumed == 0 and pending, "validation/write failure must leave pending intact")
        assert(old[1].oauth_token == "fake-old-oauth", "resolve must leave saved account intact")
        assert(rows[1].oauth_token == "fake-new-oauth", "new OAuth must win on Save")
        assert(rows[1].copilot_token == nil and rows[1].copilot_expires_at == nil,
            "failed new-account exchange must not reuse old-account bearer")
        commit()
        assert(consumed == 1 and not pending, "successful Save must consume exactly once")
        local unchanged = {{id = "deferred-save-regression", type = "github-copilot"}}
        save.resolve("user", old, unchanged, uid)()
        assert(unchanged[1].copilot_token == "fake-old-bearer", "ordinary edits retain saved tokens")
        providers.get = old_get

        local pause, expiry = nil, 900
        http.post = function(args)
            if args.url:find("/device/code", 1, true) then
                if pause == "device" then coroutine.yield("device") end
                return {responseCode = 200, body = json.encode({device_code = "fake-device",
                    user_code = "FAKE", expires_in = expiry, interval = 5})}
            end
            if pause == "oauth" then coroutine.yield("oauth") end
            return {responseCode = 200, body = json.encode({access_token = "fake-new-oauth"})}
        end
        cop._exchange_copilot_token = function()
            if pause == "exchange" then coroutine.yield("exchange") end
            return "fake-new-bearer", os.time() + 1800
        end
        cop.clear_pending(uid, key)
        assert(cop.request_device_code(uid, key))
        assert(cop.poll_authorization(uid, key).status == "authorized")
        local snapshot = assert(cop.resolve_authorized_session(uid, key))
        assert(cop.get_pending_session(uid, key), "resolve must not clear pending")
        -- A newer session must survive an older Save completion, even for the same account.
        assert(cop.request_device_code(uid, key))
        assert(cop.poll_authorization(uid, key).status == "authorized")
        assert(not cop.consume_authorized_session(uid, key, snapshot), "stale commit must not consume replacement")
        local latest = assert(cop.resolve_authorized_session(uid, key))
        assert(cop.consume_authorized_session(uid, key, latest))
        assert(not cop.get_pending_session(uid, key), "matching successful Save consumes pending")

        for _, stage in ipairs({"oauth", "exchange"}) do
            assert(cop.request_device_code(uid, key))
            pause = stage
            local co = coroutine.create(function() return cop.poll_authorization(uid, key) end)
            local resumed, at = coroutine.resume(co)
            assert(resumed and at == stage, "poll must pause at " .. stage)
            cop.clear_pending(uid, key)
            local finished, result = coroutine.resume(co)
            assert(finished and result.status == "idle", "discarded in-flight poll must return idle")
            assert(not cop.get_pending_session(uid, key), "discard must not resurrect pending")
            pause = nil
        end
        pause = "device"
        local device = coroutine.create(function() return cop.request_device_code(uid, key) end)
        assert(coroutine.resume(device))
        assert(cop.poll_authorization(uid, key).status == "pending", "device-code request remains pending")
        cop.clear_pending(uid, key)
        local device_ok, device_result = coroutine.resume(device)
        assert(device_ok and device_result == nil and not cop.get_pending_session(uid, key),
            "discarded device-code response must not resurrect login")
        local stale = coroutine.create(function() return cop.request_device_code(uid, key) end)
        assert(coroutine.resume(stale))
        pause = nil
        assert(cop.request_device_code(uid, key))
        assert(cop.poll_authorization(uid, key).status == "authorized")
        local stale_ok, stale_result = coroutine.resume(stale)
        assert(stale_ok and stale_result == nil and cop.resolve_authorized_session(uid, key),
            "older device-code response must not replace newer login")
        expiry = -1
        assert(cop.request_device_code(uid, key))
        assert(not cop.resolve_authorized_session(uid, key), "expired session cannot be saved")
        local config = require "api_config"
        local helpers = require "api_helpers"
        local ensure = helpers.ensure_dir
        local io_ok, io_err = pcall(function()
            local stage, renamed = "write", false
            helpers.ensure_dir = function() end
            local fs = {
                open = function()
                    return {
                        write = function() if stage == "write" then return nil, "full" end; return true end,
                        close = function() if stage == "close" then return nil, "full" end; return true end,
                    }
                end,
                remove = function() return true end,
                rename = function() renamed = true; return stage ~= "rename" end,
            }
            for _, failure in ipairs({"write", "close", "rename"}) do
                stage, renamed = failure, false
                assert(not config.write_config(json.object(), fs), "failed " .. failure .. " must not report success")
                if failure ~= "rename" then assert(not renamed, "failed flush must not replace saved config") end
            end
            stage = "success"
            assert(config.write_config(json.object(), fs), "successful flush and rename should save")
        end)
        helpers.ensure_dir = ensure
        assert(io_ok, io_err)
        print("PASS Copilot pending authorization deferred Save and discard races")
    end)
    providers.get, http.post, cop._exchange_copilot_token = old_get, old_post, old_exchange
    cop.clear_pending(uid, key)
    assert(ok, err)
    return true
end
