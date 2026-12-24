-- mcp_client_chrome_devtools.lua: Built-in Chrome DevTools MCP client.
-- No subprocess: this client speaks CDP directly to a Chrome remote-debugging
-- endpoint via cdp.lua (HTTP /json/version + raw WebSocket). Ported from the
-- cdc0d854 site's `handle/api.lua` action map.
--
-- Motivation: the upstream `npx chrome-devtools-mcp` cannot read HttpOnly
-- cookies (puppeteer filters them). This native-CDP path can, because
-- `Network.getCookies` returns HttpOnly cookies unchanged.
--
-- Config schema: mcp_servers entry with
--   { name, transport = "chrome-devtools", default_endpoint = "http://127.0.0.1:9222" }
-- Each tool call accepts an optional `endpoint` argument overriding the default.

local cdp = require("cdp")
local json = require("fan.json")

local M = {}
local mt = {}
mt.__index = mt

local function chrome_launch_hint(message)
  local text = tostring(message or "")
  local lower = text:lower()
  if lower:find("无法连接", 1, true)
      or lower:find("连接超时", 1, true)
      or lower:find("no chrome", 1, true)
      or lower:find("endpoint unavailable", 1, true)
      or lower:find("websocket 升级失败", 1, true)
      or lower:find("connect failed", 1, true)
      or lower:find("unreachable", 1, true)
  then
    return text .. "；请调用 launch_chrome 启动 Chrome，然后重试。"
  end
  return text
end

local function detect_headless(endpoint)
  local command_line, err = cdp.browser_command(endpoint, "Browser.getBrowserCommandLine", {})
  if not command_line or type(command_line.arguments) ~= "table" then
    return nil, err or "Browser.getBrowserCommandLine unavailable"
  end
  for _, arg in ipairs(command_line.arguments) do
    if tostring(arg) == "--headless" or tostring(arg):match("^%-%-headless=") then
      return true
    end
  end
  return false
end

-- ---------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------

local function normalize_endpoint(ep)
  if type(ep) ~= "string" or ep == "" then
    return nil, "endpoint required (or set default_endpoint on the MCP server)"
  end
  ep = ep:gsub("/+$", "")
  if not ep:match("^https?://") then ep = "http://" .. ep end
  return ep
end

local function pick_endpoint(client, args)
  local raw = (args and args.endpoint) or client._default_endpoint
  return normalize_endpoint(raw)
end

-- Parse a JSON-string field if present, else nil. Returns (value, err) where
-- err="bad json" indicates malformed; nil means "field not provided".
local function opt_json(v)
  if v == nil then return nil end
  if type(v) == "table" then return v end
  if type(v) ~= "string" or v == "" then return nil end
  local ok, d = pcall(json.decode, v)
  if not ok then return nil, "not valid JSON" end
  return d
end

-- ---------------------------------------------------------------------------
-- Tool schemas (50 tools). Every input schema includes an optional `endpoint`.
-- ---------------------------------------------------------------------------

local function ep_prop()
  return {
    type = "string",
    description = "CDP endpoint like http://127.0.0.1:9222. Omit to use the server default.",
  }
end

local function schema(props, required)
  props = props or {}
  props.endpoint = props.endpoint or ep_prop()
  return {
    type = "object",
    properties = props,
    required = json.array(required or {}),
  }
end

