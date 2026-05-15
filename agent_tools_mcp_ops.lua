-- agent_tools_mcp_ops.lua: list_mcp_tools / call_mcp_tool (split from agent_tools.execute_tool).
-- Root-only; uses ctx.get_mcp_client.

local json = require "fan.json"
local mcp_tools = require "agent_tools_mcp"

local M = {}

--- Shared ctx fields:
--   err, encode_and_maybe_spill, user_role_is_root, get_mcp_client
--   slug, opts, base, inline_limit, unrestricted

function M.list_mcp_tools(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local user_id, slug = opts.user_id, ctx.slug
    if not ctx.user_role_is_root(user_id) then
        return err("root role required")
    end

    local server = args.server
    if type(server) ~= "string" or server == "" then
        mcp_tools.log_mcp_call("list_tools", server, nil, "server required", user_id, slug)
        return err("server required")
    end

    local client, cerr = ctx.get_mcp_client(server, {
        cwd = ctx.base,
        unrestricted_git = ctx.unrestricted_git,
        user_id = user_id,
        slug = slug,
    })
    if not client then
        mcp_tools.log_mcp_call("list_tools", server, nil, cerr, user_id, slug)
        return err(tostring(cerr))
    end

    mcp_tools.log_mcp_call("list_tools", server, nil, nil, user_id, slug)
    local tools, terr = client:list_tools()
    if not tools then
        mcp_tools.log_mcp_call("list_tools", server, nil, "error=" .. tostring(terr), user_id, slug)
        return err("tools/list failed: " .. tostring(terr))
    end
    mcp_tools.log_mcp_call("list_tools", server, nil, "ok", user_id, slug)
    local tool_list = json.array(tools)
    return ctx.encode_and_maybe_spill(
        {
            server = server,
            usage = "These are tools belonging to MCP server '" .. server
                .. "'. They are not top-level agent tools. To invoke one, you MUST call the top-level tool call_mcp_tool with server='"
                .. server .. "', tool_name set to the listed tool name, and arguments set to that tool's arguments object. Do not emit any listed MCP tool name as a top-level tool call.",
            tools = tool_list,
        }, ctx.base, "mcp_tools", nil, ctx.inline_limit)
end

function M.call_mcp_tool(ctx, args)
    local err, opts = ctx.err, ctx.opts
    local user_id, slug = opts.user_id, ctx.slug
    if not ctx.user_role_is_root(user_id) then
        return err("root role required")
    end

    local server = args.server
    if type(server) ~= "string" or server == "" then
        mcp_tools.log_mcp_call("call_tool", server, args.tool_name, "server required", user_id, slug)
        return err("server required")
    end

    local tool_name = args.tool_name
    if type(tool_name) ~= "string" or tool_name == "" then
        mcp_tools.log_mcp_call("call_tool", server, tool_name, "tool_name required", user_id, slug)
        return err("tool_name required")
    end

    local arguments = args.arguments
    if type(arguments) ~= "table" then
        local message = "arguments required: expected an object containing the target MCP tool arguments"
        mcp_tools.log_mcp_call("call_tool", server, tool_name, message, user_id, slug)
        return err(message)
    end

    local client, cerr = ctx.get_mcp_client(server, {
        cwd = ctx.base,
        unrestricted_git = ctx.unrestricted_git,
        user_id = user_id,
        slug = slug,
    })
    if not client then
        mcp_tools.log_mcp_call("call_tool", server, tool_name, cerr, user_id, slug)
        return err(tostring(cerr))
    end
    mcp_tools.log_mcp_call("call_tool", server, tool_name, nil, user_id, slug)
    local result, rerr = client:call_tool(tool_name, arguments,
        {tool_call_id = opts.tool_call_id, thread_id = opts.thread_id,
            is_stopped = opts.is_stopped})
    if rerr then
        mcp_tools.log_mcp_call("call_tool", server, tool_name, "error=" .. tostring(rerr), user_id, slug)
        return err(tostring(rerr))
    end
    mcp_tools.log_mcp_result("call_tool", server, tool_name, result, user_id, slug)
    return ctx.encode_and_maybe_spill(
        { result = result }, ctx.base, "mcp_call", nil, ctx.inline_limit)
end

return M
