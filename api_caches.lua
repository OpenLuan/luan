-- Root browser controls for explicitly registered process-local caches.
local H = require "api_helpers"
local Auth = require "api_auth"
local Config = require "api_config"
local manager = require "cache_manager"
-- Register lazy data-cache adapters without starting transports or network requests.
require "providers.openai-responses"
require "providers.sap_ai_core"
require "cdp"
require "im_adapters_weixin"

local M = {}
function M.get(req, resp)
    if not Auth.require_web_root(req, resp) then return end
    return H.json_resp(resp, manager.snapshot())
end
function M.put(req, resp)
    if not Auth.require_web_root(req, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    local cfg = Config.read_config()
    local limits, err = manager.validate(data.limits, cfg.cache_limits)
    if not limits then return H.error_resp(resp, 400, err) end
    cfg.cache_limits = limits
    if not Config.write_config(cfg) then return H.error_resp(resp, 500, "Failed to save cache limits") end
    manager.configure(limits)
    return H.json_resp(resp, manager.snapshot())
end
function M.clear(req, resp)
    if not Auth.require_web_root(req, resp) then return end
    local data = H.parse_json_body(req, resp)
    if not data then return end
    if type(data.id) ~= "string" then return H.error_resp(resp, 400, "Unknown cache") end
    local result, err = manager.clear(data.id)
    if not result then return H.error_resp(resp, 400, err) end
    return H.json_resp(resp, result)
end
return M
