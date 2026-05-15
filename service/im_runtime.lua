name = "im_runtime"
status = "n/a"

-- Background IM inbound loops (Telegram getUpdates, Weixin long-poll).
-- Adapters are registered in handle/api.lua; this service only resumes loops
-- after route load via service.start() — not as require() side effects.

function onStart()
    status = "starting"
    local fan = require "fan"
    -- Resume off the service.start caller (entry co). Adapters may fan.http.
    coroutine.wrap(function()
        -- Brief yield so httpd.bind + fan.loop can start first.
        fan.sleep(0.05)
        local ok_tg, tg_ad = pcall(require, "im_adapters_telegram")
        if ok_tg and type(tg_ad) == "table" and type(tg_ad.resume_all) == "function" then
            local ok, err = pcall(tg_ad.resume_all)
            if not ok then
                print("[im_runtime] telegram resume_all error: " .. tostring(err))
            else
                print("[im_runtime] telegram resume_all done")
            end
        end
        local ok_wx, wx_ad = pcall(require, "im_adapters_weixin")
        if ok_wx and type(wx_ad) == "table" and type(wx_ad.resume_all) == "function" then
            local ok, err = pcall(wx_ad.resume_all)
            if not ok then
                print("[im_runtime] weixin resume_all error: " .. tostring(err))
            else
                print("[im_runtime] weixin resume_all done")
            end
        end
        status = "running"
    end)()
    print("[im_runtime] started (resume scheduled)")
end

function onStop()
    local ok_tg, tg_ad = pcall(require, "im_adapters_telegram")
    if ok_tg and type(tg_ad) == "table" then
        -- Best-effort: stop active poll loops (DB rows stay active for next start).
        pcall(function()
            local ctxpool = require "ctxpool"
            ctxpool:safe(function(ctx)
                local rows = ctx.im_account("select",
                    "where channel=? and status=?", "telegram", "active")
                if not rows then return end
                for _, row in ipairs(rows) do
                    if type(row.account_id) == "string" and type(tg_ad.stop) == "function" then
                        pcall(tg_ad.stop, row.account_id)
                    end
                end
            end)
        end)
    end
    local ok_wx, wx_ad = pcall(require, "im_adapters_weixin")
    if ok_wx and type(wx_ad) == "table" and type(wx_ad.stop) == "function" then
        pcall(function()
            local ctxpool = require "ctxpool"
            ctxpool:safe(function(ctx)
                local rows = ctx.im_account("select",
                    "where channel=? and status=?", "weixin", "active")
                if not rows then return end
                for _, row in ipairs(rows) do
                    if type(row.account_id) == "string" then
                        pcall(wx_ad.stop, row.account_id)
                    end
                end
            end)
        end)
    end
    status = "stopped"
    print("[im_runtime] stopped")
end

function getStatus()
    return status
end
