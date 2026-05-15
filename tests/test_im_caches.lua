-- Offline IM retention tests; HTTP, database and adapter lifecycle are mocked.
local json = require "fan.json"
return function()
    local root, now = WORKDIR or "", 1000
    local clock = {time = function() return now end}
    local base_env = setmetatable({os = clock}, {__index = _G})
    local manager = assert(loadfile(root .. "cache_manager.lua", "t", base_env))()
    local requests, fail = 0, false
    local modules = {
        ["fan.json"] = json, fan = {}, lfs = {}, multimodal = {}, ctxpool = {},
        base64 = {encode = function(value) return value end}, cache_manager = manager,
        md5 = {new = function()
            local value
            return {update = function(self, text) value = text; return self end, digest = function() return value end}
        end},
        ["fan.http"] = {post = function(opts)
            assert(opts.url:match("^https://im[%w%-]*%.invalid/ilink/bot/getconfig$"), "unexpected HTTP")
            requests = requests + 1
            if fail then return {responseCode = 500, body = "{}"} end
            return {responseCode = 200, body = json.encode({typing_ticket = "ticket-" .. requests})}
        end},
    }
    local env = setmetatable({os = clock, require = function(name) return assert(modules[name], name) end}, {__index = _G})
    local adapter = assert(loadfile(root .. "im_adapters_weixin.lua", "t", env))()
    local resolve = adapter._test.resolve_typing_ticket
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local function opts(account, token, url, peer)
        return {account_id = account or "account-a", token = token or "token-a",
            base_url = url or "https://im.invalid", peer_id = peer or "peer-a"}
    end
    local first = resolve(opts())
    check("same scope reuses typing ticket", first == resolve(opts()) and requests == 1)
    resolve(opts("account-b")); resolve(opts(nil, "token-b")); resolve(opts(nil, nil, "https://im-other.invalid")); resolve(opts(nil, nil, nil, "peer-b"))
    check("typing tickets isolate account credentials URL and peer", requests == 5 and manager.snapshot().items[1].count == 5)
    now = 1299
    check("typing TTL valid before expiry", resolve(opts()) == first and requests == 5)
    now = 1300
    check("typing hits do not renew TTL", resolve(opts()) ~= first and requests == 6)
    manager.configure({["im.typing_tickets"] = 1}); resolve(opts("account-b"))
    check("typing shrink enforces bound", manager.snapshot().items[1].count == 1)
    manager.configure({["im.typing_tickets"] = 0})
    local before = requests
    resolve(opts()); resolve(opts())
    check("typing zero disables retention", requests == before + 2 and manager.snapshot().items[1].count == 0)
    manager.configure({["im.typing_tickets"] = 8})
    local context_a, context_b = opts(), opts()
    context_a.context_token, context_b.context_token = "context-a", "context-b"
    local context_ticket = resolve(context_a)
    check("typing tickets isolate request context", context_ticket ~= resolve(context_b)
        and resolve(context_a) == context_ticket)
    manager.clear("im.typing_tickets"); fail = true
    check("failed ticket fetch is not retained", resolve(opts()) == nil and manager.snapshot().items[1].count == 0)
    fail = false; resolve(opts())
    check("typing clear does not start transport", manager.clear("im.typing_tickets").ok and manager.snapshot().items[1].count == 0)
    local state
    local install = {install = function(_, shared) state = shared end}
    local core_modules = {["fan.json"] = json, im_core_binding = install, im_core_policy = install, im_core_deliver = install}
    local core_env = setmetatable({require = function(name) return assert(core_modules[name], name) end}, {__index = _G})
    assert(loadfile(root .. "im_core.lua", "t", core_env))()
    for i = 1, 2050 do state.remember_raw_ref("peer-" .. i, {context_token = "context-" .. i}) end
    manager.clear("all")
    check("business context survives clear under retention pressure", state.raw_ref_cache["peer-1"].context_token == "context-1"
        and state.raw_ref_cache["peer-2050"].context_token == "context-2050")
    state.remember_raw_ref("peer-1", {context_token = "latest"})
    check("latest raw reference replaces prior context without eviction", state.raw_ref_cache["peer-1"].context_token == "latest")
    print("IM cache checks=" .. count)
    return true
end
