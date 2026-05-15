-- im_core_deliver.lua: deliver, typing keepalive, ingest/inbound, WA turn sink/queue.
-- Installed onto im_core facade via install(M, S). Shared RAM lives on S.

local json = require "fan.json"
local ctxpool = require "ctxpool"

local D = {}

function D.install(M, S)
    local function now()
        return S.now()
    end

    local function raw_ref_key(channel, account_id, peer_id)
        return S.raw_ref_key(channel, account_id, peer_id)
    end

    local function decode_meta_json(s)
        return S.decode_meta_json(s)
    end

    local function require_str(v, name)
        return S.require_str(v, name)
    end

    local function clear_turn_send_state(user_id)
        S.clear_turn_send_state(user_id)
    end

    --- Stop periodic typing refresh for a user (safe if none).
    function M.stop_typing_keepalive(user_id)
        user_id = tonumber(user_id)
        if not user_id then return end
        local st = S.typing_keepalive[user_id]
        if type(st) == "table" then
            st.stop = true
        end
        S.typing_keepalive[user_id] = nil
    end

    --- Start/replace 5s typing keepalive until stop_typing_keepalive / typing_cancel.
    -- out: { channel, account_id, peer_id, raw_ref } (same shape as deliver outbound).
    function M.start_typing_keepalive(user_id, out)
        user_id = tonumber(user_id)
        if not user_id or type(out) ~= "table" then return end
        if not out.channel or out.peer_id == nil or out.account_id == nil then return end
        -- Replace any previous loop for this user.
        M.stop_typing_keepalive(user_id)
        local gen = now()
        local st = {
            stop = false,
            gen = gen,
            channel = out.channel,
            account_id = out.account_id,
            peer_id = out.peer_id,
            raw_ref = type(out.raw_ref) == "table" and out.raw_ref or nil,
        }
        S.typing_keepalive[user_id] = st
        coroutine.wrap(function()
            local ok_fan, fan = pcall(require, "fan")
            if not ok_fan or type(fan) ~= "table" or type(fan.sleep) ~= "function" then
                return
            end
            while true do
                fan.sleep(S.TYPING_KEEPALIVE_SEC)
                local cur = S.typing_keepalive[user_id]
                if not cur or cur ~= st or cur.stop or cur.gen ~= gen then
                    break
                end
                -- Refresh indicator only; do not nest another keepalive manager.
                pcall(M.deliver, {
                    channel = st.channel,
                    account_id = st.account_id,
                    peer_id = st.peer_id,
                    text = "",
                    raw_ref = st.raw_ref,
                    kind = "typing",
                    _typing_keepalive_pulse = true,
                })
            end
        end)()
    end

    --- Normalize/validate ImInbound. Returns copy or nil, err.
    function M.validate_inbound(ev)
        if type(ev) ~= "table" then return nil, "inbound table required" end
        local channel, err = require_str(ev.channel, "channel")
        if not channel then return nil, err end
        local account_id, err2 = require_str(ev.account_id, "account_id")
        if not account_id then return nil, err2 end
        local peer_id, err3 = require_str(ev.peer_id, "peer_id")
        if not peer_id then return nil, err3 end
        local message_id, err4 = require_str(ev.message_id, "message_id")
        if not message_id then return nil, err4 end
        local text = ev.text
        if text ~= nil and type(text) ~= "string" then
            return nil, "text must be string"
        end
        return {
            channel = channel,
            account_id = account_id,
            peer_id = peer_id,
            message_id = message_id,
            text = text or "",
            media = type(ev.media) == "table" and ev.media or json.array(),
            reply_to = ev.reply_to,
            raw_ref = type(ev.raw_ref) == "table" and ev.raw_ref or json.object(),
            received_at = tonumber(ev.received_at) or now(),
        }
    end

    local function load_raw_ref_from_binding(channel, account_id, peer_id)
        local found
        pcall(function()
            ctxpool:safe(function(db)
                local row = db.im_binding("one",
                    "where channel=? and account_id=? and peer_id=? and status=?",
                    channel, account_id, peer_id, "active")
                if not row then return end
                local meta = decode_meta_json(row.meta_json)
                local sess = meta.last_im_session
                if type(sess) == "table" and type(sess.raw_ref) == "table" then
                    found = sess.raw_ref
                end
            end)
        end)
        return found
    end

    function M.deliver(outbound)
        if type(outbound) ~= "table" then return nil, "outbound required" end
        local channel = outbound.channel
        local ad = S.adapters[channel]
        if not ad then
            local err = "no adapter for channel: " .. tostring(channel)
            print("[im_core] deliver FAIL: " .. err)
            return nil, err
        end
        -- Fill raw_ref: memory cache → sticky session → binding.meta_json (restart-safe).
        if (not outbound.raw_ref or not next(outbound.raw_ref)) and outbound.account_id and outbound.peer_id then
            local k = raw_ref_key(channel, outbound.account_id, outbound.peer_id)
            local cached = S.raw_ref_cache[k]
            local src = "mem"
            if not cached then
                -- Sticky may hold raw_ref after restart load.
                for _, sticky in pairs(S.last_im_session) do
                    if type(sticky) == "table"
                        and sticky.channel == channel
                        and sticky.account_id == outbound.account_id
                        and tostring(sticky.peer_id) == tostring(outbound.peer_id)
                        and type(sticky.raw_ref) == "table" and next(sticky.raw_ref) then
                        cached = sticky.raw_ref
                        src = "sticky"
                        S.remember_raw_ref(k, cached)
                        break
                    end
                end
            end
            if not cached then
                cached = load_raw_ref_from_binding(channel, outbound.account_id, outbound.peer_id)
                if cached then
                    src = "db"
                    S.remember_raw_ref(k, cached)
                end
            end
            if cached then
                outbound.raw_ref = cached
                print(string.format(
                    "[im_core] deliver filled raw_ref from %s channel=%s peer=%s",
                    src, tostring(channel), tostring(outbound.peer_id)))
            end
        end
        local kind = outbound.kind or "final"
        local media_kind = outbound.media_kind
        local text_len = type(outbound.text) == "string" and #outbound.text or 0
        -- Skip noisy typing success logs; always log failures below.
        local ok, res = pcall(ad.send, outbound)
        if not ok then
            print(string.format(
                "[im_core] deliver EXCEPTION channel=%s kind=%s media=%s peer=%s err=%s",
                tostring(channel), tostring(kind), tostring(media_kind),
                tostring(outbound.peer_id), tostring(res)))
            return nil, tostring(res)
        end
        if type(res) == "table" and res.ok == false then
            print(string.format(
                "[im_core] deliver FAIL channel=%s kind=%s media=%s peer=%s err=%s",
                tostring(channel), tostring(kind), tostring(media_kind),
                tostring(outbound.peer_id), tostring(res.error)))
        elseif type(res) == "table" and res.skipped then
            print(string.format(
                "[im_core] deliver SKIP channel=%s kind=%s reason=%s peer=%s",
                tostring(channel), tostring(kind), tostring(res.reason),
                tostring(outbound.peer_id)))
        elseif kind ~= "typing" and kind ~= "typing_cancel" and kind ~= "progress" then
            print(string.format(
                "[im_core] deliver ok channel=%s kind=%s media=%s text_len=%d peer=%s",
                tostring(channel), tostring(kind), tostring(media_kind),
                text_len, tostring(outbound.peer_id)))
        end
        return res
    end

    -- ── Turn + queue ──────────────────────────────────────────────────────────

    local function remember_raw_ref(ev)
        if type(ev.raw_ref) ~= "table" then return end
        local k = raw_ref_key(ev.channel, ev.account_id, ev.peer_id)
        S.remember_raw_ref(k, ev.raw_ref)
        -- Keep binding.meta last_im_session.raw_ref fresh (context_token for outbound).
        if ev.channel and ev.account_id and ev.peer_id then
            local binding = M.resolve_binding(ev.channel, ev.account_id, ev.peer_id)
            if binding and binding.user_id then
                if type(S.persist_sticky_to_binding) == "function" then
                    S.persist_sticky_to_binding({
                        user_id = binding.user_id,
                        channel = ev.channel,
                        account_id = ev.account_id,
                        peer_id = ev.peer_id,
                        raw_ref = ev.raw_ref,
                        message_id = ev.message_id,
                        updated_at = now(),
                        started_at = now(),
                    })
                end
                -- Mirror into in-memory sticky if same user/peer.
                local sticky = S.last_im_session[tonumber(binding.user_id)]
                if type(sticky) == "table"
                    and sticky.channel == ev.channel
                    and sticky.account_id == ev.account_id
                    and tostring(sticky.peer_id) == tostring(ev.peer_id) then
                    sticky.raw_ref = ev.raw_ref
                    sticky.updated_at = now()
                end
            end
        end
    end

    local function build_sink(ev, user_id)
        local last_progress_at = 0
        local function base_out(kind, text)
            return {
                channel = ev.channel,
                account_id = ev.account_id,
                peer_id = ev.peer_id,
                text = text or "",
                raw_ref = ev.raw_ref,
                kind = kind,
            }
        end
        local function typing_out()
            return base_out("typing", "")
        end
        return {
            on_final = function(text)
                -- Stop keepalive first so a pulse cannot race after cancel.
                M.stop_typing_keepalive(user_id)
                pcall(M.deliver, base_out("typing_cancel", ""))
                -- Skip fallback if im_send_* already delivered this turn (avoids double bubbles).
                if S.turn_delivered_visible[user_id] then
                    print(string.format(
                        "[im_core] on_final skip fallback peer=%s (im_send already delivered n=%s)",
                        tostring(ev.peer_id), tostring(S.turn_delivered_visible[user_id])))
                    S.turn_delivered_visible[user_id] = nil
                    return
                end
                if type(text) == "string" and text ~= "" then
                    local res, err = M.deliver(base_out("final", text))
                    if not res or (type(res) == "table" and res.ok == false) then
                        print(string.format(
                            "[im_core] on_final deliver failed peer=%s err=%s",
                            tostring(ev.peer_id),
                            tostring(err or (res and res.error))))
                    end
                end
                S.turn_delivered_visible[user_id] = nil
            end,
            on_error = function(err)
                M.stop_typing_keepalive(user_id)
                pcall(M.deliver, base_out("typing_cancel", ""))
                local res, derr = M.deliver(base_out("error", "[Error] " .. tostring(err or "failed")))
                if not res or (type(res) == "table" and res.ok == false) then
                    print(string.format(
                        "[im_core] on_error deliver failed peer=%s orig=%s deliver_err=%s",
                        tostring(ev.peer_id), tostring(err),
                        tostring(derr or (res and res.error))))
                end
            end,
            -- Throttled mid-turn progress (adapters may map to typing or ignore).
            -- Also re-assert typing keepalive so long tool loops keep the UI indicator.
            on_progress = function(text)
                local t = now()
                if (t - last_progress_at) < S.PROGRESS_MIN_INTERVAL_SEC then
                    return
                end
                last_progress_at = t
                pcall(M.deliver, base_out("progress", text or ""))
                -- Ensure keepalive is running (idempotent replace).
                M.start_typing_keepalive(user_id, typing_out())
            end,
        }
    end

    local function run_turn_for_inbound(user_id, ev, binding)
        remember_raw_ref(ev)
        local text = ev.text or ""
        local media = type(ev.media) == "table" and ev.media or json.array()
        if text == "" and #media > 0 then
            local kinds = {}
            for _, m in ipairs(media) do
                if type(m) == "table" and m.kind then
                    table.insert(kinds, tostring(m.kind))
                end
            end
            text = "[IM media: " .. (#kinds > 0 and table.concat(kinds, ",") or "attachment") .. "]"
        end
        if text == "" then
            return nil, "empty message"
        end
        local start_fn = M._start_user_turn
        if type(start_fn) ~= "function" then
            return nil, "start_user_turn not hooked"
        end
        binding = binding or M.resolve_binding(ev.channel, ev.account_id, ev.peer_id)
        local target_slug = (binding and binding.target_slug)
            or M.default_target_slug()
        local thread_id = (binding and binding.thread_id)
            or M.im_thread_id(ev.channel, ev.account_id, ev.peer_id)
        local title = (binding and binding.title)
            or M.im_thread_title(ev.channel, ev.peer_id, binding and binding.display_name)

        M.set_turn_source(user_id, "im")
        clear_turn_send_state(user_id)
        M.set_active_context(user_id, {
            channel = ev.channel,
            account_id = ev.account_id,
            peer_id = ev.peer_id,
            raw_ref = ev.raw_ref,
            message_id = ev.message_id,
            capabilities = M.channel_capabilities(ev.channel),
            thread_id = thread_id,
            target_slug = target_slug,
            title = title,
        })
        local sink = build_sink(ev, user_id)
        local typing_out = {
            channel = ev.channel,
            account_id = ev.account_id,
            peer_id = ev.peer_id,
            text = "",
            raw_ref = ev.raw_ref,
            kind = "typing",
        }
        pcall(M.deliver, typing_out)
        M.start_typing_keepalive(user_id, typing_out)
        return start_fn({
            user_id = user_id,
            source = "im",
            channel = ev.channel,
            message = text,
            media = media,
            sink = sink,
            thread_id = thread_id,
            target_slug = target_slug,
            title = title,
            tool_profile = S.policy.client_tools or "im_tools",
            im = {
                account_id = ev.account_id,
                peer_id = ev.peer_id,
                message_id = ev.message_id,
                raw_ref = ev.raw_ref,
                capabilities = M.channel_capabilities(ev.channel),
                thread_id = thread_id,
                target_slug = target_slug,
            },
        })
    end

    --- Drain busy queue after a turn ends (called from api hook).
    -- Prefer session_key drain; fall back to any pending job for this user.
    function M.on_wa_turn_finished(user_id, slug, thread_id)
        user_id = tonumber(user_id)
        if not user_id then return end
        M.clear_active_context(user_id)
        local sk = nil
        if slug and thread_id then
            sk = S.session_key(user_id, slug, thread_id)
        end
        local q = sk and S.busy_queues[sk] or nil
        -- Legacy: also check bare user_id queue from older builds.
        if (not q or #q == 0) and type(S.busy_queues[user_id]) == "table" then
            q = S.busy_queues[user_id]
            sk = user_id
        end
        if type(q) ~= "table" or #q == 0 then return end
        local job = table.remove(q, 1)
        if not job or not job.ev then return end
        coroutine.wrap(function()
            local ok, err = run_turn_for_inbound(user_id, job.ev, job.binding)
            if not ok and job.ev then
                pcall(function()
                    build_sink(job.ev, user_id).on_error(err or "turn failed")
                end)
            end
        end)()
    end
    M.on_session_turn_finished = M.on_wa_turn_finished

    --- Main inbound entry for all adapters.
    -- @return { ok, duplicate?, queued?, unbound?, reason? } or nil, err
    function M.ingest(raw_ev)
        local ev, verr = M.validate_inbound(raw_ev)
        if not ev then return nil, verr end

        if M.idempotency_seen(ev.channel, ev.account_id, ev.message_id) then
            return { ok = true, duplicate = true }
        end

        local binding = M.resolve_binding(ev.channel, ev.account_id, ev.peer_id)
        if not binding then
            M.idempotency_mark(ev.channel, ev.account_id, ev.message_id, 0)
            remember_raw_ref(ev)
            local ad = S.adapters[ev.channel]
            if ad and type(ad.send) == "function" then
                local hint
                if ev.channel == "weixin" then
                    hint = "此微信未绑定 LUAN。\n"
                        .. "请使用扫码登录时的同一个微信号发消息；\n"
                        .. "若仍失败，请到网页 Settings → Messaging 重新扫码授权。"
                elseif ev.channel == "telegram" then
                    hint = "Not linked to LUAN yet.\n"
                        .. "1) Settings → Messaging → Link a peer\n"
                        .. "2) Channel = Telegram → Generate code\n"
                        .. "3) Send: /start CODE\n"
                        .. "(Or paste the code alone.)"
                else
                    hint = "Not linked to LUAN. Open Settings → Messaging, generate a bind code, then send it here."
                end
                pcall(ad.send, {
                    channel = ev.channel,
                    account_id = ev.account_id,
                    peer_id = ev.peer_id,
                    text = hint,
                    raw_ref = ev.raw_ref,
                    kind = "error",
                })
            end
            return { ok = false, unbound = true, reason = "no active binding" }
        end

        local user_id = binding.user_id
        local target_slug = binding.target_slug or M.default_target_slug()
        local thread_id = binding.thread_id
            or M.im_thread_id(ev.channel, ev.account_id, ev.peer_id)
        M.idempotency_mark(ev.channel, ev.account_id, ev.message_id, user_id)
        remember_raw_ref(ev)

        local busy = false
        if type(M._is_session_busy) == "function" then
            busy = not not M._is_session_busy(user_id, target_slug, thread_id)
        elseif type(M._is_wa_busy) == "function" then
            busy = not not M._is_wa_busy(user_id)
        end

        local sk = S.session_key(user_id, target_slug, thread_id)
        if busy then
            if S.policy.busy == "reject" then
                pcall(function()
                    build_sink(ev, user_id).on_error("busy")
                end)
                return { ok = false, reason = "busy" }
            end
            if not S.busy_queues[sk] then S.busy_queues[sk] = {} end
            table.insert(S.busy_queues[sk], {
                ev = ev,
                binding = binding,
                enqueued_at = now(),
            })
            return {
                ok = true,
                queued = true,
                thread_id = thread_id,
                target_slug = target_slug,
            }
        end

        local ok, err = run_turn_for_inbound(user_id, ev, binding)
        if not ok then
            return { ok = false, reason = tostring(err or "turn failed") }
        end
        return {
            ok = true,
            thread_id = thread_id,
            target_slug = target_slug,
        }
    end
end

return D
