-- agent_compact.lua: conversation compact + tool-call repair (split from handle/api.lua).
-- Wire deps after load (see handle/api.lua):
--   M._call_ai_api_streaming, M._normalize_thread_id, M._stream_history_packets,
--   M._broadcast_event, M._broadcast_ws_agent_event,
--   M._build_system_prompt (slug), M._ws_build_system_prompt (workspace).
-- Before replace_all, archive the thread JSON under conversations_history/ (same layout
-- as Clear/Delete) so mid/pre-turn/manual compact does not lose full history.

local json = require "fan.json"
local lfs = require "lfs"
local utils = require "fan.utils"

local M = {}
local STREAM_INCOMPLETE_PREFIX = "__stream_incomplete__:"

-- Compact prompt intentionally omits durable memory / session todos — those are
-- re-injected into the next system prompt and must not inflate compact context.
M.PROMPT = [=[Summarize this conversation for continuity. A developer with access to the codebase should be able to continue work from this summary alone.

## Format

1. Current Work (most important — what was being worked on RIGHT BEFORE this summary):
   - Exact task and status (in progress / blocked / done)
   - Files being modified and why
   - Where you left off (specific enough to resume without re-reading code)

2. Key Decisions & Constraints:
   - User-stated rules or constraints (preserve verbatim, e.g. "do not modify X", "always use Y")
   - Architecture/design choices made and why

3. Completed Work (brief, reverse chronological):
   - What was done, one line per item
   - Include file paths modified (no content)

4. Errors & Fixes:
   - Errors encountered and how they were resolved
   - User corrections (things the user told you to do differently)

5. Pending Tasks:
   - Bullet list of explicitly requested but not yet completed work

## Rules
- Output in the user's language.
- Do NOT include file contents, code snippets, or API response bodies.
- Do NOT include tool call details or intermediate exploration steps.
- DO preserve exact file paths, function names, and config keys mentioned.
- DO quote user instructions/constraints verbatim when they restrict future behavior.
- Do NOT restate durable agent memory (preferences, constraints, standing facts). Memory is re-injected after compact; only summarize conversation-specific progress not already covered by memory.
- Do NOT restate the session todo list (ids/status/titles). Todos are re-injected after compact; only summarize progress not already on the board.]=]

-- Compact output must leave room for the input prompt and a small safety margin.
-- Keep this separate from the normal chat max-output setting, which may default to
-- a provider maximum such as 128000 and can overflow the model context during compact.
M.DEFAULT_TOKEN_BUDGET = 4096
M.COMPACT_OUTPUT_RATIO = 0.08
M.COMPACT_OUTPUT_CAP = 16384
M.COMPACT_SAFETY_RATIO = 0.01
M.COMPACT_SAFETY_FLOOR = 1024

function M.compact_output_tokens(context_length)
    local ctx = tonumber(context_length)
    if ctx and ctx > 0 then
        local max_tokens = math.floor(ctx * M.COMPACT_OUTPUT_RATIO)
        if max_tokens > M.COMPACT_OUTPUT_CAP then max_tokens = M.COMPACT_OUTPUT_CAP end
        if max_tokens < 1 then max_tokens = 1 end
        return max_tokens
    end
    return M.DEFAULT_TOKEN_BUDGET
end

function M.compact_safety_tokens(context_length)
    local ctx = tonumber(context_length)
    if not ctx or ctx <= 0 then return M.COMPACT_SAFETY_FLOOR end
    local margin = math.floor(ctx * M.COMPACT_SAFETY_RATIO)
    if margin < M.COMPACT_SAFETY_FLOOR then margin = M.COMPACT_SAFETY_FLOOR end
    return margin
end

function M.auto_compact_threshold(context_length, request_output_tokens)
    local ctx = tonumber(context_length)
    if not ctx or ctx <= 0 then return nil end
    -- Compact output and the next normal response use separate requests. Reserve
    -- the larger output budget rather than double-counting both in one window.
    local output_reserve = M.compact_output_tokens(ctx)
    local request_budget = tonumber(request_output_tokens)
    if request_budget and request_budget > output_reserve then
        output_reserve = math.floor(request_budget)
    end
    local threshold = ctx - output_reserve - M.compact_safety_tokens(ctx)
    if threshold < 1 then threshold = 1 end
    return threshold
end

