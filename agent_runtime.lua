-- agent_runtime.lua — Shared agent turn loop for site (slug) and workspace agents.
--
-- Goal: one implementation of the AI↔tools iteration so WA / slug / dispatch do not
-- drift independently. Callers supply profile hooks (tools, execute, persist, compact).
--
-- Does NOT own HTTP/SSE endpoints, system prompts, or tool schemas — those stay in
-- handle/api.lua, workspace_agent.lua, agent_tools.lua.

local json = require "fan.json"
local fan = require "fan"
local utils = require "fan.utils"
local agent_tools = require "agent_tools"
local AgentCompact = require "agent_compact"
local media_store = require "media_store"
local usage_mod = require "usage"

local STREAM_INCOMPLETE_PREFIX = "__stream_incomplete__:"

-- Fold Anthropic-style raw iter_usage (prompt_tokens = uncached fresh input) into
-- OpenAI-style usage (prompt_tokens includes cache reads + creation) BEFORE it is
-- stored on a history_msg. The chat UI reads history_msg.usage directly per
-- assistant row and would otherwise show tiny ↑ values (e.g. "↑6") while the
-- header badge -- fed by usage_flush.accumulate_iter_usage -- shows the folded
-- total. This helper keeps provider extras (reasoning_tokens, raw_stats, ...)
-- intact and only overwrites the five normalized token counters.
local function fold_history_usage(iter_usage)
    if not iter_usage then return nil end
    local folded = usage_mod.extract(iter_usage)
    local merged = {}
    for k, v in pairs(iter_usage) do merged[k] = v end
    merged.prompt_tokens         = folded.prompt_tokens
    merged.completion_tokens     = folded.completion_tokens
    merged.cached_tokens         = folded.cached_tokens
    merged.cache_creation_tokens = folded.cache_creation_tokens
    -- Anthropic-native adapters intentionally omit total_tokens so extract() can
    -- detect and fold; restore it here so the chat info popover's "total" row
    -- has a real number instead of blank/0.
    merged.total_tokens          = folded.tokens_used
    return merged
end

local M = {}

local function default_should_compact(total_usage, config, messages)
    -- Leave room for compact output, the next normal response, and safety margin.
    local ctx_len = config and config.ai_context_length
    if ctx_len and ctx_len > 0 then
        local prompt = total_usage and total_usage.prompt_tokens or 0
        local request_output_tokens = tonumber(config.ai_max_tokens) or 128000
        local threshold = AgentCompact.auto_compact_threshold(ctx_len, request_output_tokens)
        if threshold and prompt >= threshold then return true end
    end
    -- Item cap: some providers reject > N messages ("messages exceeds N items").
    -- Compact at 90% of the cap so the next iteration's tool_calls/tool pair
    -- still fits under it.
    local max_items = config and tonumber(config.ai_max_items)
    if max_items and max_items > 0 and type(messages) == "table"
       and #messages >= math.floor(max_items * 0.9) then
        return true
    end
    return false
end

-- Decode tool arguments; bare {} is invalid for some json paths — keep plain table.
local function decode_tool_args(tool_args_str)
    local args_ok, tool_args = pcall(json.decode, tool_args_str or "{}")
    if not args_ok or type(tool_args) ~= "table" then
        return {}
    end
    return tool_args
end

local function tool_map_from(tools)
    local map = {}
    if type(tools) ~= "table" then return map end
    for _, t in ipairs(tools) do
        local fn = type(t) == "table" and t["function"] or nil
        if type(fn) == "table" and type(fn.name) == "string" and fn.name ~= "" then
            map[fn.name] = fn.parameters or {}
        end
    end
    return map
end

local function value_matches_schema(v, schema)
    if type(schema) ~= "table" then return true end
    local st = schema.type
    if st == "string" then return type(v) == "string" end
    if st == "boolean" then return type(v) == "boolean" end
    if st == "number" then return type(v) == "number" end
    if st == "integer" then return type(v) == "number" and math.floor(v) == v end
    if st == "object" or st == "array" then return type(v) == "table" end
    return true
end