local TOOLS = {
  -- ---------- discovery ----------
  {name = "version",     description = "Browser + protocol version (also connectivity probe).",
   inputSchema = schema()},
  {name = "list_pages",  description = "List all Chrome debug targets (pages + workers).",
   inputSchema = schema()},
  {name = "find_page",   description = "Look up a single page by targetId.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "new_page",    description = "Open a new page (Target.createTarget). Returns the new page id.",
   inputSchema = schema({url = {type = "string", description = "initial URL (default about:blank)"}})},
  {name = "close_page",  description = "Close a page by targetId.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},

  -- ---------- navigation / JS / screenshot ----------
  {name = "navigate", description = "Navigate a page (Page.navigate / reload / history back/forward).",
   inputSchema = schema({
     id   = {type = "string"},
     url  = {type = "string"},
     wait = {type = "number", description = "seconds to poll readyState (default 5)"},
     type = {type = "string", description = "url | back | forward | reload (default url)"},
     ignoreCache = {type = "boolean"},
   }, {"id"})},
  {name = "evaluate", description = "Run JS in the page context (Runtime.evaluate, awaitPromise + returnByValue).",
   inputSchema = schema({id = {type = "string"}, expression = {type = "string"},
     timeout = {type = "number", exclusiveMinimum = 0, maximum = 300, default = 30,
       description = "Command wait in seconds (default 30, maximum 300); does not terminate page JavaScript."}}, {"id", "expression"})},
  {name = "screenshot", description = "Capture a screenshot (default JPEG q=70). Optional fullPage / element uid.",
   inputSchema = schema({
     id      = {type = "string"},
     format  = {type = "string", description = "jpeg | png | webp (default jpeg)"},
     quality = {type = "integer", description = "0-100 (JPEG/WEBP only)"},
     fullPage = {type = "boolean"},
     uid     = {type = "string", description = "CSS-path element uid from take_snapshot"},
   }, {"id"})},
  {name = "page_command", description = "Send a raw CDP command to the page target (Page.* / DOM.* / Runtime.* / etc). A sessionId from Target.attachToTarget is kept on its owning persistent connection until Target.detachFromTarget or disconnect.",
   inputSchema = schema({
     id = {type = "string"},
     method = {type = "string", description = "e.g. Page.getLayoutMetrics"},
     params = {description = "params (JSON string or object)"},
     sessionId = {type = "string", description = "flat session id returned by Target.attachToTarget(flatten=true); routed to its persistent connection"},
   }, {"id", "method"})},
  {name = "browser_command", description = "Send a raw CDP command to the browser target (Target.* / Extensions.* / etc). Target.attachToTarget(flatten=true) creates a persistent session for later commands.",
   inputSchema = schema({
     method = {type = "string"},
     params = {description = "params (JSON string or object)"},
     sessionId = {type = "string", description = "flat session id returned by Target.attachToTarget(flatten=true); routed to its persistent connection"},
   }, {"method"})},

  -- ---------- proxy (via MV3 extension SW) ----------
  {name = "set_proxy", description = "Set Chrome's page proxy via an MV3 proxy extension (Chrome 149+).",
   inputSchema = schema({
     ext_id     = {type = "string", description = "extension id (required)"},
     ext_path   = {type = "string", description = "absolute path to the unpacked extension directory (used to wake SW)"},
     mode       = {type = "string", description = "direct | fixed_servers | pac_script"},
     servers    = {description = "array of server URLs, e.g. [\"http://127.0.0.1:7890\"]"},
     bypassList = {description = "array of bypass patterns"},
     pacScript  = {type = "string", description = "PAC FindProxyForURL body"},
   }, {"ext_id", "mode"})},
  {name = "query_proxy", description = "Read the current Chrome proxy configuration through the proxy extension.",
   inputSchema = schema({
     ext_id   = {type = "string"},
     ext_path = {type = "string"},
   }, {"ext_id"})},

  -- ---------- input automation ----------
  {name = "take_snapshot", description = "Text a11y-style snapshot; each line starts with [cssPath] which is the uid used by click/hover/fill.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "click", description = "Click an element by uid.",
   inputSchema = schema({
     id  = {type = "string"},
     uid = {type = "string"},
     dblClick = {type = "boolean"},
     includeSnapshot = {type = "boolean"},
   }, {"id", "uid"})},
  {name = "click_at", description = "Click at absolute viewport (x, y).",
   inputSchema = schema({
     id = {type = "string"}, x = {type = "number"}, y = {type = "number"},
     dblClick = {type = "boolean"},
   }, {"id", "x", "y"})},
  {name = "hover", description = "Hover over an element by uid.",
   inputSchema = schema({id = {type = "string"}, uid = {type = "string"}}, {"id", "uid"})},
  {name = "drag", description = "Drag from one uid to another.",
   inputSchema = schema({
     id = {type = "string"}, from_uid = {type = "string"}, to_uid = {type = "string"},
   }, {"id", "from_uid", "to_uid"})},
  {name = "fill", description = "Fill an input / textarea / select / checkbox (React-friendly).",
   inputSchema = schema({
     id = {type = "string"}, uid = {type = "string"}, value = {type = "string"},
   }, {"id", "uid", "value"})},
  {name = "fill_form", description = "Fill several form fields in one call.",
   inputSchema = schema({
     id = {type = "string"},
     elements = {description = "array of {uid, value} (JSON string or array)"},
   }, {"id", "elements"})},
  {name = "type_text", description = "Type text into the focused element; optional trailing key (e.g. Enter).",
   inputSchema = schema({
     id = {type = "string"}, text = {type = "string"}, submitKey = {type = "string"},
   }, {"id", "text"})},
  {name = "press_key", description = "Press a key or chord (e.g. Enter, Control+A, Control+Shift+R).",
   inputSchema = schema({id = {type = "string"}, key = {type = "string"}}, {"id", "key"})},
  {name = "upload_file", description = "Set files on a file input (path must be readable by the Chrome host).",
   inputSchema = schema({
     id = {type = "string"}, uid = {type = "string"}, filePath = {type = "string"},
   }, {"id", "uid", "filePath"})},
  {name = "handle_dialog", description = "Accept or dismiss the current JS dialog.",
   inputSchema = schema({
     id = {type = "string"},
     action = {type = "string", description = "accept | dismiss"},
     promptText = {type = "string"},
   }, {"id", "action"})},

  -- ---------- page / emulation ----------
  {name = "select_page", description = "Verify a page exists; optionally bring it to front.",
   inputSchema = schema({id = {type = "string"}, bringToFront = {type = "boolean"}}, {"id"})},
  {name = "wait_for", description = "Wait until any of `texts` appears in document.body.innerText (or timeout).",
   inputSchema = schema({
     id = {type = "string"},
     texts = {description = "array of strings to look for (JSON string or array)"},
     timeout = {type = "integer", description = "milliseconds (default 10000)"},
   }, {"id", "texts"})},
  {name = "emulate", description = "Emulate viewport / userAgent / colorScheme / cpuThrottlingRate / networkConditions / geolocation / extraHttpHeaders. Empty string clears an override.",
   inputSchema = schema({
     id = {type = "string"},
     viewport = {type = "string", description = "e.g. 375x667x2,mobile,touch"},
     userAgent = {type = "string"},
     colorScheme = {type = "string", description = "light | dark | auto"},
     cpuThrottlingRate = {type = "number"},
     networkConditions = {type = "string", description = "Offline | Slow 3G | Fast 3G | Slow 4G | Fast 4G"},
     geolocation = {type = "string", description = "<lat>,<lon>"},
     extraHttpHeaders = {type = "string", description = "JSON object string"},
   }, {"id"})},
  {name = "resize_page", description = "Set viewport width x height (device pixel ratio = 1).",
   inputSchema = schema({
     id = {type = "string"}, width = {type = "integer"}, height = {type = "integer"},
   }, {"id", "width", "height"})},

  -- ---------- events (network / console / dialogs / trace) ----------
  {name = "events_session", description = "Ensure a persistent event-listening session for the page. IMPORTANT: to capture page-load network requests, call this BEFORE navigate.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "close_events_session", description = "Release the persistent event session for the page.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "list_network_requests", description = "List network requests captured since the event session opened.",
   inputSchema = schema({
     id = {type = "string"},
     resourceTypes = {description = "array to filter by CDP resource type (JSON string or array)"},
   }, {"id"})},
  {name = "get_network_request", description = "Get one network request (includes headers + body) by its reqid.",
   inputSchema = schema({id = {type = "string"}, reqid = {type = "integer"}}, {"id", "reqid"})},
  {name = "list_console_messages", description = "List captured console messages / exceptions.",
   inputSchema = schema({
     id = {type = "string"},
     types = {description = "array of type filters (JSON string or array)"},
   }, {"id"})},
  {name = "get_console_message", description = "Get one console message by msgid.",
   inputSchema = schema({id = {type = "string"}, msgid = {type = "integer"}}, {"id", "msgid"})},

  -- ---------- performance / memory ----------
  {name = "performance_start_trace", description = "Start recording a Chrome performance trace.",
   inputSchema = schema({id = {type = "string"}, reload = {type = "boolean"}}, {"id"})},
  {name = "performance_stop_trace", description = "Stop the trace and return collected events.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "take_heapsnapshot", description = "Take a V8 heap snapshot and save the raw JSON to a file. Analysis tools live outside the sandbox.",
   inputSchema = schema({
     id = {type = "string"},
     filePath = {type = "string", description = "target file path (default tmp/heap_<ts>_<id>.heapsnapshot)"},
   }, {"id"})},

  -- ---------- cookies (HttpOnly readable — the whole point) ----------
  {name = "get_cookies", description = "Read cookies for the page. HttpOnly cookies ARE returned (this is the killer feature).",
   inputSchema = schema({id = {type = "string"}, url = {type = "string"}}, {"id"})},
  {name = "set_cookie", description = "Set a cookie (omit expires for session cookie).",
   inputSchema = schema({
     id = {type = "string"}, name = {type = "string"}, value = {type = "string"},
     url = {type = "string"}, domain = {type = "string"}, path = {type = "string"},
     expires = {type = "number"}, httpOnly = {type = "boolean"},
     secure = {type = "boolean"}, sameSite = {type = "string"},
   }, {"id", "name"})},
  {name = "delete_cookie", description = "Delete a cookie by name (scoped by url or domain+path).",
   inputSchema = schema({
     id = {type = "string"}, name = {type = "string"},
     url = {type = "string"}, domain = {type = "string"}, path = {type = "string"},
   }, {"id", "name"})},

  -- ---------- extensions (Chrome 149+) ----------
  {name = "install_extension", description = "loadUnpacked an extension (records id->path for later reload).",
   inputSchema = schema({path = {type = "string"}}, {"path"})},
  {name = "list_extensions", description = "List installed extensions derived from Target list.",
   inputSchema = schema()},
  {name = "reload_extension", description = "Reload an extension (path may be omitted if install_extension cached it).",
   inputSchema = schema({id = {type = "string"}, path = {type = "string"}}, {"id"})},
  {name = "uninstall_extension", description = "Uninstall an extension by id.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "trigger_extension_action", description = "Attempt to trigger the extension toolbar action. Note: CDP cannot dispatch chrome.action.onClicked; returns guidance for alternatives.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},

  -- ---------- 3rd-party / WebMCP ----------
  {name = "list_3p_developer_tools", description = "Probe window.__dtmcp.listTools() on the page.",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "execute_3p_developer_tool", description = "Call window.__dtmcp.executeTool(name, params).",
   inputSchema = schema({
     id = {type = "string"}, toolName = {type = "string"},
     params = {type = "string", description = "raw JSON literal for params (default {})"},
   }, {"id", "toolName"})},
  {name = "list_webmcp_tools", description = "Probe WebMCP globals on the page (Chrome 150+ with --enable-features=WebMCP).",
   inputSchema = schema({id = {type = "string"}}, {"id"})},
  {name = "execute_webmcp_tool", description = "Call a WebMCP tool by name.",
   inputSchema = schema({
     id = {type = "string"}, toolName = {type = "string"},
     input = {type = "string", description = "raw JSON literal for input (default {})"},
   }, {"id", "toolName"})},

  -- ---------- self-test ----------
  {name = "ws_echo", description = "Send a message to any WS URL and return the first response frame. For testing the WS layer without Chrome.",
   inputSchema = {
     type = "object",
     properties = {
       url = {type = "string", description = "ws:// or wss:// URL"},
       message = {type = "string", description = "text to send (default \"ping\")"},
       timeout = {type = "integer", description = "seconds (default 15)"},
     },
     required = json.array({"url"}),
   }},

  -- ---------- luan-specific: auto-launch Chrome ----------
  {name = "launch_chrome",
   description = "Ensure a local Chrome is running with remote debugging on the endpoint. If already up, returns immediately. Otherwise spawns Chrome (macOS/Linux only in v1). Endpoint host must be 127.0.0.1 or localhost.",
   inputSchema = {
     type = "object",
     properties = {
       endpoint = ep_prop(),
       executable = {type = "string", description = "path to Chrome binary; auto-detected if omitted"},
       user_data_dir = {type = "string", description = "profile dir (default $HOME/.cache/luan-chrome-devtools/profile)"},
       headless = {type = "boolean", default = false, description = "run headless (default false; HttpOnly SSO usually needs headed)"},
       extra_args = {type = "array", items = {type = "string"}, description = "extra Chrome argv"},
     },
     required = json.array(),
   }},

  {name = "close_chrome",
   description = "Shut down the Chrome running at the endpoint. Default (force=false): sends CDP Browser.close (cooperative) and polls /json/version until it stops answering. force=true: SIGTERM/SIGKILL the subprocess we spawned via launch_chrome (only works for browsers we own). Returns {closed, was_launched_by_us, was_running, pid, method = \"cdp\"|\"cdp+kill\"|\"kill\"|\"not_running\"}. Endpoint host must be 127.0.0.1 or localhost.",
   inputSchema = {
     type = "object",
     properties = {
       endpoint = ep_prop(),
       force = {type = "boolean", default = false, description = "if true and we own the proc, SIGTERM it instead of CDP Browser.close"},
       wait_sec = {type = "number", default = 3, description = "seconds to wait for the endpoint to stop answering after the close request"},
     },
     required = json.array(),
   }},
}

-- ---------------------------------------------------------------------------
-- Tool handlers: each returns (result_table_or_string, err) — same convention
-- as cdp.M.*; the caller wraps into an MCP {content=[{type=text,...}]} envelope.
-- ---------------------------------------------------------------------------

local tool_handlers = {}

tool_handlers.version    = function(ep, a) return cdp.version(ep) end
tool_handlers.list_pages = function(ep, a) return cdp.list_pages(ep) end
tool_handlers.find_page  = function(ep, a) return cdp.find_page(ep, a.id) end
tool_handlers.new_page   = function(ep, a) return cdp.new_page(ep, a.url) end
tool_handlers.close_page = function(ep, a) return cdp.close_page(ep, a.id) end

tool_handlers.navigate = function(ep, a)
  return cdp.navigate(ep, a.id, a.url, tonumber(a.wait) or 5, {
    type = a.type, ignoreCache = a.ignoreCache == true,
  })
end
tool_handlers.evaluate = function(ep, a) return cdp.evaluate(ep, a.id, a.expression, a.timeout) end
tool_handlers.screenshot = function(ep, a)
  return cdp.screenshot(ep, a.id, {
    format = a.format, quality = a.quality,
    fullPage = a.fullPage == true, uid = a.uid,
  })
end
tool_handlers.page_command = function(ep, a)
  local p, err = opt_json(a.params); if err then return nil, "params " .. err end
  return cdp.page_command(ep, a.id, a.method, p or json.object(), a.sessionId)
end
tool_handlers.browser_command = function(ep, a)
  local p, err = opt_json(a.params); if err then return nil, "params " .. err end
  return cdp.browser_command(ep, a.method, p or json.object(), a.sessionId)
end

tool_handlers.set_proxy = function(ep, a)
  local cfg = {mode = a.mode or "direct"}
  local s, es = opt_json(a.servers);    if es then return nil, "servers " .. es end
  if s ~= nil then cfg.servers = s end
  local b, eb = opt_json(a.bypassList); if eb then return nil, "bypassList " .. eb end
  if b ~= nil then cfg.bypassList = b end
  if a.pacScript and a.pacScript ~= "" then cfg.pacScript = a.pacScript end
  return cdp.set_proxy(ep, a.ext_id, a.ext_path, cfg)
end
tool_handlers.query_proxy = function(ep, a) return cdp.query_proxy(ep, a.ext_id, a.ext_path) end

tool_handlers.take_snapshot = function(ep, a) return cdp.take_snapshot(ep, a.id) end
tool_handlers.click         = function(ep, a)
  return cdp.click(ep, a.id, a.uid, {
    dblClick = a.dblClick == true, includeSnapshot = a.includeSnapshot == true,
  })
end
tool_handlers.click_at = function(ep, a)
  return cdp.click_at(ep, a.id, tonumber(a.x), tonumber(a.y), {dblClick = a.dblClick == true})
end
tool_handlers.hover = function(ep, a) return cdp.hover(ep, a.id, a.uid) end
tool_handlers.drag  = function(ep, a) return cdp.drag(ep, a.id, a.from_uid, a.to_uid) end
tool_handlers.fill  = function(ep, a) return cdp.fill(ep, a.id, a.uid, a.value) end
tool_handlers.fill_form = function(ep, a)
  local els, err = opt_json(a.elements); if err then return nil, "elements " .. err end
  return cdp.fill_form(ep, a.id, els or json.array())
end
tool_handlers.type_text = function(ep, a) return cdp.type_text(ep, a.id, a.text, a.submitKey) end
tool_handlers.press_key = function(ep, a) return cdp.press_key(ep, a.id, a.key) end
tool_handlers.upload_file = function(ep, a) return cdp.upload_file(ep, a.id, a.uid, a.filePath) end
tool_handlers.handle_dialog = function(ep, a) return cdp.handle_dialog(ep, a.id, a.action, a.promptText) end

tool_handlers.select_page = function(ep, a) return cdp.select_page(ep, a.id, a.bringToFront == true) end
tool_handlers.wait_for = function(ep, a)
  local texts, err = opt_json(a.texts); if err then return nil, "texts " .. err end
  return cdp.wait_for(ep, a.id, texts or json.array(), tonumber(a.timeout))
end
tool_handlers.emulate = function(ep, a)
  return cdp.emulate(ep, a.id, {
    viewport = a.viewport, userAgent = a.userAgent, colorScheme = a.colorScheme,
    cpuThrottlingRate = a.cpuThrottlingRate, networkConditions = a.networkConditions,
    geolocation = a.geolocation, extraHttpHeaders = a.extraHttpHeaders,
  })
end
tool_handlers.resize_page = function(ep, a)
  return cdp.resize_page(ep, a.id, tonumber(a.width), tonumber(a.height))
end

tool_handlers.events_session = function(ep, a) return cdp.events_status(ep, a.id) end
tool_handlers.close_events_session = function(ep, a) return cdp.close_events_session(ep, a.id) end
tool_handlers.list_network_requests = function(ep, a)
  local types, err = opt_json(a.resourceTypes); if err then return nil, "resourceTypes " .. err end
  return cdp.list_network_requests(ep, a.id, {resourceTypes = types})
end
tool_handlers.get_network_request = function(ep, a)
  return cdp.get_network_request(ep, a.id, tonumber(a.reqid))
end
tool_handlers.list_console_messages = function(ep, a)
  local types, err = opt_json(a.types); if err then return nil, "types " .. err end
  return cdp.list_console_messages(ep, a.id, {types = types})
end
tool_handlers.get_console_message = function(ep, a)
  return cdp.get_console_message(ep, a.id, tonumber(a.msgid))
end

tool_handlers.performance_start_trace = function(ep, a)
  return cdp.performance_start_trace(ep, a.id, {reload = a.reload == true})
end
tool_handlers.performance_stop_trace = function(ep, a) return cdp.performance_stop_trace(ep, a.id) end
tool_handlers.take_heapsnapshot = function(ep, a) return cdp.take_heapsnapshot(ep, a.id, a.filePath) end

tool_handlers.get_cookies = function(ep, a) return cdp.get_cookies(ep, a.id, a.url) end
tool_handlers.set_cookie  = function(ep, a)
  return cdp.set_cookie(ep, a.id, a.name, a.value, {
    url = a.url, domain = a.domain, path = a.path,
    expires = a.expires, httpOnly = a.httpOnly == true,
    secure = a.secure == true, sameSite = a.sameSite,
  })
end
tool_handlers.delete_cookie = function(ep, a)
  return cdp.delete_cookie(ep, a.id, a.name, {url = a.url, domain = a.domain, path = a.path})
end

tool_handlers.install_extension        = function(ep, a) return cdp.install_extension(ep, a.path) end
tool_handlers.list_extensions          = function(ep, a) return cdp.list_extensions(ep) end
tool_handlers.reload_extension         = function(ep, a) return cdp.reload_extension(ep, a.id, a.path) end
tool_handlers.uninstall_extension      = function(ep, a) return cdp.uninstall_extension(ep, a.id) end
tool_handlers.trigger_extension_action = function(ep, a) return cdp.trigger_extension_action(ep, a.id) end

tool_handlers.list_3p_developer_tools    = function(ep, a) return cdp.list_3p_developer_tools(ep, a.id) end
tool_handlers.execute_3p_developer_tool  = function(ep, a)
  return cdp.execute_3p_developer_tool(ep, a.id, a.toolName, a.params)
end
tool_handlers.list_webmcp_tools    = function(ep, a) return cdp.list_webmcp_tools(ep, a.id) end
tool_handlers.execute_webmcp_tool  = function(ep, a)
  return cdp.execute_webmcp_tool(ep, a.id, a.toolName, a.input)
end

-- ws_echo takes no endpoint; overrides pick_endpoint path in call_tool.
tool_handlers.ws_echo = function(_ep, a)
  if not a.url or a.url == "" then return nil, "url required" end
  return cdp.ws_echo(a.url, a.message, tonumber(a.timeout))
end

-- launch_chrome uses opts.endpoint directly (no default-endpoint fallback since
-- it's the auto-start action itself; but we still respect client._default_endpoint).
tool_handlers.launch_chrome = function(_ep, a)
  local endpoint = (a and a.endpoint) or _ep
  return cdp.launch_chrome({
    endpoint = endpoint,
    executable = a.executable,
    user_data_dir = a.user_data_dir,
    headless = a.headless == true,
    extra_args = a.extra_args,
  })
end

-- close_chrome: mirror of launch_chrome. Uses the resolved endpoint (default
-- or caller-supplied) so a client that always pins "http://127.0.0.1:9222"
-- can call close_chrome without passing endpoint explicitly.
tool_handlers.close_chrome = function(_ep, a)
  local endpoint = (a and a.endpoint) or _ep
  return cdp.close_chrome({
    endpoint = endpoint,
    force = a and a.force == true,
    wait_sec = a and tonumber(a.wait_sec),
  })
end

-- Tools that intentionally do not need an endpoint parameter check.
local NO_ENDPOINT_TOOLS = {ws_echo = true}

-- ---------------------------------------------------------------------------
-- Client lifecycle (mirrors mcp_client_gh)
-- ---------------------------------------------------------------------------

-- Native Chrome MCP transport: when opts.native = {enabled=true, url, headers},
-- install the passthrough backend into cdp.lua (module-global; native mode is a
-- site-wide setting via NATIVE_CHROME_MCP_ENABLED so all cdt clients share it).
local native_chrome_backend = require "native_chrome_backend"

function M.connect(opts)
  opts = opts or {}
  local default_endpoint = opts.default_endpoint
  if type(default_endpoint) == "string" and default_endpoint ~= "" then
    local norm, nerr = normalize_endpoint(default_endpoint)
    if not norm then return nil, "default_endpoint invalid: " .. tostring(nerr) end
    default_endpoint = norm
  else
    default_endpoint = "http://127.0.0.1:9222"
  end

  if opts.native and opts.native.enabled then
    -- The native MCP listener and Chrome's CDP endpoint are separate ports.
    -- Native transport normally listens on 9323, while its managed Chrome
    -- always exposes CDP on 9222. Never pass the MCP listener port to CDP.
    default_endpoint = "http://127.0.0.1:9222"
    local backend, berr = native_chrome_backend.connect({
      url = opts.native.url,
      headers = opts.native.headers,
    })
    if not backend then return nil, "native chrome backend connect failed: " .. tostring(berr) end
    cdp.set_native_backend(backend)
  else
    -- Native mode is process-wide; an explicit direct client must clear a
    -- backend left by an earlier native connection/fallback attempt.
    cdp.set_native_backend(nil)
  end

  local client = setmetatable({
    _default_endpoint = default_endpoint,
    _initialized = true,
    _disconnected = false,
    _server_info = {name = "builtin-chrome-devtools", version = "1.0"},
  }, mt)
  return client
end

function mt:list_tools()
  if not self._initialized then return nil, "not initialized" end
  return TOOLS
end

function mt:call_tool(name, arguments)
  if not self._initialized then return nil, "not initialized" end
  arguments = arguments or {}
  local handler = tool_handlers[name]
  if not handler then
    self._disconnected = true
    return nil, "unknown chrome-devtools tool: " .. tostring(name)
  end

  -- Resolve endpoint (unless the tool doesn't take one).
  local ep, eerr
  if NO_ENDPOINT_TOOLS[name] then
    ep = nil
  else
    ep, eerr = pick_endpoint(self, arguments)
    if not ep then
      self._disconnected = true
      return nil, chrome_launch_hint(eerr)
    end
  end

  local ok, result, err = pcall(handler, ep, arguments)
  if not ok then
    self._disconnected = true
    return nil, chrome_launch_hint("chrome-devtools handler failed: " .. tostring(result))
  end
  if err then
    self._disconnected = true
    err = chrome_launch_hint(err)
  end

  -- Add a best-effort browser state hint without changing the tool content
  -- format. Detection failures are intentionally ignored: the Chrome command
  -- itself must not fail just because Browser.getBrowserCommandLine is absent.
  local chrome_headless
  if not err and ep then
    local detect_ok, detected = pcall(detect_headless, ep)
    if detect_ok then chrome_headless = detected end
  end

  -- Build the MCP content envelope. cdp results are Lua tables; encode to JSON.
  local content = json.array()
  if result ~= nil then
    local text
    if type(result) == "string" then
      text = result
    else
      local ok_encode, encoded = pcall(json.encode, result)
      text = ok_encode and encoded or ("[encode error] " .. tostring(encoded))
    end
    table.insert(content, {type = "text", text = text})
  end
  if err then
    table.insert(content, {type = "text", text = "[error] " .. tostring(err)})
  end
  if #content == 0 then
    table.insert(content, {type = "text", text = "(no output)"})
  end
  local envelope = {content = content}
  if chrome_headless ~= nil then
    envelope.chrome_headless = chrome_headless
  end
  return envelope
end

-- Idle transport shim so ai_client / test_connection code that pokes the
-- generic JSON-RPC surface keeps working (mcp_client_gh does the same).
function mt:call(method, params, timeout) return {result = json.object()}, nil end
function mt:notify(method, params) end

function mt:diagnostic()
  if not self._initialized then return " [not initialized]" end
  local ok = cdp.version(self._default_endpoint)
  if ok then
    return " [chrome-devtools ok @ " .. self._default_endpoint .. "]"
  end
  return " [chrome-devtools no chrome @ " .. self._default_endpoint .. "]"
end

function mt:close()
  self._initialized = false
  self._disconnected = true
  -- Best-effort: sweep event sessions belonging to our default endpoint.
  -- cdp.close_events_session is per-page; we do not know the page ids from
  -- the client alone. cdp keeps sessions in a module-local table, and the
  -- keepalive sweep in events_session drops dead ones on next access. So
  -- letting them go idle is safe.
end

return M
