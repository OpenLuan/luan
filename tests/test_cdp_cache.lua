-- Offline regression coverage for CDP diagnostic retention; no Chrome or network is used.
local json = require "fan.json"

local function repo_root()
  if WORKDIR and WORKDIR ~= "" then return WORKDIR:gsub("/*$", "/") end
  local source = debug.getinfo(1, "S").source
  local file = source:sub(1, 1) == "@" and source:sub(2) or source
  local root = file:match("^(.*)/luan/tests/[^/]+$")
  if root then return root .. "/runtime/" end
  if file:match("^tests/") then return "../runtime/" end
  error("cannot locate runtime from test source: " .. tostring(file))
end

local function new_manager()
  local chunk, err = loadfile(repo_root() .. "cache_manager.lua")
  assert(chunk, err)
  return chunk()
end

local function load_cdp(manager)
  local missing = {}
  local fake_fan = {
    sleep = function() end,
    gettime = function() return 0 end,
  }
  local fake_http = {
    get = function() error("unexpected network request in CDP cache test") end,
    post = function() error("unexpected network request in CDP cache test") end,
  }
  local fake_tcpd = {
    connect = function() error("unexpected WebSocket connection in CDP cache test") end,
  }
  local fake_popen = {popen = function() error("unexpected process launch in CDP cache test") end}
  local fake_process_manager = {}
  local fake_openssl = {random = function() return "1234" end}
  local require_map = {
    base64 = {encode = function() return "" end, decode = function() return "" end},
    ["fan.json"] = json,
    fan = fake_fan,
    wait_poll = {pause = function() error("unexpected wait in CDP cache test") end},
    ["fan.http"] = fake_http,
    ["fan.tcpd"] = fake_tcpd,
    ["fan.popen"] = fake_popen,
    process_manager = fake_process_manager,
    openssl = fake_openssl,
    cache_manager = manager,
    lfs = {},
  }
  local env = setmetatable({
    require = function(name)
      local value = require_map[name]
      if value == nil then
        missing[name] = true
        error("unexpected require in CDP cache test: " .. tostring(name), 2)
      end
      return value
    end,
  }, {__index = _G})
  local chunk, err
  local source = repo_root() .. "cdp.lua"
  if _VERSION == "Lua 5.1" then
    chunk, err = loadfile(source)
    if chunk then setfenv(chunk, env) end
  else
    chunk, err = loadfile(source, "t", env)
  end
  assert(chunk, err)
  return chunk(), missing
end