local function validate_args_against_schema(args, schema)
    if type(args) ~= "table" then return false end
    if type(schema) ~= "table" then return true end
    if type(schema.required) == "table" then
        for _, k in ipairs(schema.required) do
            if args[k] == nil then return false end
        end
    end
    local props = schema.properties
    if type(props) == "table" then
        for k, v in pairs(args) do
            if props[k] and not value_matches_schema(v, props[k]) then
                return false
            end
        end
    end
    return true
end

local function validate_tool_call(tc, tool_map, allow_unknown)
    if type(tc) ~= "table" then return false end
    local fn = tc["function"]
    if type(fn) ~= "table" or type(fn.name) ~= "string" or fn.name == "" then return false end
    local schema = tool_map and tool_map[fn.name]
    if schema == nil and not allow_unknown then return false end
    if type(fn.arguments) ~= "string" or fn.arguments == "" then fn.arguments = "{}" end
    local ok, args = pcall(json.decode, fn.arguments)
    if not ok or type(args) ~= "table" then return false end
    if schema == nil then return true end
    return validate_args_against_schema(args, schema)
end

-- Detect high-confidence model/tool protocol leakage inside writable content.
-- This is intentionally field-scoped: ordinary text may legitimately mention
-- "assistant to=...", but source/document content containing a serialized tool
-- transcript should require an explicit user confirmation before execution.
local SUSPICIOUS_CONTENT_FIELDS = {
    edit_file = {old_content = true, new_content = true},
    create_file = {content = true},
    write_file = {content = true},
}

local function suspicious_tool_call(tool_name, args)
    local fields = SUSPICIOUS_CONTENT_FIELDS[tool_name]
    if not fields or type(args) ~= "table" then return nil end
    for field, _ in pairs(fields) do
        local value = args[field]
        if type(value) == "string" then
            local lower = value:lower()
            if lower:find("assistant to=functions.", 1, true)
                or lower:find("assistant to=functions", 1, true)
                or (lower:find("need proper tool", 1, true)
                    and lower:find("functions.", 1, true)) then
                return field
            end
        end
    end
    return nil
end

