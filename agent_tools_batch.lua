-- agent_tools_batch.lua: same-path edit_file ordering + tool result batch flush.
-- Split from agent_tools.lua (order_tool_calls / annotate / store / flush).

local json = require "fan.json"
local chat_history = require "chat_history"
local media_store = require "media_store"

local M = {}

-- Count lines in edit_file new_content the same way execute_tool does
-- (strip one trailing newline, then split on \n). Empty → 0 lines.
local function edit_file_new_line_count(new_content)
    if new_content == nil then return 0 end
    local nc = tostring(new_content)
    if nc == "" then return 0 end
    if nc:sub(-1) == "\n" then nc = nc:sub(1, -2) end
    if nc == "" then return 0 end
    local n = 0
    for _ in (nc .. "\n"):gmatch("([^\n]*)\n") do
        n = n + 1
    end
    return n
end

local function edit_file_args_from_tc(tc)
    local fn = type(tc) == "table" and tc["function"] or nil
    if type(fn) ~= "table" or fn.name ~= "edit_file" then return nil end
    local args = fn.arguments
    if type(args) == "string" then
        local okd, decoded = pcall(json.decode, args)
        args = okd and decoded or nil
    end
    if type(args) ~= "table" or type(args.path) ~= "string" or args.path == "" then
        return nil
    end
    local from_line = tonumber(args.from_line) or 0
    local to_line = tonumber(args.to_line) or from_line
    if from_line < 1 then from_line = 0 end
    if to_line < from_line then to_line = from_line end
    local old_lines = 0
    if from_line >= 1 then
        old_lines = to_line - from_line + 1
    end
    local new_lines = edit_file_new_line_count(args.new_content)
    return {
        path = args.path,
        from_line = from_line,
        to_line = to_line,
        old_lines = old_lines,
        new_lines = new_lines,
        delta = new_lines - old_lines,
    }
end

-- Plan same-path edit_file execution order: always high→low by from_line
-- (bottom-up). Equal from_line: higher to_line first, then stable by orig_i.
-- No special-case for zero-delta. Returns ordered items + warn map for
-- annotate (later-executed edit above with line-count change).
local function plan_edit_file_group(group)
    local n = #group
    if n <= 1 then
        return group, {}
    end

    local ordered = {}
    for i = 1, n do
        ordered[i] = group[i]
    end
    table.sort(ordered, function(a, b)
        if a.from_line ~= b.from_line then
            return a.from_line > b.from_line
        end
        if a.to_line ~= b.to_line then
            return a.to_line > b.to_line
        end
        return a.orig_i < b.orig_i
    end)

    -- After bottom-up, a later edit Y that sits entirely above X and changes
    -- line count can shift absolute line numbers of X's region in the final file.
    local warn = {}
    for i = 1, #ordered do
        local x = ordered[i]
        for j = i + 1, #ordered do
            local y = ordered[j]
            if y.delta ~= 0 and y.to_line < x.from_line then
                warn[x.id] = {
                    by_from = y.from_line,
                    by_to = y.to_line,
                    by_delta = y.delta,
                }
                break
            end
        end
    end

    return ordered, warn
end

local function collect_edit_file_groups(tool_calls)
    local by_path = {}
    if type(tool_calls) ~= "table" then return by_path end
    for i, tc in ipairs(tool_calls) do
        local meta = edit_file_args_from_tc(tc)
        if meta and tc.id ~= nil then
            local it = {
                tc = tc,
                id = tc.id,
                path = meta.path,
                from_line = meta.from_line,
                to_line = meta.to_line,
                old_lines = meta.old_lines,
                new_lines = meta.new_lines,
                delta = meta.delta,
                orig_i = i,
            }
            local g = by_path[meta.path]
            if not g then
                g = {}
                by_path[meta.path] = g
            end
            table.insert(g, it)
        end
    end
    return by_path
end

-- Reorder tool_calls for execution (and matching history/UI order).
-- Same-path edit_file: always bottom-up (high from_line → low) among the
-- slots those edits already occupy. Other tools keep their slots.
-- Does not mutate edit_file argument contents.
local function shallow_copy_tc(tc)
    local copy = {}
    for k, v in pairs(tc) do copy[k] = v end
    return copy
end

