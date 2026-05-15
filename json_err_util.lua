-- Shared JSON encode/decode error formatting for sandbox + agent tools.
-- Call-site detection lives in the C JSON encoder (require "fan.json");
-- this module owns short messages, wrapper-site rewrite when an exec context
-- is known, and [user slug unit] tags.

local M = {}

function M.short_err(msg)
    msg = tostring(msg or "unknown error")
    local cut = msg:find("[\r\n]%s*stack traceback:") or msg:find("stack traceback:")
    if cut then msg = msg:sub(1, cut - 1) end
    msg = msg:gsub("%s*at %[C%]:%-?%d+:?", " ")
    msg = msg:gsub("%s+", " "):match("^%s*(.-)%s*$") or msg
    if #msg > 400 then msg = msg:sub(1, 400) .. "..." end
    return msg
end

function M.ctx_bits(ctx)
    local bits = {}
    if not ctx then return bits end
    if ctx.user_id ~= nil then bits[#bits + 1] = "user=" .. tostring(ctx.user_id) end
    if ctx.slug then bits[#bits + 1] = "slug=" .. tostring(ctx.slug) end
    if ctx.kind and ctx.name then
        bits[#bits + 1] = tostring(ctx.kind) .. "=" .. tostring(ctx.name)
    elseif ctx.name then
        bits[#bits + 1] = tostring(ctx.name)
    end
    if ctx.req and ctx.req ~= "" then bits[#bits + 1] = "req=" .. tostring(ctx.req) end
    return bits
end

function M.ctx_suffix(ctx)
    local bits = M.ctx_bits(ctx)
    if #bits == 0 then return "" end
    return " [" .. table.concat(bits, " ") .. "]"
end

-- Escape % for use as a gsub replacement string (%% -> literal %).
local function gsub_repl(s)
    return tostring(s):gsub("%%", "%%%%")
end

-- When the stack only shows pcall wrappers, rewrite misleading sites to ctx.name.
local function rewrite_wrapper_site(reason, name)
    local at = "at " .. gsub_repl(name)
    return reason
        :gsub("at service%.site_routes:%-?%d+", at)
        :gsub("at handle%.api:%-?%d+", at)
        :gsub("at handle/api%.lua:%-?%d+", at)
        :gsub("at agent_tools%.lua:%-?%d+", at)
        :gsub("at agent_tools:%-?%d+", at)
        :gsub("at _amalgamated%.lua:%-?%d+", at)
        :gsub("at %?", at)
end

-- raw: error from json.encode; ctx: optional {user_id, slug, kind, name, req}
function M.format_encode_failure(raw, ctx)
    local reason = M.short_err(raw)
    if ctx and ctx.name then
        reason = rewrite_wrapper_site(reason, tostring(ctx.name))
    end
    return reason .. M.ctx_suffix(ctx)
end

return M
