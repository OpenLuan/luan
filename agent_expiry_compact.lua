-- agent_expiry_compact.lua: server-side pre-expiry compaction for finished agent threads.
-- The scheduler is process-local; durable chat history remains the source of truth.

local fan = require "fan"
local AgentCompact = require "agent_compact"

local M = {}
local pending = {}
local dependencies = {}
local DEFAULT_TTL_SECONDS = 5 * 60
local PRECOMPACT_SECONDS = 10
local MIN_AUTO_COMPACT_CONTEXT_LENGTH = 100000

local function key(user_id, slug, thread_id)
    return tostring(user_id) .. ":" .. tostring(slug) .. ":" .. tostring(thread_id)
end

local function copy_table(source)
    local out = {}
    for k, v in pairs(source or {}) do out[k] = v end
    return out
end

local function auto_compact_context_eligible(context_length)
    local ctx_len = tonumber(context_length)
    return ctx_len ~= nil and ctx_len >= MIN_AUTO_COMPACT_CONTEXT_LENGTH
end

local function expiry_seconds(config)
    local opts = type(config) == "table" and config.ai_request_options or nil
    local ttl = config and (config.ai_prompt_cache_ttl or config.prompt_cache_ttl)
    if ttl == nil and type(opts) == "table" then ttl = opts.prompt_cache_ttl end
    ttl = tonumber(ttl)
    if ttl ~= nil and ttl == 0 then return 0 end
    if not ttl or ttl < 1 then ttl = DEFAULT_TTL_SECONDS end
    return math.floor(ttl)
end

function M.expiry_seconds(config)
    return expiry_seconds(config)
end

local function sleep_until(deadline)
    while true do
        local remaining = deadline - os.time()
        if remaining <= 0 then return true end
        fan.sleep(math.min(remaining, 60))
    end
end

function M.configure(deps)
    dependencies = type(deps) == "table" and deps or {}
end

function M.schedule(user_id, slug, thread_id, config, usage)
    if not user_id or not slug or not thread_id then return false, "invalid expiry compact target" end
    if type(config) ~= "table" or type(usage) ~= "table" then return false, "missing expiry compact context" end
    local k = key(user_id, slug, thread_id)
    local generation = (pending[k] or 0) + 1
    pending[k] = generation
    local cfg = copy_table(config)
    local saved_usage = copy_table(usage)
    local ttl = expiry_seconds(cfg)
    if ttl == 0 then
        pending[k] = nil
        return true
    end
    coroutine.wrap(function()
        local ok, err = pcall(function()
            if not sleep_until(os.time() + math.max(0, ttl - PRECOMPACT_SECONDS)) then return end
            if pending[k] ~= generation then return end
            if type(dependencies.should_run) == "function"
                and not dependencies.should_run(user_id, slug, thread_id) then return end
            local ctx_len = tonumber(cfg.ai_context_length)
            if not auto_compact_context_eligible(ctx_len) then return end
            local request_output_tokens = tonumber(cfg.ai_max_tokens) or 128000
            local threshold = AgentCompact.auto_compact_threshold(ctx_len, request_output_tokens)
            local prompt_tokens = tonumber(saved_usage.prompt_tokens) or 0
            if not threshold or prompt_tokens < threshold then return end
            if type(dependencies.compact) == "function" then
                dependencies.compact(user_id, slug, thread_id, cfg, saved_usage)
            end
        end)
        if not ok then print("[agent-expiry-compact] failed: " .. tostring(err)) end
        if pending[k] == generation then pending[k] = nil end
    end)()
    return true
end

function M.cancel(user_id, slug, thread_id)
    pending[key(user_id, slug, thread_id)] = nil
end

function M._pending_count()
    local n = 0
    for _ in pairs(pending) do n = n + 1 end
    return n
end

function M._expiry_seconds(config)
    return expiry_seconds(config)
end

function M._auto_compact_context_eligible(context_length)
    return auto_compact_context_eligible(context_length)
end

return M
