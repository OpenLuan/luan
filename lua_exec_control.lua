-- Execution-scoped cooperative cancellation. No scheduling or forced coroutine close.
local M = {}
local stacks = setmetatable({}, {__mode = "k"})
local active = setmetatable({}, {__mode = "k"})
local main = {}
local function key() return coroutine.running() or main end
function M.current()
    local stack = stacks[key()]
    return stack and stack[#stack]
end
function M.push(options)
    local token = M.current()
    if not token then
        options = options or {}
        token = {is_stopped = options.is_stopped, user_id = options.user_id,
            session_id = options.session_id, cancelled = false}
        active[token] = true
    end
    local co = key()
    local stack = stacks[co] or {}
    stacks[co] = stack
    stack[#stack + 1] = token
    return token
end
function M.pop()
    local co = key()
    local stack = stacks[co]
    if stack then
        stack[#stack] = nil
        if #stack == 0 then stacks[co] = nil end
    end
end
function M.cancel_session(user_id, session_id)
    if session_id == nil then return end
    for token in pairs(active) do
        if token.user_id == user_id and token.session_id == session_id then token.cancelled = true end
    end
end
function M.stopped(token)
    token = token or M.current()
    if not token then return false end
    if not token.cancelled and type(token.is_stopped) == "function" then
        local ok, stopped = pcall(token.is_stopped)
        if not ok or stopped then token.cancelled = true end
    end
    return token.cancelled
end
function M.check()
    local token = M.current()
    if M.stopped(token) then error("execution cancelled", 0) end
    if token and token.failure then error(token.failure, 0) end
end
-- Bind children to the token at creation, not to whoever resumes them later.
function M.bind(co, token)
    if token then stacks[co] = {token} end
end
function M.release(co) stacks[co] = nil end
function M.sandbox_api(check)
    local function protected(fn, ...)
        check()
        local result = table.pack(pcall(fn, ...))
        check()
        return table.unpack(result, 1, result.n)
    end
    local function extended(fn, handler, ...)
        check()
        local result = table.pack(xpcall(fn, function(err)
            if M.stopped() or (M.current() and M.current().failure) then return err end
            check()
            return handler(err)
        end, ...))
        check()
        return table.unpack(result, 1, result.n)
    end
    local api = {}
    api.create = function(fn)
        local token = M.current()
        local co = coroutine.create(function(...)
            check()
            local result = table.pack(fn(...))
            check()
            return table.unpack(result, 1, result.n)
        end)
        M.bind(co, token)
        if token and token.hook then debug.sethook(co, token.hook, "", 100000) end
        return co
    end
    api.resume = function(co, ...)
        check()
        local stack = stacks[co]
        local token = stack and stack[#stack]
        if not token then
            token = M.current()
            M.bind(co, token)
            if token and token.hook then debug.sethook(co, token.hook, "", 100000) end
        end
        if M.stopped(token) then error("execution cancelled", 0) end
        if token and token.failure then error(token.failure, 0) end
        local result = table.pack(coroutine.resume(co, ...))
        if coroutine.status(co) == "dead" then M.release(co) end
        check()
        if M.stopped(token) then error("execution cancelled", 0) end
        if token and token.failure then error(token.failure, 0) end
        return table.unpack(result, 1, result.n)
    end
    api.wrap = function(fn)
        local co = api.create(fn)
        return function(...)
            local result = table.pack(api.resume(co, ...))
            if not result[1] then error(result[2], 2) end
            return table.unpack(result, 2, result.n)
        end
    end
    api.yield = function(...)
        check()
        local result = table.pack(coroutine.yield(...))
        check()
        return table.unpack(result, 1, result.n)
    end
    api.running, api.status, api.isyieldable = coroutine.running, coroutine.status, coroutine.isyieldable
    return protected, extended, api
end
return M