function M.token_budget_suffix(context_length, budget)
    local ctx = tonumber(context_length)
    local max_tokens = tonumber(budget) or M.compact_output_tokens(ctx)
    if max_tokens < 1 then max_tokens = 1 end
    if ctx and ctx > 0 then
        return string.format(
            "\n\nToken budget: max %d tokens (compact output budget for %d context). Compress aggressively to fit.",
            max_tokens, ctx
        )
    end
    return string.format(
        "\n\nToken budget: max %d tokens. Compress aggressively to fit.",
        max_tokens
    )
end

-- Drop historical tool_calls / tool results before the last user message.
-- Keep the current turn intact (from last user through trailing assistant/tool
-- messages) so mid-loop progress is still visible to the compact model.
-- Returns (stripped_messages, changed).
function M.strip_tools_before_last_user(messages)
    local last_user = 0
    for i = #messages, 1, -1 do
        local m = messages[i]
        if m and m.role == "user" then
            last_user = i
            break
        end
    end
    -- No user message: treat entire list as history and strip tools.
    if last_user == 0 then last_user = #messages + 1 end

    local out = {}
    local changed = false
    for i, msg in ipairs(messages) do
        if i >= last_user then
            table.insert(out, msg)
        elseif msg.role == "tool" then
            changed = true
        elseif msg.role == "assistant" and msg.tool_calls then
            changed = true
            local content = msg.content
            if type(content) == "string" and content:match("%S") then
                local kept = { role = "assistant", content = content }
                if msg.reasoning then kept.reasoning = msg.reasoning end
                table.insert(out, kept)
            end
            -- tool-only assistant turns (no prose) are dropped
        else
            table.insert(out, msg)
        end
    end
    return out, changed
end

local function assistant_has_content(msg)
    if type(msg) ~= "table" or msg.role ~= "assistant" then return false end
    if type(msg.content) == "string" then return msg.content ~= "" end
    if type(msg.content) == "table" then return #msg.content > 0 end
    return false
end

-- Ensure every assistant tool_calls message is immediately followed by matching
-- tool result messages; fill any missing ones with interrupted placeholders.
function M.repair_interrupted_tool_calls(msgs)
    if not msgs or #msgs == 0 then return msgs end

    local fixed = {}
    local i = 1
    while i <= #msgs do
        local msg = msgs[i]

        if msg.role == "assistant" and msg.tool_calls and #msg.tool_calls > 0 then
            table.insert(fixed, msg)

            local expected = {}
            local order = {}
            for _, tc in ipairs(msg.tool_calls) do
                if tc.id then
                    expected[tc.id] = false
                    table.insert(order, tc.id)
                end
            end

            local j = i + 1
            while j <= #msgs and msgs[j].role == "tool" do
                local tmsg = msgs[j]
                local tc_id = tmsg.tool_call_id
                if tc_id and expected[tc_id] == false then
                    expected[tc_id] = true
                    table.insert(fixed, tmsg)
                end
                j = j + 1
            end

            for _, tc_id in ipairs(order) do
                if expected[tc_id] == false then
                    table.insert(fixed, {
                        role = "tool",
                        tool_call_id = tc_id,
                        content = json.encode({error = "interrupted: tool call was not completed"})
                    })
                end
            end

            i = j
        elseif msg.role == "tool" then
            -- Drop orphan tool messages that are not directly tied to preceding tool_calls.
            i = i + 1
        else
            table.insert(fixed, msg)
            i = i + 1
        end
    end

    return fixed
end

-- Server-generated assistant error rows ("[Error] ..." / "Error: ...").
-- agent_runtime.lua no longer persists errors (they are live-event only), but
-- durable histories written by older builds may still carry them. Left in place
-- they end history on an assistant turn — which strict providers such as
-- Anthropic reject as unsupported prefill — so callers strip them before a
-- request. Only server shapes match; a normal reply that merely quotes an error
-- is not affected (it would not start with the prefix and/or would carry text).
function M.is_assistant_error_row(m)
    if type(m) ~= "table" or m.role ~= "assistant" then return false end
    if type(m.tool_calls) == "table" and #m.tool_calls > 0 then return false end
    local c = type(m.content) == "string" and m.content or ""
    if c == "" and type(m.content) == "table" then
        for _, b in ipairs(m.content) do
            if type(b) == "table" and b.type == "text"
                and type(b.text) == "string" and b.text:match("%S") then
                c = b.text
                break
            end
        end
    end
    local t = c:match("^%s*(.-)%s*$") or ""
    return t:match("^%[Error%]") ~= nil or t:match("^Error:") ~= nil
end

