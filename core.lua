-- luan/core.lua — Luan application entry point (`fan core.lua`).
--
-- Luan keeps its own entry instead of webase's core.lua (which pins the Lua
-- httpd backend); the framework modules it requires (route, service, webfile,
-- mapping, mimetypes, lru, weakify, json shim) come from the luafan2 runtime:
-- the flattened /root/ tree in the release images for Docker builds, and the
-- build_runtime.sh layer2 copy for native builds.

print("core.lua")

_S = {conn_count = 0}
connmap = {}

local _S = _S
local connmap = connmap

local fan = require "fan"
-- Restore v1 flat POSIX helpers for Luan code; fan.compat is idempotent.
require "fan.compat"
local config = require "config"

local httpd = require "fan.httpd"

local route = require "route"
local utils = require "fan.utils"
local mapping = require "mapping"

local webfile = require "webfile"

-- Default CA bundle for outbound HTTPS via fan.http (libcurl + OpenSSL):
-- the runtime ships Mozilla's cacert.pem under WORKDIR. Without this,
-- OpenSSL falls back to its compile-time default directory (not present on
-- macOS), which fails with "unable to get local issuer certificate (20)"
-- for every provider / webhook call. Per-request opts.cainfo still wins.
do
  local ok_ca, ssl_ca = pcall(require, "ssl_ca")
  if ok_ca and type(ssl_ca) == "table" and type(ssl_ca.init) == "function" then
    ssl_ca.init()
  else
    local cacert = (WORKDIR or "") .. "cacert.pem"
    local f = io.open(cacert, "rb")
    if f then
      f:close()
      local ok_http, http = pcall(require, "fan.http")
      if ok_http and http and http.cainfo then
        http.cainfo(cacert)
      end
    end
  end
end

local service = require "service"
print(service.start())
require "api_caches"
local cache_manager = require "cache_manager"
local cache_config = require("config_utils").read_global_config()
local migrated, cache_err = cache_manager.load_persisted(cache_config.cache_limits)
if not migrated then print("[cache] invalid persisted limits: " .. tostring(cache_err))
elseif #migrated.ignored > 0 then
  print("[cache] ignored obsolete/invalid persisted policies: " .. table.concat(migrated.ignored, ", "))
end

math.randomseed(utils.gettime())

function onService(req, resp)
  req.path = mapping[req.path] or req.path

  if not route.web(req, resp) then
    return webfile.web(req, resp)
  end
end

local serv2, bind_err = httpd.bind{
  host = config.service_host,
  port = config.service_port,
  onService = onService,
}

if not serv2 then
  -- httpd.bind returns (nil, err) on failure (port in use, permission
  -- denied, invalid host, ...). Raise a human-readable error so embedders
  -- (LuaBridge on the native host, Docker in the CI image) surface it
  -- instead of "attempt to index a nil value".
  error(string.format(
    "httpd.bind failed on %s:%s: %s",
    tostring(config.service_host), tostring(config.service_port),
    tostring(bind_err or "unknown")), 0)
end

if serv2.host and serv2.port then
  print(serv2.host, serv2.port)
else
  print(tostring(config.service_host), tostring(config.service_port))
end

fan.loop()

-- After the event loop exits (fan.loop_break / SIGTERM in an embedder),
-- run shutdown hooks so services can release DB handles and external
-- resources before lua_close. Service modules append to _SHUTDOWN_HOOKS.
if _SHUTDOWN_HOOKS then
  for _, fn in ipairs(_SHUTDOWN_HOOKS) do
    pcall(fn)
  end
end