function M.order_tool_calls(tool_calls)
    if type(tool_calls) ~= "table" then
        return tool_calls
    end
    if #tool_calls <= 1 then
        return tool_calls
    end

    local n = #tool_calls
    local out = {}
    for i = 1, n do
        out[i] = tool_calls[i]
    end

    local by_path = collect_edit_file_groups(tool_calls)
    for _, group in pairs(by_path) do
        if #group > 1 then
            local planned = plan_edit_file_group(group)
            local slots = {}
            for _, it in ipairs(group) do
                table.insert(slots, it.orig_i)
            end
            table.sort(slots)

            -- Gemini parallel tool calls attach thought_signature only to the
            -- first functionCall part. If reordering moves that call out of
            -- slots[1], keep the signature on the new slots[1] call so the
            -- next turn still validates.
            local orig_first = tool_calls[slots[1]]
            local first_sig = type(orig_first) == "table"
                and (orig_first.thought_signature or orig_first.thoughtSignature) or nil
            local only_first_has_sig = type(first_sig) == "string" and first_sig ~= ""
            if only_first_has_sig then
                for j = 2, #slots do
                    local other = tool_calls[slots[j]]
                    if type(other) == "table" and (other.thought_signature or other.thoughtSignature) then
                        only_first_has_sig = false
                        break
                    end
                end
            end

            for j, slot in ipairs(slots) do
                out[slot] = planned[j].tc
            end

            if only_first_has_sig and out[slots[1]] ~= orig_first then
                local head = shallow_copy_tc(out[slots[1]])
                head.thought_signature = first_sig
                out[slots[1]] = head
                for j = 2, #slots do
                    if out[slots[j]] == orig_first then
                        local moved = shallow_copy_tc(out[slots[j]])
                        moved.thought_signature = nil
                        moved.thoughtSignature = nil
                        out[slots[j]] = moved
                        break
                    end
                end
            end
        end
    end

    return out
end

-- Annotate successful edit_file results when a later-executed same-path edit
-- above them changes line count (delta ~= 0). tool_calls arrive already
-- ordered by order_tool_calls (bottom-up), so only a short note is needed;
-- failed results are not annotated.
-- results_by_id: id -> JSON string.
function M.annotate_edit_file_batch_results(tool_calls, results_by_id)
    if type(tool_calls) ~= "table" or type(results_by_id) ~= "table" then
        return
    end

    local by_path = collect_edit_file_groups(tool_calls)
    for _, group in pairs(by_path) do
        -- Partial batch: ignore tool_calls that never produced a result.
        local executed = {}
        for _, it in ipairs(group) do
            if results_by_id[it.id] ~= nil then
                table.insert(executed, it)
            end
        end
        if #executed > 1 then
            local _, warn = plan_edit_file_group(executed)
            for id, w in pairs(warn) do
                -- Short message only; batch policy lives in system Tool reminders.
                local msg = string.format(
                    "Line numbers may have shifted after later edit L%d-%d (%+d lines).",
                    w.by_from, w.by_to, w.by_delta
                )
                local raw = results_by_id[id]
                if type(raw) == "string" and raw ~= "" then
                    local okd, obj = pcall(json.decode, raw)
                    -- Only successful edits; leave error payloads untouched.
                    if okd and type(obj) == "table" and obj.ok == true then
                        obj.line_numbers_may_shift = true
                        obj.note = msg
                        local ok_enc, encoded = pcall(json.encode, obj)
                        if ok_enc and type(encoded) == "string" then
                            results_by_id[id] = encoded
                        end
                    end
                end
            end
        end
    end
end

-- Shared buffer for a tool batch: execute in any order, then flush in the
-- caller's tool_calls order (prefer execution order) after annotate.
function M.new_tool_result_batch()
    return {
        content_by_id = {},
        meta_by_id = {},
    }
end

function M.store_tool_result(batch, tc_id, tool_name, content, duration_ms)
    if type(batch) ~= "table" or tc_id == nil then
        return
    end
    batch.content_by_id[tc_id] = content
    batch.meta_by_id[tc_id] = {
        name = tool_name,
        duration_ms = duration_ms,
    }
end

