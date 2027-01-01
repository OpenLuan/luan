-- usage_flush.lua: token usage buffers + periodic DB flush (from handle/api.lua).
-- Pairs with usage.lua (extract/normalize). Flush every ~5s via start_loop().

local fan = require "fan"
local ctxpool = require "ctxpool"
local usage_mod = require "usage"
local model_pricing = require "model_pricing"

local M = {}

-- Settings-level provider totals (aggregated).
local token_usage_buf = {}
-- user.instruction_count deltas (written by site sandbox paths; flushed here).
local instruction_buf = {}
-- Pending per-call site agent rows (flushed to agent_token_usage every ~5s).
local agent_token_usage_buf = {}

function M.get_token_usage_buf()
    return token_usage_buf
end

function M.set_token_usage_buf(v)
    token_usage_buf = v or {}
end

function M.get_agent_token_usage_buf()
    return agent_token_usage_buf
end

function M.get_instruction_buf()
    return instruction_buf
end

-- Settings-level provider totals (aggregated). Per-call agent rows (site + WA)
-- go via accumulate_iter_usage → agent_token_usage_buf (DB table).
-- WA uses reserved slug "__workspace_agent__". `usage` may include billed_*.
function M.track_token_usage(user_id, provider, model, usage, slug)
    if not usage or not user_id then return end
    local u = usage_mod.extract(usage)
    -- Prefer turn-level billed sum when present (each model call's prompt counted).
    local bill_prompt = tonumber(usage.billed_prompt_tokens)
    if not bill_prompt or bill_prompt < 0 then bill_prompt = u.prompt_tokens end
    local bill_completion = tonumber(usage.billed_completion_tokens)
    if not bill_completion or bill_completion < 0 then bill_completion = u.completion_tokens end
    local bill_cached = tonumber(usage.billed_cached_tokens)
    if not bill_cached or bill_cached < 0 then bill_cached = u.cached_tokens end
    local bill_creation = tonumber(usage.billed_cache_creation_tokens)
    if not bill_creation or bill_creation < 0 then bill_creation = u.cache_creation_tokens end
    -- Upstream API call count (multi-tool turn may set api_calls; single call defaults to 1).
    local calls = tonumber(usage.api_calls) or tonumber(usage.call_count)
    if not calls or calls < 1 then calls = 1 end

    local pkey = provider or ""
    local mkey = model or ""
    if not token_usage_buf[user_id] then token_usage_buf[user_id] = {} end
    local buf = token_usage_buf[user_id]
    if not buf[pkey] then buf[pkey] = {} end
    if not buf[pkey][mkey] then
        buf[pkey][mkey] = {
            prompt_tokens = 0, completion_tokens = 0,
            cached_tokens = 0, cache_creation_tokens = 0, call_count = 0,
            cost = 0,
        }
    end
    local b = buf[pkey][mkey]
    b.prompt_tokens = b.prompt_tokens + bill_prompt
    b.completion_tokens = b.completion_tokens + bill_completion
    b.cached_tokens = b.cached_tokens + bill_cached
    b.cache_creation_tokens = b.cache_creation_tokens + bill_creation
    b.call_count = (b.call_count or 0) + calls
    b.cost = (b.cost or 0) + (tonumber(u.cost) or 0)

    -- Turn marker only (tokens already recorded per API call). Includes WA slug.
    if type(slug) == "string" and slug ~= "" and usage.inc_turn then
        table.insert(agent_token_usage_buf, {
            user_id = user_id,
            slug = slug,
            provider = pkey,
            model = mkey,
            prompt_tokens = 0,
            completion_tokens = 0,
            cached_tokens = 0,
            cache_creation_tokens = 0,
            function_calls = 0,
            turns = 1,
            created_at = os.time(),
        })
    end
end

-- Count model-requested tool calls (each entry in tool_calls), not API round-trips.
-- Attach to the last per-call buffer row; if that row already flushed, enqueue a delta.
function M.add_function_calls(total_usage, n)
    n = tonumber(n) or 0
    if n < 1 or type(total_usage) ~= "table" then return end
    total_usage.function_calls = (tonumber(total_usage.function_calls) or 0) + n
    local last = total_usage._last_agent_call
    if type(last) ~= "table" then return end
    if last._flushed then
        table.insert(agent_token_usage_buf, {
            user_id = last.user_id,
            slug = last.slug,
            provider = last.provider or "",
            model = last.model or "",
            prompt_tokens = 0,
            completion_tokens = 0,
            cached_tokens = 0,
            cache_creation_tokens = 0,
            function_calls = n,
            turns = 0,
            created_at = os.time(),
        })
    else
        last.function_calls = (tonumber(last.function_calls) or 0) + n
    end
end

-- Fold one streaming iteration into total_usage.
-- prompt/completion/total_tokens describe the latest API call's window, not
-- cumulative output already included in later prompts (compact threshold + UI %).
-- billed_* / api_calls sum every upstream API call for durable accounting.
-- Optional meta {user_id, slug, provider, model}: enqueue one agent_token_usage row.
function M.accumulate_iter_usage(total_usage, iter_usage, meta)
    local nu = usage_mod.extract(iter_usage)
    total_usage.prompt_tokens = nu.prompt_tokens
    total_usage.completion_tokens = nu.completion_tokens
    total_usage.total_tokens = nu.tokens_used
    total_usage.cached_tokens = nu.cached_tokens
    total_usage.cache_creation_tokens = nu.cache_creation_tokens
    if nu.traffic_type then total_usage.traffic_type = nu.traffic_type end
    local iter_cost = nu.cost
    if iter_cost == nil and type(meta) == "table" then
        iter_cost = model_pricing.cost(meta.provider, meta.model, nu)
        if iter_cost ~= nil then
            iter_usage.cost = iter_cost
            nu.cost = iter_cost
        end
    end
    if iter_cost ~= nil then
        total_usage.cost = (tonumber(total_usage.cost) or 0) + (tonumber(iter_cost) or 0)
    end
    total_usage.billed_prompt_tokens = (total_usage.billed_prompt_tokens or 0) + nu.prompt_tokens
    total_usage.billed_completion_tokens = (total_usage.billed_completion_tokens or 0) + nu.completion_tokens
    total_usage.billed_cached_tokens = (total_usage.billed_cached_tokens or 0) + nu.cached_tokens
    total_usage.billed_cache_creation_tokens = (total_usage.billed_cache_creation_tokens or 0) + nu.cache_creation_tokens
    total_usage.api_calls = (total_usage.api_calls or 0) + 1

    if type(meta) == "table" and meta.user_id and type(meta.slug) == "string" and meta.slug ~= "" then
        local row = {
            user_id = meta.user_id,
            slug = meta.slug,
            provider = meta.provider or "",
            model = meta.model or "",
            prompt_tokens = nu.prompt_tokens or 0,
            completion_tokens = nu.completion_tokens or 0,
            cached_tokens = nu.cached_tokens or 0,
            cache_creation_tokens = nu.cache_creation_tokens or 0,
            function_calls = 0,
            turns = 0,
            created_at = os.time(),
        }
        table.insert(agent_token_usage_buf, row)
        -- Mutable ref so subsequent tool_calls in this iteration attach here.
        total_usage._last_agent_call = row
    end
    return total_usage
end

local loop_started = false

-- Background flush: provider totals, instruction counts, agent detail + summary.
function M.start_loop()
    if loop_started then return end
    loop_started = true
    coroutine.wrap(function()
        while true do
            fan.sleep(5)
            local tbuf = token_usage_buf
            token_usage_buf = {}
            for uid, providers in pairs(tbuf) do
                for provider, models in pairs(providers) do
                    for model, u in pairs(models) do
                        pcall(function()
                            ctxpool:safe(function(ctx)
                                local existing = ctx.token_usage("one", "where user_id=? and provider=? and model=?", uid, provider, model)
                                local calls = tonumber(u.call_count) or 0
                                if existing then
                                    existing.prompt_tokens = existing.prompt_tokens + u.prompt_tokens
                                    existing.completion_tokens = existing.completion_tokens + u.completion_tokens
                                    existing.cached_tokens = existing.cached_tokens + u.cached_tokens
                                    existing.cache_creation_tokens = existing.cache_creation_tokens + u.cache_creation_tokens
                                    existing.call_count = (tonumber(existing.call_count) or 0) + calls
                                    existing.cost = (tonumber(existing.cost) or 0) + (tonumber(u.cost) or 0)
                                    existing:update()
                                else
                                    ctx.token_usage("new", {
                                        user_id = uid, provider = provider, model = model,
                                        prompt_tokens = u.prompt_tokens,
                                        completion_tokens = u.completion_tokens,
                                        cached_tokens = u.cached_tokens,
                                        cache_creation_tokens = u.cache_creation_tokens,
                                        call_count = calls,
                                        cost = tonumber(u.cost) or 0,
                                    })
                                end
                            end)
                        end)
                    end
                end
            end
            local ibuf = instruction_buf
            instruction_buf = {}
            for uid, count in pairs(ibuf) do
                pcall(function()
                    ctxpool:safe(function(ctx)
                        local u = ctx.user("one", "where id=?", uid)
                        if u then
                            u.instruction_count = (u.instruction_count or 0) + count
                            u:update()
                        end
                    end)
                end)
            end
            -- Flush per-call agent usage: detail log + O(1) summary upsert per (user, slug).
            -- Swap buffer first so concurrent turns append to a fresh list; re-queue on failure.
            local abuf = agent_token_usage_buf
            agent_token_usage_buf = {}
            if #abuf > 0 then
                local ok_flush = pcall(function()
                    ctxpool:safe(function(ctx)
                        -- Aggregate this batch by user_id:slug so summary is one upsert per key.
                        local deltas = {}
                        local function delta_key(uid, slug)
                            return tostring(uid) .. "\0" .. tostring(slug)
                        end
                        local function add_delta(row)
                            local pin = tonumber(row.prompt_tokens) or 0
                            local cout = tonumber(row.completion_tokens) or 0
                            local cached = tonumber(row.cached_tokens) or 0
                            local creation = tonumber(row.cache_creation_tokens) or 0
                            local fcalls = tonumber(row.function_calls) or 0
                            local turns = tonumber(row.turns) or 0
                            -- API call = row with token usage (not pure turn / pure FC delta).
                            local is_call = (pin > 0 or cout > 0 or cached > 0 or creation > 0)
                            local k = delta_key(row.user_id, row.slug)
                            local d = deltas[k]
                            if not d then
                                d = {
                                    user_id = row.user_id,
                                    slug = row.slug,
                                    prompt_tokens = 0,
                                    completion_tokens = 0,
                                    cached_tokens = 0,
                                    cache_creation_tokens = 0,
                                    function_calls = 0,
                                    turns = 0,
                                    call_count = 0,
                                    updated_at = 0,
                                }
                                deltas[k] = d
                            end
                            d.prompt_tokens = d.prompt_tokens + pin
                            d.completion_tokens = d.completion_tokens + cout
                            d.cached_tokens = d.cached_tokens + cached
                            d.cache_creation_tokens = d.cache_creation_tokens + creation
                            d.function_calls = d.function_calls + fcalls
                            d.turns = d.turns + turns
                            if is_call then
                                d.call_count = d.call_count + 1
                            end
                            local ts = tonumber(row.created_at) or os.time()
                            if ts > d.updated_at then d.updated_at = ts end
                        end

                        for _, row in ipairs(abuf) do
                            if type(row) == "table" and row.user_id and type(row.slug) == "string" and row.slug ~= "" then
                                local pin = tonumber(row.prompt_tokens) or 0
                                local cout = tonumber(row.completion_tokens) or 0
                                local cached = tonumber(row.cached_tokens) or 0
                                local creation = tonumber(row.cache_creation_tokens) or 0
                                local fcalls = tonumber(row.function_calls) or 0
                                local turns = tonumber(row.turns) or 0
                                local created_at = tonumber(row.created_at) or os.time()
                                ctx.agent_token_usage("new", {
                                    user_id = row.user_id,
                                    slug = row.slug,
                                    provider = row.provider or "",
                                    model = row.model or "",
                                    prompt_tokens = pin,
                                    completion_tokens = cout,
                                    cached_tokens = cached,
                                    cache_creation_tokens = creation,
                                    function_calls = fcalls,
                                    turns = turns,
                                    created_at = created_at,
                                })
                                add_delta({
                                    user_id = row.user_id,
                                    slug = row.slug,
                                    prompt_tokens = pin,
                                    completion_tokens = cout,
                                    cached_tokens = cached,
                                    cache_creation_tokens = creation,
                                    function_calls = fcalls,
                                    turns = turns,
                                    created_at = created_at,
                                })
                                -- Mark so later function_calls attach as a delta row, not lost.
                                row._flushed = true
                            end
                        end

                        for _, d in pairs(deltas) do
                            local existing = ctx.agent_usage_summary("one",
                                "where user_id=? and slug=?", d.user_id, d.slug)
                            if existing then
                                existing.prompt_tokens = (tonumber(existing.prompt_tokens) or 0) + d.prompt_tokens
                                existing.completion_tokens = (tonumber(existing.completion_tokens) or 0) + d.completion_tokens
                                existing.cached_tokens = (tonumber(existing.cached_tokens) or 0) + d.cached_tokens
                                existing.cache_creation_tokens = (tonumber(existing.cache_creation_tokens) or 0) + d.cache_creation_tokens
                                existing.function_calls = (tonumber(existing.function_calls) or 0) + d.function_calls
                                existing.turns = (tonumber(existing.turns) or 0) + d.turns
                                existing.call_count = (tonumber(existing.call_count) or 0) + d.call_count
                                existing.updated_at = d.updated_at > 0 and d.updated_at or os.time()
                                existing:update()
                            else
                                ctx.agent_usage_summary("new", {
                                    user_id = d.user_id,
                                    slug = d.slug,
                                    prompt_tokens = d.prompt_tokens,
                                    completion_tokens = d.completion_tokens,
                                    cached_tokens = d.cached_tokens,
                                    cache_creation_tokens = d.cache_creation_tokens,
                                    function_calls = d.function_calls,
                                    turns = d.turns,
                                    call_count = d.call_count,
                                    updated_at = d.updated_at > 0 and d.updated_at or os.time(),
                                })
                            end
                        end
                    end)
                end)
                if not ok_flush then
                    for _, row in ipairs(abuf) do
                        if type(row) == "table" and not row._flushed then
                            table.insert(agent_token_usage_buf, row)
                        end
                    end
                end
            end
        end
    end)()
end

return M