local function think_ranges(content)
    local ranges = {}
    if type(content) ~= "string" then return ranges end
    local lower = content:lower()
    local pos = 1
    while true do
        local s, e, tag = lower:find("<([%w_:%-]*think[%w_:%-]*)[^>]*>", pos)
        if not s then break end
        local close_tag = "</" .. tag .. ">"
        local cs, ce = lower:find(close_tag, e + 1, true)
        if cs then
            ranges[#ranges + 1] = {s = s, e = ce}
            pos = ce + 1
        else
            ranges[#ranges + 1] = {s = s, e = #content}
            break
        end
    end
    return ranges
end

local function in_ranges(pos, ranges)
    for _, r in ipairs(ranges) do
        if pos >= r.s and pos <= r.e then return true, r.e end
    end
    return false, nil
end

-- Parse XML-style <invoke> blocks from assistant content into tool_calls.
-- Think tags (<think>, <longcat_think>, <model_thinking>, namespaced variants,
-- etc.) are treated as reasoning-only regions: any <invoke> inside them is not
-- parsed as a tool call. Parsed calls must match the current tool schema.
-- Returns: tool_calls array (or nil), remaining_content (text outside invokes).
local function parse_invoke_xml(content, tools)
    if type(content) ~= "string" then return nil, content end
    if not content:find("invoke", 1, true) then return nil, content end

    local tool_map = tool_map_from(tools)
    local ranges = think_ranges(content)
    local tool_calls = {}
    local text_parts = {}
    local pos = 1
    local len = #content

    -- Pattern matches <invoke, <prefix:invoke, etc.
    local OPEN_PAT = "<[%w_]-:?invoke%s"
    local CLOSE_PLAIN = "</invoke>"

    while pos <= len do
        local invoke_start = content:find(OPEN_PAT, pos)
        if not invoke_start then
            local tail = content:sub(pos)
            if tail:match("%S") then text_parts[#text_parts + 1] = tail end
            break
        end

        local inside_think, think_end = in_ranges(invoke_start, ranges)
        if inside_think then
            local before = content:sub(pos, think_end)
            if before:match("%S") then text_parts[#text_parts + 1] = before end
            pos = think_end + 1
        else
            if invoke_start > pos then
                local before = content:sub(pos, invoke_start - 1)
                if before:match("%S") then text_parts[#text_parts + 1] = before end
            end
            local tag_prefix = content:sub(invoke_start):match("^<([%w_]-:?)invoke")
            local close_tag = (tag_prefix and tag_prefix ~= "") and ("</" .. tag_prefix .. "invoke>") or CLOSE_PLAIN
            local invoke_end = content:find(close_tag, invoke_start, true)
            if not invoke_end and close_tag ~= CLOSE_PLAIN then
                close_tag = CLOSE_PLAIN
                invoke_end = content:find(close_tag, invoke_start, true)
            end
            if not invoke_end then
                local tail = content:sub(invoke_start)
                if tail:match("%S") then text_parts[#text_parts + 1] = tail end
                break
            end
            local block = content:sub(invoke_start, invoke_end + #close_tag - 1)
            pos = invoke_end + #close_tag

            local tool_name = block:match('<[%w_]-:?invoke%s+name="([^"]+)"')
            if not tool_name or tool_map[tool_name] == nil then
                text_parts[#text_parts + 1] = block
            else
                local args = {}
                for pname, pval in block:gmatch('<[%w_]-:?parameter%s+name="([^"]+)"%s*>(.-)</[%w_]-:?parameter>') do
                    pval = pval:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&"):gsub("&quot;", '"')
                    local ok_j, jval = pcall(json.decode, pval)
                    args[pname] = ok_j and jval or pval
                end
                if validate_args_against_schema(args, tool_map[tool_name]) then
                    local ok_enc, arg_str = pcall(json.encode, args)
                    if not ok_enc then arg_str = "{}" end
                    local tc_id = "call-" .. string.format("%x", math.floor(utils.gettime() * 1000))
                        .. "-" .. tostring(#tool_calls)
                    tool_calls[#tool_calls + 1] = {
                        type = "function",
                        id = tc_id,
                        ["function"] = {name = tool_name, arguments = arg_str},
                    }
                else
                    text_parts[#text_parts + 1] = block
                end
            end
        end
    end

    if #tool_calls == 0 then return nil, content end
    local remaining = table.concat(text_parts, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
    if remaining == "" then remaining = nil end
    return tool_calls, remaining
end

local function sanitize_tool_call_message(msg, tool_map, allow_unknown)
    if type(msg) ~= "table" or type(msg.tool_calls) ~= "table" then return msg, false end
    local valid = {}
    local removed = false
    for _, tc in ipairs(msg.tool_calls) do
        local fn = type(tc) == "table" and tc["function"] or nil
        local keep_for_result = type(fn) == "table"
            and type(fn.name) == "string" and fn.name ~= ""
        if keep_for_result then
            if type(fn.arguments) ~= "string" or fn.arguments == "" then fn.arguments = "{}" end
            local args_ok, args = pcall(json.decode, fn.arguments)
            keep_for_result = args_ok and type(args) == "table"
        end
        if validate_tool_call(tc, tool_map, allow_unknown) or keep_for_result then
            valid[#valid + 1] = tc
        else
            removed = true
        end
    end
    if #valid > 0 then
        msg.tool_calls = valid
        return msg, removed
    end
    msg.tool_calls = nil
    if msg.content or msg.reasoning then
        return msg, removed
    end
    return nil, removed
end

--[[
run_turn(opts) -> result_table

Required:
  messages          array (system first); mutated in place
  config            AI config table
  send_event(ev)    stream/control events
  call_ai(config, messages, tools, send_event, check_stopped)
                    -> msg, err, finish, iter_usage
  is_stopped()      -> bool
  execute_tool(name, args, ctx) -> result_string
      ctx = { tc, session_id, tool_args_str, ordered_tcs, history_msg, batch }

Optional:
  max_iterations           default 100
  get_tools(iteration)     -> tools list or nil (compact = no tools)
  clear_stopped()          clear stop flag after handling
  on_before_iteration(iter, state)  -- drain pending, IM progress, etc.
      -> truthy if a queued user message was injected this iteration (skips compact)
  should_compact(total_usage, config, messages)  default 0.9 * context or 0.9 * max_items
  run_compact(messages, state) -> new_messages|nil
      state has total_usage; on success caller should zero prompt_tokens via hook
  on_after_compact(new_messages, state)
  accumulate_usage(total_usage, iter_usage)  -- if nil, only merge basic fields
  on_usage(total_usage)
  persist_message(msg)     -- if set, called for assistant(+tools) / tool flush path uses flush_opts
  flush_tool_batch(ordered_tcs, batch, history_msg, state)  -- override full flush
  user_id, slug            passed to default flush / prepare
  thread_id                for default flush
  ch                       chat db for default flush
  prepare_final_assistant(h)  -- e.g. ui_runtime.prepare_history_message
  on_tool_calls_prepared(ordered_tcs, history_msg, state)  -- fork cut id
  on_server_tool_start(tool_name, tc, state)  -- server-side tool begins
  on_server_tool_batch_flushed(ordered_tcs, batch, history_msg, state)
      -- server-side tool results are durable
  after_each_tool(name, result, ctx, state)
  emit_length_warning      default true for interactive; auto may set false
  length_warning_text
  on_stopped_partial(msg, state)  -- stopped mid-stream with partial assistant
  no_tools                 disable tool execution
  include_tools_when_no_tools  keep schemas in requests while execution is disabled
  session_id
  skip_persist_tool_assistant  if true, only table.insert messages (WA auto-turn)

Returns:
  {
    messages = messages,          -- full including system
    done = bool,
    was_stopped = bool,
    iterations = n,
    total_usage = table,
    last_content = string,        -- last final assistant text if any
    finish = last_finish_reason,
  }
]]
function M.run_turn(opts)
    if type(opts) ~= "table" then
        return nil, "opts required"
    end
    local messages = opts.messages
    if type(messages) ~= "table" then
        return nil, "messages required"
    end
    local config = opts.config
    local send_event = opts.send_event
    local call_ai = opts.call_ai
    local is_stopped = opts.is_stopped
    local execute_tool = opts.execute_tool
    if type(call_ai) ~= "function" then return nil, "call_ai required" end
    if type(is_stopped) ~= "function" then return nil, "is_stopped required" end
    if type(execute_tool) ~= "function" then return nil, "execute_tool required" end
    if type(send_event) ~= "function" then
        send_event = function() end
    end

    local max_iterations = opts.max_iterations or (config and config.agent_max_iterations) or 100
    local get_tools = opts.get_tools
    local clear_stopped = opts.clear_stopped
    local should_compact = opts.should_compact or default_should_compact
    local run_compact = opts.run_compact
    local on_before_iteration = opts.on_before_iteration
    local on_after_compact = opts.on_after_compact
    local accumulate_usage = opts.accumulate_usage
    local on_usage = opts.on_usage
    local prepare_final = opts.prepare_final_assistant
    local on_tool_calls_prepared = opts.on_tool_calls_prepared
    local on_server_tool_start = opts.on_server_tool_start
    local on_server_tool_batch_flushed = opts.on_server_tool_batch_flushed
    local after_each_tool = opts.after_each_tool
    local on_final_text = opts.on_final_text
    local on_stopped_partial = opts.on_stopped_partial
    local emit_length_warning = opts.emit_length_warning
    if emit_length_warning == nil then emit_length_warning = true end
    local length_warning_text = opts.length_warning_text
        or "[Warning] Response was truncated due to token limit."
    local skip_persist = opts.skip_persist_tool_assistant == true
    local no_tools = opts.no_tools == true
    local include_tools_when_no_tools = opts.include_tools_when_no_tools == true
    local allow_suspicious = opts.allow_suspicious_tool_arguments == true
        and opts.user_confirmed_tool_arguments == true
    local session_id = opts.session_id
    local user_id = opts.user_id
    local slug = opts.slug
    local thread_id = opts.thread_id
    local ch = opts.ch
    local persist_message = opts.persist_message
    local flush_tool_batch = opts.flush_tool_batch
    local should_flush_server_tool_batch = opts.should_flush_server_tool_batch
    local function persist_usage_message(iter_usage, duration_ms)
        if not iter_usage or not persist_message or skip_persist then return end
        local usage = fold_history_usage(iter_usage)
        if usage then
            pcall(persist_message, {
                role = "usage",
                usage = usage,
                model = config and config.ai_model,
                duration_ms = duration_ms,
            })
        end
    end

    local total_usage = opts.total_usage
    if type(total_usage) ~= "table" then
        total_usage = { prompt_tokens = 0, completion_tokens = 0, total_tokens = 0 }
    end

    local state = {
        messages = messages,
        total_usage = total_usage,
        session_id = session_id,
        user_id = user_id,
        slug = slug,
        thread_id = thread_id,
        ch = ch,
        config = config,
        last_content = "",
        fork_cut_msg_id = nil,
    }

    local iterations = 0
    local done = false
    local was_stopped = false
    local last_finish = nil
    local continue_injected = false

    local function handle_stop_flag(msg)
        if user_id and slug then require("process_completion").clear(user_id, slug, thread_id or "main") end
        if clear_stopped then pcall(clear_stopped) end
        was_stopped = true
        if msg and msg.content and msg.content ~= "" then
            if on_stopped_partial then
                pcall(on_stopped_partial, msg, state)
            else
                local h = { role = "assistant", content = msg.content }
                if msg.reasoning then h.reasoning = msg.reasoning end
                if msg.reasoning_opaque then h.reasoning_opaque = msg.reasoning_opaque end
                if msg.model then h.model = msg.model end
                table.insert(messages, h)
                if persist_message and not skip_persist then
                    pcall(persist_message, h)
                end
            end
        end
    end

    while not done and iterations < max_iterations do
        iterations = iterations + 1
        state.iterations = iterations

        if is_stopped() then
            handle_stop_flag()
            break
        end

        if iterations > 1 then
            -- A truthy hook return means "a queued user message was just injected
            -- into this iteration"; auto-compact must then be skipped, because
            -- replacing the history would silently drop that fresh message.
            local pending_injected = continue_injected
            continue_injected = false
            if on_before_iteration then
                local ok_i, injected = pcall(on_before_iteration, iterations, state)
                pending_injected = pending_injected or (ok_i and injected == true)
            end
            if run_compact and not pending_injected and should_compact(total_usage, config, messages) then
                local ok_c, new_msgs, compact_usage, compact_duration_ms = pcall(run_compact, messages, state)
                if not ok_c then
                    -- Preserve the existing behavior for ordinary compact errors.
                elseif compact_usage == "stopped" then
                    if clear_stopped then pcall(clear_stopped) end
                    was_stopped = true
                    done = true
                    break
                elseif type(compact_usage) == "string"
                    and compact_usage:sub(1, #STREAM_INCOMPLETE_PREFIX) == STREAM_INCOMPLETE_PREFIX then
                    state.ai_error = "Response stream ended early during compact. Original history was preserved."
                    send_event({ type = "error", content = state.ai_error })
                    done = true
                    break
                elseif type(new_msgs) == "table" then
                    messages = new_msgs
                    state.messages = messages
                    if compact_usage then
                        if accumulate_usage then
                            pcall(accumulate_usage, total_usage, compact_usage, state)
                        else
                            for _, k in ipairs({ "prompt_tokens", "completion_tokens", "total_tokens",
                                "cached_tokens", "cache_creation_tokens", "cost" }) do
                                local v = tonumber(compact_usage[k])
                                if v then
                                    total_usage[k] = (tonumber(total_usage[k]) or 0) + v
                                end
                            end
                        end
                        persist_usage_message(compact_usage, compact_duration_ms)
                        send_event({ type = "usage", usage = total_usage })
                        if on_usage then pcall(on_usage, total_usage, state) end
                    end
                    if on_after_compact then
                        pcall(on_after_compact, new_msgs, state)
                    end
                end
            end
            send_event({ type = "thinking" })
            fan.sleep(0.01)
        end

        local tools = nil
        if (not no_tools or include_tools_when_no_tools) and get_tools then
            local ok_t, t = pcall(get_tools, iterations, state)
            if ok_t then tools = t end
        end

        local check_stopped = function()
            return is_stopped()
        end
        -- Hydrate path-image parts with base64 for this LLM request only
        -- (a copy is used; the original messages stay reference-shaped).
        local ai_messages = messages
        if user_id then
            local hydrated = media_store.hydrate_messages(messages, user_id, slug)
            if hydrated then ai_messages = hydrated end
        end
        local request_t0 = utils.gettime()
        local msg, err, finish, iter_usage = call_ai(config, ai_messages, tools, send_event, check_stopped)
        local request_duration_ms = math.floor((utils.gettime() - request_t0) * 1000 + 0.5)
        state.last_duration_ms = request_duration_ms
        last_finish = finish

        if err == "stopped" then
            if clear_stopped then pcall(clear_stopped) end
            was_stopped = true
            break
        end
        if is_stopped() then
            handle_stop_flag(msg)
            break
        end

        if iter_usage then
            if accumulate_usage then
                pcall(accumulate_usage, total_usage, iter_usage, state)
            else
                -- Minimal merge when caller does not inject billing helper.
                for _, k in ipairs({ "prompt_tokens", "completion_tokens", "total_tokens",
                    "cached_tokens", "cache_creation_tokens", "cost" }) do
                    local v = tonumber(iter_usage[k])
                    if v then
                        total_usage[k] = (tonumber(total_usage[k]) or 0) + v
                    end
                end
            end
            state.iter_usage = iter_usage
            send_event({ type = "usage", usage = total_usage })
            if on_usage then pcall(on_usage, total_usage, state) end
        end

        local stream_incomplete = type(err) == "string"
            and err:sub(1, #STREAM_INCOMPLETE_PREFIX) == STREAM_INCOMPLETE_PREFIX
        if err ~= nil and err ~= "" then
            local err_text = err or "AI request failed"
            if stream_incomplete then
                err_text = "Response stream ended early. Resume to continue."
                if err:find("[missing_response_completed]", 1, true) then
                    err_text = "Response stream ended before response.completed. Resume to request a new response."
                end
                local transport_marker = "[transport_error] "
                local transport_start = err:find(transport_marker, 1, true)
                if transport_start then
                    local transport_error = err:sub(transport_start + #transport_marker)
                    if transport_error ~= "" then
                        err_text = err_text .. " Transport error: " .. transport_error
                    end
                end
                if err:find("[tools_withheld]", 1, true) then
                    err_text = err_text .. " Tool calls from this response were not executed."
                end
                state.stream_incomplete = true
            end
            state.ai_error = err_text
            -- A partial Responses text is durable history, but incomplete tool calls
            -- must never enter the normal tool execution path. Persist text first,
            -- then a private marker and the user-visible recovery error.
            if stream_incomplete and msg and msg.content and msg.content ~= "" then
                local partial_h = { role = "assistant", content = msg.content }
                if msg.reasoning then partial_h.reasoning = msg.reasoning end
                if msg.reasoning_opaque then partial_h.reasoning_opaque = msg.reasoning_opaque end
                if msg.model then partial_h.model = msg.model end
                table.insert(messages, partial_h)
                if persist_message and not skip_persist then
                    pcall(persist_message, partial_h)
                end
            end
            if stream_incomplete and persist_message and not skip_persist then
                pcall(persist_message, { role = "notification", content = "__stream_incomplete__" })
            end
            -- on_ai_error may return false to suppress default error emit (orphan session).
            local suppress = false
            if opts.on_ai_error then
                local ok_e, r = pcall(opts.on_ai_error, err_text, state)
                if ok_e and r == false then suppress = true end
            end
            if not suppress then
                -- Errors are turn state, NOT conversation content. Announce them on
                -- the live event channel only: persisting an assistant "[Error] ..."
                -- row would (a) leave history ending on an assistant row, which strict
                -- providers such as Anthropic reject as unsupported prefill, and
                -- (b) self-amplify, because every failed retry appends another row.
                -- Recovery is driven by state.ai_error + the done frame, so nothing
                -- downstream needs a durable error row.
                send_event({ type = "error", content = err_text })
            end
            break
        end

        send_event({ type = "assistant_end" })

        -- If model emitted XML <invoke> blocks in content instead of native tool_calls,
        -- parse them into tool_calls so the normal execution path handles them. The
        -- parser ignores thinking tags and validates against the active tool schema.
        -- A compact request may include schemas for cache stability, but must never
        -- parse or execute tool calls.
        if not no_tools and (not msg.tool_calls or #msg.tool_calls == 0) and msg.content then
            local parsed_tcs, remaining = parse_invoke_xml(msg.content, tools)
            if parsed_tcs then
                msg.tool_calls = parsed_tcs
                msg.content = remaining
            end
        end
        if not no_tools and msg.tool_calls and tools then
            local tool_map = tool_map_from(tools)
            msg = sanitize_tool_call_message(msg, tool_map) or {role = "assistant", content = msg.content or ""}
        end

        if not no_tools and msg.tool_calls and #msg.tool_calls > 0 and finish ~= "length" then
            local ordered_tcs = agent_tools.order_tool_calls(msg.tool_calls)
            local suspicious = json.array()
            for _, tc in ipairs(ordered_tcs) do
                local fn = tc["function"] or {}
                local args_ok, args = pcall(json.decode, fn.arguments or "{}")
                if args_ok and type(args) == "table" then
                    local field = suspicious_tool_call(fn.name, args)
                    if field then
                        suspicious[#suspicious + 1] = {id = tc.id, name = fn.name, field = field}
                    end
                end
            end
            if #suspicious > 0 and not allow_suspicious then
                state.ai_error = "Suspicious tool arguments blocked. Stop changing files and ask the user to confirm explicitly before retrying."
                state.suspicious_tool_arguments = suspicious
                local suspicious_by_id = {}
                for _, item in ipairs(suspicious) do suspicious_by_id[item.id] = true end
                local blocked_history = {role = "assistant", tool_calls = ordered_tcs}
                if msg.content then blocked_history.content = msg.content end
                if msg.reasoning then blocked_history.reasoning = msg.reasoning end
                if msg.reasoning_opaque then blocked_history.reasoning_opaque = msg.reasoning_opaque end
                table.insert(messages, blocked_history)
                if persist_message and not skip_persist then pcall(persist_message, blocked_history) end
                for _, item in ipairs(ordered_tcs) do
                    local fn = item["function"] or {}
                    local blocked_result = json.encode({
                        error = suspicious_by_id[item.id]
                            and "tool call blocked: suspicious protocol text in writable content; stop and ask the user for explicit confirmation"
                            or "tool call not executed because another tool call in this batch requires explicit user confirmation",
                        confirmation_required = true,
                    })
                    local tool_msg = {role = "tool", tool_call_id = item.id, content = blocked_result}
                    table.insert(messages, tool_msg)
                    if persist_message and not skip_persist then pcall(persist_message, tool_msg) end
                    send_event({type = "tool_result", name = fn.name, id = item.id, tool_call_id = item.id, content = blocked_result})
                end
                send_event({type = "error", content = state.ai_error, code = "suspicious_tool_arguments", confirmation_required = true})
                done = true
                break
            end
            if opts.add_function_calls then
                pcall(opts.add_function_calls, total_usage, #ordered_tcs)
            end

            local history_msg = { role = "assistant" }
            if msg.content then history_msg.content = msg.content end
            if msg.reasoning then history_msg.reasoning = msg.reasoning end
            if msg.reasoning_opaque then history_msg.reasoning_opaque = msg.reasoning_opaque end
            if msg.model then history_msg.model = msg.model end
            history_msg.tool_calls = ordered_tcs
            table.insert(messages, history_msg)

            if persist_message and not skip_persist then
                pcall(persist_message, history_msg)
            end
            if on_tool_calls_prepared then
                pcall(on_tool_calls_prepared, ordered_tcs, history_msg, state)
            end

            local batch = agent_tools.new_tool_result_batch()
            -- Phase 1: emit all tool_call events so UI shows them immediately.
            for _, tc in ipairs(ordered_tcs) do
                local fn = tc["function"] or {}
                local tool_name = fn.name
                local tool_args_str = fn.arguments or "{}"
                send_event({
                    type = "tool_call",
                    name = tool_name,
                    arguments = tool_args_str,
                    id = tc.id,
                })
            end
            -- Phase 2: execute tools sequentially.
            for _, tc in ipairs(ordered_tcs) do
                local fn = tc["function"] or {}
                local tool_name = fn.name
                local tool_args_str = fn.arguments or "{}"
                local tool_args = decode_tool_args(tool_args_str)
                local tool_t0 = utils.gettime()
                local tool_started_at = os.time()
                local emit_tool_started = true
                if on_server_tool_start then
                    local ok_start, is_server = pcall(on_server_tool_start, tool_name, tc, state, tool_started_at)
                    if ok_start and is_server == false then emit_tool_started = false end
                end
                if emit_tool_started then
                    send_event({
                        type = "tool_started",
                        name = tool_name,
                        arguments = tool_args_str,
                        id = tc.id,
                        tool_call_id = tc.id,
                        started_at = tool_started_at,
                        started_at_ms = math.floor(tool_started_at * 1000),
                    })
                end
                local ctx = {
                    tc = tc,
                    session_id = session_id,
                    tool_args_str = tool_args_str,
                    ordered_tcs = ordered_tcs,
                    history_msg = history_msg,
                    batch = batch,
                    state = state,
                }
                local ok_ex, tool_result = pcall(execute_tool, tool_name, tool_args, ctx)
                if not ok_ex then
                    tool_result = json.encode({ error = tostring(tool_result) })
                    print("[agent_runtime] tool error (" .. tostring(tool_name) .. "): " .. tostring(tool_result))
                elseif type(tool_result) ~= "string" then
                    -- Allow table returns from execute_tool.
                    local ok_enc, enc = pcall(json.encode, tool_result)
                    tool_result = ok_enc and enc or json.encode({ error = "non-string tool result" })
                end
                local tool_ms = math.floor((utils.gettime() - tool_t0) * 1000 + 0.5)
                agent_tools.store_tool_result(batch, tc.id, tool_name, tool_result, tool_ms)
                if after_each_tool then
                    pcall(after_each_tool, tool_name, tool_result, ctx, state)
                end
            end

            local allow_server_flush = true
            if should_flush_server_tool_batch then
                local ok_allow, allowed = pcall(
                    should_flush_server_tool_batch, ordered_tcs, batch, history_msg, state)
                if ok_allow and allowed == false then allow_server_flush = false end
            end
            local flushed = false
            if allow_server_flush then
                if flush_tool_batch then
                    local ok_flush, result_flush = pcall(flush_tool_batch, ordered_tcs, batch, history_msg, state)
                    flushed = ok_flush and result_flush ~= false
                else
                    agent_tools.flush_tool_result_batch(ordered_tcs, batch, {
                        send_event = send_event,
                        messages = messages,
                        ch = skip_persist and nil or ch,
                        user_id = user_id,
                        slug = slug,
                        thread_id = thread_id,
                        assistant_msg = history_msg,
                    })
                    flushed = true
                end
            end
            if flushed and not skip_persist and ch and history_msg.id then
                local durable = true
                for _, tc in ipairs(ordered_tcs) do
                    local found = false
                    for _, row in ipairs(messages) do
                        if row.role == "tool" and row.tool_call_id == tc.id and row.id then found = true; break end
                    end
                    if not found then durable = false; break end
                end
                if durable then require("process_completion").arm_batch(user_id, slug, thread_id, ordered_tcs, config) end
            end
            persist_usage_message(iter_usage, request_duration_ms)
            if on_server_tool_batch_flushed then
                pcall(on_server_tool_batch_flushed, ordered_tcs, batch, history_msg, state)
            end
        else
            local h = { role = "assistant", content = msg.content or "" }
            if msg.reasoning then h.reasoning = msg.reasoning end
            if msg.reasoning_opaque then h.reasoning_opaque = msg.reasoning_opaque end
            if msg.model then h.model = msg.model end
            if prepare_final then
                pcall(prepare_final, h, state)
            end
            table.insert(messages, h)
            if persist_message and not skip_persist then
                pcall(persist_message, h)
            end
            persist_usage_message(iter_usage, request_duration_ms)
            state.last_content = msg.content or ""
            done = true
        end

        if finish == "length" then
            if emit_length_warning then
                local warn_h = { role = "assistant", content = length_warning_text }
                table.insert(messages, warn_h)
                if persist_message and not skip_persist then
                    pcall(persist_message, warn_h)
                end
            end
            done = true
        end

        if done and not was_stopped and on_final_text then
            local ok_f, cont = pcall(on_final_text, state)
            if ok_f and cont then
                done = false
                continue_injected = true
            end
        end
    end

    return {
        messages = messages,
        done = done,
        was_stopped = was_stopped,
        iterations = iterations,
        total_usage = total_usage,
        last_usage = state.iter_usage,
        last_duration_ms = state.last_duration_ms,
        last_content = state.last_content or "",
        finish = last_finish,
        max_iterations = max_iterations,
        hit_max_iterations = (not done and not was_stopped and iterations >= max_iterations
            and not state.ai_error),
        ai_error = state.ai_error,
        stream_incomplete = state.stream_incomplete == true,
    }
end

return M
