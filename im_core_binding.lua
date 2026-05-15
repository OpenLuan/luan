-- im_core_binding.lua: adapters, bind codes/peers, accounts, sticky/active context.
-- Installed onto im_core facade via install(M, S). Shared RAM lives on S.

local json = require "fan.json"
local ctxpool = require "ctxpool"

local B = {}

function B.install(M, S)
    local function now()
        return S.now()
    end

    local function raw_ref_key(channel, account_id, peer_id)
        return S.raw_ref_key(channel, account_id, peer_id)
    end

    local function decode_meta_json(s)
        return S.decode_meta_json(s)
    end

    local function encode_meta_json(t)
        return S.encode_meta_json(t)
    end

    local function require_str(v, name)
        return S.require_str(v, name)
    end

    local function clear_turn_send_state(user_id)
        S.clear_turn_send_state(user_id)
    end

    local function copy_im_ctx(ctx)
        if type(ctx) ~= "table" then return nil end
        return {
            channel = ctx.channel,
            account_id = ctx.account_id,
            peer_id = ctx.peer_id,
            raw_ref = type(ctx.raw_ref) == "table" and ctx.raw_ref or json.object(),
            capabilities = ctx.capabilities or M.channel_capabilities(ctx.channel),
            message_id = ctx.message_id,
            started_at = ctx.started_at or now(),
            sticky = ctx.sticky,
            updated_at = ctx.updated_at,
            thread_id = ctx.thread_id,
            target_slug = ctx.target_slug,
            title = ctx.title,
        }
    end

    --- Short stable hash for thread_id parts (hex, truncated).
    local function short_hash(s, n)
        n = tonumber(n) or 10
        local md5 = require "md5"
        local dig = md5.new():update(tostring(s or "")):digest()
        if type(dig) ~= "string" then dig = tostring(s or "x") end
        dig = dig:gsub("[^%w]", "")
        if #dig < n then
            dig = dig .. string.rep("0", n - #dig)
        end
        return dig:sub(1, n)
    end

    --- Stable IM fork id: im_{channel}_{hashAcc}_{hashPeer} (≤64, [%w_%-]+).
    function M.im_thread_id(channel, account_id, peer_id)
        local ch = tostring(channel or "ch"):gsub("[^%w%-]", ""):sub(1, 12)
        if ch == "" then ch = "ch" end
        local ha = short_hash(account_id, 10)
        local hp = short_hash(peer_id, 12)
        local tid = "im_" .. ch .. "_" .. ha .. "_" .. hp
        if #tid > 64 then tid = tid:sub(1, 64) end
        return tid
    end

    function M.im_thread_title(channel, peer_id, display_name)
        local label = channel == "weixin" and "WeChat"
            or (channel == "telegram" and "Telegram")
            or tostring(channel or "IM")
        local who = (type(display_name) == "string" and display_name ~= "")
            and display_name
            or tostring(peer_id or "")
        if #who > 24 then who = who:sub(1, 21) .. "…" end
        return "IM · " .. label .. (who ~= "" and (" · " .. who) or "")
    end

    function M.default_target_slug()
        return (S.policy and S.policy.default_target_slug) or "__workspace_agent__"
    end

    --- Read target_slug from binding meta (default WA reserved slug).
    function M.binding_target_slug(binding_or_meta)
        local meta = binding_or_meta
        if type(binding_or_meta) == "table" and binding_or_meta.meta_json then
            meta = decode_meta_json(binding_or_meta.meta_json)
        elseif type(binding_or_meta) == "table" and binding_or_meta.target_slug then
            return tostring(binding_or_meta.target_slug)
        elseif type(binding_or_meta) == "string" then
            meta = decode_meta_json(binding_or_meta)
        end
        if type(meta) == "table" and type(meta.target_slug) == "string" and meta.target_slug ~= "" then
            return meta.target_slug
        end
        return M.default_target_slug()
    end

    --- Persist sticky IM session on im_binding.meta_json (survives process restart).
    -- Account activation (token, get_updates_buf, scanner) stays on im_account.config_json.
    local function persist_sticky_to_binding(ctx)
        if type(ctx) ~= "table" then return end
        local user_id = tonumber(ctx.user_id)
        local channel = ctx.channel
        local account_id = ctx.account_id
        local peer_id = ctx.peer_id
        if not user_id or not channel or not account_id or not peer_id then return end
        pcall(function()
            ctxpool:safe(function(db)
                local row = db.im_binding("one",
                    "where user_id=? and channel=? and account_id=? and peer_id=? and status=?",
                    user_id, channel, account_id, peer_id, "active")
                if not row then
                    -- Fallback: any active binding for this user+channel+account (last peer).
                    row = db.im_binding("one",
                        "where user_id=? and channel=? and account_id=? and status=? order by updated_at desc",
                        user_id, channel, account_id, "active")
                end
                if not row then return end
                local meta = decode_meta_json(row.meta_json)
                meta.last_im_session = {
                    channel = channel,
                    account_id = account_id,
                    peer_id = tostring(peer_id),
                    raw_ref = type(ctx.raw_ref) == "table" and ctx.raw_ref or json.object(),
                    message_id = ctx.message_id,
                    updated_at = tonumber(ctx.updated_at) or now(),
                    started_at = tonumber(ctx.started_at) or now(),
                    turn_source = (ctx.turn_source == "im" or ctx.turn_source == "web") and ctx.turn_source or nil,
                    thread_id = type(ctx.thread_id) == "string" and ctx.thread_id or nil,
                    target_slug = type(ctx.target_slug) == "string" and ctx.target_slug or nil,
                }
                row.meta_json = encode_meta_json(meta)
                row.updated_at = now()
                row:update()
            end)
        end)
    end

    --- Load sticky from DB when memory empty (after restart / new worker).
    local function load_sticky_from_db(user_id)
        user_id = tonumber(user_id)
        if not user_id then return nil end
        local loaded
        pcall(function()
            ctxpool:safe(function(db)
                -- Prefer binding with freshest last_im_session.updated_at among active.
                local rows = db.im_binding("select",
                    "where user_id=? and status=? order by updated_at desc",
                    user_id, "active")
                if not rows then return end
                local best, best_ts = nil, 0
                for _, row in ipairs(rows) do
                    local meta = decode_meta_json(row.meta_json)
                    local sess = meta.last_im_session
                    if type(sess) == "table" and sess.channel and sess.account_id and sess.peer_id then
                        local ts = tonumber(sess.updated_at) or tonumber(row.updated_at) or 0
                        if ts > best_ts then
                            best_ts = ts
                            best = sess
                            best.user_id = user_id
                            -- Prefer row peer if sess peer missing.
                            if not best.peer_id then best.peer_id = row.peer_id end
                            if not best.account_id then best.account_id = row.account_id end
                            if not best.channel then best.channel = row.channel end
                        end
                    end
                end
                if best then
                    if best_ts > 0 and (now() - best_ts) > S.STICKY_IM_TTL_SEC then
                        return
                    end
                    local tid = best.thread_id
                    if type(tid) ~= "string" or tid == "" then
                        tid = M.im_thread_id(best.channel, best.account_id, best.peer_id)
                    end
                    loaded = {
                        channel = best.channel,
                        account_id = best.account_id,
                        peer_id = best.peer_id,
                        raw_ref = type(best.raw_ref) == "table" and best.raw_ref or json.object(),
                        capabilities = M.channel_capabilities(best.channel),
                        message_id = best.message_id,
                        started_at = best.started_at or best_ts,
                        updated_at = best_ts,
                        sticky = true,
                        user_id = user_id,
                        turn_source = (best.turn_source == "im" or best.turn_source == "web") and best.turn_source or nil,
                        thread_id = tid,
                        target_slug = type(best.target_slug) == "string" and best.target_slug or nil,
                        title = type(best.title) == "string" and best.title or nil,
                    }
                end
            end)
        end)
        return loaded
    end

    -- Expose sticky helpers for deliver / policy (same process RAM).
    S.persist_sticky_to_binding = persist_sticky_to_binding
    S.load_sticky_from_db = load_sticky_from_db
    S.copy_im_ctx = copy_im_ctx

    function M.set_active_context(user_id, ctx)
        user_id = tonumber(user_id)
        if not user_id then return end
        if type(ctx) ~= "table" then
            S.active_ctx[user_id] = nil
            return
        end
        local t = now()
        local thread_id = ctx.thread_id
        if type(thread_id) ~= "string" or thread_id == "" then
            thread_id = M.im_thread_id(ctx.channel, ctx.account_id, ctx.peer_id)
        end
        local target_slug = ctx.target_slug
        if type(target_slug) ~= "string" or target_slug == "" then
            target_slug = M.default_target_slug()
        end
        local stored = {
            channel = ctx.channel,
            account_id = ctx.account_id,
            peer_id = ctx.peer_id,
            raw_ref = type(ctx.raw_ref) == "table" and ctx.raw_ref or json.object(),
            capabilities = ctx.capabilities or M.channel_capabilities(ctx.channel),
            message_id = ctx.message_id,
            started_at = t,
            sticky = false,
            user_id = user_id,
            thread_id = thread_id,
            target_slug = target_slug,
            title = ctx.title,
        }
        S.active_ctx[user_id] = stored
        -- Refresh sticky session for follow-up auto-turns (task_notification, etc.).
        local sticky = copy_im_ctx(stored)
        sticky.sticky = true
        sticky.updated_at = t
        sticky.user_id = user_id
        sticky.turn_source = S.last_turn_source[user_id] or "im"
        S.last_im_session[user_id] = sticky
        persist_sticky_to_binding(sticky)
    end

    --- In-turn context, or sticky last IM peer (memory → DB after restart).
    -- Prefer context_for_thread(user_id, thread_id) when the chat thread is known
    -- (Web on an IM fork tab must not use a different peer's sticky).
    function M.get_active_context(user_id)
        user_id = tonumber(user_id)
        if not user_id then return nil end
        if S.active_ctx[user_id] then return S.active_ctx[user_id] end
        local sticky = S.last_im_session[user_id]
        if type(sticky) ~= "table" then
            sticky = load_sticky_from_db(user_id)
            if sticky then
                S.last_im_session[user_id] = sticky
                -- Also repopulate raw_ref_cache for deliver.
                if type(sticky.raw_ref) == "table" and sticky.channel and sticky.account_id and sticky.peer_id then
                    S.remember_raw_ref(raw_ref_key(sticky.channel, sticky.account_id, sticky.peer_id), sticky.raw_ref)
                end
                print(string.format(
                    "[im_core] sticky loaded from DB user=%s channel=%s peer=%s thread=%s",
                    tostring(user_id), tostring(sticky.channel), tostring(sticky.peer_id),
                    tostring(sticky.thread_id)))
            end
        end
        if type(sticky) ~= "table" then return nil end
        local updated = tonumber(sticky.updated_at or sticky.started_at) or 0
        if updated > 0 and (now() - updated) > S.STICKY_IM_TTL_SEC then
            S.last_im_session[user_id] = nil
            return nil
        end
        -- Debug-only last_turn_source (does not select tools).
        if not S.last_turn_source[user_id]
            and (sticky.turn_source == "im" or sticky.turn_source == "web") then
            S.last_turn_source[user_id] = sticky.turn_source
        end
        if type(sticky.thread_id) ~= "string" or sticky.thread_id == "" then
            sticky.thread_id = M.im_thread_id(sticky.channel, sticky.account_id, sticky.peer_id)
        end
        if not sticky.capabilities then
            sticky.capabilities = M.channel_capabilities(sticky.channel)
        end
        return sticky
    end

    --- Resolve deliver / capability context for a specific chat thread_id.
    -- Order: matching active_ctx → matching sticky → scan im_binding by im_thread_id.
    -- Does not use last_turn_source. Soft-warms sticky when resolved from binding.
    function M.context_for_thread(user_id, thread_id)
        user_id = tonumber(user_id)
        if not user_id then return nil end
        if type(thread_id) ~= "string" or not thread_id:match("^im_") then
            return nil
        end

        local active = S.active_ctx[user_id]
        if type(active) == "table" and active.thread_id == thread_id then
            return active
        end

        local sticky = S.last_im_session[user_id]
        if type(sticky) ~= "table" then
            sticky = load_sticky_from_db(user_id)
            if sticky then
                S.last_im_session[user_id] = sticky
                if type(sticky.raw_ref) == "table" and sticky.channel
                    and sticky.account_id and sticky.peer_id then
                    S.remember_raw_ref(raw_ref_key(sticky.channel, sticky.account_id, sticky.peer_id),
                        sticky.raw_ref)
                end
            end
        end
        if type(sticky) == "table" then
            local updated = tonumber(sticky.updated_at or sticky.started_at) or 0
            local expired = updated > 0 and (now() - updated) > S.STICKY_IM_TTL_SEC
            if not expired then
                local stid = sticky.thread_id
                if type(stid) ~= "string" or stid == "" then
                    stid = M.im_thread_id(sticky.channel, sticky.account_id, sticky.peer_id)
                    sticky.thread_id = stid
                end
                if stid == thread_id then
                    sticky.sticky = true
                    sticky.capabilities = sticky.capabilities or M.channel_capabilities(sticky.channel)
                    sticky.user_id = user_id
                    return sticky
                end
            end
        end

        -- Binding scan: stable im_thread_id match (Web open of an IM tab without sticky).
        local found
        pcall(function()
            ctxpool:safe(function(db)
                local rows = db.im_binding("select",
                    "where user_id=? and status=?", user_id, "active")
                if not rows then return end
                for _, row in ipairs(rows) do
                    local tid = M.im_thread_id(row.channel, row.account_id, row.peer_id)
                    if tid == thread_id then
                        local meta = decode_meta_json(row.meta_json)
                        local raw_ref = json.object()
                        local sess = meta.last_im_session
                        if type(sess) == "table" and type(sess.raw_ref) == "table" then
                            raw_ref = sess.raw_ref
                        end
                        local cached = S.raw_ref_cache[raw_ref_key(
                            row.channel, row.account_id, row.peer_id)]
                        if type(cached) == "table" then
                            raw_ref = cached
                        end
                        found = {
                            channel = row.channel,
                            account_id = row.account_id,
                            peer_id = row.peer_id,
                            raw_ref = raw_ref,
                            capabilities = M.channel_capabilities(row.channel),
                            sticky = true,
                            user_id = user_id,
                            thread_id = tid,
                            target_slug = M.binding_target_slug(meta),
                            title = M.im_thread_title(row.channel, row.peer_id, row.display_name),
                            updated_at = tonumber(row.updated_at) or now(),
                            started_at = tonumber(row.created_at) or now(),
                        }
                        return
                    end
                end
            end)
        end)
        if not found then return nil end

        -- Soft-warm sticky so execute_im_tool / follow-ups share the same peer.
        local cur = S.last_im_session[user_id]
        if type(cur) ~= "table" or cur.thread_id ~= thread_id then
            local copy = copy_im_ctx(found)
            copy.sticky = true
            copy.updated_at = now()
            copy.user_id = user_id
            S.last_im_session[user_id] = copy
            if type(found.raw_ref) == "table" then
                S.remember_raw_ref(raw_ref_key(found.channel, found.account_id, found.peer_id),
                    found.raw_ref)
            end
        end
        return found
    end

    --- Ensure active_ctx matches this IM fork for the current turn (Web or channel).
    -- Safe no-op when already set for the same thread_id. Non-IM threads ignored.
    function M.ensure_turn_context(user_id, thread_id)
        user_id = tonumber(user_id)
        if not user_id then return nil end
        if type(thread_id) ~= "string" or not thread_id:match("^im_") then
            return nil
        end
        local active = S.active_ctx[user_id]
        if type(active) == "table" and active.thread_id == thread_id then
            return active
        end
        local ctx = M.context_for_thread(user_id, thread_id)
        if not ctx then return nil end
        M.set_active_context(user_id, {
            channel = ctx.channel,
            account_id = ctx.account_id,
            peer_id = ctx.peer_id,
            raw_ref = ctx.raw_ref,
            capabilities = ctx.capabilities,
            thread_id = thread_id,
            target_slug = ctx.target_slug,
            title = ctx.title,
            message_id = ctx.message_id,
        })
        return S.active_ctx[user_id]
    end

    --- End of WA turn: drop in-turn marker only; keep sticky so follow-ups can still im_send_*.
    function M.clear_active_context(user_id)
        user_id = tonumber(user_id)
        if not user_id then return end
        -- Keepalive should already be stopped by on_final; belt-and-suspenders.
        M.stop_typing_keepalive(user_id)
        S.active_ctx[user_id] = nil
        clear_turn_send_state(user_id)
        local sticky = S.last_im_session[user_id]
        if type(sticky) == "table" then
            sticky.updated_at = now()
            sticky.sticky = true
            sticky.user_id = user_id
            -- Touch DB so TTL / restart pick the same peer.
            persist_sticky_to_binding(sticky)
        end
    end

    --- Full clear (web-only intent, logout, reauth). Drops sticky peer as well.
    function M.clear_im_session(user_id)
        user_id = tonumber(user_id)
        if not user_id then return end
        M.stop_typing_keepalive(user_id)
        S.active_ctx[user_id] = nil
        S.last_im_session[user_id] = nil
        S.last_turn_source[user_id] = nil
        clear_turn_send_state(user_id)
        -- Clear last_im_session keys on all active bindings for this user (best-effort).
        pcall(function()
            ctxpool:safe(function(db)
                local rows = db.im_binding("select",
                    "where user_id=? and status=?", user_id, "active")
                if not rows then return end
                for _, row in ipairs(rows) do
                    local meta = decode_meta_json(row.meta_json)
                    if meta.last_im_session then
                        meta.last_im_session = nil
                        row.meta_json = encode_meta_json(meta)
                        row.updated_at = now()
                        row:update()
                    end
                end
            end)
        end)
    end

    --- Register a channel adapter. adapter.id must match channel string.
    function M.register_adapter(adapter)
        if type(adapter) ~= "table" or type(adapter.id) ~= "string" or adapter.id == "" then
            return false, "adapter.id required"
        end
        if type(adapter.send) ~= "function" then
            return false, "adapter.send required"
        end
        S.adapters[adapter.id] = adapter
        return true
    end

    function M.get_adapter(channel)
        if type(channel) ~= "string" then return nil end
        return S.adapters[channel]
    end

    function M.list_adapters()
        local out = json.array()
        for id, ad in pairs(S.adapters) do
            table.insert(out, {
                id = id,
                label = ad.label or id,
            })
        end
        return out
    end

    -- ── Bind codes (in-memory, like remote_hands pending) ────────────────────

    local function purge_expired_bind_codes()
        local t = now()
        for code, row in pairs(S.bind_codes) do
            if type(row) == "table" and tonumber(row.expires_at) and row.expires_at < t then
                S.bind_codes[code] = nil
            end
        end
    end

    local function random_bind_code()
        local chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        local out = {}
        for i = 1, 8 do
            local n = math.random(1, #chars)
            out[i] = chars:sub(n, n)
        end
        -- ABCD-EFGH style
        return table.concat(out, "", 1, 4) .. "-" .. table.concat(out, "", 5, 8)
    end

    --- Normalize bind code: trim, upper, strip internal spaces.
    local function normalize_bind_code(code)
        if type(code) ~= "string" then return nil end
        code = code:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", "")
        code = string.upper(code)
        if code == "" then return nil end
        return code
    end

    function M.create_bind_code(user_id, channel)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        local ch, err = require_str(channel, "channel")
        if not ch then return nil, err end
        channel = ch
        purge_expired_bind_codes()
        local code = random_bind_code()
        -- Extremely unlikely collision; retry a few times.
        for _ = 1, 5 do
            if not S.bind_codes[code] then break end
            code = random_bind_code()
        end
        local exp = now() + (S.policy.bind_code_ttl_sec or 600)
        S.bind_codes[code] = {
            user_id = user_id,
            channel = channel,
            expires_at = exp,
            created_at = now(),
        }
        return { code = code, channel = channel, expires_at = exp }
    end

    --- Direct peer → user bind (no code). Used by WeChat QR (ilink_user_id) and complete_bind.
    -- @param opts.display_name optional
    -- @return binding table or nil, err
    function M.bind_peer(user_id, channel, account_id, peer_id, opts)
        opts = opts or {}
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        local err
        channel, err = require_str(channel, "channel")
        if not channel then return nil, err end
        account_id, err = require_str(account_id, "account_id")
        if not account_id then return nil, err end
        peer_id, err = require_str(peer_id, "peer_id")
        if not peer_id then return nil, err end

        local display_name = type(opts.display_name) == "string" and opts.display_name or ""
        local t = now()
        local binding
        local ok_db, db_err = pcall(function()
            ctxpool:safe(function(ctx)
                -- Revoke any other active binding on same peer triple.
                local existing = ctx.im_binding("select",
                    "where channel=? and account_id=? and peer_id=? and status=?",
                    channel, account_id, peer_id, "active")
                if existing then
                    for _, b in ipairs(existing) do
                        b.status = "revoked"
                        b.updated_at = t
                        b:update()
                    end
                end
                -- Reactivate same user+peer if present.
                local mine = ctx.im_binding("one",
                    "where user_id=? and channel=? and account_id=? and peer_id=?",
                    user_id, channel, account_id, peer_id)
                if mine then
                    mine.status = "active"
                    mine.display_name = display_name ~= "" and display_name or mine.display_name
                    mine.updated_at = t
                    mine:update()
                    binding = mine
                else
                    binding = ctx.im_binding("new", {
                        user_id = user_id,
                        channel = channel,
                        account_id = account_id,
                        peer_id = peer_id,
                        status = "active",
                        display_name = display_name,
                        meta_json = "{}",
                        created_at = t,
                        updated_at = t,
                    })
                end
            end)
        end)
        if not ok_db then return nil, "db error: " .. tostring(db_err) end
        if not binding then return nil, "bind failed" end
        return {
            id = binding.id,
            user_id = user_id,
            channel = channel,
            account_id = account_id,
            peer_id = peer_id,
            status = "active",
            display_name = display_name,
        }
    end

    --- Complete bind: peer claims code → active im_binding row (Telegram / manual).
    function M.complete_bind(channel, account_id, peer_id, code, opts)
        opts = opts or {}
        local err
        channel, err = require_str(channel, "channel")
        if not channel then return nil, err end
        account_id, err = require_str(account_id, "account_id")
        if not account_id then return nil, err end
        peer_id, err = require_str(peer_id, "peer_id")
        if not peer_id then return nil, err end
        code = normalize_bind_code(code)
        if not code then return nil, "code required" end
        purge_expired_bind_codes()
        local row = S.bind_codes[code]
        if not row then return nil, "invalid or expired code" end
        if row.channel ~= channel then return nil, "channel mismatch" end
        if tonumber(row.expires_at) < now() then
            S.bind_codes[code] = nil
            return nil, "invalid or expired code"
        end
        local user_id = row.user_id
        S.bind_codes[code] = nil
        return M.bind_peer(user_id, channel, account_id, peer_id, opts)
    end

    function M.list_bindings(user_id)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        local out = json.array()
        pcall(function()
            ctxpool:safe(function(ctx)
                local rows = ctx.im_binding("select",
                    "where user_id=? and status=? order by updated_at desc",
                    user_id, "active")
                if not rows then return end
                for _, b in ipairs(rows) do
                    local meta = decode_meta_json(b.meta_json)
                    local target = M.binding_target_slug(meta)
                    local tid = M.im_thread_id(b.channel, b.account_id, b.peer_id)
                    table.insert(out, {
                        id = b.id,
                        channel = b.channel,
                        account_id = b.account_id,
                        peer_id = b.peer_id,
                        status = b.status,
                        display_name = b.display_name or "",
                        created_at = b.created_at,
                        updated_at = b.updated_at,
                        target_slug = target,
                        thread_id = tid,
                        title = M.im_thread_title(b.channel, b.peer_id, b.display_name),
                    })
                end
            end)
        end)
        return out
    end

    function M.revoke_binding(user_id, channel, peer_id, account_id)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        local err
        channel, err = require_str(channel, "channel")
        if not channel then return nil, err end
        peer_id, err = require_str(peer_id, "peer_id")
        if not peer_id then return nil, err end
        local t = now()
        local n = 0
        pcall(function()
            ctxpool:safe(function(ctx)
                local q, args
                if type(account_id) == "string" and account_id ~= "" then
                    q = "where user_id=? and channel=? and peer_id=? and account_id=? and status=?"
                    args = { user_id, channel, peer_id, account_id, "active" }
                else
                    q = "where user_id=? and channel=? and peer_id=? and status=?"
                    args = { user_id, channel, peer_id, "active" }
                end
                local rows = ctx.im_binding("select", q, table.unpack(args))
                if not rows then return end
                for _, b in ipairs(rows) do
                    b.status = "revoked"
                    b.updated_at = t
                    b:update()
                    n = n + 1
                end
            end)
        end)
        return { ok = true, revoked = n }
    end

    function M.resolve_binding(channel, account_id, peer_id)
        local found
        pcall(function()
            ctxpool:safe(function(ctx)
                found = ctx.im_binding("one",
                    "where channel=? and account_id=? and peer_id=? and status=?",
                    channel, account_id, peer_id, "active")
            end)
        end)
        if not found then return nil end
        local meta = decode_meta_json(found.meta_json)
        local target = M.binding_target_slug(meta)
        local tid = M.im_thread_id(found.channel, found.account_id, found.peer_id)
        return {
            id = found.id,
            user_id = found.user_id,
            channel = found.channel,
            account_id = found.account_id,
            peer_id = found.peer_id,
            status = found.status,
            display_name = found.display_name or "",
            target_slug = target,
            thread_id = tid,
            title = M.im_thread_title(found.channel, found.peer_id, found.display_name),
            meta = meta,
        }
    end

    --- Validate target_slug: reserved WA or a site owned by this user.
    function M.validate_target_slug(user_id, target_slug)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        if type(target_slug) ~= "string" or target_slug == "" then
            return M.default_target_slug()
        end
        target_slug = target_slug:match("^%s*(.-)%s*$") or target_slug
        if target_slug == "" then
            return M.default_target_slug()
        end
        local reserved = S.RESERVED_WA_SLUG or "__workspace_agent__"
        if target_slug == reserved then
            return target_slug
        end
        -- Reject path-like / reserved-looking junk early.
        if target_slug:find("[/\\%s]") or target_slug:sub(1, 2) == "__" then
            return nil, "invalid target_slug"
        end
        local found
        pcall(function()
            ctxpool:safe(function(ctx)
                found = ctx.site("one", "where user_id=? and slug=?", user_id, target_slug)
            end)
        end)
        if not found then
            return nil, "site slug not found for this user: " .. target_slug
        end
        return target_slug
    end

    --- Set binding.target_slug in meta_json (P0: default WA, optional business slug).
    function M.set_binding_target_slug(user_id, channel, peer_id, target_slug, account_id)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        local err
        channel, err = require_str(channel, "channel")
        if not channel then return nil, err end
        peer_id, err = require_str(peer_id, "peer_id")
        if not peer_id then return nil, err end
        if type(target_slug) ~= "string" or target_slug == "" then
            target_slug = M.default_target_slug()
        end
        local ok_slug, slug_or_err = M.validate_target_slug(user_id, target_slug)
        if not ok_slug then
            return nil, slug_or_err or "invalid target_slug"
        end
        target_slug = ok_slug
        local t = now()
        local updated
        local ok_db, db_err = pcall(function()
            ctxpool:safe(function(ctx)
                local q, args
                if type(account_id) == "string" and account_id ~= "" then
                    q = "where user_id=? and channel=? and peer_id=? and account_id=? and status=?"
                    args = { user_id, channel, peer_id, account_id, "active" }
                else
                    q = "where user_id=? and channel=? and peer_id=? and status=?"
                    args = { user_id, channel, peer_id, "active" }
                end
                local rows = ctx.im_binding("select", q, table.unpack(args))
                if not rows then return end
                for _, b in ipairs(rows) do
                    local meta = decode_meta_json(b.meta_json)
                    meta.target_slug = target_slug
                    b.meta_json = encode_meta_json(meta)
                    b.updated_at = t
                    b:update()
                    updated = {
                        id = b.id,
                        channel = b.channel,
                        account_id = b.account_id,
                        peer_id = b.peer_id,
                        target_slug = target_slug,
                        thread_id = M.im_thread_id(b.channel, b.account_id, b.peer_id),
                        title = M.im_thread_title(b.channel, b.peer_id, b.display_name),
                    }
                end
            end)
        end)
        if not ok_db then return nil, "db error: " .. tostring(db_err) end
        if not updated then return nil, "binding not found" end
        return updated
    end

    -- ── Accounts (CRUD helpers; secrets never fully returned in list) ────────

    local function mask_credential(s)
        if type(s) ~= "string" or s == "" then return "" end
        if #s <= 8 then return "****" end
        return s:sub(1, 4) .. "…" .. s:sub(-4)
    end

    function M.list_accounts(user_id)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        local out = json.array()
        pcall(function()
            ctxpool:safe(function(ctx)
                local rows = ctx.im_account("select",
                    "where user_id=? order by updated_at desc", user_id)
                if not rows then return end
                for _, a in ipairs(rows) do
                    table.insert(out, {
                        id = a.id,
                        channel = a.channel,
                        account_id = a.account_id,
                        display_name = a.display_name or "",
                        status = a.status,
                        credential_masked = mask_credential(a.credential),
                        config_json = a.config_json or "{}",
                        created_at = a.created_at,
                        updated_at = a.updated_at,
                    })
                end
            end)
        end)
        return out
    end

    function M.upsert_account(user_id, fields)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        if type(fields) ~= "table" then return nil, "fields required" end
        local channel, err = require_str(fields.channel, "channel")
        if not channel then return nil, err end
        local account_id, err2 = require_str(fields.account_id, "account_id")
        if not account_id then return nil, err2 end
        local t = now()
        local saved
        local ok_db, db_err = pcall(function()
            ctxpool:safe(function(ctx)
                local row = ctx.im_account("one",
                    "where user_id=? and channel=? and account_id=?",
                    user_id, channel, account_id)
                local cfg = fields.config_json
                if type(cfg) == "table" then
                    -- bare {} is ambiguous for C json; empty map → "{}"
                    if next(cfg) == nil then
                        cfg = "{}"
                    else
                        local ok_e, enc = pcall(json.encode, cfg)
                        cfg = ok_e and enc or "{}"
                    end
                end
                if type(cfg) ~= "string" or cfg == "" then cfg = "{}" end
                if row then
                    if fields.credential ~= nil then row.credential = tostring(fields.credential) end
                    if fields.display_name ~= nil then row.display_name = tostring(fields.display_name) end
                    if fields.status ~= nil then row.status = tostring(fields.status) end
                    if fields.config_json ~= nil then row.config_json = cfg end
                    row.updated_at = t
                    row:update()
                    saved = row
                else
                    saved = ctx.im_account("new", {
                        user_id = user_id,
                        channel = channel,
                        account_id = account_id,
                        display_name = tostring(fields.display_name or ""),
                        credential = tostring(fields.credential or ""),
                        credential_ref = tostring(fields.credential_ref or ""),
                        config_json = cfg,
                        status = tostring(fields.status or "active"),
                        created_at = t,
                        updated_at = t,
                    })
                end
            end)
        end)
        if not ok_db then return nil, "db error: " .. tostring(db_err) end
        if not saved then return nil, "upsert failed" end
        return {
            id = saved.id,
            channel = channel,
            account_id = account_id,
            display_name = saved.display_name,
            status = saved.status,
            credential_masked = mask_credential(saved.credential),
        }
    end

    function M.get_account_credential(user_id, channel, account_id)
        local cred
        pcall(function()
            ctxpool:safe(function(ctx)
                local row = ctx.im_account("one",
                    "where user_id=? and channel=? and account_id=?",
                    user_id, channel, account_id)
                if row then cred = row.credential end
            end)
        end)
        return cred
    end

    function M.delete_account(user_id, channel, account_id)
        user_id = tonumber(user_id)
        if not user_id then return nil, "user_id required" end
        local n = 0
        pcall(function()
            ctxpool:safe(function(ctx)
                n = ctx.im_account("delete",
                    "where user_id=? and channel=? and account_id=?",
                    user_id, channel, account_id) or 0
                -- Revoke bindings for this account.
                local rows = ctx.im_binding("select",
                    "where user_id=? and channel=? and account_id=? and status=?",
                    user_id, channel, account_id, "active")
                if rows then
                    local t = now()
                    for _, b in ipairs(rows) do
                        b.status = "revoked"
                        b.updated_at = t
                        b:update()
                    end
                end
            end)
        end)
        local ad = S.adapters[channel]
        if ad and type(ad.stop) == "function" then
            pcall(ad.stop, account_id)
        end
        return { ok = true, deleted = n }
    end

    function M.redact_secret(s)
        if type(s) ~= "string" or s == "" then return "" end
        if #s <= 8 then return "****" end
        return s:sub(1, 4) .. "…" .. s:sub(-4)
    end

    -- ── Idempotency ──────────────────────────────────────────────────────────

    function M.gc_idempotency(ttl_sec)
        ttl_sec = tonumber(ttl_sec) or S.IDEMPOTENCY_TTL_SEC
        local cutoff = now() - ttl_sec
        local n = 0
        pcall(function()
            ctxpool:safe(function(ctx)
                n = ctx.im_idempotency("delete", "where created_at<?", cutoff) or 0
            end)
        end)
        S.last_idempotency_gc = now()
        return n
    end

    local function maybe_gc_idempotency()
        if (now() - S.last_idempotency_gc) < 3600 then return end
        pcall(M.gc_idempotency)
    end

    function M.idempotency_seen(channel, account_id, message_id)
        maybe_gc_idempotency()
        local seen = false
        pcall(function()
            ctxpool:safe(function(ctx)
                local row = ctx.im_idempotency("one",
                    "where channel=? and account_id=? and message_id=?",
                    channel, account_id, message_id)
                if row then seen = true end
            end)
        end)
        return seen
    end

    function M.idempotency_mark(channel, account_id, message_id, user_id)
        pcall(function()
            ctxpool:safe(function(ctx)
                local row = ctx.im_idempotency("one",
                    "where channel=? and account_id=? and message_id=?",
                    channel, account_id, message_id)
                if row then return end
                ctx.im_idempotency("new", {
                    channel = channel,
                    account_id = account_id,
                    message_id = message_id,
                    user_id = tonumber(user_id) or 0,
                    created_at = now(),
                })
            end)
        end)
    end

    function M.start_account(channel, account_cfg)
        local ad = S.adapters[channel]
        if not ad then return nil, "no adapter" end
        if type(ad.start) ~= "function" then return true end -- nothing to start
        return ad.start(account_cfg)
    end

    function M.stop_account(channel, account_id)
        local ad = S.adapters[channel]
        if not ad or type(ad.stop) ~= "function" then return true end
        return ad.stop(account_id)
    end
end

return B