-- Annotate same-path edit_file results, then emit/append in calling order.
-- opts: send_event(fn)?, messages(table)?, ch(history handle with :append)?,
--       assistant_msg?, user_id?, slug?, thread_id?
function M.flush_tool_result_batch(tool_calls, batch, opts)
    if type(tool_calls) ~= "table" or type(batch) ~= "table" then
        return
    end
    opts = opts or {}
    M.annotate_edit_file_batch_results(tool_calls, batch.content_by_id)
    local ui_runtime = nil
    if opts.user_id and opts.slug then
        local ok_req, mod = pcall(require, "ui_runtime")
        if ok_req then ui_runtime = mod end
    end
    local image_parts = json.array()
    for _, tc in ipairs(tool_calls) do
        local content = batch.content_by_id[tc.id]
        local meta = batch.meta_by_id[tc.id]
        if meta and content ~= nil then
            local tool_name = meta.name
                or (tc["function"] and tc["function"].name)
                or ""
            local duration_ms = meta.duration_ms
            if ui_runtime and type(content) == "string" then
                local rewritten = ui_runtime.prepare_content(
                    opts.user_id, opts.slug, content, tc.id)
                if type(rewritten) == "string" then
                    content = rewritten
                    batch.content_by_id[tc.id] = content
                end
            end
            if type(duration_ms) == "number" then
                if type(content) ~= "string" then
                    content = tostring(content)
                end
                local ok_json, result_obj = pcall(json.decode, content)
                if ok_json and type(result_obj) == "table" and #result_obj == 0 then
                    result_obj.duration_ms = math.floor(duration_ms)
                    local ok_encoded, encoded = pcall(json.encode, result_obj)
                    if ok_encoded and type(encoded) == "string" then
                        content = encoded
                    end
                end
                batch.content_by_id[tc.id] = content
            end
            local tool_msg = {
                role = "tool",
                tool_call_id = tc.id,
                content = content,
                duration_ms = duration_ms,
            }
            if type(opts.thread_id) == "string" and opts.thread_id ~= "" then
                tool_msg.thread_id = opts.thread_id
            end
            if opts.messages then
                table.insert(opts.messages, tool_msg)
            end
            -- Persist first; broadcast durable type=message (not ephemeral tool_result).
            if opts.ch then
                local id = opts.ch:append(tool_msg, opts.thread_id)
                if id ~= nil then tool_msg.id = id end
            end
            if opts.send_event then
                local ev = chat_history.message_event(tool_msg)
                if ev then
                    -- Keep name for UI badges that still read event.name.
                    if tool_name ~= "" then ev.name = tool_name end
                    opts.send_event(ev)
                end
            end

            -- Collect image parts until every tool result in this assistant turn
            -- has been emitted. Chat Completions requires all tool results to stay
            -- together before the follow-up user message.
            if tool_name == "recognize_image" then
                local ok_payload, payload = pcall(json.decode, content)
                local synthetic = ok_payload and type(payload) == "table"
                    and payload.synthetic_user_message or nil
                if type(synthetic) == "table"
                    and type(synthetic.content) == "table" then
                    for _, part in ipairs(synthetic.content) do
                        table.insert(image_parts, part)
                    end
                end
            end
        end
    end

    -- Emit one user message for all images, after all tool results. This keeps
    -- multi-tool turns valid: assistant(tool_calls), tool(...), tool(...), user(images).
    if #image_parts > 0 then
        local image_msg = {
            role = "user",
            content = image_parts,
        }
        local ai_image_msg = image_msg
        if opts.user_id and opts.slug then
            local hydrated = media_store.hydrate_messages(
                {image_msg}, opts.user_id, opts.slug)
            if hydrated and hydrated[1] then ai_image_msg = hydrated[1] end
        end
        if type(opts.thread_id) == "string" and opts.thread_id ~= "" then
            image_msg.thread_id = opts.thread_id
            ai_image_msg.thread_id = opts.thread_id
        end
        if opts.messages then
            table.insert(opts.messages, ai_image_msg)
        end
        if opts.ch then
            local id = opts.ch:append(image_msg, opts.thread_id)
            if id ~= nil then image_msg.id = id end
        end
        if opts.send_event then
            local image_ev = chat_history.message_event(image_msg)
            if image_ev then opts.send_event(image_ev) end
        end
    end
end

return M
