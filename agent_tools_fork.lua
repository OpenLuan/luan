-- agent_tools_fork.lua: fork_* tool handlers (split from agent_tools.execute_tool).
-- Dispatches to opts.fork_list / fork_create / fork_dispatch / fork_result / fork_delete.
-- Main-thread only (also filtered in tools_for via MAIN_ONLY_TOOLS).

local json = require "fan.json"
local chat_history = require "chat_history"

local M = {}

--- Shared ctx fields:
--   err, encode_and_maybe_spill, slug, opts, base, inline_limit, DEFAULT_THREAD_ID

local function default_thread_id(ctx)
    return ctx.DEFAULT_THREAD_ID
        or (chat_history and chat_history.DEFAULT_THREAD_ID)
        or "main"
end

local function gate_main_and_closures(ctx)
    local err, opts = ctx.err, ctx.opts
    local call_tid = opts.thread_id
    if chat_history and chat_history.normalize_thread_id then
        local n = chat_history.normalize_thread_id(call_tid)
        if n then call_tid = n end
    end
    local DEFAULT_THREAD_ID = default_thread_id(ctx)
    if call_tid == nil or call_tid == "" then call_tid = DEFAULT_THREAD_ID end
    if call_tid ~= DEFAULT_THREAD_ID then
        return nil, err("fork tools are only available on the main thread")
    end
    if type(opts.fork_list) ~= "function"
        and type(opts.fork_create) ~= "function"
        and type(opts.fork_dispatch) ~= "function"
        and type(opts.fork_result) ~= "function"
        and type(opts.fork_delete) ~= "function" then
        return nil, err("fork tools unavailable in this context")
    end
    return true
end

function M.fork_list(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local ok_gate, gate_err = gate_main_and_closures(ctx)
    if not ok_gate then return gate_err end
    if type(opts.fork_list) ~= "function" then
        return err("fork tools unavailable in this context")
    end
    local ok_c, res = pcall(opts.fork_list, {
        include_hidden = args and args.include_hidden == true,
    })
    if not ok_c then return err(tostring(res)) end
    if type(res) ~= "table" then return err(tostring(res or "fork_list failed")) end
    if res.error then return err(res.error) end
    return ctx.encode_and_maybe_spill(res, ctx.base, "fork_list", nil, ctx.inline_limit)
end

function M.fork_create(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local ok_gate, gate_err = gate_main_and_closures(ctx)
    if not ok_gate then return gate_err end
    if type(opts.fork_create) ~= "function" then
        return err("fork tools unavailable in this context")
    end
    local ok_c, res = pcall(opts.fork_create, {
        title = args and args.title,
        keep_history = args and args.keep_history == true,
        fork_cut_msg_id = opts.fork_cut_msg_id,
        provider = args and args.provider,
        model = args and args.model,
    })
    if not ok_c then return err(tostring(res)) end
    if type(res) ~= "table" then return err(tostring(res or "fork_create failed")) end
    if res.error then return err(res.error) end
    return json.encode(res)
end

function M.fork_dispatch(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local ok_gate, gate_err = gate_main_and_closures(ctx)
    if not ok_gate then return gate_err end
    if type(opts.fork_dispatch) ~= "function" then
        return err("fork tools unavailable in this context")
    end
    local prompt = args and args.prompt
    if type(prompt) ~= "string" or prompt == "" then
        return err("prompt required")
    end
    local ok_c, res = pcall(opts.fork_dispatch, {
        thread_id = args and args.thread_id,
        prompt = prompt,
        images = args and args.images,
        title = args and args.title,
        keep_history = args and args.keep_history == true,
        fork_cut_msg_id = opts.fork_cut_msg_id,
        provider = args and args.provider,
        model = args and args.model,
    })
    if not ok_c then return err(tostring(res)) end
    if type(res) ~= "table" then return err(tostring(res or "fork_dispatch failed")) end
    if res.error then return err(res.error) end
    return json.encode(res)
end

function M.fork_result(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local ok_gate, gate_err = gate_main_and_closures(ctx)
    if not ok_gate then return gate_err end
    if type(opts.fork_result) ~= "function" then
        return err("fork tools unavailable in this context")
    end
    local tid = args and args.thread_id
    if type(tid) ~= "string" or tid == "" then
        return err("thread_id required")
    end
    local ok_c, res = pcall(opts.fork_result, { thread_id = tid })
    if not ok_c then return err(tostring(res)) end
    if type(res) ~= "table" then return err(tostring(res or "fork_result failed")) end
    if res.error then return err(res.error) end
    return ctx.encode_and_maybe_spill(res, ctx.base, "fork_result", nil, ctx.inline_limit)
end

function M.fork_delete(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local ok_gate, gate_err = gate_main_and_closures(ctx)
    if not ok_gate then return gate_err end
    if type(opts.fork_delete) ~= "function" then
        return err("fork tools unavailable in this context")
    end
    local tid = args and args.thread_id
    if type(tid) ~= "string" or tid == "" then
        return err("thread_id required")
    end
    local ok_c, res = pcall(opts.fork_delete, { thread_id = tid })
    if not ok_c then return err(tostring(res)) end
    if type(res) ~= "table" then return err(tostring(res or "fork_delete failed")) end
    if res.error then return err(res.error) end
    return json.encode(res)
end

function M.fork(ctx, args)
    local err = ctx.err
    local action = args and args.action
    if action == "list" then
        return M.fork_list(ctx, args)
    elseif action == "create" then
        return M.fork_create(ctx, args)
    elseif action == "dispatch" then
        return M.fork_dispatch(ctx, args)
    elseif action == "result" then
        return M.fork_result(ctx, args)
    elseif action == "delete" then
        return M.fork_delete(ctx, args)
    end
    return err("invalid fork action")
end

return M
