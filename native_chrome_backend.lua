-- native_chrome_backend.lua: CDP transport backend that forwards CDP primitives
-- to the app's native Chrome MCP over its generic passthrough tools
-- (http_command / page_command / browser_command). Installed into cdp.lua via
-- cdp.set_native_backend() so the full 50-tool chrome-devtools client keeps its
-- composite handlers but talks to the native (single-instance, authenticated)
-- Chrome manager instead of opening its own connections.
--
-- Backend contract (see cdp.lua set_native_backend):
--   http_json(path) -> decoded JSON table | nil, err
--   ws_command(ws_url, method, params, route_session_id, timeout_sec) -> result | nil, err
--   route_session_id selects the persistent native connection; params.sessionId
--   remains the CDP protocol parameter for Target.detachFromTarget.
--   close() -> teardown (optional)

local mcp_client_http = require "mcp_client_http"
local json = require "fan.json"

local M = {}

-- Decode a native tool result {content=[{type="text", text=...}], isError?}.
local function tool_result(resp)
  if not resp then return nil, "no response" end
  local text = ""
  if type(resp.content) == "table" and resp.content[1] then
    text = tostring(resp.content[1].text or "")
  end
  if resp.isError == true then
    return nil, (text ~= "" and text or "native chrome mcp error")
  end
  if text == "" or text == "{}" then
    return json.object()
  end
  local ok, data = pcall(json.decode, text)
  if not ok then
    return nil, "native chrome mcp returned non-JSON: " .. text:sub(1, 200)
  end
  return data
end

-- Connect to the native Chrome MCP endpoint and build the backend.
-- opts: { url = "http://127.0.0.1:9323/mcp", headers = {Authorization=...} }
function M.connect(opts)
  opts = opts or {}
  if not opts.url or opts.url == "" then
    return nil, "native chrome mcp url required"
  end
  local client, cerr = mcp_client_http.connect({
    url = opts.url,
    headers = opts.headers,
    clientInfo = { name = "luan-native-chrome-backend", version = "1.0" },
  })
  if not client then return nil, "native chrome mcp connect failed: " .. tostring(cerr) end

  -- Capability check: the running app build must expose the generic CDP
  -- passthrough tools, otherwise fail fast so callers can fall back to the
  -- direct CDP client (avoids "unknown tool" errors on stale app builds).
  local tools, terr = client:list_tools()
  if not tools then
    pcall(function() client:close() end)
    return nil, "native chrome mcp list_tools failed: " .. tostring(terr)
  end
  local have = {}
  for _, t in ipairs(tools) do
    if type(t) == "table" and t.name then have[t.name] = true end
  end
  for _, need in ipairs({ "http_command", "page_command", "browser_command" }) do
    if not have[need] then
      pcall(function() client:close() end)
      return nil, "native chrome mcp missing passthrough tool: " .. need ..
                  " (rebuild the app; stale build without generic CDP tools)"
    end
  end

  -- WS health probe: a stale/buggy app build would surface as `wsFailed` on
  -- every page/browser WS command while the tools still list fine. Probe once
  -- (Target.getTargets over the browser WS) so callers fall back to the direct
  -- CDP client instead of failing per-call.
  local probe, perr = client:call_tool("browser_command", {
    method = "Target.getTargets", params = json.object(),
  })
  if not probe or probe.isError == true then
    pcall(function() client:close() end)
    local why = perr or (probe and probe.content and probe.content[1]
                         and tostring(probe.content[1].text)) or "unknown"
    return nil, "native chrome mcp WS probe failed: " .. tostring(why):sub(1, 200) ..
                " (rebuild the app; CDP WS not working)"
  end

  local state = {
    client = client,
    browser_ws = nil,   -- browser WebSocket URL (from /json/version)
    ws_to_id = {},      -- page wsUrl -> targetId
  }

  local backend = {}

  -- GET /json/version (native side also runs ensureChrome).
  local function version(timeout_sec)
    local resp, err = client:call_tool("http_command", { method = "GET", path = "/json/version" }, timeout_sec)
    if not resp then return nil, err end
    return tool_result(resp)
  end

  -- Refresh wsUrl->targetId map from /json/list (and browser wsUrl lazily).
  local function refresh_targets(timeout_sec)
    local list, lerr = backend.http_json("/json/list", timeout_sec)
    if not list then return nil, lerr end
    local map = {}
    if type(list) == "table" then
      for _, t in ipairs(list) do
        if type(t) == "table" and t.webSocketDebuggerUrl then
          map[t.webSocketDebuggerUrl] = t.id
        end
      end
    end
    state.ws_to_id = map
    local v, verr = version(timeout_sec)
    if not v then return nil, verr end
    state.browser_ws = v.webSocketDebuggerUrl
    return true
  end

  -- http_json replacement: path like /json/version, /json/list,
  -- /json/new?url=..., /json/activate/{id}, /json/close/{id}.
  function backend.http_json(path, timeout_sec)
    local method = "GET"
    if path:match("^/json/new") or path:match("^/json/activate") or path:match("^/json/close") then
      method = "PUT"
    end
    local resp, err = client:call_tool("http_command", { method = method, path = path }, timeout_sec)
    if not resp then return nil, err end
    return tool_result(resp)
  end

  -- ws_command: resolve the ws url to a target, then page_command /
  -- browser_command on the native side.
  function backend.ws_command(ws_url, method, params, route_session_id, timeout_sec)
    local id = state.ws_to_id[ws_url]
    if not id then
      local ok, rerr = refresh_targets(timeout_sec)
      if not ok then return nil, rerr end
      id = state.ws_to_id[ws_url]
    end
    local args = { method = method, params = params or json.object() }
    if route_session_id then
      args.sessionId = route_session_id
      if method ~= "Target.detachFromTarget" then
        args.cdpSessionId = route_session_id
      end
    end

    if state.browser_ws and ws_url == state.browser_ws then
      local resp, err = client:call_tool("browser_command", args, timeout_sec)
      if not resp then return nil, err end
      return tool_result(resp)
    end
    if not id then
      return nil, "no target id for ws url (page may have closed): " .. tostring(ws_url)
    end
    args.id = id
    local resp, err = client:call_tool("page_command", args, timeout_sec)
    if not resp then return nil, err end
    return tool_result(resp)
  end

  function backend.close()
    pcall(function() client:close() end)
  end

  return backend
end

return M
