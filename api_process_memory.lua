-- Root-browser-only diagnostics; sampling never changes GC or allocator policy.
local H = require "api_helpers"
local Auth = require "api_auth"
local memory = require "process_memory"
local M = {}
function M.get(req, resp)
    if not Auth.require_web_root(req, resp) then return end
    resp:addheader("Cache-Control", "no-store")
    return H.json_resp(resp, memory.snapshot())
end
return M
