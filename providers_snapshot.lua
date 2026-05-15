-- providers_snapshot.lua: build + broadcast provider list to chat SSE.
--
-- Chat SSE (POST /_api/sites/:slug/chat {connect:true}) pushes a
-- {type="providers_snapshot", ...} event so the client provider select
-- always reflects the machine that will actually run the turn.
-- For remote-hands bind (slug proxied to a client), the chat SSE is
-- established on the client side via slug_proxy — so the snapshot
-- naturally comes from the client, not the remote.
--
-- Design notes:
--   * Ephemeral: never persisted, never appended to session.event_buffer
--     (would replay stale providers on reconnect). Each new SSE connect
--     triggers a fresh push (see api_agent_chat data.connect branch).
--   * Broadcast is user-scoped: A's provider changes only push to A's
--     open SSE connections. Global providers (root-edited) only push to
--     root's own SSE (avoid broadcast storm).

local json = require "fan.json"
local H = require "api_helpers"
local Config = require "api_config"

local M = {}

-- Wire-in from handle/api.lua (avoid circular require).
--   M._site_channel : Channel instance shared by chat SSE.
--   M._sanitize_utf8 : optional utf8 sanitizer for publish_raw payloads.
M._site_channel = nil
M._sanitize_utf8 = nil

local WA_SLUG = "__workspace_agent__"

--- Build a snapshot for one (user, slug) pair.
-- Returns table (never nil). Encodes to JSON-safe values.
function M.build_snapshot(user_id, slug, thread_id)
    local user_id_num = tonumber(user_id)
    if not user_id_num then
        return {
            type = "providers_snapshot",
            providers = json.array(),
            default_provider = "",
            default_model = "",
            thread_id = thread_id or "main",
        }
    end

    local global_cfg = Config.read_config and Config.read_config() or {}
    local user_cfg = Config.get_user_config and Config.get_user_config(user_id_num) or {}

    local merged = json.array()
    for _, p in ipairs(H.sanitize_providers(global_cfg.ai_providers or {}, true)) do
        if not p.disabled then table.insert(merged, p) end
    end
    for _, p in ipairs(H.sanitize_providers(user_cfg.ai_providers or {})) do
        if not p.disabled then table.insert(merged, p) end
    end

    local is_wa = (tostring(slug) == WA_SLUG)
    local default_provider
    local default_model
    if is_wa then
        default_provider = user_cfg.default_provider_ws_agent or ""
        default_model = user_cfg.default_model_ws_agent or ""
    else
        default_provider = user_cfg.default_provider_slug_agent or ""
        default_model = user_cfg.default_model_slug_agent or ""
    end

    -- Per-chat provider memory, keyed by scope then thread:
    --   chat_provider_by_slug[scope][thread_id] = { provider, model }
    -- scope = slug when per-slug is on, else the shared "*" slot. Each thread
    -- (main + every fork) keeps its own choice; a thread with no entry yields
    -- empty selected_* so the client falls back to default_provider.
    -- Broadcasts pass thread_id=nil (session-agnostic) → empty selection; the
    -- precise per-thread value is delivered on the connect push (tab switch).
    local per_slug = user_cfg.chat_provider_per_slug == true
    local by_slug = type(user_cfg.chat_provider_by_slug) == "table"
        and user_cfg.chat_provider_by_slug or nil
    local selected_provider = ""
    local selected_model = ""
    if by_slug and thread_id then
        local scope = per_slug and tostring(slug) or "*"
        local bucket = by_slug[scope]
        local sel = type(bucket) == "table" and bucket[tostring(thread_id)] or nil
        if type(sel) == "table" then
            selected_provider = sel.provider or ""
            selected_model = sel.model or ""
        end
    end

    return {
        type = "providers_snapshot",
        providers = merged,
        default_provider = default_provider,
        default_model = default_model,
        selected_provider = selected_provider,
        selected_model = selected_model,
        per_slug_enabled = per_slug,
        allow_custom_model = user_cfg.allow_custom_model == true,
        thread_id = thread_id or "main",
    }
end

--- Encode snapshot as a single SSE frame ("data: ...\n\n").
function M.encode_frame(snapshot)
    local ok, payload = pcall(json.encode, snapshot)
    if not ok then
        print("[providers_snapshot] encode failed: " .. tostring(payload))
        return nil
    end
    return "data: " .. payload .. "\n\n"
end

--- Push snapshot into one SSE writer (used by connect branch).
-- write_fn: function(line) — usually resp:reply_chunk wrapper.
function M.push_to_writer(user_id, slug, thread_id, write_fn)
    if type(write_fn) ~= "function" then return end
    local snap = M.build_snapshot(user_id, slug, thread_id)
    local frame = M.encode_frame(snap)
    if not frame then return end
    pcall(write_fn, frame)
end

--- List all site-bus keys currently subscribed for this user_id.
-- Channel keys are chat_key(user_id, slug) = "uid:slug".
local function keys_for_user(user_id)
    local ch = M._site_channel
    if not ch or type(ch._conns) ~= "table" then return {} end
    local prefix = tostring(user_id) .. ":"
    local out = {}
    for key, conns in pairs(ch._conns) do
        if type(key) == "string" and key:sub(1, #prefix) == prefix
            and type(conns) == "table" and #conns > 0 then
            -- key format is "uid:slug"; extract slug (everything after first ":").
            local slug = key:sub(#prefix + 1)
            if slug and slug ~= "" then
                table.insert(out, { key = key, slug = slug })
            end
        end
    end
    return out
end

--- Broadcast providers_snapshot to every open chat SSE for this user.
-- No session_id filter: any subscribed (user, slug) key gets pushed once.
-- Silently no-ops when the bus has no live subscribers for the user.
function M.broadcast(user_id)
    local user_id_num = tonumber(user_id)
    if not user_id_num then return 0 end
    local ch = M._site_channel
    if not ch then return 0 end

    local sanitize = M._sanitize_utf8
    local pushed = 0
    for _, entry in ipairs(keys_for_user(user_id_num)) do
        -- Snapshot depends on slug (WA vs site defaults differ).
        local snap = M.build_snapshot(user_id_num, entry.slug, nil)
        -- thread_id: broadcasts are session-agnostic; client dispatches by type only.
        snap.thread_id = nil
        local frame = M.encode_frame(snap)
        if frame then
            local payload = sanitize and sanitize(frame) or frame
            ch:publish_raw(entry.key, payload)
            pushed = pushed + 1
        end
    end
    if pushed > 0 then
        print(string.format("[providers_snapshot] broadcast user=%d fanout=%d", user_id_num, pushed))
    end
    return pushed
end

return M
