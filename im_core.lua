-- im_core.lua: unified IM bridge facade (channel-agnostic).
-- Adapters call ingest(); core binds peer → user, runs agent turn on an IM fork thread,
-- deliver() via adapter.send.
-- Route B: no OpenClaw; weixin/telegram are thin adapters only.
-- IM-specific tools (im_send_*) route through active_ctx → adapter.send.
--
-- Product (v2): each peer has a stable IM fork (thread_id); tools are keyed by
-- thread kind (IM fork always has im_send_*; never last_turn_source).
-- Split: policy/tools | binding/accounts | deliver/ingest.
-- Public require "im_core" API; shared RAM lives on S below.

local json = require "fan.json"

local M = {}

-- Shared process state + helpers for submodules (install(M, S)).
local S = {
    -- Default policy (product freeze v2).
    policy = {
        session = "im_fork",             -- per-peer stable fork (not shared_main)
        busy = "queue",                  -- queue | reject (per slug+thread)
        -- Legacy label only (Settings status). Tools use thread kind, not this field.
        client_tools = "im_tools",
        bind_code_ttl_sec = 600,
        default_target_slug = "__workspace_agent__",
    },

    -- channel id → adapter module table { id, start, stop, send, ... }
    adapters = {},

    -- Pending bind codes: code → { user_id, channel, expires_at, created_at }
    bind_codes = {},

    -- Inbound queue while target session busy:
    -- session_key (user_id:slug:thread_id) → { ImInbound-derived jobs }
    busy_queues = {},

    -- Last raw_ref per (channel, account_id, peer_id) for outbound context_token etc.
    -- Persistence is best-effort; this business context is not safely evictable.
    -- It remains outside generic cache clearing until durable rehydration is guaranteed.
    raw_ref_cache = {},

    -- Active IM turn context: user_id → { channel, account_id, peer_id, raw_ref,
    --   capabilities, thread_id, target_slug }
    -- Cleared when the turn ends (on_wa_turn_finished / on_session_turn_finished).
    active_ctx = {},

    -- Sticky IM session: survives turn end so task_notification / follow-up auto-turns
    -- can still deliver to the last peer (context_token / raw_ref).
    -- Tool list is driven by IM fork thread_id, not sticky alone.
    last_im_session = {},
    STICKY_IM_TTL_SEC = 6 * 3600, -- 6h after last IM activity

    -- Legacy: last user-facing origin "im"|"web". Kept for status/debug only;
    -- no longer selects the tools array (IM fork thread does).
    last_turn_source = {},

    -- Canvas / widget tools need a live web canvas — stripped on IM forks.
    IM_EXCLUDED_WA_TOOLS = {
        open_page = true,
        place_widget = true,
        close_page = true,
        close_placement = true,
        reload_page = true,
        set_layout = true,
        get_workspace = true,
        exec_js = true,
        get_console_logs = true,
        lock_layout = true,
        unlock_layout = true,
        set_background = true,
        get_widget_states = true,
        list_widgets = true,
        get_widget = true,
        save_widget = true,
        restore_widget = true,
        delete_widget = true,
    },

    -- Typing keepalive (WeChat sendtyping UI expires ~few seconds without refresh).
    -- user_id → { stop, channel, account_id, peer_id, raw_ref, gen }
    typing_keepalive = {},
    TYPING_KEEPALIVE_SEC = 5,

    -- Per-turn: count of successful user-visible IM delivers via im_send_* (not typing).
    -- When >0, on_final must NOT re-send assistant final text (classic double-bubble).
    turn_delivered_visible = {},
    -- Per-turn fingerprints of successful im_send_* payloads (dedupe multi-iteration retries).
    -- user_id → { [fp] = true }
    turn_send_fps = {},
    -- Soft cap: distinct successful user-visible im_send_* per turn (anti tool-loop spam).
    MAX_VISIBLE_IM_SENDS_PER_TURN = 8,

    IDEMPOTENCY_TTL_SEC = 7 * 24 * 3600, -- 7 days
    last_idempotency_gc = 0,

    PROGRESS_MIN_INTERVAL_SEC = 3,

    RESERVED_WA_SLUG = "__workspace_agent__",
}

function S.now()
    return os.time()
end

function S.raw_ref_key(channel, account_id, peer_id)
    return tostring(channel) .. "\0" .. tostring(account_id) .. "\0" .. tostring(peer_id)
end

function S.remember_raw_ref(key, value)
    -- Persistence is best-effort: do not evict the only current delivery context.
    if type(key) == "string" and type(value) == "table" then S.raw_ref_cache[key] = value end
end

function S.decode_meta_json(s)
    if type(s) ~= "string" or s == "" or s == "{}" then
        return json.object()
    end
    local ok, t = pcall(json.decode, s)
    if ok and type(t) == "table" then return t end
    return json.object()
end

function S.encode_meta_json(t)
    if type(t) ~= "table" then return "{}" end
    if next(t) == nil then return "{}" end
    local ok, s = pcall(json.encode, t)
    return (ok and type(s) == "string" and s ~= "") and s or "{}"
end

function S.require_str(v, name)
    if type(v) ~= "string" or v == "" then
        return nil, name .. " required"
    end
    return v
end

function S.clear_turn_send_state(user_id)
    user_id = tonumber(user_id)
    if not user_id then return end
    S.turn_delivered_visible[user_id] = nil
    S.turn_send_fps[user_id] = nil
end

--- Session key for busy queue / multi-thread WA: user_id:slug:thread_id
function S.session_key(user_id, slug, thread_id)
    return tostring(user_id or 0)
        .. ":"
        .. tostring(slug or S.RESERVED_WA_SLUG or "__workspace_agent__")
        .. ":"
        .. tostring(thread_id or "main")
end

-- Injected by handle/api.lua (agent runtime).
-- start_user_turn({ user_id, source, message, sink, thread_id, target_slug, media, im, ... }) -> ok, err
M._start_user_turn = nil
-- is_session_busy(user_id, slug, thread_id) -> boolean (preferred)
M._is_session_busy = nil
-- Legacy alias: is_wa_busy(user_id) — any WA thread busy (fallback)
M._is_wa_busy = nil

-- Install order: binding (sticky helpers on S) → policy (tools) → deliver (ingest).
require("im_core_binding").install(M, S)
require("im_core_policy").install(M, S)
require("im_core_deliver").install(M, S)

return M
