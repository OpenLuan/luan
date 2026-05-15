-- SQLite-only chat history diagnostics must expose an explicit cache shape.

return function()
    local chat_history = require "chat_history"
    local stats = chat_history.stats()
    assert(type(stats) == "table", "chat_history.stats must return a table")
    assert(stats.storage_only == true, "chat history must identify SQLite-only storage")
    assert(stats.size == 0 and stats.max_size == 0, "SQLite-only cache size must be zero")
    assert(stats.bytes_used == 0, "SQLite-only cache bytes must be zero")
    assert(stats.hits == 0 and stats.misses == 0 and stats.evictions == 0,
        "SQLite-only cache counters must be zero")
    assert(stats.note == "SQLite-only", "chat history diagnostic note must be explicit")

    local path = "/tmp/luan-live-usage-" .. tostring(os.time()) .. ".db"
    local ch = chat_history.open(path)
    assert(ch:write_live_usage("fork_a", {prompt_tokens = 11}), "fork_a usage write failed")
    assert(ch:write_live_usage("fork_b", {prompt_tokens = 22}), "fork_b usage write failed")
    assert(ch:read_live_usage("fork_a").prompt_tokens == 11, "fork_a usage read failed")
    assert(ch:read_live_usage("fork_b").prompt_tokens == 22, "fork_b usage read failed")
    assert(ch:delete_thread("fork_a"), "fork_a delete failed")
    assert(ch:read_live_usage("fork_a") == nil, "deleted fork usage was retained")
    assert(ch:read_live_usage("fork_b").prompt_tokens == 22, "other fork usage was deleted")
    ch:release()
    os.remove(path)
    os.remove(path:gsub("%.db$", "_cache"))

    print("PASS chat_history SQLite-only diagnostics and per-thread live usage")
    return true
end
