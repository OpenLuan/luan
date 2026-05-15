-- auto_hook.lua: conversation "did you finish?" auto-send hook.
--
-- Configured per user and slug (user.config.auto_hook_by_slug[slug]).
-- After an interactive site-agent turn ends (conversation done), if the last
-- assistant reply does NOT contain the configured safety word, the hook may
-- auto-resume a resumable stopped turn or auto-send the configured follow-up
-- text as a new user turn — up to `max_auto_sends` times per conversation.
--
-- Counting is per (user, slug, thread), kept in memory for the process
-- lifetime. A user-initiated (manual) turn resets the thread count; chained
-- auto-sends do not, so a loop always stops at the cap.

local json = require "fan.json"
local ctxpool = require "ctxpool"

local M = {}
local state = {} -- [user:slug:tid] = count

local function read_user_config(user_id, slug)
    local db_user = ctxpool:safe(function(ctx)
        return ctx.user("one", "where id=?", user_id)
    end)
    if not db_user then return nil end
    local ok, cfg = pcall(json.decode, db_user.config or "{}")
    if not ok or type(cfg) ~= "table" then return nil end
    local by_slug = cfg.auto_hook_by_slug
    local hook = type(by_slug) == "table" and by_slug[slug] or nil
    if type(hook) ~= "table" then return nil end
    return hook
end

local function key_of(user_id, slug, tid)
    return tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(tid)
end

-- Common CJK / full-width punctuation & spaces (multi-byte UTF-8, so they are
-- NOT covered by the ASCII %p/%s classes and must be listed explicitly).
local CJK_PUNCT = {
    "。", "，", "、", "！", "？", "；", "：", "…", "—", "～", "·",
    "「", "」", "『", "』", "（", "）", "《", "》", "〈", "〉", "【", "】",
    "“", "”", "‘", "’", "　",
}

-- Normalize a string for completion-word comparison: drop punctuation,
-- whitespace and symbols (both ASCII and common CJK/full-width), keeping only
-- "letters" (ASCII alphanumerics + any multi-byte UTF-8 text such as CJK).
-- Equality on the normalized forms lets "已做完。" match "已做完" while
-- "没有已做完" still fails — this is equality, not substring matching.
local function normalize_word(s)
    if type(s) ~= "string" then return "" end
    -- ASCII punctuation / whitespace / control chars (all in 0-127, so CJK
    -- bytes >= 128 are untouched).
    s = s:gsub("[%s%p%c]", "")
    for _, p in ipairs(CJK_PUNCT) do
        s = s:gsub(p, "")
    end
    return s
end

-- Decide whether to auto-send now. On success returns (true, text).
-- opts.manual = true -> this is a user-initiated turn: reset the count first.
function M.should_fire(user_id, slug, tid, last_content, opts)
    opts = opts or {}
    local hook = read_user_config(user_id, slug)
    if not hook or hook.enabled ~= true then return false end
    local text = hook.auto_send_text
    if type(text) ~= "string" or text == "" then return false end
    -- Exact match on the "letters" only: strip punctuation / whitespace /
    -- symbols from BOTH the reply and the completion word, then require full
    -- equality. This lets "已做完。" match "已做完", while "没有已做完" still
    -- fails (it is not equality, only trailing/surrounding noise is ignored).
    local safety = hook.safety_word
    if type(safety) == "string" and type(last_content) == "string" then
        local sw = normalize_word(safety)
        if sw ~= "" and normalize_word(last_content) == sw then
            return false -- reply equals the completion word (noise ignored) -> satisfied
        end
    end
    local key = key_of(user_id, slug, tid)
    if opts.manual then state[key] = 0 end
    local count = state[key] or 0
    local max = tonumber(hook.max_auto_sends)
    if not max or max < 1 then max = 1 end
    if count >= max then return false end
    state[key] = count + 1
    return true, text
end

-- Undo one count when the auto-send did not actually run (dispatch failure).
function M.rollback(user_id, slug, tid)
    local key = key_of(user_id, slug, tid)
    local c = state[key]
    if c and c > 0 then state[key] = c - 1 end
end

return M