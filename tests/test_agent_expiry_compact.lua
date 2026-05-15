return function()
    local compact = require "agent_compact"
    local expiry = require "agent_expiry_compact"

    assert(expiry._expiry_seconds({}) == 300)
    assert(expiry._expiry_seconds({ai_request_options = {prompt_cache_ttl = 91}}) == 91)
    assert(expiry._expiry_seconds({ai_prompt_cache_ttl = 42}) == 42)
    assert(expiry._expiry_seconds({ai_request_options = {prompt_cache_ttl = 0}}) == 0)
    assert(not expiry._auto_compact_context_eligible(99999))
    assert(expiry._auto_compact_context_eligible(100000))
    assert(not expiry._auto_compact_context_eligible(nil))
    local threshold = compact.auto_compact_threshold(100000, 4096)
    assert(threshold == 90976, "expiry threshold must reserve the larger output budget without double-counting")

    local compact_calls = 0
    local compact_args
    local allow_run = true
    expiry.configure({
        should_run = function() return allow_run end,
        compact = function(user_id, slug, thread_id, config, usage)
            compact_calls = compact_calls + 1
            compact_args = {user_id, slug, thread_id, config, usage}
        end,
    })

    local ok = expiry.schedule("expiry-user", "expiry-site", "main", {
        ai_prompt_cache_ttl = 2,
        ai_context_length = 100000,
        ai_max_tokens = 4096,
    }, {prompt_tokens = 90976})
    assert(ok == true)
    assert(compact_calls == 1, "eligible expiry schedule must invoke compact")
    assert(compact_args[1] == "expiry-user" and compact_args[2] == "expiry-site"
        and compact_args[3] == "main")
    assert(compact_args[5].prompt_tokens == 90976)
    assert(expiry._pending_count() == 0, "completed expiry schedule must be cleared")

    local before = compact_calls
    expiry.schedule("expiry-user", "low-tokens", "main", {
        ai_prompt_cache_ttl = 2,
        ai_context_length = 100000,
        ai_max_tokens = 4096,
    }, {prompt_tokens = 90975})
    assert(compact_calls == before, "below threshold must not invoke compact")

    expiry.schedule("expiry-user", "small-context", "main", {
        ai_prompt_cache_ttl = 2,
        ai_context_length = 99999,
        ai_max_tokens = 4096,
    }, {prompt_tokens = 99999})
    assert(compact_calls == before, "small context must not invoke compact")

    allow_run = false
    expiry.schedule("expiry-user", "blocked", "main", {
        ai_prompt_cache_ttl = 2,
        ai_context_length = 100000,
        ai_max_tokens = 4096,
    }, {prompt_tokens = 99999})
    assert(compact_calls == before, "should_run=false must skip compact")

    allow_run = true
    expiry.schedule("expiry-user", "no-expiry", "main", {
        ai_prompt_cache_ttl = 0,
        ai_context_length = 100000,
        ai_max_tokens = 4096,
    }, {prompt_tokens = 99999})
    assert(compact_calls == before, "TTL zero must disable expiry compact")
    assert(expiry._pending_count() == 0, "TTL zero must not leave a pending schedule")

    expiry.configure({})
    print("PASS agent expiry compact scheduling, TTL, threshold, and guards")
    return true
end