-- Drop every assistant error row (not only trailing ones): a failed turn can be
-- followed by another user turn, so the poison row may sit anywhere in history.
-- Returns (filtered, changed); the input table is left untouched.
function M.strip_assistant_error_rows(msgs)
    if type(msgs) ~= "table" or #msgs == 0 then return msgs, false end
    local out = {}
    local changed = false
    for _, m in ipairs(msgs) do
        if M.is_assistant_error_row(m) then
            changed = true
        else
            table.insert(out, m)
        end
    end
    if not changed then return msgs, false end
    return out, true
end

-- Filter + repair a chat-history array before sending to the model.
-- Mirrors the sanity pass in api_agent_chat.lua's main handler:
--   * Track pending tool_call ids from the last assistant tool_calls;
--   * Drop orphan tool messages (tc_id not in current pending set, or dup);
--   * Merge a naked assistant content row into the following assistant
--     tool_calls row (streamed rows can land as two separate persist calls);
--   * Reset the pending set on any non-assistant / non-tool row;
--   * Finally run repair_interrupted_tool_calls to fill missing tool rows
--     with an "interrupted" placeholder and drop any leftover orphan tools.
-- Callers (like via_chat) that load raw history from load_for_ai should run
-- this to avoid feeding malformed tool_call/tool pairs to the LLM.
function M.filter_and_repair_history_messages(msgs)
    if type(msgs) ~= "table" or #msgs == 0 then return msgs end
    local out = {}
    local pending_tc_ids = {}
    local seen_tc_ids = {}
    for _, msg in ipairs(msgs) do
        if type(msg) ~= "table" then
            -- skip
        elseif msg.role == "assistant" and msg.tool_calls then
            pending_tc_ids = {}
            seen_tc_ids = {}
            for _, tc in ipairs(msg.tool_calls) do
                if tc.id then pending_tc_ids[tc.id] = true end
            end
            local prev = out[#out]
            if prev and prev.role == "assistant" and not prev.tool_calls and prev.content then
                prev.tool_calls = msg.tool_calls
                if msg.reasoning and not prev.reasoning then
                    prev.reasoning = msg.reasoning
                end
                if msg.reasoning_opaque and not prev.reasoning_opaque then
                    prev.reasoning_opaque = msg.reasoning_opaque
                end
            else
                table.insert(out, msg)
            end
        elseif msg.role == "tool" then
            local tc_id = msg.tool_call_id
            if tc_id and pending_tc_ids[tc_id] and not seen_tc_ids[tc_id] then
                seen_tc_ids[tc_id] = true
                table.insert(out, msg)
            end
            -- else: orphan tool row, drop silently
        elseif msg.role == "assistant" and not assistant_has_content(msg)
            and (type(msg.tool_calls) ~= "table" or #msg.tool_calls == 0) then
            -- Strict providers reject empty assistant messages. This also removes
            -- stale rows left by interrupted streaming turns.
            pending_tc_ids = {}
            seen_tc_ids = {}
        else
            pending_tc_ids = {}
            seen_tc_ids = {}
            table.insert(out, msg)
        end
    end
    return M.repair_interrupted_tool_calls(out)
end

local function call_ai(config, messages, tools, send_event, is_stopped)
    local fn = M._call_ai_api_streaming
    if type(fn) ~= "function" then
        return nil
    end
    return fn(config, messages, tools, send_event, is_stopped)
end

local function normalize_thread_id(tid)
    local fn = M._normalize_thread_id
    if type(fn) == "function" then
        return fn(tid)
    end
    if tid == nil or tid == "" then return "main" end
    return tostring(tid)
end

-- Archive thread chat JSON under {workspace}/conversations_history/ before compact
-- wipes durable rows. Same directory as Clear/Delete; filename prefix compact_.
-- Returns relative path on success, or nil plus an error on failure.
function M.archive_before_replace(ch, thread_id, opts)
    opts = opts or {}
    if not ch or type(ch.build_json_array) ~= "function" then
        return nil, "chat db unavailable"
    end
    local tid = normalize_thread_id(thread_id)
    local n = 0
    if type(ch.count) == "function" then
        n = tonumber(ch:count(tid)) or 0
    end
    if n <= 0 then return nil, nil end

    local base = opts.workspace_base
    if type(base) ~= "string" or base == "" then
        local uid, slug = opts.user_id, opts.slug
        if not uid then return nil, "workspace user is required" end
        local ok_at, agent_tools = pcall(require, "agent_tools")
        if not ok_at or type(agent_tools) ~= "table"
            or type(agent_tools.workspace_base) ~= "function" then
            return nil, "workspace base unavailable"
        end
        -- WA / missing slug → user workspace root (same as __workspace_agent__).
        if type(slug) ~= "string" or slug == "" then
            slug = "__workspace_agent__"
        end
        base = agent_tools.workspace_base(uid, slug)
    end
    if type(base) ~= "string" or base == "" then return nil, "workspace base unavailable" end

    local ok_raw, raw = pcall(ch.build_json_array, ch, tid)
    if not ok_raw or type(raw) ~= "string" then return nil, "failed to read current conversation" end
    if raw == "" or raw == "[]" then return nil, nil end

    local archive_dir = base .. "/conversations_history"
    local mkdir_ok, mkdir_result = pcall(lfs.mkdir, archive_dir)
    local dir_attr = lfs.attributes(archive_dir)
    if (not mkdir_ok or mkdir_result == false)
        and not (dir_attr and dir_attr.mode == "directory") then
        return nil, "failed to create conversation history directory"
    end
    local suffix = (tid ~= "main") and ("_" .. tid) or ""
    local stem = "compact_" .. os.date("%Y%m%d_%H%M%S") .. suffix
    local filename = stem .. ".json"
    local n = 1
    while lfs.attributes(archive_dir .. "/" .. filename) do
        filename = stem .. "_" .. tostring(n) .. ".json"
        n = n + 1
    end
    local path = archive_dir .. "/" .. filename
    local af = io.open(path, "w")
    if not af then
        print("[chat] compact archive open failed: " .. path)
        return nil, "failed to archive current conversation"
    end
    local ok_w, werr = pcall(function()
        local wrote, write_err = af:write(raw)
        if not wrote then error(write_err or "write failed") end
        local closed, close_err = af:close()
        if closed == false then error(close_err or "close failed") end
    end)
    if not ok_w then
        pcall(function() af:close() end)
        print("[chat] compact archive write failed: " .. tostring(werr))
        return nil, "failed to archive current conversation: " .. tostring(werr)
    end
    local rel = "conversations_history/" .. filename
    print(string.format(
        "[chat] compact archived thread=%s path=%s rows≈%s",
        tostring(tid), rel, tostring(n)
    ))
    return rel
end

-- Hydrate path-image parts exactly like agent_runtime does for normal turns.
-- Without this the compact request serializes images as "[image: path]"
-- placeholders, diverging from the previous request's prefix and breaking
-- provider prompt-cache reuse from that message onward.
local function hydrate_for_ai(messages, media_ctx)
    if type(media_ctx) ~= "table" or not media_ctx.user_id then return messages end
    local ok_ms, media_store = pcall(require, "media_store")
    if not ok_ms or type(media_store) ~= "table" or type(media_store.hydrate_messages) ~= "function" then
        return messages
    end
    local ok_h, hydrated = pcall(media_store.hydrate_messages, messages, media_ctx.user_id, media_ctx.slug)
    if ok_h and type(hydrated) == "table" then return hydrated end
    return messages
end
M._hydrate_for_ai = hydrate_for_ai

function M.call_once(messages, config, send_event, token_limit, tools, is_stopped, media_ctx)
    local compact_msgs = {}
    for _, msg in ipairs(messages) do
        table.insert(compact_msgs, msg)
    end
    table.insert(compact_msgs, { role = "user", content = M.PROMPT .. token_limit })
    compact_msgs = hydrate_for_ai(compact_msgs, media_ctx)

    if send_event then send_event({ type = "thinking" }) end
    -- The first attempt keeps the normal system/tools prefix so the provider can
    -- reuse the preceding conversation cache. Recovery retries may pass nil tools.
    local request_t0 = utils.gettime()
    local msg, err, finish, usage = call_ai(config, compact_msgs, tools, send_event, is_stopped)
    local duration_ms = math.floor((utils.gettime() - request_t0) * 1000 + 0.5)
    if not msg or not msg.content then return nil, err, finish, usage, duration_ms end
    return { { role = "assistant", content = msg.content } }, nil, finish, usage, duration_ms
end

-- Compact a messages array in-place and persist to DB.
-- Used both for end-of-turn and mid-loop compaction.
-- Returns compacted messages array, compact-call usage, request duration_ms, or nil on failure.
--
-- On first failure: strip historical tool_calls/results (before last user only),
-- keep the current turn's tools, and retry once.
--
-- opts.continue = true  → mid-loop: emit done with final=false so the UI keeps
--                         the stop button (session is still running).
-- opts.continue omitted → final compact (legacy/end-of-turn): final=true.
-- Archives durable history under conversations_history/ before replace_all.
function M.do_compact(messages, ch, config, send_event, opts)
    opts = opts or {}
    local ctx_len = config and config.ai_context_length
    local compact_config = {}
    for k, v in pairs(config or {}) do compact_config[k] = v end
    compact_config.ai_max_tokens = M.compact_output_tokens(ctx_len)
    local token_limit = M.token_budget_suffix(ctx_len, compact_config.ai_max_tokens)
    local is_stopped = opts.is_stopped

    -- First attempt deliberately preserves the normal system/tools prefix so a
    -- large preceding conversation can reuse provider prompt cache.
    local media_ctx = { user_id = opts.user_id, slug = opts.slug }
    local compacted, compact_err, compact_finish, compact_usage, compact_duration_ms = M.call_once(
        messages, compact_config, send_event, token_limit, opts.tools, is_stopped, media_ctx)
    if not compacted and not (type(compact_err) == "string"
        and compact_err:sub(1, #STREAM_INCOMPLETE_PREFIX) == STREAM_INCOMPLETE_PREFIX)
        and compact_err ~= "stopped" then
        local stripped, changed = M.strip_tools_before_last_user(messages)
        if changed then
            print("[chat] compact failed; retry after stripping historical tool calls/results")
            -- Recovery is allowed to sacrifice cache reuse: the history was
            -- structurally repaired and no longer matches the previous prefix.
            compacted, compact_err, compact_finish, compact_usage, compact_duration_ms = M.call_once(
                stripped, compact_config, send_event, token_limit, nil, is_stopped, media_ctx)
        end
    end
    if not compacted then return nil, compact_err end

    local compact_tid = normalize_thread_id(opts.thread_id)
    -- Snapshot full thread before wipe (mid-loop / pre-turn / auto_history).
    local _, archive_err = M.archive_before_replace(ch, compact_tid, opts)
    if archive_err then
        print("[chat] compact aborted: " .. tostring(archive_err))
        return nil
    end
    if ch then ch:replace_all(compacted, compact_tid) end
    -- Drop stream chunks from the compact AI call before re-streaming durable rows.
    -- Otherwise a mid-compact reconnect replays thinking_content on top of the summary.
    if opts.session and type(opts.session.event_buffer) == "table" then
        opts.session.event_buffer = {}
    end
    if send_event then
        -- final=false: mid-loop compact; client must NOT treat as turn end.
        -- History was rewritten: re-stream durable rows so UI matches SQLite.
        local is_continue = opts["continue"] == true
        -- Mid-loop compact keeps the turn running: envelope.active must reflect
        -- that so the client's history_begin/history_end handlers do NOT clear
        -- isChatSender / replaying. Otherwise a following pending_tool event on
        -- the same site bus is dropped by the (replaying || !isChatSender) gate
        -- and the server-side wait times out after 30s. Non-continue compact
        -- (pre-turn / auto_history) legitimately ends the interactive window
        -- and stays active=false.
        local hist_envelope = { compact = true, thread_id = compact_tid, active = is_continue or nil }
        local stream_history_packets = M._stream_history_packets
        local broadcast_event = M._broadcast_event
        local broadcast_ws_agent_event = M._broadcast_ws_agent_event
        local uid, slug = opts.user_id, opts.slug
        local is_slug_bus = uid and slug and slug ~= "" and slug ~= "__workspace_agent__"
        if ch and type(stream_history_packets) == "function" then
            if is_slug_bus then
                stream_history_packets(ch, hist_envelope, function(line)
                    if type(broadcast_event) == "function" then
                        broadcast_event(uid, slug, line)
                    end
                end, compact_tid)
            elseif uid then
                stream_history_packets(ch, { compact = true, active = is_continue or nil }, function(line)
                    if type(broadcast_ws_agent_event) == "function" then
                        broadcast_ws_agent_event(uid, line)
                    end
                end)
            end
        end
        -- Mid-loop compact re-broadcasts history_begin → messages → history_end.
        -- Client sets `replaying = true` on history_begin(active) and only clears
        -- it on `replay_end` (or turn done). Non-mid caller paths that broadcast
        -- history rely on SSE endpoint's own replay_end. For mid-compact the
        -- broadcast is standalone, so we must emit replay_end ourselves — else
        -- the next pending_tool event is dropped by the `replaying` gate.
        if is_continue then
            local replay_end_line = "data: " .. json.encode({
                type = "replay_end", thread_id = compact_tid,
            }) .. "\n\n"
            if is_slug_bus and type(broadcast_event) == "function" then
                broadcast_event(uid, slug, replay_end_line)
            elseif uid and type(broadcast_ws_agent_event) == "function" then
                broadcast_ws_agent_event(uid, replay_end_line)
            end
        end
        send_event({
            type = "done",
            compact = true,
            final = not is_continue,
            ["continue"] = is_continue and true or nil,
            last_id = ch and ch.last_id and ch:last_id(compact_tid) or nil,
            thread_id = compact_tid,
        })
    end
    return compacted, compact_usage, compact_duration_ms
end

-- Mid-loop compact: compact the current messages and rebuild for continuation.
-- Returns new messages array with [system, summary, continue user msg], or nil if compact fails.
-- mem_opts: {user_id, slug?, scope?, site_name?, language?, thread_id?} — used to rebuild system
-- (memory + todos re-injected there, not into the compact prompt).
function M.mid_loop(messages, ch, config, send_event, system_prompt, mem_opts)
    mem_opts = mem_opts or {}
    local compact_tid = normalize_thread_id(mem_opts.thread_id)
    local compacted, compact_usage, compact_duration_ms = M.do_compact(messages, ch, config, send_event, {
        ["continue"] = true,
        session = mem_opts.session,
        user_id = mem_opts.user_id,
        slug = mem_opts.slug,
        scope = mem_opts.scope,
        thread_id = compact_tid,
        tools = mem_opts.tools,
        is_stopped = mem_opts.is_stopped,
    })
    if not compacted then return nil, compact_usage end

    local sys = system_prompt
    local ctx_len = config and config.ai_context_length
    local is_ws = mem_opts.scope == "workspace" or mem_opts.scope == "ws"
    if mem_opts.user_id then
        local ok_sp, rebuilt
        if is_ws then
            local ws_build = M._ws_build_system_prompt
            if type(ws_build) == "function" then
                ok_sp, rebuilt = pcall(
                    ws_build,
                    mem_opts.language,
                    mem_opts.user_id,
                    ctx_len
                )
            end
            if ok_sp and type(rebuilt) == "string" then
                local ok_imc, im_core = pcall(require, "im_core")
                if ok_imc and im_core and type(im_core.append_im_capability) == "function" then
                    rebuilt = select(1,
                        im_core.append_im_capability(rebuilt, mem_opts.user_id, compact_tid))
                end
            end
        elseif mem_opts.slug then
            local build_sp = M._build_system_prompt
            if type(build_sp) == "function" then
                local site_name = mem_opts.site_name
                if type(site_name) ~= "string" or site_name == "" then
                    site_name = mem_opts.slug
                end
                ok_sp, rebuilt = pcall(
                    build_sp,
                    site_name,
                    mem_opts.slug,
                    mem_opts.language,
                    mem_opts.user_id,
                    ctx_len,
                    compact_tid
                )
            end
        end
        if ok_sp and type(rebuilt) == "string" and rebuilt ~= "" then
            sys = rebuilt
        end
    end

    -- Rebuild messages: system + compacted summary + continue instruction
    local new_messages = {}
    if sys then
        table.insert(new_messages, {role = "system", content = sys})
    end
    table.insert(new_messages, compacted[1])  -- assistant summary
    local continue_msg = "Continue with the pending task described above. Pick up where you left off."
    if not is_ws then
        -- Site agent: current task is re-injected into system.
        continue_msg = "Continue with the pending task. Prefer the Current Task in the system prompt; update the board with `todo action=\"update\"`, and on complete continue `next`."
    end
    table.insert(new_messages, { role = "user", content = continue_msg })
    return new_messages, compact_usage, compact_duration_ms
end

-- Legacy wrapper: compact DB history at end of turn (old behavior for backward compat)
function M.auto_history(ch, config, send_event, mem_opts)
    local ctx_len = config.ai_context_length
    if not ctx_len or ctx_len <= 0 then return end

    local hist = ch:load_for_ai()
    if #hist < 3 then return end

    local messages = {}
    for _, msg in ipairs(hist) do
        table.insert(messages, msg)
    end

    M.do_compact(messages, ch, config, send_event, mem_opts)
end

return M
