-- api_im.lua: HTTP handlers for IM bridge (Settings Messaging + webhooks).
-- Per-user; require_login except telegram webhook (secret-validated, M3).
-- Telegram inbound default: getUpdates long-poll (LAN); optional public HTTPS webhook.

local H = require "api_helpers"
local Auth = require "api_auth"
local im_core = require "im_core"
local json = require "fan.json"

local require_login = Auth.require_login

local M = {}

local function header_get(req, name)
    if not req or type(req.headers) ~= "table" then return nil end
    local want = string.lower(name)
    for k, v in pairs(req.headers) do
        if type(k) == "string" and string.lower(k) == want then
            if type(v) == "table" then return v[1] end
            return v
        end
    end
    return nil
end

-- ── Bindings ─────────────────────────────────────────────────────────────

function M.list_bindings(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local list, err = im_core.list_bindings(user.id)
    if not list then return H.error_resp(resp, 500, tostring(err or "list failed")) end
    H.json_resp(resp, { ok = true, bindings = list })
end

function M.create_bind_code(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local channel = data.channel
    if type(channel) ~= "string" or channel == "" then
        return H.error_resp(resp, 400, "channel required")
    end
    local row, err = im_core.create_bind_code(user.id, channel)
    if not row then return H.error_resp(resp, 400, tostring(err or "failed")) end
    H.json_resp(resp, { ok = true, code = row.code, channel = row.channel, expires_at = row.expires_at })
end

function M.complete_bind(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    -- Manual complete from Settings (peer_id known) or adapter path.
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local binding, err = im_core.complete_bind(
        data.channel, data.account_id, data.peer_id, data.code,
        { display_name = data.display_name }
    )
    if not binding then return H.error_resp(resp, 400, tostring(err or "bind failed")) end
    -- Ensure binding belongs to caller when completed via authenticated API.
    if tonumber(binding.user_id) ~= tonumber(user.id) then
        return H.error_resp(resp, 403, "code belongs to another user")
    end
    H.json_resp(resp, { ok = true, binding = binding })
end

--- POST /im/bindings/link — Settings Approve/Link peer (no bind code, no webhook).
-- Body: channel, account_id, peer_id [, display_name] [, target_slug] [, skip_resolve]
-- Telegram: optionally getChat to verify peer + fill display_name (skip_resolve=true to force).
function M.link_peer(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local channel = data.channel
    local account_id = data.account_id
    local peer_id = data.peer_id
    if type(channel) ~= "string" or channel == "" then
        return H.error_resp(resp, 400, "channel required")
    end
    if type(account_id) ~= "string" or account_id == "" then
        return H.error_resp(resp, 400, "account_id required")
    end
    if peer_id == nil or tostring(peer_id) == "" then
        return H.error_resp(resp, 400, "peer_id required")
    end
    peer_id = tostring(peer_id):match("^%s*(.-)%s*$") or tostring(peer_id)
    if peer_id == "" then
        return H.error_resp(resp, 400, "peer_id required")
    end

    -- Ensure account belongs to this user (prevent linking against someone else's bot id).
    local accounts, aerr = im_core.list_accounts(user.id)
    if not accounts then
        return H.error_resp(resp, 500, tostring(aerr or "list accounts failed"))
    end
    local owned = false
    for _, a in ipairs(accounts) do
        if a and a.channel == channel and tostring(a.account_id) == account_id
            and (not a.status or a.status == "active") then
            owned = true
            break
        end
    end
    if not owned then
        return H.error_resp(resp, 400, "account not found for this user (save the bot first)")
    end

    local display_name = type(data.display_name) == "string" and data.display_name or ""
    local resolved = nil
    if channel == "telegram" and data.skip_resolve ~= true then
        local ok_tg, tg = pcall(require, "im_adapters_telegram")
        if ok_tg and tg and type(tg.resolve_peer) == "function" then
            local info, rerr = tg.resolve_peer(account_id, peer_id)
            if not info then
                return H.error_resp(resp, 400, tostring(rerr or "telegram getChat failed")
                    .. " — open the bot chat once, then paste your numeric user id (or use skip_resolve)")
            end
            resolved = info
            peer_id = info.peer_id or peer_id
            if display_name == "" and type(info.display_name) == "string" then
                display_name = info.display_name
            end
        end
    end

    local binding, berr = im_core.bind_peer(user.id, channel, account_id, peer_id, {
        display_name = display_name,
    })
    if not binding then
        return H.error_resp(resp, 400, tostring(berr or "bind failed"))
    end

    -- Optional target_slug on first link.
    if type(data.target_slug) == "string" and data.target_slug ~= "" then
        local updated, terr = im_core.set_binding_target_slug(
            user.id, channel, peer_id, data.target_slug, account_id)
        if updated then
            binding.target_slug = updated.target_slug or data.target_slug
            binding.thread_id = updated.thread_id or binding.thread_id
            binding.title = updated.title or binding.title
        elseif terr then
            -- Bind succeeded; target is optional — surface as warning field.
            binding.target_error = tostring(terr)
        end
    end

    -- Enrich response like list_bindings when thread helpers exist.
    if type(im_core.im_thread_id) == "function" and not binding.thread_id then
        binding.thread_id = im_core.im_thread_id(channel, account_id, peer_id)
    end
    if type(im_core.im_thread_title) == "function" and (not binding.title or binding.title == "") then
        binding.title = im_core.im_thread_title(channel, peer_id, display_name)
    end

    -- Best-effort notice to Telegram peer (needs prior /start so bot can message them).
    local notice_sent = false
    local notice_error = nil
    if channel == "telegram" and data.notify ~= false then
        local ok_tg, tg = pcall(require, "im_adapters_telegram")
        if ok_tg and tg and type(tg.send) == "function" then
            local send_res = tg.send({
                channel = "telegram",
                account_id = account_id,
                peer_id = peer_id,
                text = "Linked to LUAN from Settings. You can chat here — same history as the web agent.",
                kind = "final",
            })
            if type(send_res) == "table" and send_res.ok then
                notice_sent = true
            else
                notice_error = type(send_res) == "table" and send_res.error or "send failed"
            end
        end
    end

    H.json_resp(resp, {
        ok = true,
        binding = binding,
        resolved = resolved,
        notice_sent = notice_sent,
        notice_error = notice_error,
    })
end

function M.revoke_binding(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local res, err = im_core.revoke_binding(user.id, data.channel, data.peer_id, data.account_id)
    if not res then return H.error_resp(resp, 400, tostring(err or "revoke failed")) end
    H.json_resp(resp, res)
end

--- POST /im/bindings/target — set binding.target_slug (default __workspace_agent__).
function M.set_binding_target(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local updated, err = im_core.set_binding_target_slug(
        user.id, data.channel, data.peer_id, data.target_slug, data.account_id)
    if not updated then return H.error_resp(resp, 400, tostring(err or "update failed")) end
    H.json_resp(resp, { ok = true, binding = updated })
end

-- ── Accounts ─────────────────────────────────────────────────────────────

function M.list_accounts(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local list, err = im_core.list_accounts(user.id)
    if not list then return H.error_resp(resp, 500, tostring(err or "list failed")) end
    -- Enrich telegram accounts with webhook path + poll status.
    local ok_tg, tg = pcall(require, "im_adapters_telegram")
    if type(list) == "table" then
        for _, a in ipairs(list) do
            if a.channel == "telegram" then
                a.webhook_path = "/_api/im/telegram/webhook/" .. tostring(a.account_id)
                if ok_tg and tg and type(tg.poll_status) == "function" then
                    local st = tg.poll_status(a.account_id)
                    if type(st) == "table" then
                        a.polling = st.polling == true
                        a.poll_offset = st.offset
                        a.inbound_mode = st.polling and "poll" or "webhook_or_idle"
                    end
                end
            end
        end
    end
    local adapters = im_core.list_adapters()
    H.json_resp(resp, { ok = true, accounts = list, adapters = adapters, policy = im_core.get_policy() })
end

function M.upsert_account(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end

    -- Telegram: default account_id from token; ensure webhook_secret in config_json.
    if data.channel == "telegram" then
        local ok_tg, tg = pcall(require, "im_adapters_telegram")
        if ok_tg and tg then
            if (not data.account_id or data.account_id == "") and type(data.credential) == "string" then
                data.account_id = tg.account_id_from_token(data.credential)
            end
            local secret, cfg = tg.ensure_webhook_secret(user.id, data.account_id, data.config_json)
            if type(data.config_json) == "table" then
                for k, v in pairs(cfg) do data.config_json[k] = data.config_json[k] or v end
            else
                data.config_json = cfg
            end
            -- Re-run ensure after upsert so secret is persisted even on first insert.
            data._tg_webhook_secret = secret
        end
    end

    local row, err = im_core.upsert_account(user.id, data)
    if not row then return H.error_resp(resp, 400, tostring(err or "upsert failed")) end

    -- Persist webhook_secret on first create (upsert may not have had account row yet).
    if data.channel == "telegram" then
        local ok_tg, tg = pcall(require, "im_adapters_telegram")
        if ok_tg and tg then
            local secret = tg.ensure_webhook_secret(user.id, row.account_id, nil)
            row.webhook_path = "/_api/im/telegram/webhook/" .. tostring(row.account_id)
            -- Do not return full secret to UI by default; optional for advanced setup.
            if data.return_webhook_secret then
                row.webhook_secret = secret
            end
            -- Default inbound = getUpdates poll (LAN). Pass webhook_url or mode=webhook for push.
            local cred = data.credential
            if (type(cred) ~= "string" or cred == "")
                and type(im_core.get_account_credential) == "function" then
                cred = im_core.get_account_credential(user.id, "telegram", row.account_id)
            end
            local start_cfg = {
                user_id = user.id,
                account_id = row.account_id,
                credential = cred,
                webhook_secret = secret,
                webhook_url = data.webhook_url,
                mode = data.mode,
                poll = data.poll,
            }
            if (not start_cfg.mode or start_cfg.mode == "")
                and (not start_cfg.webhook_url or start_cfg.webhook_url == "")
                and data.start ~= false then
                start_cfg.mode = "poll"
            end
            if type(start_cfg.credential) == "string" and start_cfg.credential ~= "" then
                local started, serr = im_core.start_account("telegram", start_cfg)
                if type(started) == "table" then
                    row.inbound_mode = started.mode or (started.poll and "poll") or nil
                    row.polling = started.poll == true
                elseif serr then
                    row.start_error = tostring(serr)
                end
            end
        end
    elseif data.start then
        pcall(im_core.start_account, data.channel, {
            user_id = user.id,
            account_id = data.account_id or row.account_id,
            credential = data.credential,
        })
    end
    H.json_resp(resp, { ok = true, account = row })
end

function M.delete_account(req, resp, account_key)
    local user = require_login(req, resp)
    if not user then return end
    -- account_key format: "channel/account_id" URL-decoded path tail, or JSON body.
    local channel, account_id
    if type(account_key) == "string" and account_key ~= "" then
        channel, account_id = account_key:match("^([^/]+)/(.+)$")
    end
    if (not channel or not account_id) and req.body and #req.body > 0 then
        local data = H.parse_json_body(req, resp)
        if not data then return end
        channel, account_id = data.channel, data.account_id
    end
    if not channel or not account_id then
        return H.error_resp(resp, 400, "channel and account_id required")
    end
    local res, err = im_core.delete_account(user.id, channel, account_id)
    if not res then return H.error_resp(resp, 400, tostring(err or "delete failed")) end
    H.json_resp(resp, res)
end

-- ── Status / policy (read) ───────────────────────────────────────────────

function M.get_status(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    -- Opportunistic idempotency GC (also runs on ingest).
    pcall(im_core.gc_idempotency)
    H.json_resp(resp, {
        ok = true,
        policy = im_core.get_policy(),
        adapters = im_core.list_adapters(),
    })
end

-- ── Telegram webhook (M3) ────────────────────────────────────────────────
-- POST /_api/im/telegram/webhook/:hook_id
-- hook_id = account_id or webhook_secret from im_account.config_json.
-- Optional header X-Telegram-Bot-Api-Secret-Token must match stored secret when set.

--- Ensure telegram account_id belongs to the logged-in user.
local function owned_telegram_account(user_id, account_id)
    if type(account_id) ~= "string" or account_id == "" then
        return nil, "account_id required"
    end
    local accounts, aerr = im_core.list_accounts(user_id)
    if not accounts then
        return nil, tostring(aerr or "list accounts failed")
    end
    for _, a in ipairs(accounts) do
        if a and a.channel == "telegram" and tostring(a.account_id) == account_id
            and (not a.status or a.status == "active") then
            return a
        end
    end
    return nil, "telegram account not found for this user"
end

--- POST /im/telegram/set-webhook — call Bot API setWebhook (public HTTPS required).
-- Stops getUpdates poll for this account (webhook and getUpdates are mutually exclusive).
-- Body: account_id, base_url (https origin) | webhook_url (full), optional drop_pending_updates.
function M.telegram_set_webhook(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local account_id = data.account_id
    local owned, oerr = owned_telegram_account(user.id, account_id)
    if not owned then
        return H.error_resp(resp, 400, tostring(oerr or "account not found"))
    end
    local ok_tg, tg = pcall(require, "im_adapters_telegram")
    if not ok_tg or not tg or type(tg.set_webhook) ~= "function" then
        return H.error_resp(resp, 500, "telegram adapter missing set_webhook")
    end
    pcall(function()
        tg.ensure_webhook_secret(user.id, account_id, nil)
    end)
    -- Stop poll first (clears RAM token cache; set_webhook reloads credential from DB).
    if type(tg.stop) == "function" then
        pcall(tg.stop, account_id)
    end
    local res, err = tg.set_webhook(account_id, data.webhook_url, {
        base_url = data.base_url,
        drop_pending_updates = data.drop_pending_updates == true,
    })
    if not res then
        return H.error_resp(resp, 400, tostring(err or "setWebhook failed"))
    end
    H.json_resp(resp, {
        ok = true,
        account_id = account_id,
        url = res.url,
        description = res.description,
        webhook_path = "/_api/im/telegram/webhook/" .. tostring(account_id),
        mode = "webhook",
        note = "getUpdates poll stopped; inbound via webhook only",
    })
end

--- POST /im/telegram/start-poll — start getUpdates long-poll (LAN inbound; clears webhook).
-- Body: { account_id }
function M.telegram_start_poll(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local account_id = data.account_id
    local owned, oerr = owned_telegram_account(user.id, account_id)
    if not owned then
        return H.error_resp(resp, 400, tostring(oerr or "account not found"))
    end
    local ok_tg, tg = pcall(require, "im_adapters_telegram")
    if not ok_tg or not tg then
        return H.error_resp(resp, 500, "telegram adapter missing")
    end
    -- list_accounts masks credential; load full token for start.
    local cred = nil
    if type(im_core.get_account_credential) == "function" then
        cred = im_core.get_account_credential(user.id, "telegram", account_id)
    end
    if type(cred) ~= "string" or cred == "" then
        return H.error_resp(resp, 400, "telegram credential missing")
    end
    local started, serr = im_core.start_account("telegram", {
        user_id = user.id,
        account_id = account_id,
        credential = cred,
        config_json = owned.config_json,
        mode = "poll",
    })
    if not started then
        return H.error_resp(resp, 400, tostring(serr or "start poll failed"))
    end
    H.json_resp(resp, {
        ok = true,
        account_id = account_id,
        mode = (type(started) == "table" and started.mode) or "poll",
        polling = true,
    })
end

--- GET /im/telegram/webhook-info?account_id= — Bot API getWebhookInfo.
function M.telegram_webhook_info(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local account_id = nil
    if req.params and type(req.params.account_id) == "string" then
        account_id = req.params.account_id
    elseif type(req.path) == "string" then
        account_id = req.path:match("account_id=([^&]+)")
        if account_id then
            account_id = account_id:gsub("%%(%x%x)", function(h)
                return string.char(tonumber(h, 16))
            end)
        end
    end
    if type(account_id) ~= "string" or account_id == "" then
        return H.error_resp(resp, 400, "account_id required")
    end
    local owned, oerr = owned_telegram_account(user.id, account_id)
    if not owned then
        return H.error_resp(resp, 400, tostring(oerr or "account not found"))
    end
    local ok_tg, tg = pcall(require, "im_adapters_telegram")
    if not ok_tg or not tg or type(tg.get_webhook_info) ~= "function" then
        return H.error_resp(resp, 500, "telegram adapter missing get_webhook_info")
    end
    local info, err = tg.get_webhook_info(account_id)
    if not info then
        return H.error_resp(resp, 400, tostring(err or "getWebhookInfo failed"))
    end
    local expected = nil
    if type(tg.webhook_url_for) == "function" then
        -- Best-effort expected path only (no base); UI compares full URL.
        expected = "/_api/im/telegram/webhook/" .. tostring(account_id)
    end
    H.json_resp(resp, {
        ok = true,
        account_id = account_id,
        webhook_path = expected,
        info = info,
    })
end

function M.telegram_webhook(req, resp, hook_id)
    if type(hook_id) ~= "string" or hook_id == "" then
        return H.error_resp(resp, 400, "hook id required")
    end
    local ok_tg, tg = pcall(require, "im_adapters_telegram")
    if not ok_tg or not tg then
        return H.error_resp(resp, 500, "telegram adapter missing")
    end
    local acct, rerr = tg.resolve_hook(hook_id)
    if not acct then
        return H.error_resp(resp, 404, tostring(rerr or "unknown webhook"))
    end
    -- Auth: path may be account_id or webhook_secret.
    -- - hook_id == webhook_secret → path is enough
    -- - hook_id == account_id → if Telegram sends X-Telegram-Bot-Api-Secret-Token it must match;
    --   if header absent, allow (account_id path for simple setups / local tunnel)
    local hdr = header_get(req, "X-Telegram-Bot-Api-Secret-Token")
        or header_get(req, "x-telegram-bot-api-secret-token")
    local secret = acct.webhook_secret
    if type(secret) == "string" and secret ~= "" then
        if hook_id == secret then
            -- path carries secret
        elseif hook_id == acct.account_id then
            if type(hdr) == "string" and hdr ~= "" and hdr ~= secret then
                return H.error_resp(resp, 401, "invalid webhook secret")
            end
        else
            -- resolved via secret scan but path differs — require header
            if hdr ~= secret then
                return H.error_resp(resp, 401, "invalid webhook secret")
            end
        end
    end
    local body = req.body
    if not body or #body == 0 then
        return H.error_resp(resp, 400, "empty body")
    end
    local ok_j, update = pcall(json.decode, body)
    if not ok_j or type(update) ~= "table" then
        return H.error_resp(resp, 400, "invalid json")
    end
    local result = tg.handle_update(update, acct)
    -- Always 200 to Telegram when auth passed (avoid retry storms on business errors).
    H.json_resp(resp, result or { ok = true })
end

-- ── Weixin login (M4) ────────────────────────────────────────────────────

function M.weixin_login_start(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local ok_wx, wx = pcall(require, "im_adapters_weixin")
    if not ok_wx or not wx then
        return H.error_resp(resp, 500, "weixin adapter missing")
    end
    local opts = {}
    if req.body and #req.body > 0 then
        local data = H.parse_json_body(req, resp)
        if not data then return end
        opts.base_url = data.base_url
        opts.bot_type = data.bot_type
    end
    local res, err = wx.login_start(user.id, opts)
    if not res then return H.error_resp(resp, 400, tostring(err or "login start failed")) end
    H.json_resp(resp, res)
end

function M.weixin_login_status(req, resp)
    local user = require_login(req, resp)
    if not user then return end
    local ok_wx, wx = pcall(require, "im_adapters_weixin")
    if not ok_wx or not wx then
        return H.error_resp(resp, 500, "weixin adapter missing")
    end
    local session_id = nil
    local verify_code = nil
    if req.params and req.params.session_id then
        session_id = req.params.session_id
    end
    if type(req.query) == "string" then
        session_id = session_id or req.query:match("session_id=([^&]*)")
        verify_code = req.query:match("verify_code=([^&]*)")
        if session_id then
            session_id = session_id:gsub("%%(%x%x)", function(h)
                return string.char(tonumber(h, 16))
            end)
        end
        if verify_code then
            verify_code = verify_code:gsub("%%(%x%x)", function(h)
                return string.char(tonumber(h, 16))
            end)
        end
    end
    if (not session_id or session_id == "") and req.body and #req.body > 0 then
        local ok_j, data = pcall(json.decode, req.body)
        if ok_j and type(data) == "table" then
            session_id = data.session_id or session_id
            verify_code = data.verify_code or verify_code
        end
    end
    if type(session_id) ~= "string" or session_id == "" then
        return H.error_resp(resp, 400, "session_id required")
    end
    local res, err = wx.login_status(user.id, session_id, { verify_code = verify_code })
    if not res then return H.error_resp(resp, 400, tostring(err or "status failed")) end
    H.json_resp(resp, res)
end

return M
