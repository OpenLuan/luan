-- Real shared lifecycle regression using harmless local shell fixtures only.
return function()
    local background = require "background_process"
    local base64 = require "base64"
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local uid, slug = 99883, "git-log-fixture"
    local owner = {kind = "git", user_id = uid, slug = slug, tool_call_id = "git-fixture", thread_id = "main"}
    local job = assert(background.start({command = {"/bin/sh", "-c", "printf abcdefgh; printf error >&2"},
        owner = owner, foreground = true, capture_limit = 2, display_command = "git fixture"}))
    local result = assert(background.wait(job))
    check("real Git owner retained", result.owner.kind == "git")
    check("preview cap does not close process", result.status == "completed" and result.truncated and result.stdout == "ab")
    local out = assert(background.read_global_log(job.id, "stdout", 0, 65536))
    check("full spool independent of preview", base64.decode(out.data_b64) == "abcdefgh")
    check("cross slug inaccessible", background.get(uid, "other", job.id) == nil)
    check("metadata excludes output", background.get(uid, slug, job.id, false).stdout == nil)
    local timeout = assert(background.start({command = {"/bin/sh", "-c", "sleep 5"},
        owner = owner, foreground = true, timeout_ms = 100}))
    check("real deadline terminates", background.wait(timeout).timed_out)
    local killed = assert(background.start({command = {"/bin/sh", "-c", "sleep 5"},
        owner = owner, foreground = true}))
    check("cross slug kill denied", background.kill(uid, "other", killed.id) == nil)
    local stopped = assert(background.kill(uid, slug, killed.id, {source = "user_ui", user_id = uid}))
    check("kill provenance retained", stopped.killed and stopped.termination_source == "user_ui")
    -- Read-only Git invocation through the actual authenticated client.
    local client = assert(require("mcp_client_git").connect({cwd = WORKDIR, user_id = uid, slug = slug}))
    local git = assert(client:call_tool("git_status", require("fan.json").object(),
        {tool_call_id = "real-git-status", thread_id = "main"}))
    check("real Git client retains process metadata", git.process_id and git.process.owner.kind == "git")
    check("real Git log scoped and readable", background.get(uid, slug, git.process_id, false).full_log_available)
    client:close()
    print("PASS git_process_real: " .. count .. " checks")
    return true
end
