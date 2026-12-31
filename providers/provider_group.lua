-- Provider Group adapter.
-- Implements failover across a list of member providers.
-- Unlike other adapters, this one implements a high-level `call` method
-- rather than build_request/process_chunk/build_response, because it
-- orchestrates multiple sub-calls to different adapters.

local json = require "fan.json"
local fan = require "fan"
local provider_persistence = require "provider_persistence"

local M = {}
local TERMINAL_ERROR_PREFIX = "__terminal__:"
local STREAM_INCOMPLETE_PREFIX = "__stream_incomplete__:"

--- High-level call that iterates group members with failover.
-- @param config   table with _group_name, _group_members, _all_providers, _user_id, _read_config_for_user, ai_timeout, ai_retries
-- @param messages conversation messages
-- @param tools    tool definitions
-- @param send_event  callback for streaming events (may be nil)
-- @param is_stopped  function returning true when cancelled (may be nil)
-- @param call_impl   the low-level streaming call function (from ai_streaming)
-- @param attempt     outer retry attempt number
-- @param gemini_thinking_fallback whether the current retry already disabled thinking
function M.call(config, messages, tools, send_event, is_stopped, call_impl, attempt, gemini_thinking_fallback)
    local noop = function() end
    send_event = send_event or noop

    local group_name = config._group_name or ""
    local user_id = config._user_id
    local base_timeout = tonumber(config.ai_timeout) or 300
    local last_err
    local terminal_err

    local all_providers = config._all_providers or {}
    local group_members = config._group_members or {}

    -- Resolve member names to provider objects
    local members = {}
    for _, name in ipairs(group_members) do
        local found = false
        for _, p in ipairs(all_providers) do
            if p.name == name and not p.disabled then
                table.insert(members, p)
                found = true
                break
            end
        end
        if not found then
            print("[provider-group] " .. group_name .. ": member '" .. name .. "' not found in all_providers (" .. #all_providers .. " total)")
        end
    end

    table.sort(members, function(a, b)
        return (a.fail_count or 0) < (b.fail_count or 0)
    end)

    if #members == 0 then
        local available = {}
        for _, p in ipairs(all_providers) do table.insert(available, p.name or "?") end
        print("[provider-group] " .. group_name .. ": no members found! group.members=" .. json.encode(group_members) .. " available=" .. json.encode(available))
        return nil, "no members resolved in group"
    end

    -- Track which providers had their fail_count changed during this call,
    -- so we can persist them once at the end.
    local dirty = {}
    local function mark_dirty(p)
        dirty[p.name] = {
            scope = p._scope == "global" and "global" or "user",
            fail_count = p.fail_count or 0,
        }
    end

    -- Single pass: try each member once, failover on failure
    local ctx_tag = config._context or ""
    if ctx_tag ~= "" then ctx_tag = " [" .. ctx_tag .. "]" end
    if #members ~= #group_members then
        print("[provider-group]" .. ctx_tag .. " " .. group_name .. ": resolved " .. #members .. "/" .. #group_members .. " members")
    end
    local function flush()
        if user_id and next(dirty) ~= nil then
            provider_persistence.persist(user_id, dirty)
        end
    end
    local group_fallback = gemini_thinking_fallback
    for i, member in ipairs(members) do
        if is_stopped and is_stopped() then flush(); return nil, "stopped" end

        -- Validate model is available before attempting
        local model = (type(member.model) == "string" and member.model ~= "") and member.model or nil
        if not model then
            print("[provider-group]" .. ctx_tag .. " " .. group_name .. ": " .. (member.name or "?") .. " skipped (model not configured)")
            send_event({type = "provider_failover", failed = member.name, error = "model not configured"})
        else
            config.provider = member
            config.ai_model = nil  -- let apply_to_config resolve from member
            config.ai_timeout = base_timeout

            print("[provider-group]" .. ctx_tag .. " " .. group_name .. ": trying " .. member.name .. " (" .. i .. "/" .. #members .. ")")
            local member_fallback = group_fallback and member.type == "gemini"
            local msg, err, finish, iter_usage, used_fallback = call_impl(config, messages, tools, send_event, is_stopped,
                attempt, false, member_fallback)
            if used_fallback then group_fallback = true end
            if type(err) == "string"
                and err:sub(1, #STREAM_INCOMPLETE_PREFIX) == STREAM_INCOMPLETE_PREFIX then
                -- Do not fail over or retry a partially consumed Responses stream.
                flush()
                return msg, err, finish, iter_usage, used_fallback
            end
            if msg and (msg.content or msg.tool_calls) then
                if (member.fail_count or 0) ~= 0 then
                    member.fail_count = nil
                    mark_dirty(member)
                end
                config.ai_provider_display = group_name
                config.ai_provider_type = "provider_group"
                config.provider = nil
                config.ai_timeout = base_timeout
                local tokens = ""
                if iter_usage then
                    local pt = iter_usage.prompt_tokens or (iter_usage.usage and iter_usage.usage.prompt_tokens) or 0
                    local ct = iter_usage.completion_tokens or (iter_usage.usage and iter_usage.usage.completion_tokens) or 0
                    tokens = " (tokens: " .. pt .. "+" .. ct .. ")"
                end
                print("[provider-group]" .. ctx_tag .. " " .. group_name .. ": " .. member.name .. " ok" .. tokens)
                flush()
                return msg, err, finish, iter_usage, used_fallback
            end
            if msg and not msg.content and not msg.tool_calls then
                err = err or "empty response from provider"
                print("[provider-group]" .. ctx_tag .. " " .. group_name .. ": " .. member.name .. " returned empty response, treating as failure")
            end
            if err == "stopped" then flush(); return nil, "stopped" end

            member.fail_count = (member.fail_count or 0) + 1
            mark_dirty(member)
            last_err = err
            local display_err = err
            if type(err) == "string"
                and err:sub(1, #TERMINAL_ERROR_PREFIX) == TERMINAL_ERROR_PREFIX then
                terminal_err = err
                display_err = err:sub(#TERMINAL_ERROR_PREFIX + 1)
            end
            print("[provider-group]" .. ctx_tag .. " " .. group_name .. ": " .. member.name .. " failed (" .. (display_err or "unknown") .. ")")
            send_event({type = "provider_failover", failed = member.name, error = display_err})
        end
    end

    local final_err = terminal_err or last_err or "all providers in group failed"
    print("[provider-group]" .. ctx_tag .. " " .. group_name .. " all " .. #members .. " members failed, last_err=" .. final_err)
    config.ai_provider_type = "provider_group"
    config.provider = nil
    config.ai_timeout = base_timeout
    flush()
    return nil, final_err, nil, nil, group_fallback
end

-- Stub methods so providers_mod.get("provider_group") doesn't crash
-- if someone accidentally calls these.
function M.build_request() return nil end
function M.new_state() return {} end
function M.process_chunk() return {} end
function M.build_response() return nil end
function M.parse_response() return nil end

return M
