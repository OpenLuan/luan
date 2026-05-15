-- curlimp_facade.lua: the single in-process browser TLS fingerprint backend.
-- Both Linux and Apple builds expose the native curlimp binding. Apple links
-- libcurl-impersonate directly, so ordinary HTTP and fingerprinted requests
-- share one libcurl implementation and lifecycle.

local M = {}

local resolved_impl = nil
local resolved_tag = nil

local function resolve()
    if resolved_impl ~= nil then return resolved_impl, resolved_tag end

    local ok_native, native = pcall(require, "curlimp")
    if ok_native and type(native) == "table" and type(native.request) == "function"
       and not native._mock then
        resolved_impl = native
        resolved_tag = "inproc"
        return resolved_impl, resolved_tag
    end

    resolved_impl = false
    resolved_tag = "none"
    return resolved_impl, resolved_tag
end

function M.request(args)
    local impl = resolve()
    if not impl then return nil, "no curlimp backend available" end
    return impl.request(args)
end

function M.backend()
    local _, tag = resolve()
    return tag or "none"
end

return M
