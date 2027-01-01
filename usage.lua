-- Token usage normalization. See docs for full background.
--
-- Two provider styles produce semantically different usage payloads:
--   OpenAI: prompt_tokens already includes cached + creation; total = prompt + completion.
--   Anthropic native: prompt_tokens is the *new* (uncached) input; total may be missing or
--                     follow a different convention.
--
-- extract_usage() folds cache back into prompt_tokens so downstream code can treat
-- prompt_tokens as the true total input (including all cache hits and writes), and
-- tokens_used == prompt_tokens + completion_tokens always holds.

local M = {}

function M.extract(usage)
    if not usage then
        return {tokens_used=0, prompt_tokens=0, completion_tokens=0,
                cached_tokens=0, cache_creation_tokens=0}
    end
    local prompt     = usage.prompt_tokens         or 0
    local completion = usage.completion_tokens     or 0
    local total      = usage.total_tokens          or 0
    local cached     = usage.cached_tokens         or 0
    local creation   = usage.cache_creation_tokens or 0
    local reasoning  = usage.reasoning_tokens      or 0
    local reasoning_separate = reasoning > 0 and total > 0
        and total == prompt + completion + reasoning
    if (cached > 0 or creation > 0) then
        local total_includes_prompt = total > 0
            and (total == prompt + completion or reasoning_separate)
        if not total_includes_prompt then
            -- Anthropic-native or unknown style: prompt is "uncached new input",
            -- fold cache reads + writes back into the prompt total. Gemini thinking
            -- responses include reasoning tokens in total_tokens, so that form is
            -- also treated as already including the cache.
            prompt = prompt + cached + creation
        end
        -- OpenAI/Gemini style: prompt already includes cache; leave it alone.
    end
    if reasoning_separate then
        -- Gemini reports candidatesTokenCount separately from thoughtsTokenCount,
        -- whereas OpenAI/Anthropic include reasoning in completion/output tokens
        -- and Gemini bills thoughts at the output rate. Fold reasoning into
        -- completion_tokens so cost, total_tokens, and usage stats stay uniform.
        completion = completion + reasoning
    end
    return {
        tokens_used           = prompt + completion,
        prompt_tokens         = prompt,
        completion_tokens     = completion,
        cached_tokens         = cached,
        cache_creation_tokens = creation,
        reasoning_tokens      = usage.reasoning_tokens,
        traffic_type          = usage.traffic_type,
        cost                  = usage.cost,
    }
end

return M
