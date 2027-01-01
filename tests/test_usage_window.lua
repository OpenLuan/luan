-- Latest-call context counters must remain separate from billable turn totals.
return function()
    local flush = require "usage_flush"
    local total = {prompt_tokens = 0, completion_tokens = 0, total_tokens = 0}
    flush.accumulate_iter_usage(total, {
        prompt_tokens = 332000, completion_tokens = 123000,
        total_tokens = 455000, cached_tokens = 332000, cost = 0.1,
    })
    flush.accumulate_iter_usage(total, {
        prompt_tokens = 336000, completion_tokens = 1100,
        total_tokens = 337100, cached_tokens = 332000, cost = 0.2,
    })
    assert(total.prompt_tokens == 336000, "prompt must be the latest API input")
    assert(total.completion_tokens == 1100, "context output must not accumulate")
    assert(total.total_tokens == 337100, "context must not double-count prior output")
    assert(total.cached_tokens == 332000, "cache is included in prompt, not added twice")
    assert(total.billed_prompt_tokens == 668000, "billable input must accumulate")
    assert(total.billed_completion_tokens == 124100, "billable output must accumulate")
    assert(total.billed_cached_tokens == 664000, "billable cache must accumulate")
    assert(total.api_calls == 2, "API call count must accumulate")
    assert(math.abs(total.cost - 0.3) < 1e-12, "billable cost must accumulate")

    -- Copilot AIU is separate from USD pricing; Copilot still uses model pricing.
    local copilot_total = {prompt_tokens = 0, completion_tokens = 0, total_tokens = 0}
    local copilot_iter = {
        prompt_tokens = 9644, completion_tokens = 12, total_tokens = 9656,
        cached_tokens = 9622, cache_creation_tokens = 19,
        raw_stats = {copilot_usage = {total_nano_aiu = 10489500}},
    }
    local copilot_meta = {provider = "copilot", model = "gpt-6-luna"}
    local expected_copilot_cost = require("model_pricing").cost(
        copilot_meta.provider, copilot_meta.model, copilot_iter)
    assert(expected_copilot_cost ~= nil, "Copilot test model price must be configured")
    flush.accumulate_iter_usage(copilot_total, copilot_iter, copilot_meta)
    assert(copilot_iter.cost == expected_copilot_cost,
        "Copilot cost must come from model pricing, not AIU")
    assert(copilot_total.cost == expected_copilot_cost,
        "Copilot aggregate cost must retain model pricing")

    -- Final accounting must consume billed totals, never latest-window counters.
    local original_buffer = flush.get_token_usage_buf()
    flush.set_token_usage_buf({})
    local ok, err = pcall(function()
        flush.track_token_usage(-1, "usage-window-fixture", "test-model", total)
        local billed = flush.get_token_usage_buf()[-1]["usage-window-fixture"]["test-model"]
        assert(billed.prompt_tokens == 668000 and billed.completion_tokens == 124100,
            "final accounting must retain all API calls' billable tokens")
        assert(billed.cached_tokens == 664000 and billed.call_count == 2,
            "final accounting must retain cumulative cache and call counts")
        assert(math.abs(billed.cost - 0.3) < 1e-12, "final accounting must retain cost")
    end)
    flush.set_token_usage_buf(original_buffer)
    assert(ok, err)

    -- A loaded legacy live snapshot must be corrected by the next API call.
    total.completion_tokens = 124100
    flush.accumulate_iter_usage(total, {
        prompt_tokens = 340000, completion_tokens = 0,
        total_tokens = 340000, cached_tokens = 0, cost = 0,
    })
    assert(total.completion_tokens == 0 and total.total_tokens == 340000,
        "legacy cumulative output must not survive a new usage update")
    assert(total.cached_tokens == 0, "stale cache counters must be replaced")
    assert(total.billed_completion_tokens == 124100, "zero output must preserve billing")

    -- Anthropic-style input must still fold cache into the latest window.
    flush.accumulate_iter_usage(total, {
        prompt_tokens = 100, completion_tokens = 20,
        cached_tokens = 1000, cache_creation_tokens = 200, cost = 0,
    })
    assert(total.prompt_tokens == 1300 and total.total_tokens == 1320,
        "Anthropic cache normalization must remain intact")
    assert(total.completion_tokens == 20, "normalized output must remain per-call")

    -- Gemini thinking usage includes reasoning tokens in total_tokens while
    -- prompt_tokens already includes cached input. Do not add the cache twice.
    local usage = require "usage"
    local gemini = usage.extract({
        prompt_tokens = 97005, completion_tokens = 60, total_tokens = 97119,
        cached_tokens = 94664, reasoning_tokens = 54,
    })
    assert(gemini.prompt_tokens == 97005,
        "Gemini thinking prompt must not double-count cached tokens")
    assert(gemini.completion_tokens == 114,
        "Gemini thinking output folds separate reasoning tokens into completion_tokens")
    assert(gemini.tokens_used == 97119,
        "normalized Gemini total preserves upstream prompt + candidates + thoughts")
    assert(gemini.cached_tokens == 94664,
        "Gemini cached token count must be preserved")

    print("PASS latest context window and cumulative billing usage")
    return true
end