return function()
  local checks = 0
  local function check(name, condition)
    assert(condition, "FAIL " .. name)
    checks = checks + 1
    print("PASS " .. name)
  end

  local manager = new_manager()
  local cdp = load_cdp(manager)
  local test = cdp._test
  check("CDP diagnostics adapter registers with 4096 default",
    manager.snapshot().items[1].id == "cdp.diagnostics"
    and manager.snapshot().items[1].default_limit == 4096)

  test.resize(4)
  local first = test.new_session()
  -- Continuous incoming events must be consumed without any polling tool call.
  local rx = test.receive_data
  local conn = {close = function(self) self.closed = true end, send = function() end}
  local function frame(payload)
    local n = #payload
    if n < 126 then return string.char(0x81, n) .. payload end
    return string.char(0x81, 126) .. string.pack(">I2", n) .. payload
  end
  local delivered = 0
  local state = {buf = "", handshaken = true, event_handler = function() delivered = delivered + 1 end}
  local wire = frame(json.encode({method = "Runtime.consoleAPICalled", params = {text = string.rep("x", 512)}}))
  for i = 1, 10000 do rx(conn, state, wire) end
  check("idle CDP listener consumes 10000 events without polling", delivered == 10000 and state.rx_bytes == 0 and state.buf == "")
  rx(conn, state, wire:sub(1, 3))
  check("partial frame queues original chunks", state.rx_bytes == 3 and state.rx[1] == wire:sub(1, 3))
  rx(conn, state, wire:sub(4))
  check("partial frame completes once", delivered == 10001 and state.rx_bytes == 0)
  state.waiting_id = 7
  rx(conn, state, frame(json.encode({id = 7, result = {ok = true}})))
  check("event listener preserves matching command response", state.reply and state.reply.id == 7 and delivered == 10001)
  local one_shot = {buf = "", handshaken = true}
  rx(conn, one_shot, wire:sub(1, 3)); rx(conn, one_shot, wire:sub(4))
  check("one-shot frames use chunk queue", one_shot.rx_last == 2 and one_shot.buf == "")
  check("one-shot parser consumes queued frame", test.next_frame(one_shot).payload ~= "" and one_shot.rx_bytes == 0)
  local oversized = {buf = "", handshaken = true, event_handler = function() error("unexpected oversized event") end}
  rx(conn, oversized, string.char(0x81, 127) .. string.pack(">I8", test.max_receive_bytes + 1))
  check("oversized announced frame closes before allocating payload", oversized.closed and oversized.rx_bytes == 0 and conn.closed)
  conn.closed = false
  local huge_length = {buf = "", handshaken = true, event_handler = function() error("unexpected huge event") end}
  local huge_ok = pcall(rx, conn, huge_length, string.char(0x81, 127, 0x7F) .. string.rep("\255", 7))
  check("unsigned 64-bit announced length fails closed without unpack overflow", huge_ok and huge_length.closed and huge_length.rx_bytes == 0 and conn.closed)
  conn.closed = false
  local upgrade = {buf = "", handshaken = false}
  rx(conn, upgrade, string.rep("x", 65537))
  check("upgrade header is bounded", upgrade.closed and upgrade.buf == "" and conn.closed)
  local message = json.encode({method = "Runtime.consoleAPICalled", params = {text = "fragmented"}})
  local split = math.floor(#message / 2)
  local fragments = string.char(0x01, split) .. message:sub(1, split)
    .. string.char(0x89, 1) .. "p" -- A valid control frame may interrupt a fragmented message.
    .. string.char(0x80, #message - split) .. message:sub(split + 1)
  local invalid_headers = {
    string.char(0xC1, 0), string.char(0x09, 0), string.char(0x89, 126), string.char(0x83, 0),
    string.char(0x8B, 0), string.char(0x80, 0), string.char(0x81, 0x80),
    string.char(0x81, 126, 0, 125), string.char(0x81, 127) .. string.pack(">I8", 65535),
    string.char(0x88, 1) .. "x", string.char(0x88, 2) .. string.pack(">I2", 1005),
    string.char(0x88, 3) .. string.pack(">I2", 1000) .. "\255",
  }
  for i, header in ipairs(invalid_headers) do
    local invalid = {buf = "", handshaken = true, event_handler = function() error("unexpected invalid event") end}
    conn.closed = false
    rx(conn, invalid, header)
    check("malformed WebSocket frame fails closed " .. i, invalid.closed and invalid.rx_bytes == 0 and conn.closed)
  end
  state.waiting_id = nil
  rx(conn, state, fragments)
  check("WebSocket message fragments are reassembled", delivered == 10002 and state.fragments == nil and state.rx_bytes == 0)

  local second = test.new_session()
  local request = {requestId = "request-a", url = "https://example.invalid", method = "GET"}
  local console = {type = "log", text = "hello"}
  test.add(first, "network", request)
  test.add(second, "trace", {name = "trace-event"})
  test.add(first, "console", console)
  test.add(second, "dialogs", {message = "dialog"})
  check("all event types and sessions share the global entry budget",
    test.stats().count == 4 and #first.network == 1 and #first.console == 1
    and #second.dialogs == 1 and #second.trace == 1)

  test.add(second, "network", {requestId = "request-b", url = "https://example.invalid/2"})
  check("global FIFO evicts oldest entry and keeps counts bounded",
    test.stats().count == 4 and #first.network == 0 and #first.console == 1
    and #second.dialogs == 1 and #second.trace == 1 and #second.network == 1
    and test.stats().evictions == 1)
  check("request and console IDs do not reuse array length after eviction",
    request.reqid == 1 and console.msgid == 1 and second.network[1].reqid == 2)

  test.resize(2)
  check("shrink immediately removes oldest retained entries",
    test.stats().count == 2 and #first.console == 0 and #second.dialogs == 1
    and #second.trace == 0 and #second.network == 1 and second.traceTruncated == true)

  test.resize(0)
  local skipped_trace = {name = "not-retained"}
  test.add(first, "trace", skipped_trace)
  test.add(first, "network", {requestId = "request-c"})
  check("zero disables retention and marks dropped trace data",
    test.stats().count == 0 and #first.trace == 0 and #first.network == 0
    and first.traceTruncated == true)

  test.resize(10)
  test.add(first, "network", {requestId = "request-d"})
  test.add(second, "trace", {name = "trace-kept"})
  local cleared = test.clear()
  check("clear removes only diagnostic entries and leaves sessions usable",
    cleared.ok and test.stats().count == 0 and #first.network == 0
    and #second.trace == 0 and second.traceTruncated == true)
  test.add(first, "network", {requestId = "request-e"})
  check("retention continues after clear and IDs remain monotonic",
    test.stats().count == 1 and first.network[1].reqid == 5)

  test.release(first)
  check("session release removes owned diagnostic references", test.stats().count == 0 and #first.network == 0)
  local original_session = cdp.events_session
  local closed, commands = false, 0
  first.conn, first.st = {_native = true, close = function() closed = true end}, {buf = ""}
  first.ev = first
  cdp.events_session = function() return first end
  cdp.set_native_backend({ws_command = function(_, method)
    commands = commands + 1
    assert(method == "Page.handleJavaScriptDialog" or method == "Tracing.end" or method == "Tracing.start", "unexpected command")
    if method == "Tracing.start" then test.add(first, "trace", {name = "during-start"}) end
    return json.object()
  end})
  manager.clear("cdp.diagnostics")
  local handled = cdp.handle_dialog("mock", "page", "accept")
  check("cleared diagnostics preserve connection and live dialog control",
    handled and handled.handled == true and handled.dialog_known == false and not closed and commands == 1)
  local invalid = cdp.handle_dialog("mock", "page", "invalid")
  check("invalid dialog action cannot dismiss a dialog", invalid.handled == false
    and invalid.error_code == "cdp_invalid_dialog_action" and commands == 1)
  first.traceActive = false
  local started = cdp.performance_start_trace("mock", "page")
  check("trace start retains events delivered during command", started.started and #first.trace == 1
    and first.trace[1].name == "during-start" and first.traceTruncated == false)
  first.traceActive, first.traceComplete, first.traceTruncated = true, true, true
  local trace = cdp.performance_stop_trace("mock", "page")
  check("truncated trace explicitly reports incomplete result", trace.complete == false
    and trace.truncated == true and trace.error_code == "cdp_trace_truncated")
  cdp.events_session = original_session
  cdp.set_native_backend(nil)
  manager.configure({["cdp.diagnostics"] = 4096})
  check("strict JSON encoding of cache usage snapshot", type(json.encode(manager.snapshot())) == "string")
  print("CDP cache checks=" .. checks)
  return true
end
