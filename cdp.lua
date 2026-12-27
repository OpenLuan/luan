-- luan/cdp.lua
-- 原生 Lua 的 Chrome DevTools Protocol (CDP) 客户端（对应 chrome-devtools-mcp 的 slim 核心）。
-- 通过 HTTP 发现页面（/json/version、/json/list），用原始 WebSocket 连接页面 Target 发送 CDP 命令。
-- 依赖：openssl(random/base64 可选)、base64、json、fan.tcpd、fan.sleep、Lua 5.3+ 位运算。

local base64 = require("base64")
local json = require("fan.json")
local fan = require("fan")            -- fan.sleep
local wait_poll = require "wait_poll"
local http = require("fan.http")      -- HTTP client (separate module)
-- fan.tcpd (callback-based client via native fan.tcp.connect_async) — replaces the
-- previous tcpd_compat Lua shim whose fan.spawn+raw:receive loop leaked a parked
-- coroutine per connection into the Lua registry.
local tcpd = require("fan.tcpd")
local popen = require("fan.popen")    -- detached Chrome process
local process_manager = require("process_manager")
local openssl = require("openssl")
local digest = openssl.digest
local cache_manager = require("cache_manager")

local M = {}

-- Module-local state (kept across MCP tool calls; reset on Lua reload).
-- Was previously sandbox `_S` in the cdc0d854 port; moved here so the MCP client
-- does not depend on sandbox globals.
local event_sessions = {}
local flat_sessions = {}
local ext_paths = {}
local native_backend = nil

-- Weak-key map: fan.tcpd async conn userdata -> state table ({ buf, closed,
-- err, connected, ... }). The three tcpd callbacks (onconnected/onread/
-- ondisconnected) must not capture the state table as an upvalue, because
-- that forms a Lua-side cycle (callback upvalue -> state -> conn userdata ->
-- registry callback ref -> callback upvalue) which the collector cannot
-- break while any registry ref keeps the callback alive. Looking up state
-- through this weak-keyed table instead keeps the only non-trivial strong
-- reference on the Lua side pointing from the local `conn` variable to the
-- userdata — once the owner drops it, both the userdata and this map entry
-- disappear together. __mode="k": entries vanish when the key is collected.
local ws_states = setmetatable({}, { __mode = "k" })

-- Event payloads share one process-wide FIFO entry budget.
local event_limit = 4096
local event_count, event_evictions = 0, 0
local event_first, event_last
local next_request_event_id, next_console_event_id = 0, 0

local function unlink_event_node(node, mark_trace_truncated)
  if node.prev then node.prev.next = node.next else event_first = node.next end
  if node.next then node.next.prev = node.prev else event_last = node.prev end
  node.prev, node.next = nil, nil
  event_count = event_count - 1
  local list = node.list
  for i = #list, 1, -1 do
    if list[i] == node.value then
      table.remove(list, i)
      break
    end
  end
  if mark_trace_truncated ~= false and node.kind == "trace" and node.owner then
    node.owner.traceTruncated = true
  end
  node.owner, node.list, node.value = nil, nil, nil
end

local function retain_event(owner, list, kind, value)
  if event_limit <= 0 then
    if kind == "trace" then owner.traceTruncated = true end
    return false
  end
  local node = {owner = owner, list = list, kind = kind, value = value, prev = event_last}
  if event_last then event_last.next = node else event_first = node end
  event_last = node
  list[#list + 1] = value
  event_count = event_count + 1
  while event_count > event_limit do
    event_evictions = event_evictions + 1
    unlink_event_node(event_first)
  end
  return true
end

local function clear_event_entries(owner, specific_list, mark_trace_truncated)
  local node = event_first
  while node do
    local following = node.next
    if (not owner or node.owner == owner) and (not specific_list or node.list == specific_list) then
      unlink_event_node(node, mark_trace_truncated)
    end
    node = following
  end
end

cache_manager.register("cdp.diagnostics", {
  label = "CDP diagnostic events",
  description = "Retained Network, Console, Dialog and Trace event entries",
  default = 4096,
}, {
  resize = function(value)
    event_limit = value
    while event_count > event_limit do
      event_evictions = event_evictions + 1
      unlink_event_node(event_first)
    end
  end,
  clear = function()
    clear_event_entries(nil, nil, true)
  end,
  stats = function()
    return {size = event_count, evictions = event_evictions}
  end,
})

M._test = {
  new_session = function()
    return {
      network = json.array(), console = json.array(), dialogs = json.array(), trace = json.array(),
      traceActive = true, traceComplete = false, traceTruncated = false,
    }
  end,
  add = function(session, kind, value)
    if kind == "network" then
      next_request_event_id = next_request_event_id + 1
      value.reqid = next_request_event_id
      return retain_event(session, session.network, kind, value)
    elseif kind == "console" then
      next_console_event_id = next_console_event_id + 1
      value.msgid = next_console_event_id
      return retain_event(session, session.console, kind, value)
    end
    local list = session[kind]
    assert(list == session.dialogs or list == session.trace, "unsupported CDP event kind")
    return retain_event(session, list, kind, value)
  end,
  resize = function(limit)
    return cache_manager.configure({["cdp.diagnostics"] = limit})
  end,
  clear = function()
    return cache_manager.clear("cdp.diagnostics")
  end,
  stats = function()
    return {count = event_count, evictions = event_evictions, limit = event_limit}
  end,
  release = function(session) clear_event_entries(session, nil, false) end,
}

-- Optional transport backend that forwards CDP primitives elsewhere (e.g. the
-- app's native Chrome MCP generic passthrough tools). nil = direct connection.
-- Backend contract:
--   http_json(path) -> decoded JSON table | nil, err   (path like /json/version)
--   ws_command(ws_url, method, params, route_session_id, timeout_sec) -> result | nil, err
--   route_session_id is native connection routing; params.sessionId remains a CDP parameter.
--   close() -> teardown (optional)
function M.set_native_backend(b)
  if native_backend and native_backend ~= b and native_backend.close then
    pcall(native_backend.close)
  end
  native_backend = b
end

-- True when the native transport backend is installed.
function M.native_enabled()
  return native_backend ~= nil
end

local function bx(a, b) return a ~ b end

local function b64decode(s)
  if base64.decode then return base64.decode(s) end
  return openssl.base64(s, false)
end

local function b64encode(s)
  if base64.encode then return base64.encode(s) end
  return openssl.base64(s)
end

-- ---------------------------------------------------------------------------
-- WebSocket 帧构造 / 解析
-- ---------------------------------------------------------------------------

local function build_frame(opcode, payload)
  local head = { string.char(0x80 | opcode) } -- FIN=1 + opcode
  local len = #payload
  if len <= 125 then
    head[#head + 1] = string.char(0x80 | len) -- MASK=1
  elseif len <= 0xFFFF then
    head[#head + 1] = string.char(0x80 | 126)
    head[#head + 1] = string.pack(">I2", len)
  else
    head[#head + 1] = string.char(0x80 | 127)
    head[#head + 1] = string.pack(">I8", len)
  end
  local key = openssl.random(4)
  local masked = {}
  for i = 1, len do
    masked[i] = string.char(bx(payload:byte(i), key:byte(((i - 1) % 4) + 1)))
  end
  head[#head + 1] = key
  head[#head + 1] = table.concat(masked)
  return table.concat(head)
end

-- 从 buf 的 pos 处尝试解析一个完整帧；返回 newpos, frame 或 nil
local function try_frame(buf, pos)
  if #buf - pos + 1 < 2 then return nil end
  local b0 = buf:byte(pos)
  local opcode = b0 & 0x0F
  local b1 = buf:byte(pos + 1)
  local masked = (b1 & 0x80) ~= 0
  local len = b1 & 0x7F
  local off = pos + 2
  if len == 126 then
    if #buf - off + 1 < 2 then return nil end
    len = string.unpack(">I2", buf, off)
    off = off + 2
  elseif len == 127 then
    if #buf - off + 1 < 8 then return nil end
    len = string.unpack(">I8", buf, off)
    off = off + 8
  end
  local maskkey
  if masked then
    if #buf - off + 1 < 4 then return nil end
    maskkey = buf:sub(off, off + 3)
    off = off + 4
  end
  if #buf - off + 1 < len then return nil end
  local payload = buf:sub(off, off + len - 1)
  if masked and len > 0 then
    local t = {}
    for i = 1, len do
      t[i] = string.char(bx(payload:byte(i), maskkey:byte(((i - 1) % 4) + 1)))
    end
    payload = table.concat(t)
  end
  return off + len, { fin = (b0 & 0x80) ~= 0, opcode = opcode, payload = payload }
end

-- Bound incomplete frames and avoid copying the accumulated receive buffer on every read.
local MAX_WS_BYTES = 64 * 1024 * 1024
local MAX_UPGRADE_BYTES = 64 * 1024
local function clear_receive(st)
  st.buf = ""
  st.rx = nil
  st.fragments = nil
  st.fragment_bytes = 0
  st.fragment_opcode = nil
  st.rx_bytes = 0
  st.rx_first = 1
  st.rx_last = 0
end

local function receive_bytes(st, count, consume)
  local parts, left = {}, count
  local first = st.rx_first or 1
  for i = first, st.rx_last or 0 do
    local chunk = st.rx[i]
    local n = math.min(left, #chunk)
    parts[#parts + 1] = n == #chunk and chunk or chunk:sub(1, n)
    left = left - n
    if consume then
      if n == #chunk then st.rx[i] = nil; st.rx_first = i + 1
      else st.rx[i] = chunk:sub(n + 1) end
    end
    if left == 0 then break end
  end
  if consume then
    st.rx_bytes = st.rx_bytes - count
    if st.rx_bytes == 0 then st.rx = nil; st.rx_first = 1; st.rx_last = 0 end
  end
  return table.concat(parts)
end

local function next_frame(st)
  -- Legacy/offline callers may still supply a string buffer.
  if not st.rx then
    if not st.buf or st.buf == "" then return nil end
    st.rx = {st.buf}; st.rx_first = 1; st.rx_last = 1; st.rx_bytes = #st.buf; st.buf = ""
  end
  if st.rx_bytes < 2 then return nil end
  local head = receive_bytes(st, math.min(14, st.rx_bytes), false)
  local b0, b1 = head:byte(1, 2)
  local opcode = b0 & 0x0F
  local control = opcode >= 8
  local len = b1 & 0x7F
  if (b1 & 0x80) ~= 0 or (b0 & 0x70) ~= 0 or (opcode ~= 0 and opcode ~= 1 and opcode ~= 2
      and opcode ~= 8 and opcode ~= 9 and opcode ~= 10)
      or (control and ((b0 & 0x80) == 0 or len > 125)) then
    st.closed = true; st.err = "invalid WebSocket frame header"; clear_receive(st); return nil
  end
  local header = 2
  if len == 126 then
    if #head < 4 then return nil end
    len = string.unpack(">I2", head, 3); header = 4
    if len < 126 then st.closed = true; st.err = "non-minimal WebSocket length"; clear_receive(st); return nil end
  elseif len == 127 then
    if #head < 10 then return nil end
    -- RFC 6455 lengths must not have the high bit set.
    if head:byte(3) >= 128 then st.closed = true; st.err = "invalid WebSocket length"; clear_receive(st); return nil end
    -- Reject above-budget unsigned lengths before unpacking into Lua's signed integer.
    if head:byte(3) ~= 0 or head:byte(4) ~= 0 or head:byte(5) ~= 0 or head:byte(6) ~= 0 then
      st.closed = true; st.err = "WebSocket frame exceeds receive limit"; clear_receive(st); return nil
    end
    len = string.unpack(">I8", head, 3); header = 10
    if len < 65536 then st.closed = true; st.err = "non-minimal WebSocket length"; clear_receive(st); return nil end
  end
  if len > MAX_WS_BYTES then st.closed = true; st.err = "WebSocket frame exceeds receive limit"; clear_receive(st); return nil end
  if head:byte(2) & 0x80 ~= 0 then header = header + 4 end
  if st.rx_bytes < header + len then return nil end
  local wire = receive_bytes(st, header + len, true)
  local _, frame = try_frame(wire, 1)
  if frame and frame.opcode == 8 and #frame.payload > 0 then
    local code = #frame.payload >= 2 and string.unpack(">I2", frame.payload) or 0
    local valid_code = (code >= 1000 and code <= 1014 and code ~= 1004 and code ~= 1005 and code ~= 1006)
      or (code >= 3000 and code <= 4999)
    if not valid_code or not utf8.len(frame.payload:sub(3)) then
      st.closed = true; st.err = "invalid WebSocket close payload"; clear_receive(st); return nil
    end
  end
  return frame
end

local function next_message(st)
  while true do
    local frame = next_frame(st)
    if not frame then return nil end
    local op = frame.opcode
    if op >= 8 then return frame end
    if op == 1 or op == 2 then
      if st.fragments then st.closed = true; st.err = "invalid WebSocket fragment sequence"; clear_receive(st); return nil end
      if frame.fin then return frame end
      st.fragments = {frame.payload}; st.fragment_bytes = #frame.payload; st.fragment_opcode = op
    elseif op == 0 and st.fragments then
      st.fragment_bytes = st.fragment_bytes + #frame.payload
      if st.fragment_bytes > MAX_WS_BYTES then st.closed = true; st.err = "WebSocket message exceeds receive limit"; clear_receive(st); return nil end
      st.fragments[#st.fragments + 1] = frame.payload
      if frame.fin then
        local payload, opcode = table.concat(st.fragments), st.fragment_opcode
        st.fragments = nil; st.fragment_bytes = 0; st.fragment_opcode = nil
        return {fin = true, opcode = opcode, payload = payload}
      end
    else
      st.closed = true; st.err = "invalid WebSocket continuation"; clear_receive(st); return nil
    end
  end
end

-- Process complete messages on arrival for established event listeners.
-- `conn` is passed explicitly; receive state never owns the connection.
local function pump_events(conn, st, on_event)
  while true do
    local frame = next_message(st)
    if not frame then break end
    if frame.opcode == 0x8 then
      st.closed = true
      st.err = "对端关闭连接"
      clear_receive(st)
      if conn then conn:close() end
      break
    elseif frame.opcode == 0x9 then
      if conn and not st.closed then conn:send(build_frame(0xA, frame.payload)) end
    elseif frame.opcode == 0x1 or frame.opcode == 0x2 then
      local ok_msg, msg = pcall(json.decode, frame.payload)
      if ok_msg and type(msg) == "table" then
        if msg.id and msg.id == st.waiting_id then st.reply = msg
        elseif msg.method then on_event(msg) end
      end
    end
  end
end

-- ---------------------------------------------------------------------------
local function receive_data(conn, st, data)
  if st.closed then return end
  if not st.handshaken then
    -- Upgrade headers are small; retain at most the header budget plus one read.
    if #(st.buf or "") + #data > MAX_WS_BYTES + 14 then
      st.closed = true; st.err = "WebSocket upgrade exceeds receive limit"
    else
      st.buf = (st.buf or "") .. data
      local ending = st.buf:find("\r\n\r\n", 1, true)
      if (ending and ending + 3 > MAX_UPGRADE_BYTES) or (not ending and #st.buf > MAX_UPGRADE_BYTES) then
        st.closed = true; st.err = "WebSocket upgrade header exceeds limit"
      end
    end
  else
    local size = (st.rx_bytes or 0) + #(st.buf or "") + (st.fragment_bytes or 0)
    if size + #data > MAX_WS_BYTES + 14 then
      st.closed = true; st.err = "WebSocket receive buffer exceeds limit"
    else
      if not st.rx then
        st.rx = {}; st.rx_first = 1; st.rx_last = 0; st.rx_bytes = 0
        if st.buf and st.buf ~= "" then
          st.rx_last = 1; st.rx[1] = st.buf; st.rx_bytes = #st.buf; st.buf = ""
        end
      end
      st.rx_last = st.rx_last + 1
      st.rx[st.rx_last] = data
      st.rx_bytes = st.rx_bytes + #data
      if st.event_handler then pump_events(conn, st, st.event_handler) end
    end
  end
  if st.closed then
    clear_receive(st)
    st.event_handler = nil
    if conn then conn:close() end
  end
end

M._test.receive_data = receive_data
M._test.next_frame = next_frame
M._test.clear_receive = clear_receive
M._test.max_receive_bytes = MAX_WS_BYTES

-- WebSocket connection (HTTP Upgrade over raw TCP, including wss).
-- ---------------------------------------------------------------------------

local function parse_ws_url(url)
  local scheme, rest = url:match("^(wss?)://(.*)$")
  if not scheme then return nil, "不是合法的 websocket 地址: " .. tostring(url) end
  local hostport, path = rest:match("^([^/]*)(/.*)$")
  if not hostport then hostport, path = rest, "/" end
  local host, port = hostport:match("^([^:]+):(%d+)$")
  if not host then
    host = hostport
    port = (scheme == "wss") and 443 or 80
  end
  return { scheme = scheme, host = host, port = tonumber(port), path = path }
end

-- One-shot reads have no idle timeout; command deadlines bound their waits.
-- native 模式下（无 on_event、非 force_direct）返回代理 conn：命令经 native_backend 透传，
-- 事件流（on_event）始终直连——native 透传是一次性命令-响应，无法承载常驻事件。
local function ws_connect(url, timeout, on_event, read_timeout, force_direct)
  if native_backend and not on_event and not force_direct then
    local proxy = { _native = true, _native_wsurl = url }
    function proxy:close() end
    return proxy, { closed = false }
  end
  local u, perr = parse_ws_url(url)
  if not u then return nil, perr end
  timeout = timeout or 20
  -- One-shot commands own a deadline; idle reads must not preempt awaitPromise.
  read_timeout = read_timeout or (on_event and (timeout + 5) or 0)

  local st = {
    buf = "",
    closed = false,
    err = nil,
    connected = false,
    handshaken = false,
    id_seq = 0,
    -- Deliberately no st.conn here: see ws_states (module top). The callbacks
    -- below look state up through ws_states[self] so they do not capture st
    -- as an upvalue, which would otherwise close a Lua cycle that keeps the
    -- conn userdata alive forever (callback -> st -> conn -> registry ref ->
    -- callback). Callers that need to send on the conn pass it in explicitly
    -- (see pump / pump_events signatures).
  }

  if not tcpd then
    return nil, "fan.tcpd is unavailable in this runtime"
  end
  local ok_conn, conn = pcall(tcpd.connect, {
    host = u.host,
    port = u.port,
    ssl = (u.scheme == "wss"),
    ssl_host = u.host,
    read_timeout = read_timeout,
    write_timeout = timeout + 5,
    onconnected = function(self)
      local s = ws_states[self]
      if s then s.connected = true end
    end,
    onread = function(self, data)
      local s = ws_states[self]
      if s then receive_data(self, s, data) end
    end,
    ondisconnected = function(self, reason)
      local s = ws_states[self]
      if s then
        local owner = s.session_owner
        s.closed = true
        s.err = reason
        clear_receive(s)
        s.event_handler = nil
        s.reply = nil
        s.waiting_id = nil
        if owner and flat_sessions[owner] and flat_sessions[owner].conn == self then
          flat_sessions[owner] = nil
        end
        ws_states[self] = nil
      end
    end,
  })
  if not ok_conn or not conn then
    return nil, "无法连接 " .. u.host .. ":" .. u.port .. "（" .. tostring(conn) .. "）"
  end
  ws_states[conn] = st

  -- 等待连接建立
  local deadline = fan.gettime() + timeout
  while not st.connected and not st.closed and fan.gettime() < deadline do
    wait_poll.pause(deadline)
  end
  if not st.connected then
    st.closed = true
    clear_receive(st)
    ws_states[conn] = nil
    conn:close()
    return nil, "连接超时: " .. url
  end

  local key = b64encode(openssl.random(16))
  local req = "GET " .. u.path .. " HTTP/1.1\r\n"
    .. "Host: " .. u.host .. ":" .. u.port .. "\r\n"
    .. "Upgrade: websocket\r\n"
    .. "Connection: Upgrade\r\n"
    .. "Sec-WebSocket-Key: " .. key .. "\r\n"
    .. "Sec-WebSocket-Version: 13\r\n"
    .. "\r\n"
  conn:send(req)

  -- 等待 101 响应头
  deadline = fan.gettime() + timeout
  local pos = nil
  while fan.gettime() < deadline do
    if st.closed then break end
    pos = st.buf:find("\r\n\r\n", 1, true)
    if pos then break end
    wait_poll.pause(deadline)
  end
  if not pos then
    st.closed = true
    clear_receive(st)
    ws_states[conn] = nil
    conn:close()
    return nil, "WebSocket 升级失败（无响应/超时）: " .. url
  end
  local head = st.buf:sub(1, pos + 3)
  st.buf = st.buf:sub(pos + 4)
  local status = head:match("^HTTP/%d%.%d (%d+)")
  local accept
  for line in head:gmatch("[^\r\n]+") do
    local name, value = line:match("^([^:]+):%s*(.-)%s*$")
    if name and name:lower() == "sec-websocket-accept" then
      accept = value
      break
    end
  end
  local sha1 = digest.new("sha1")
  sha1:update(key .. "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
  local expected = b64encode(sha1:final(true))
  if not status or status ~= "101" then
    st.closed = true
    clear_receive(st)
    ws_states[conn] = nil
    conn:close()
    return nil, "WebSocket 升级失败，HTTP " .. tostring(status or "?") .. ": " .. (head:match("^[^\r\n]*") or "")
  end
  if not accept or accept ~= expected then
    st.closed = true
    clear_receive(st)
    ws_states[conn] = nil
    conn:close()
    return nil, "WebSocket 升级失败，Sec-WebSocket-Accept 校验不匹配"
  end
  st.handshaken = true
  return conn, st
end

-- 处理缓冲区内所有完整帧，返回第一条消息（json 解码后的表）
-- `conn` is passed in so that pump can reply to pings without the state table
-- holding a back-reference to the fan.tcpd userdata; see ws_states.
local function pump(conn, st)
  if st.reply then local reply = st.reply; st.reply = nil; return reply end
  while true do
    local frame = next_message(st)
    if not frame then return nil end
    if frame.opcode == 0x8 then
      st.closed = true
      st.err = "对端关闭连接"
      clear_receive(st)
      if conn then conn:close() end
      return nil
    elseif frame.opcode == 0x9 then
      if conn and not st.closed then conn:send(build_frame(0xA, frame.payload)) end
    elseif frame.opcode == 0x1 or frame.opcode == 0x2 then
      local ok_msg, msg = pcall(json.decode, frame.payload)
      return ok_msg and type(msg) == "table" and msg or frame.payload
    end
  end
end

-- 发送一条 CDP 命令并等待对应 id 的响应；返回 result, err
-- session_id 是 CDP 协议 session；route_session_id 仅供 native 连接池路由。
local function command(conn, st, method, params, session_id, on_msg, timeout_sec, route_session_id)
  -- Native transport: proxy conns carry _native + the target ws url; the
  -- backend performs the command and returns the result directly. Detach
  -- keeps its protocol sessionId in params but still needs a route key.
  if native_backend and conn and conn._native then
    local route = route_session_id or session_id
    if method == "Target.detachFromTarget" and params and params.sessionId then
      route = route or params.sessionId
    end
    return native_backend.ws_command(conn._native_wsurl, method, params, route, timeout_sec)
  end
  st.id_seq = st.id_seq + 1
  local id = st.id_seq
  local payload_t = { id = id, method = method, params = params or json.object() }
  if session_id then payload_t.sessionId = session_id end
  local payload = json.encode(payload_t)
  if st.closed then return nil, "连接已关闭: " .. tostring(st.err or "") end
  st.waiting_id = id
  st.reply = nil
  conn:send(build_frame(0x1, payload))

  local deadline = fan.gettime() + (tonumber(timeout_sec) or 30)
  while fan.gettime() < deadline do
    if st.closed then return nil, "连接已关闭: " .. tostring(st.err or "") end
    local msg = pump(conn, st)
    if msg then
      if msg.id == id then
        st.waiting_id = nil
        if msg.error then
          return nil, (msg.error.message or "CDP 错误") .. (msg.error.data and (" (" .. msg.error.data .. ")") or "")
        end
        return msg.result or json.object()
      end
      if on_msg and type(msg) == "table" and msg.method then
        on_msg(msg)
      end
      -- 其他命令的响应：忽略（on_msg 未消费的事件帧在此丢弃）
    else
      wait_poll.pause(deadline)
    end
  end
  st.waiting_id = nil
  st.reply = nil
  return nil, "CDP 命令超时: " .. method
end

-- ---------------------------------------------------------------------------
-- HTTP 辅助
-- ---------------------------------------------------------------------------

local function http_json(url, timeout)
  -- Native transport: route /json/* discovery calls to the backend (which
  -- also guarantees Chrome is up), regardless of the endpoint host:port.
  if native_backend then
    local path = url:match("^https?://[^/]+(/json/.*)$")
    if path then
      return native_backend.http_json(path, timeout)
    end
  end
  local r = http.get({ url = url, timeout = timeout or 15 })
  if not r then return nil, "无响应: " .. url end
  if r.error then return nil, r.error end
  if r.responseCode ~= 200 then
    return nil, "HTTP " .. tostring(r.responseCode) .. " @ " .. url
  end
  local ok, data = pcall(json.decode, r.body)
  if not ok then return nil, "无法解析 JSON: " .. url end
  return data
end

-- ---------------------------------------------------------------------------
-- Flat Target session lifecycle
-- ---------------------------------------------------------------------------

local function release_flat_session(session_id, detach)
  local s = flat_sessions[session_id]
  if not s then return false end
  flat_sessions[session_id] = nil
  if s.st then
    s.st.session_owner = nil
    if detach and not s.st.closed then
      pcall(function()
        command(s.conn, s.st, "Target.detachFromTarget", {sessionId = session_id})
      end)
    end
    clear_receive(s.st)
    s.st.event_handler = nil
    s.st.reply = nil
    s.st.waiting_id = nil
    s.st.closed = true
  end
  if s.conn then
    ws_states[s.conn] = nil
    pcall(function() s.conn:close() end)
  end
  return true
end

local function flat_session_for(session_id)
  local s = session_id and flat_sessions[session_id]
  if not s then return nil end
  if not s.st or s.st.closed or not s.conn then
    release_flat_session(session_id, false)
    return nil
  end
  return s
end

local function register_flat_session(session_id, conn, st, endpoint, target_id)
  assert(session_id and session_id ~= "", "CDP attach did not return sessionId")
  flat_sessions[session_id] = {
    conn = conn, st = st, endpoint = endpoint, target_id = target_id,
  }
  st.session_owner = session_id
  return flat_sessions[session_id]
end

-- ---------------------------------------------------------------------------
-- 公开 API
-- ---------------------------------------------------------------------------

-- 浏览器版本信息（同时作为连通性探测）
function M.version(endpoint, timeout)
  local data, err = http_json(endpoint .. "/json/version", timeout)
  if not data then return nil, err end
  return {
    browser = data.Browser or "unknown",
    protocolVersion = data["Protocol-Version"] or "",
    webSocketDebuggerUrl = data.webSocketDebuggerUrl or "",
  }
end

-- 列出所有调试目标
function M.list_pages(endpoint, timeout)
  local ver, verr = M.version(endpoint, timeout)
  if not ver then return nil, verr end
  local targets, terr = http_json(endpoint .. "/json/list", timeout)
  if not targets then return nil, terr end
  local pages = json.array()
  for _, t in ipairs(targets) do
    table.insert(pages, {
      id = t.id or "",
      type = t.type or "",
      title = t.title or "",
      url = t.url or "",
      wsUrl = t.webSocketDebuggerUrl or "",
    })
  end
  return { browser = ver, pages = pages }
end

function M.find_page(endpoint, id, timeout)
  if not id or id == "" then return nil, "缺少页面 id" end
  local res, err = M.list_pages(endpoint, timeout)
  if not res then return nil, err end
  for _, p in ipairs(res.pages) do
    if p.id == id then return p end
  end
  return nil, "未找到页面: " .. tostring(id)
end

-- 新建页面（通过浏览器级 Target.createTarget）
function M.new_page(endpoint, url)
  local ver, verr = M.version(endpoint)
  if not ver then return nil, verr end
  local conn, st = ws_connect(ver.webSocketDebuggerUrl)
  if not conn then return nil, st end
  local res, cerr = command(conn, st, "Target.createTarget", { url = url or "about:blank" })
  conn:close()
  if not res then return nil, cerr end
  local targetId = res.targetId
  for _ = 1, 20 do
    fan.sleep(0.1)
    local pg, perr = M.find_page(endpoint, targetId)
    if pg then return pg end
    if perr then return nil, perr end
  end
  return nil, "页面已创建但无法在列表中查询到"
end

-- 关闭页面
function M.close_page(endpoint, id)
  for session_id, s in pairs(flat_sessions) do
    if s.endpoint == endpoint and s.target_id == id then release_flat_session(session_id, true) end
  end
  local ver, verr = M.version(endpoint)
  if not ver then return nil, verr end
  local conn, st = ws_connect(ver.webSocketDebuggerUrl)
  if not conn then return nil, st end
  local res, cerr = command(conn, st, "Target.closeTarget", { targetId = id })
  conn:close()
  if not res then return nil, cerr end
  return { closed = res.success == true, targetId = id }
end

-- Send a page-target CDP command. Flat sessions are routed to their owning persistent connection.
function M.page_command(endpoint, id, method, params, session_id, timeout_sec)
  if session_id then
    local s = flat_session_for(session_id)
    if not s then return nil, "未知或已关闭的 CDP sessionId: " .. tostring(session_id) end
    if s.endpoint ~= endpoint then return nil, "CDP sessionId 不属于当前 endpoint" end
    local routed_session = method == "Target.detachFromTarget" and nil or session_id
    local command_params = method == "Target.detachFromTarget" and (params or json.object()) or params
    if method == "Target.detachFromTarget" then
      command_params.sessionId = session_id
    end
    local route_session_id = method == "Target.detachFromTarget" and session_id or nil
    local res, cerr = command(s.conn, s.st, method, command_params, routed_session, nil, timeout_sec, route_session_id)
    if method == "Target.detachFromTarget" and not native_backend
       and cerr and cerr:find("No session with given id", 1, true) then
      release_flat_session(session_id, false)
      return json.object(), nil
    end
    if method == "Target.detachFromTarget" and res then release_flat_session(session_id, false) end
    return res, cerr
  end
  local pg, perr = M.find_page(endpoint, id, timeout_sec)
  if not pg then return nil, perr end
  local conn, st = ws_connect(pg.wsUrl, timeout_sec, nil, 0)
  if not conn then return nil, st end
  local res, cerr = command(conn, st, method, params, nil, nil, timeout_sec)
  conn:close()
  return res, cerr
end

-- Send a browser-target CDP command. Flat sessions are routed to their owning persistent connection.
function M.browser_command(endpoint, method, params, session_id, timeout_sec)
  if session_id then
    local s = flat_session_for(session_id)
    if not s then return nil, "未知或已关闭的 CDP sessionId: " .. tostring(session_id) end
    if s.endpoint ~= endpoint then return nil, "CDP sessionId 不属于当前 endpoint" end
    local routed_session = method == "Target.detachFromTarget" and nil or session_id
    local command_params = method == "Target.detachFromTarget" and (params or json.object()) or params
    if method == "Target.detachFromTarget" then
      command_params.sessionId = session_id
    end
    local route_session_id = method == "Target.detachFromTarget" and session_id or nil
    local res, cerr = command(s.conn, s.st, method, command_params, routed_session, nil, timeout_sec, route_session_id)
    if method == "Target.detachFromTarget" and not native_backend
       and cerr and cerr:find("No session with given id", 1, true) then
      release_flat_session(session_id, false)
      return json.object(), nil
    end
    if method == "Target.detachFromTarget" and res then release_flat_session(session_id, false) end
    return res, cerr
  end
  local ver, verr = M.version(endpoint, timeout_sec)
  if not ver then return nil, verr end
  local conn, st = ws_connect(ver.webSocketDebuggerUrl, timeout_sec)
  if not conn then return nil, st end
  local res, cerr = command(conn, st, method, params, nil, nil, timeout_sec)
  if res and method == "Target.attachToTarget" and params and params.flatten == true and res.sessionId then
    register_flat_session(res.sessionId, conn, st, endpoint, params.targetId)
  else
    conn:close()
  end
  return res, cerr
end

-- 诊断钩子：同一条连接内 attach(flatten) + evaluate。用于验证 Chrome 对
-- flat session 的行为（sessionId 是否真的只对创建它的连接有效）。
function M.attach_evaluate(endpoint, target_id, expression)
  local ver, verr = M.version(endpoint)
  if not ver then return nil, verr end
  local conn, st = ws_connect(ver.webSocketDebuggerUrl)
  if not conn then return nil, st end
  local at, aerr = command(conn, st, "Target.attachToTarget", {
    targetId = target_id, flatten = true,
  })
  if not at then
    conn:close()
    return nil, "attachToTarget failed: " .. tostring(aerr)
  end
  local res, rerr = command(conn, st, "Runtime.evaluate", {
    expression = expression,
    returnByValue = true,
    awaitPromise = true,
  }, at.sessionId)
  conn:close()
  if not res then return nil, rerr end
  return { sessionId = at.sessionId, result = res }
end

-- 诊断钩子：同一条连接内对 service worker attach + evaluate（验证 Chrome
-- 是否允许扩展 SW 的浏览器级 flat attach；native set_proxy 依赖此路径）。
function M.sw_attach_evaluate(endpoint, sw_id, expression)
  local ver, verr = M.version(endpoint)
  if not ver then return nil, verr end
  local conn, st = ws_connect(ver.webSocketDebuggerUrl)
  if not conn then return nil, st end
  local at, aerr = command(conn, st, "Target.attachToTarget", {
    targetId = sw_id, flatten = true,
  })
  if not at then
    conn:close()
    return nil, "sw attachToTarget failed: " .. tostring(aerr)
  end
  local res, rerr = command(conn, st, "Runtime.evaluate", {
    expression = expression,
    returnByValue = true,
    awaitPromise = true,
  }, at.sessionId)
  conn:close()
  if not res then return nil, rerr end
  return { sessionId = at.sessionId, result = res }
end

-- 定位代理扩展的 service worker；MV3 SW 空闲休眠时用 Extensions.loadUnpacked 重载唤醒。
local function ensure_sw(endpoint, ext_id, ext_path)
  local function find_sw()
    local targets, terr = M.browser_command(endpoint, "Target.getTargets", json.object())
    if not targets then return nil, terr end
    for _, t in ipairs(targets.targetInfos or json.array()) do
      if t.type == "service_worker" and t.url and t.url:find("chrome%-extension://" .. ext_id .. "/", 1) then
        return t
      end
    end
    return nil
  end

  local sw = find_sw()
  if not sw and ext_path and ext_path ~= "" then
    -- MV3 SW 空闲休眠时通过重载扩展唤醒
    local _, lerr = M.browser_command(endpoint, "Extensions.loadUnpacked", { path = ext_path })
    if lerr then return nil, "唤醒扩展失败: " .. lerr end
    for _ = 1, 10 do
      fan.sleep(0.3)
      sw = find_sw()
      if sw then break end
    end
    if not sw then return nil, "无法唤醒扩展 Service Worker" end
  end
  if not sw then return nil, "扩展 Service Worker 未运行且未提供唤醒路径" end
  return sw
end

-- 通过代理扩展的 service worker 动态设置 Chrome 代理（chrome.proxy.settings.set）。
-- ext_id: 扩展 id；ext_path: 扩展目录绝对路径（SW 休眠时用于唤醒）；cfg: {mode, servers, bypassList, pacScript}
function M.set_proxy(endpoint, ext_id, ext_path, cfg)
  if not ext_id or ext_id == "" then return nil, "缺少扩展 id" end
  cfg = cfg or json.object()

  local sw, swerr = ensure_sw(endpoint, ext_id, ext_path)
  if not sw then return nil, swerr end

  local cfg_json = json.encode(cfg)
  local expr = [[new Promise(resolve => {
    const cfg = ]] .. cfg_json .. [[;
    const value = { mode: 'direct' };
    if (cfg && cfg.mode === 'fixed_servers' && Array.isArray(cfg.servers) && cfg.servers.length > 0) {
      const ps = (s) => {
        const m = String(s).match(/^(?:(\w+):\/\/)?([^:]+?)(?::(\d+))?$/);
        if (!m) return { scheme: 'http', host: String(s), port: 80 };
        const sc = m[1] || 'http';
        return { scheme: sc, host: m[2], port: parseInt(m[3] || (sc === 'https' ? 443 : 80), 10) };
      };
      const first = ps(cfg.servers[0]);
      const rules = { bypassList: Array.isArray(cfg.bypassList) ? cfg.bypassList : [] };
      if (cfg.servers.length === 1) {
        rules.singleProxy = first;
      } else {
        const second = ps(cfg.servers[1]);
        rules.proxyForHttp = first;
        rules.proxyForHttps = second;
      }
      value.mode = 'fixed_servers';
      value.rules = rules;
    } else if (cfg && cfg.mode === 'pac_script' && cfg.pacScript) {
      value.mode = 'pac_script';
      value.pacScript = { data: cfg.pacScript };
    }
    chrome.proxy.settings.set({ value, scope: 'regular' }, () => {
      const err = chrome.runtime.lastError;
      chrome.proxy.settings.get({}, (r) => resolve({
        ok: !err,
        err: err ? err.message : '',
        applied: value,
        current: r && r.value
      }));
    });
  })]]

  local ver, verr = M.version(endpoint)
  if not ver then return nil, verr end
  local conn, st = ws_connect(ver.webSocketDebuggerUrl)
  if not conn then return nil, st end
  local at, aerr = command(conn, st, "Target.attachToTarget", { targetId = sw.targetId, flatten = true })
  if not at then
    conn:close()
    return nil, "attachToTarget 失败: " .. tostring(aerr)
  end
  local res, rerr = command(conn, st, "Runtime.evaluate", {
    expression = expr,
    awaitPromise = true,
    returnByValue = true,
    timeout = 8000,
  }, at.sessionId)
  conn:close()
  if not res then return nil, "在扩展上下文中执行失败: " .. tostring(rerr) end
  if res.exceptionDetails then
    local ed = res.exceptionDetails
    return nil, "扩展脚本异常: " .. tostring(ed.exception and (ed.exception.description or ed.exception.value) or ed.text or "?")
  end
  return res.result and res.result.value
end

-- 查询代理扩展当前的 Chrome 代理配置（chrome.proxy.settings.get）。
-- 复用 ensure_sw 的定位/唤醒逻辑，attach 到 SW 后 evaluate 读回当前配置。
function M.query_proxy(endpoint, ext_id, ext_path)
  if not ext_id or ext_id == "" then return nil, "缺少扩展 id" end
  local sw, swerr = ensure_sw(endpoint, ext_id, ext_path)
  if not sw then return nil, swerr end

  local expr = [[new Promise(resolve => {
    chrome.proxy.settings.get({}, (r) => resolve({
      ok: true,
      current: r && r.value,
      levelOfControl: r && r.levelOfControl
    }));
  })]]

  local ver, verr = M.version(endpoint)
  if not ver then return nil, verr end
  local conn, st = ws_connect(ver.webSocketDebuggerUrl)
  if not conn then return nil, st end
  local at, aerr = command(conn, st, "Target.attachToTarget", { targetId = sw.targetId, flatten = true })
  if not at then
    conn:close()
    return nil, "attachToTarget 失败: " .. tostring(aerr)
  end
  local res, rerr = command(conn, st, "Runtime.evaluate", {
    expression = expr,
    awaitPromise = true,
    returnByValue = true,
    timeout = 8000,
  }, at.sessionId)
  conn:close()
  if not res then return nil, "在扩展上下文中执行失败: " .. tostring(rerr) end
  if res.exceptionDetails then
    local ed = res.exceptionDetails
    return nil, "扩展脚本异常: " .. tostring(ed.exception and (ed.exception.description or ed.exception.value) or ed.text or "?")
  end
  return res.result and res.result.value
end

-- 导航（可选等待页面加载完成）
-- 导航（可选等待页面加载完成；type: url/back/forward/reload，ignoreCache 用于 reload）
function M.navigate(endpoint, id, url, wait_sec, opts)
  opts = opts or json.object()
  local kind = opts.type or "url"
  local pg, perr = M.find_page(endpoint, id)
  if not pg then return nil, perr end
  local conn, st = ws_connect(pg.wsUrl)
  if not conn then return nil, st end

  local res, cerr
  if kind == "back" or kind == "forward" then
    local hist, herr = command(conn, st, "Page.getNavigationHistory", json.object())
    if not hist then
      conn:close()
      return nil, herr
    end
    local idx = (hist.currentIndex or 0) + (kind == "back" and -1 or 1)
    local entries = hist.entries or json.array()
    local entry = entries[idx + 1]
    if not entry then
      conn:close()
      return nil, (kind == "back" and "无法后退（无历史记录）" or "无法前进（无历史记录）")
    end
    res, cerr = command(conn, st, "Page.navigateToHistoryEntry", { entryId = entry.id })
  elseif kind == "reload" then
    res, cerr = command(conn, st, "Page.reload", { ignoreCache = opts.ignoreCache == true })
  else
    if not url or url == "" then
      conn:close()
      return nil, "缺少 url"
    end
    res, cerr = command(conn, st, "Page.navigate", { url = url })
  end
  if not res then
    conn:close()
    return nil, cerr
  end

  local readyState = ""
  if wait_sec and wait_sec > 0 then
    local deadline = fan.gettime() + math.min(wait_sec, 30)
    while fan.gettime() < deadline do
      local r, e = command(conn, st, "Runtime.evaluate", {
        expression = "document.readyState",
        returnByValue = true,
      })
      if r and r.result and r.result.value then readyState = r.result.value end
      if readyState == "complete" then break end
      fan.sleep(0.2)
    end
  end
  conn:close()
  return { url = res.url or url or "", readyState = readyState, frameId = res.frameId or "", type = kind }
end

-- 在页面执行 JavaScript（awaitPromise，返回 byValue 值）
function M.evaluate(endpoint, id, expression, timeout_sec)
  if not expression or expression == "" then return nil, "缺少 expression" end
  if timeout_sec ~= nil and (type(timeout_sec) ~= "number" or timeout_sec ~= timeout_sec
      or timeout_sec <= 0 or timeout_sec > 300) then
    return nil, "evaluate timeout must be a finite number greater than 0 and at most 300 seconds"
  end
  timeout_sec = timeout_sec or 30
  local res, err = M.page_command(endpoint, id, "Runtime.evaluate", {
    expression = expression,
    returnByValue = true,
    awaitPromise = true,
  }, nil, timeout_sec)
  if not res then return nil, err end
  if res.exceptionDetails then
    local ed = res.exceptionDetails
    local desc = ed.exception and (ed.exception.description or ed.exception.value) or ed.text or "脚本异常"
    return nil, tostring(desc)
  end
  local rv = res.result or json.object()
  return { value = rv.value, type = rv.type or "undefined" }
end

-- 截图（默认 jpeg，压缩质量可调；支持 fullPage 全页与 uid 元素截图）
function M.screenshot(endpoint, id, opts)
  opts = opts or json.object()
  local fmt = opts.format or "jpeg"
  if fmt ~= "png" and fmt ~= "jpeg" and fmt ~= "webp" then
    return nil, "不支持的截图格式: " .. tostring(fmt)
  end
  local params = { format = fmt, fromSurface = true, captureBeyondViewport = false }
  if fmt ~= "png" then
    params.quality = tonumber(opts.quality) or 70
  end
  if opts.fullPage == true then
    local lm, lerr = M.page_command(endpoint, id, "Page.getLayoutMetrics", json.object())
    if not lm then return nil, lerr end
    local c = lm.cssContentSize or json.object()
    params.captureBeyondViewport = true
    params.clip = { x = 0, y = 0, width = c.width or 800, height = c.height or 600, scale = 1 }
  elseif opts.uid then
    local js = [[(() => {
      const uid = ]] .. json.encode(opts.uid) .. [[;
      const el = document.querySelector(uid);
      if (!el) return { error: '元素不存在: ' + uid };
      el.scrollIntoView({ block: 'center', inline: 'center' });
      const r = el.getBoundingClientRect();
      return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2),
               w: Math.max(1, Math.round(r.width)), h: Math.max(1, Math.round(r.height)) };
    })()]]
    local lr, lerr2 = M.evaluate(endpoint, id, js)
    if not lr then return nil, lerr2 end
    local v = lr.value
    if not v or type(v) ~= "table" then return nil, "无法定位元素: " .. tostring(opts.uid) end
    if v.error then return nil, v.error end
    params.clip = { x = v.x - v.w / 2, y = v.y - v.h / 2, width = v.w, height = v.h, scale = 1 }
  end
  local res, err = M.page_command(endpoint, id, "Page.captureScreenshot", params)
  if not res then return nil, err end
  if not res.data then return nil, "截图返回为空" end
  local mime = fmt == "png" and "image/png" or (fmt == "webp" and "image/webp" or "image/jpeg")
  return {
    base64 = res.data,
    bytes = #b64decode(res.data),
    mimeType = mime,
    format = fmt,
  }
end

-- 内部自测钩子：连接任意 WS 端点，发送一条文本消息，返回第一条回包。
-- 用于在不依赖 Chrome 的情况下验证 WebSocket 协议层（升级握手 + 帧编解码 + ping/pong）。
function M.ws_echo(url, message, timeout)
  local conn, st = ws_connect(url, timeout or 15, nil, nil, true) -- force direct (self-test)
  if not conn then return nil, st end
  local ok_send, serr = pcall(function()
    conn:send(build_frame(0x1, message or "ping"))
  end)
  if not ok_send then
    conn:close()
    return nil, "发送失败: " .. tostring(serr)
  end
  local deadline = fan.gettime() + (timeout or 15)
  while fan.gettime() < deadline do
    if st.closed then
      conn:close()
      return nil, "连接关闭: " .. tostring(st.err or "")
    end
    local msg = pump(conn, st)
    if msg ~= nil then
      conn:close()
      return msg
    end
    wait_poll.pause(deadline)
  end
  conn:close()
  return nil, "ws_echo 等待回包超时"
end

-- ===========================================================================
-- 事件监听会话（Network / Console / Dialog / Trace 常驻收集）
-- Each (endpoint, pageId) keeps a persistent WS connection; events pumped into event_sessions.
-- ===========================================================================


local function session_key(endpoint, id)
  return endpoint .. "|" .. tostring(id or "")
end

local function find_req(list, requestId)
  for _, r in ipairs(list) do
    if r.requestId == requestId then return r end
  end
  return nil
end

-- WS 保活：连接空闲超过 15s 时发一个 ping（Chrome 必回 pong），
-- 避免 tcpd read_timeout 因页面空闲无数据而掐断事件会话。
local function keepalive(s)
  if not s or not s.conn or not s.st or s.st.closed then return end
  local now = os.time()
  if not s.last_ping or (now - s.last_ping) >= 15 then
    s.last_ping = now
    local ok = pcall(function() s.conn:send(build_frame(0x9, "")) end)
    if not ok then
      s.st.closed = true
      s.st.err = s.st.err or "keepalive 发送失败"
      clear_receive(s.st)
      s.st.event_handler = nil; s.st.reply = nil; s.st.waiting_id = nil
      ws_states[s.conn] = nil
      pcall(function() s.conn:close() end)
    end
  end
end

-- 建立（或复用）页面的常驻事件监听会话
function M.events_session(endpoint, id)
  if not id then return nil, "缺少页面 id" end
  if not event_sessions then event_sessions = {} end
  local key = session_key(endpoint, id)
  local s = event_sessions[key]
  if s and s.st and not s.st.closed then
    keepalive(s)
    if not s.st.closed then return s end
  end
  -- Sweep dead sessions so event_sessions does not accumulate zombies
  for k2, v in pairs(event_sessions) do
    if v and ((not v.st) or v.st.closed or (not v.conn)) then
      clear_event_entries(v.ev, nil, false)
      if v.st then clear_receive(v.st); v.st.event_handler = nil; v.st.reply = nil; v.st.waiting_id = nil end
      if v.conn then ws_states[v.conn] = nil; pcall(function() v.conn:close() end) end
      event_sessions[k2] = nil
    end
  end

  local pg, perr = M.find_page(endpoint, id)
  if not pg then return nil, perr end

  local ev = {
    network = json.array(),
    console = json.array(),
    dialogs = json.array(),
    trace = json.array(),
    traceActive = false,
    traceComplete = false,
    traceTruncated = false,
  }

  local ev_handler = function(msg)
    local m = msg.method
    if m == "Network.requestWillBeSent" then
      local p = msg.params or json.object()
      local req = p.request or json.object()
      next_request_event_id = next_request_event_id + 1
      retain_event(ev, ev.network, "network", {
        reqid = next_request_event_id,
        requestId = p.requestId or "",
        url = req.url or "",
        method = req.method or "",
        type = p.type or "",
        timestamp = p.timestamp or 0,
        wallTime = p.wallTime or 0,
        requestHeaders = req.headers or json.object(),
        postData = req.postData or "",
        phase = "request",
      })
    elseif m == "Network.responseReceived" then
      local p = msg.params or json.object()
      local req = find_req(ev.network, p.requestId)
      if req then
        local resp = p.response or json.object()
        req.status = resp.status or 0
        req.statusText = resp.statusText or ""
        req.mimeType = resp.mimeType or ""
        req.remoteIPAddress = resp.remoteIPAddress or ""
        req.remotePort = resp.remotePort or 0
        req.responseHeaders = resp.headers or json.object()
        req.phase = "response"
      end
    elseif m == "Network.loadingFinished" then
      local req = find_req(ev.network, msg.params and msg.params.requestId)
      if req then
        req.phase = "finished"
        req.encodedDataLength = (msg.params and msg.params.encodedDataLength) or 0
      end
    elseif m == "Network.loadingFailed" then
      local req = find_req(ev.network, msg.params and msg.params.requestId)
      if req then
        req.phase = "failed"
        req.errorText = (msg.params and msg.params.errorText) or ""
      end
    elseif m == "Runtime.consoleAPICalled" then
      local p = msg.params or json.object()
      local args = json.array()
      for _, a in ipairs(p.args or json.array()) do
        args[#args + 1] = a.value or a.description or ("<" .. tostring(a.type or "?") .. ">")
      end
      next_console_event_id = next_console_event_id + 1
      retain_event(ev, ev.console, "console", {
        msgid = next_console_event_id,
        type = p.type or "log",
        text = table.concat(args, " "),
        timestamp = p.timestamp or 0,
      })
    elseif m == "Runtime.exceptionThrown" then
      local p = msg.params or json.object()
      local ed = p.exceptionDetails or json.object()
      local desc = ""
      if ed.exception then
        desc = ed.exception.description or ed.exception.value or ""
      end
      next_console_event_id = next_console_event_id + 1
      retain_event(ev, ev.console, "console", {
        msgid = next_console_event_id,
        type = "exception",
        text = tostring(ed.text or "Uncaught") .. (desc ~= "" and (" " .. tostring(desc)) or ""),
        timestamp = os.time(),
      })
    elseif m == "Page.javascriptDialogOpening" then
      local p = msg.params or json.object()
      retain_event(ev, ev.dialogs, "dialog", {
        message = p.message or "",
        dialogType = p.type or "",
        hasBrowserHandler = p.hasBrowserHandler or false,
      })
    elseif m == "Tracing.dataCollected" then
      local vals = (msg.params and msg.params.value) or json.array()
      for _, t in ipairs(vals) do
        retain_event(ev, ev.trace, "trace", t)
      end
    elseif m == "Tracing.tracingComplete" then
      ev.traceComplete = true
    end
  end

  -- read_timeout=600：页面空闲时 Chrome 无数据，长读超时 + keepalive 保证会话常驻
  local conn, st = ws_connect(pg.wsUrl, 20, ev_handler, 600)
  if not conn then
    return nil, st
  end

  local ok1, e1 = command(conn, st, "Page.enable", json.object(), nil, ev_handler)
  local ok2, e2 = command(conn, st, "Runtime.enable", json.object(), nil, ev_handler)
  local ok3, e3 = command(conn, st, "Network.enable", json.object(), nil, ev_handler)
  if not ok1 or not ok2 or not ok3 then
    clear_event_entries(ev, nil, false)
    conn:close()
    return nil, "启用事件域失败: " .. tostring(e1 or e2 or e3)
  end

  st.event_handler = ev_handler
  pump_events(conn, st, ev_handler)
  s = { conn = conn, st = st, ev = ev, id = id, endpoint = endpoint, handler = ev_handler, last_ping = os.time() }
  event_sessions[key] = s
  return s
end

-- 关闭页面的事件监听会话（释放连接）
function M.close_events_session(endpoint, id)
  if not event_sessions then return { closed = true } end
  local s = event_sessions[session_key(endpoint, id)]
  if s then clear_event_entries(s.ev, nil, false) end
  if s and s.st then
    clear_receive(s.st)
    s.st.event_handler = nil
    s.st.reply = nil
    s.st.closed = true
  end
  if s and s.conn then
    ws_states[s.conn] = nil
    pcall(function() s.conn:close() end)
  end
  event_sessions[session_key(endpoint, id)] = nil
  return { closed = true }
end

-- 事件会话状态：建立（或复用）会话并刷新缓冲，返回各类事件计数。
-- 供 HTTP 层 events_session action 使用（避免把 conn/st 对象泄漏出模块）。
function M.events_status(endpoint, id)
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  pump_events(s.conn, s.st, s.handler)
  return {
    established = true,
    id = id,
    endpoint = endpoint,
    network = #s.ev.network,
    console = #s.ev.console,
    dialogs = #s.ev.dialogs,
    trace = #s.ev.trace,
    traceActive = s.ev.traceActive == true,
    traceTruncated = s.ev.traceTruncated == true,
  }
end

local function contains(t, v)
  for _, x in ipairs(t) do
    if x == v then return true end
  end
  return false
end

-- 列出最近网络请求
function M.list_network_requests(endpoint, id, opts)
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  pump_events(s.conn, s.st, s.handler)
  opts = opts or json.object()
  local types = opts.resourceTypes
  local requests = json.array()
  for _, r in ipairs(s.ev.network) do
    if not (types and #types > 0) or contains(types, r.type) then
      requests[#requests + 1] = {
        reqid = r.reqid,
        url = r.url,
        method = r.method,
        type = r.type,
        status = r.status or 0,
        mimeType = r.mimeType or "",
        phase = r.phase or "request",
      }
    end
  end
  return { requests = requests, total = #requests }
end

-- 获取单个网络请求详情（含请求/响应头与响应体）
function M.get_network_request(endpoint, id, reqid)
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  pump_events(s.conn, s.st, s.handler)
  local r
  for _, x in ipairs(s.ev.network) do
    if x.reqid == tonumber(reqid) then r = x break end
  end
  if not r then return nil, "网络请求不存在: " .. tostring(reqid) end

  local body
  local res, berr = M.page_command(endpoint, id, "Network.getResponseBody", { requestId = r.requestId })
  if res then
    body = { base64 = res.base64 == true, data = res.body }
  else
    body = { error = tostring(berr) }
  end

  return {
    reqid = r.reqid,
    url = r.url,
    method = r.method,
    type = r.type,
    status = r.status or 0,
    statusText = r.statusText or "",
    mimeType = r.mimeType or "",
    phase = r.phase or "request",
    timestamp = r.timestamp or 0,
    requestHeaders = r.requestHeaders,
    responseHeaders = r.responseHeaders,
    postData = r.postData,
    body = body,
  }
end

-- 列出控制台消息
function M.list_console_messages(endpoint, id, opts)
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  pump_events(s.conn, s.st, s.handler)
  opts = opts or json.object()
  local types = opts.types
  local messages = json.array()
  for _, m in ipairs(s.ev.console) do
    if not (types and #types > 0) or contains(types, m.type) then
      messages[#messages + 1] = m
    end
  end
  return { messages = messages, total = #messages }
end

-- 按 msgid 取单条控制台消息
function M.get_console_message(endpoint, id, msgid)
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  pump_events(s.conn, s.st, s.handler)
  for _, m in ipairs(s.ev.console) do
    if m.msgid == tonumber(msgid) then return m end
  end
  return nil, "控制台消息不存在: " .. tostring(msgid)
end

-- 处理当前打开的 JS 对话框
function M.handle_dialog(endpoint, id, action, prompt_text)
  if action ~= "accept" and action ~= "dismiss" then
    return {handled = false, error_code = "cdp_invalid_dialog_action"}
  end
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  pump_events(s.conn, s.st, s.handler)
  local d = s.ev.dialogs[#s.ev.dialogs]
  -- Diagnostic eviction must not disable control of a live browser dialog.
  d = d or json.object()
  local params = { accept = (action == "accept") }
  if prompt_text and prompt_text ~= "" then params.promptText = prompt_text end
  local res, err = command(s.conn, s.st, "Page.handleJavaScriptDialog", params, nil, s.handler)
  if not res then return nil, err end
  return { handled = true, dialog_known = d.dialogType ~= nil, message = d.message, type = d.dialogType, action = action }
end

-- 性能 trace：开始录制
function M.performance_start_trace(endpoint, id, opts)
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  if s.ev.traceActive then return nil, "已有一个 trace 在录制中" end
  opts = opts or json.object()

  local categories = "devtools.timeline,disabled-by-default-devtools.timeline,v8.execute,"
    .. "blink.user_timing,blink.console,disabled-by-default-v8.cpu_profiler,"
    .. "disabled-by-default-v8.cpu_profiler.hires,devtools.timeline.frame"
  -- Reset before the command: its wait loop can already deliver new trace data.
  clear_event_entries(nil, s.ev.trace, false)
  s.ev.trace = json.array()
  s.ev.traceComplete = false
  s.ev.traceTruncated = false
  local res, err = command(s.conn, s.st, "Tracing.start", {
    categories = categories,
    transferMode = "ReportEvents",
  }, nil, s.handler)
  if not res then return nil, err end
  s.ev.traceActive = true
  if opts.reload == true then
    M.page_command(endpoint, id, "Page.reload", json.object())
  end
  return { started = true, reload = opts.reload == true }
end

-- 性能 trace：停止并返回收集到的事件
function M.performance_stop_trace(endpoint, id)
  local s, serr = M.events_session(endpoint, id)
  if not s then return nil, serr end
  if not s.ev.traceActive then return nil, "没有正在录制的 trace" end
  local res, err = command(s.conn, s.st, "Tracing.end", json.object(), nil, s.handler)
  if not res then return nil, err end
  local deadline = fan.gettime() + 15
  while fan.gettime() < deadline do
    pump_events(s.conn, s.st, s.handler)
    if s.ev.traceComplete then break end
    fan.sleep(0.1)
  end
  s.ev.traceActive = false
  local evts = json.array()
  for _, item in ipairs(s.ev.trace) do evts[#evts + 1] = item end
  local complete = s.ev.traceComplete == true and s.ev.traceTruncated ~= true
  local error_code
  if s.ev.traceTruncated then
    error_code = "cdp_trace_truncated"
  elseif not s.ev.traceComplete then
    error_code = "cdp_trace_timeout"
  end
  return {
    complete = complete,
    events = evts,
    count = #evts,
    truncated = s.ev.traceTruncated == true,
    error_code = error_code,
  }
end

-- ===========================================================================
-- 页面快照与输入自动化（uid = 元素 CSS 路径选择器，来自 take_snapshot）
-- ===========================================================================

-- 注入 JS：定位 uid 元素并返回中心坐标
local function uid_pos_js(uid)
  return [[(() => {
    const uid = ]] .. json.encode(uid) .. [[;
    const el = document.querySelector(uid);
    if (!el) return { error: '元素不存在: ' + uid };
    el.scrollIntoView({ block: 'center', inline: 'center' });
    const r = el.getBoundingClientRect();
    return {
      x: Math.round(r.left + r.width / 2),
      y: Math.round(r.top + r.height / 2),
      w: Math.round(r.width),
      h: Math.round(r.height),
      tag: el.tagName.toLowerCase(),
      id: el.id || ''
    };
  })()]]
end

-- 元素坐标（供 click/hover/drag 等使用）
local function locate(endpoint, id, uid)
  local res, err = M.evaluate(endpoint, id, uid_pos_js(uid))
  if not res then return nil, err end
  local v = res.value
  if not v or type(v) ~= "table" then return nil, "无法定位元素: " .. tostring(uid) end
  if v.error then return nil, v.error end
  return v
end

-- 鼠标事件辅助
local function mouse_event(endpoint, id, ev_type, x, y, opts)
  opts = opts or json.object()
  local params = {
    type = ev_type,
    x = x,
    y = y,
    button = opts.button or "left",
    buttons = opts.buttons or 1,
    clickCount = opts.clickCount or 1,
    modifiers = opts.modifiers or 0,
  }
  return M.page_command(endpoint, id, "Input.dispatchMouseEvent", params)
end

-- 生成页面 a11y 风格快照：每行 `[cssPath] <tag ...> "text"`，cssPath 即 uid
local SNAP_JS = [[(() => {
  const esc = (s) => String(s == null ? '' : s).replace(/\s+/g, ' ').trim();
  const cssPath = (el) => {
    const parts = [];
    let node = el;
    while (node && node.nodeType === 1) {
      let part = node.tagName.toLowerCase();
      if (node.id) { parts.unshift(part + '#' + CSS.escape(node.id)); break; }
      const parent = node.parentElement;
      if (parent) {
        const kids = Array.from(parent.children);
        const same = kids.filter((c) => c.tagName === node.tagName);
        if (same.length > 1) part += ':nth-child(' + (kids.indexOf(node) + 1) + ')';
      }
      parts.unshift(part);
      node = node.parentElement;
    }
    return parts.join(' > ');
  };
  const out = [];
  const walk = (el, depth) => {
    if (depth > 14 || out.length >= 500) return;
    if (el.nodeType !== 1) return;
    const tag = el.tagName.toLowerCase();
    if (tag === 'script' || tag === 'style' || tag === 'template' || tag === 'noscript') return;
    const st = window.getComputedStyle(el);
    if (st.display === 'none' || st.visibility === 'hidden' || el.hidden || el.getAttribute('aria-hidden') === 'true') return;
    let line = '[' + cssPath(el) + '] <' + tag;
    const role = el.getAttribute('role');
    if (role) line += ' role=' + role;
    if (el.tagName === 'INPUT') {
      const t = (el.type || 'text').toLowerCase();
      line += ' type=' + t;
      if (t !== 'password') line += ' [value=' + (el.value ? '"' + esc(el.value) + '"' : 'empty') + ']';
      else line += ' [password]';
    } else if (el.tagName === 'SELECT') {
      const sel = el.options[el.selectedIndex];
      line += ' [selected=' + esc(sel ? sel.text : '') + ']';
    } else if (el.tagName === 'IMG') {
      line += ' [alt=' + esc(el.alt || '') + ']';
    } else if (el.tagName === 'A') {
      line += ' [href=' + esc(el.getAttribute('href') || '') + ']';
    } else if (el.tagName === 'TEXTAREA') {
      line += ' [value=' + (el.value ? '"' + esc(el.value) + '"' : 'empty') + ']';
    }
    const label = el.getAttribute('aria-label');
    const placeholder = el.getAttribute('placeholder');
    if (label) line += ' [label=' + esc(label) + ']';
    if (placeholder) line += ' [placeholder=' + esc(placeholder) + ']';
    const text = el.childElementCount === 0 ? esc(el.innerText || '') : '';
    if (text) line += ' "' + text + '"';
    line += '>';
    out.push(line);
    for (const c of el.children) walk(c, depth + 1);
  };
  walk(document.body, 0);
  return out.join('\n');
})()]]

-- 文本快照（uid 即元素 CSS 路径，可直接用于 click/fill/hover 等）
function M.take_snapshot(endpoint, id, opts)
  local res, err = M.evaluate(endpoint, id, SNAP_JS)
  if not res then return nil, err end
  local snapshot = res.value or ""
  local _, n = snapshot:gsub("%[", "")
  return { snapshot = snapshot, uidCount = n }
end

-- 点击元素（uid）
function M.click(endpoint, id, uid, opts)
  opts = opts or json.object()
  local pos, perr = locate(endpoint, id, uid)
  if not pos then return nil, perr end
  local dbl = opts.dblClick == true
  local cc = dbl and 2 or 1
  local e1 = mouse_event(endpoint, id, "mousePressed", pos.x, pos.y, { clickCount = cc })
  if not e1 then return nil, e1 end
  local e2 = mouse_event(endpoint, id, "mouseReleased", pos.x, pos.y, { clickCount = cc })
  if not e2 then return nil, e2 end
  local out = { clicked = true, x = pos.x, y = pos.y, tag = pos.tag, dblClick = dbl }
  if opts.includeSnapshot then
    local snap, serr = M.take_snapshot(endpoint, id)
    if snap then out.snapshot = snap.snapshot end
  end
  return out
end

-- 按坐标点击（x, y 为视口坐标）
function M.click_at(endpoint, id, x, y, opts)
  opts = opts or json.object()
  local dbl = opts.dblClick == true
  local cc = dbl and 2 or 1
  local e1 = mouse_event(endpoint, id, "mousePressed", x, y, { clickCount = cc })
  if not e1 then return nil, e1 end
  local e2 = mouse_event(endpoint, id, "mouseReleased", x, y, { clickCount = cc })
  if not e2 then return nil, e2 end
  return { clicked = true, x = x, y = y, dblClick = dbl }
end

-- 悬停到元素上
function M.hover(endpoint, id, uid)
  local pos, perr = locate(endpoint, id, uid)
  if not pos then return nil, perr end
  local e = mouse_event(endpoint, id, "mouseMoved", pos.x, pos.y)
  if not e then return nil, e end
  return { hovered = true, x = pos.x, y = pos.y }
end

-- 拖拽：从 from_uid 拖到 to_uid（mouse 序列）
function M.drag(endpoint, id, from_uid, to_uid)
  local a, aerr = locate(endpoint, id, from_uid)
  if not a then return nil, aerr end
  local b, berr = locate(endpoint, id, to_uid)
  if not b then return nil, berr end
  local e1 = mouse_event(endpoint, id, "mousePressed", a.x, a.y, { button = "left", buttons = 1 })
  if not e1 then return nil, e1 end
  for i = 1, 5 do
    local t = i / 5
    local mx = math.floor(a.x + (b.x - a.x) * t)
    local my = math.floor(a.y + (b.y - a.y) * t)
    mouse_event(endpoint, id, "mouseMoved", mx, my, { button = "left", buttons = 1 })
  end
  local e2 = mouse_event(endpoint, id, "mouseReleased", b.x, b.y, { button = "left", buttons = 0 })
  if not e2 then return nil, e2 end
  return { dragged = true, from = { x = a.x, y = a.y }, to = { x = b.x, y = b.y } }
end

-- 填充 input/textarea/select/checkbox（React/Vue 兼容：native setter + 事件）
function M.fill(endpoint, id, uid, value)
  local js = [[(() => {
    const uid = ]] .. json.encode(uid) .. [[;
    const val = ]] .. json.encode(value) .. [[;
    const el = document.querySelector(uid);
    if (!el) return { error: '元素不存在: ' + uid };
    el.focus();
    const tag = el.tagName.toLowerCase();
    if (tag === 'select') {
      const opts = Array.from(el.options);
      const hit = opts.find(o => o.value === val || o.text === val);
      if (!hit) return { error: '选项不存在: ' + val };
      el.value = hit.value;
      el.dispatchEvent(new Event('change', { bubbles: true }));
      return { ok: true, kind: 'select', option: hit.text };
    }
    if (el.type === 'checkbox' || el.type === 'radio') {
      if (val === 'true' || val === 'on' || val === true) {
        if (!el.checked) el.click();
      } else {
        el.checked = false;
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }
      return { ok: true, kind: 'check', checked: el.checked };
    }
    const proto = tag === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    if (proto && Object.getOwnPropertyDescriptor(proto, 'value')) {
      const desc = Object.getOwnPropertyDescriptor(proto, 'value');
      desc.set.call(el, val);
    } else {
      el.textContent = val;
    }
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return { ok: true, kind: 'value', value: el.value !== undefined ? el.value : el.textContent };
  })()]]
  local res, err = M.evaluate(endpoint, id, js)
  if not res then return nil, err end
  local v = res.value
  if not v or type(v) ~= "table" then return nil, "填充失败" end
  if v.error then return nil, v.error end
  return { filled = true, kind = v.kind }
end

-- 一次填充多个表单元素（elements: [{uid, value}]）
function M.fill_form(endpoint, id, elements)
  if not elements or #elements == 0 then return nil, "缺少 elements" end
  local filled = json.array()
  for _, e in ipairs(elements) do
    if not e.uid then return nil, "element 缺少 uid" end
    local res, err = M.fill(endpoint, id, e.uid, e.value)
    if not res then return nil, err end
    filled[#filled + 1] = { uid = e.uid, ok = true, kind = res.kind }
  end
  return { filled = filled, total = #filled }
end

-- 向已聚焦输入框键入文本（可选尾随按键）
function M.type_text(endpoint, id, text, submit_key)
  local res, err = M.page_command(endpoint, id, "Input.insertText", { text = text })
  if not res then return nil, err end
  local out = { typed = true, text = text }
  if submit_key and submit_key ~= "" then
    local k, kerr = M.press_key(endpoint, id, submit_key)
    if not k then return nil, kerr end
    out.submitKey = submit_key
  end
  return out
end

local KEY_MAP = {
  Enter = { code = "Enter", vk = 13 }, Tab = { code = "Tab", vk = 9 },
  Escape = { code = "Escape", vk = 27 }, Backspace = { code = "Backspace", vk = 8 },
  Delete = { code = "Delete", vk = 46 },
  ArrowUp = { code = "ArrowUp", vk = 38 }, ArrowDown = { code = "ArrowDown", vk = 40 },
  ArrowLeft = { code = "ArrowLeft", vk = 37 }, ArrowRight = { code = "ArrowRight", vk = 39 },
  Home = { code = "Home", vk = 36 }, End = { code = "End", vk = 35 },
  PageUp = { code = "PageUp", vk = 33 }, PageDown = { code = "PageDown", vk = 34 },
  Space = { code = "Space", vk = 32 }, [" "] = { code = "Space", vk = 32 },
  F1 = { code = "F1", vk = 112 }, F2 = { code = "F2", vk = 113 }, F3 = { code = "F3", vk = 114 },
  F4 = { code = "F4", vk = 115 }, F5 = { code = "F5", vk = 116 }, F6 = { code = "F6", vk = 117 },
  F7 = { code = "F7", vk = 118 }, F8 = { code = "F8", vk = 119 }, F9 = { code = "F9", vk = 120 },
  F10 = { code = "F10", vk = 121 }, F11 = { code = "F11", vk = 122 }, F12 = { code = "F12", vk = 123 },
}

local function key_info(k)
  local m = KEY_MAP[k]
  if m then return m.code, m.vk end
  if #k == 1 then
    local b = k:byte()
    local vk = b
    if b >= 97 and b <= 122 then vk = b - 32 end
    local code = k:upper()
    if b >= 65 and b <= 90 then code = "Key" .. code
    elseif b >= 48 and b <= 57 then code = "Digit" .. code
    end
    return code, vk
  end
  return nil, nil
end

-- 按键/组合键（如 "Enter"、"Control+A"、"Control+Shift+R"）
function M.press_key(endpoint, id, key)
  if not key or key == "" then return nil, "缺少 key" end
  local parts = json.array()
  for p in key:gmatch("[^+]+") do parts[#parts + 1] = p end
  local keyname = parts[#parts]
  local mods = 0
  for i = 1, #parts - 1 do
    local m = parts[i]:lower()
    if m == "control" or m == "ctrl" then mods = mods | 2
    elseif m == "shift" then mods = mods | 8
    elseif m == "alt" then mods = mods | 1
    elseif m == "meta" then mods = mods | 4
    end
  end
  local code, vk = key_info(keyname)
  if not code then return nil, "不支持的按键: " .. keyname end
  local d1 = {
    type = "keyDown", key = keyname, code = code,
    windowsVirtualKeyCode = vk, nativeVirtualKeyCode = vk, modifiers = mods,
  }
  if #keyname == 1 and mods == 0 then d1.text = keyname end
  local r1 = M.page_command(endpoint, id, "Input.dispatchKeyEvent", d1)
  if not r1 then return nil, r1 end
  local d2 = {
    type = "keyUp", key = keyname, code = code,
    windowsVirtualKeyCode = vk, nativeVirtualKeyCode = vk, modifiers = mods,
  }
  local r2 = M.page_command(endpoint, id, "Input.dispatchKeyEvent", d2)
  if not r2 then return nil, r2 end
  return { pressed = true, key = keyname, modifiers = mods }
end

-- 上传文件到 file input（文件路径为 Chrome 所在机器可访问的绝对路径）
function M.upload_file(endpoint, id, uid, file_path)
  if not file_path or file_path == "" then return nil, "缺少 filePath" end
  local doc, derr = M.page_command(endpoint, id, "DOM.getDocument", { depth = 1 })
  if not doc then return nil, derr end
  local q, qerr = M.page_command(endpoint, id, "DOM.querySelector", { nodeId = doc.root.nodeId, selector = uid })
  if not q then return nil, qerr end
  local res, ferr = M.page_command(endpoint, id, "DOM.setFileInputFiles", {
    files = json.array({ file_path }),
    nodeId = q.nodeId,
  })
  if not res then return nil, ferr end
  return { uploaded = true, filePath = file_path, uid = uid }
end

-- 选择页面作为后续操作上下文（本站显式传 id；此处校验存在 + 可选置前）
function M.select_page(endpoint, id, bring_to_front)
  local pg, perr = M.find_page(endpoint, id)
  if not pg then return nil, perr end
  local front = false
  if bring_to_front == true then
    local r, err = M.page_command(endpoint, id, "Page.bringToFront", json.object())
    if not r then return nil, err end
    front = true
  end
  return { id = id, title = pg.title or "", url = pg.url or "", broughtToFront = front }
end

-- 等待指定文本出现在页面上（任一命中即返回）
function M.wait_for(endpoint, id, texts, timeout_ms)
  if not texts or #texts == 0 then return nil, "缺少待等待文本" end
  local requested_ms = tonumber(timeout_ms) or 10000
  if requested_ms < 0 then requested_ms = 0 end
  local deadline = fan.gettime() + (requested_ms / 1000)
  while fan.gettime() < deadline do
    local remaining = deadline - fan.gettime()
    if remaining <= 0 then break end
    local res, err = M.evaluate(endpoint, id,
      "document.body && document.body.innerText ? document.body.innerText : ''",
      remaining)
    if res and res.value and res.value ~= "" then
      for _, t in ipairs(texts) do
        if tostring(res.value):find(tostring(t), 1, true) then
          return { matched = tostring(t), timeoutMs = requested_ms }
        end
      end
    end
    local sleep_for = math.min(0.2, deadline - fan.gettime())
    if sleep_for > 0 then fan.sleep(sleep_for) end
  end
  return nil, "等待超时（未出现: " .. table.concat(texts, " / ") .. "）"
end

-- ===========================================================================
-- Emulation（设备/视口/UA/网络/地理/配色/CPU/额外请求头）
-- ===========================================================================

local NET_CONDITIONS = {
  ["Offline"] = { offline = true, latency = 0, download = 0, upload = 0 },
  ["Slow 3G"] = { offline = false, latency = 2000, download = math.floor(500 * 1024 / 8), upload = math.floor(500 * 1024 / 8) },
  ["Fast 3G"] = { offline = false, latency = 1500, download = math.floor(1.6 * 1024 * 1024 / 8), upload = math.floor(750 * 1024 / 8) },
  ["Slow 4G"] = { offline = false, latency = 1700, download = math.floor(4 * 1024 * 1024 / 8), upload = math.floor(3 * 1024 * 1024 / 8) },
  ["Fast 4G"] = { offline = false, latency = 562, download = math.floor(9 * 1024 * 1024 / 8), upload = math.floor(3.75 * 1024 * 1024 / 8) },
}

local function parse_viewport(vp)
  local base, flags = vp:match("^([^,]+),(.*)$")
  if not base then base, flags = vp, "" end
  local w, h, dpr = base:match("^(%d+)x(%d+)x(%d+)$")
  if not w then
    w, h = base:match("^(%d+)x(%d+)$")
    dpr = dpr or 1
  end
  if not w then
    return nil, "viewport 格式: <width>x<height>x<devicePixelRatio>[,mobile][,touch][,landscape]"
  end
  local mobile = flags:find("mobile", 1, true) ~= nil
  local touch = flags:find("touch", 1, true) ~= nil
  return tonumber(w), tonumber(h), tonumber(dpr or 1), mobile, touch
end

-- 模拟各类特性。opts: viewport/userAgent/colorScheme/cpuThrottlingRate/
--   networkConditions/geolocation/extraHttpHeaders；空字符串或省略表示清除对应项
function M.emulate(endpoint, id, opts)
  opts = opts or json.object()

  if opts.viewport ~= nil then
    if opts.viewport == "" then
      M.page_command(endpoint, id, "Emulation.clearDeviceMetricsOverride", json.object())
      M.page_command(endpoint, id, "Emulation.setTouchEmulationEnabled", { enabled = false, maxTouchPoints = 1 })
    else
      local w, h, dpr, mobile = parse_viewport(opts.viewport)
      if not w then return nil, h end
      local res = M.page_command(endpoint, id, "Emulation.setDeviceMetricsOverride", {
        width = w, height = h, deviceScaleFactor = dpr, mobile = mobile,
      })
      if not res then return nil, res end
      if mobile then
        M.page_command(endpoint, id, "Emulation.setTouchEmulationEnabled", { enabled = true, maxTouchPoints = 5 })
      end
    end
  end

  if opts.userAgent ~= nil then
    if opts.userAgent == "" then
      M.page_command(endpoint, id, "Emulation.clearUserAgentOverride", json.object())
    else
      M.page_command(endpoint, id, "Emulation.setUserAgentOverride", { userAgent = opts.userAgent })
    end
  end

  if opts.colorScheme ~= nil then
    local features = json.array()
    local value = (opts.colorScheme == "auto") and "" or opts.colorScheme
    features[1] = { name = "prefers-color-scheme", value = value }
    M.page_command(endpoint, id, "Emulation.setEmulatedMedia", { features = features })
  end

  if opts.cpuThrottlingRate ~= nil then
    M.page_command(endpoint, id, "Emulation.setCPUThrottlingRate", { rate = tonumber(opts.cpuThrottlingRate) or 1 })
  end

  if opts.networkConditions ~= nil then
    if opts.networkConditions == "" then
      M.page_command(endpoint, id, "Network.emulateNetworkConditions", {
        offline = false, latency = 0, downloadThroughput = -1, uploadThroughput = -1,
      })
    else
      local nc = NET_CONDITIONS[opts.networkConditions]
      if not nc then return nil, "未知网络条件: " .. tostring(opts.networkConditions) end
      M.page_command(endpoint, id, "Network.emulateNetworkConditions", {
        offline = nc.offline, latency = nc.latency,
        downloadThroughput = nc.download, uploadThroughput = nc.upload,
      })
    end
  end

  if opts.geolocation ~= nil then
    if opts.geolocation == "" then
      M.page_command(endpoint, id, "Emulation.clearGeolocationOverride", json.object())
    else
      local lat, lon = opts.geolocation:match("^%s*(%-?%d+%.?%d*)%s*,%s*(%-?%d+%.?%d*)%s*$")
      if not lat then return nil, "geolocation 格式: <lat>,<lon>" end
      M.page_command(endpoint, id, "Emulation.setGeolocationOverride", {
        latitude = tonumber(lat), longitude = tonumber(lon), accuracy = 1,
      })
    end
  end

  if opts.extraHttpHeaders ~= nil then
    if opts.extraHttpHeaders == "" then
      M.page_command(endpoint, id, "Network.setExtraHTTPHeaders", { headers = json.object() })
    else
      local ok, hd = pcall(json.decode, opts.extraHttpHeaders)
      if not ok then return nil, "extraHttpHeaders 不是合法 JSON" end
      M.page_command(endpoint, id, "Network.setExtraHTTPHeaders", { headers = hd })
    end
  end

  return { applied = opts }
end

-- 调整页面窗口尺寸（视口模拟）
function M.resize_page(endpoint, id, width, height)
  local res, err = M.emulate(endpoint, id, { viewport = tostring(width) .. "x" .. tostring(height) .. "x1" })
  if not res then return nil, err end
  return { resized = true, width = tonumber(width), height = tonumber(height) }
end

-- ===========================================================================
-- Cookies（Network 域）
-- ===========================================================================

-- 读取页面 cookies；url 可选（按 URL 域过滤）。session cookie 的 session=true / expires=0。
function M.get_cookies(endpoint, id, url)
  local params = json.object()
  if url and url ~= "" then params.urls = json.array({ url }) end
  local res, err = M.page_command(endpoint, id, "Network.getCookies", params)
  if not res then return nil, err end
  local cookies = json.array()
  for _, c in ipairs(res.cookies or json.array()) do
    cookies[#cookies + 1] = {
      name = c.name or "",
      value = c.value or "",
      domain = c.domain or "",
      path = c.path or "",
      expires = c.expires or 0,
      size = c.size or 0,
      httpOnly = c.httpOnly == true,
      secure = c.secure == true,
      session = c.session == true,
      sameSite = c.sameSite or "",
      priority = c.priority or "",
    }
  end
  return { cookies = cookies, total = #cookies }
end

-- 设置 cookie（session cookie：不传 expires 即可）
function M.set_cookie(endpoint, id, name, value, opts)
  if not name or name == "" then return nil, "缺少 name" end
  opts = opts or json.object()
  local params = { name = name, value = value or "" }
  if opts.url and opts.url ~= "" then
    params.url = opts.url
  else
    if opts.domain and opts.domain ~= "" then params.domain = opts.domain end
    if opts.path and opts.path ~= "" then params.path = opts.path end
  end
  if opts.expires ~= nil and opts.expires ~= "" then params.expires = tonumber(opts.expires) end
  if opts.httpOnly == true then params.httpOnly = true end
  if opts.secure == true then params.secure = true end
  if opts.sameSite and opts.sameSite ~= "" then params.sameSite = opts.sameSite end
  local res, err = M.page_command(endpoint, id, "Network.setCookie", params)
  if not res then return nil, err end
  if res.success ~= true then return nil, "设置 cookie 失败（参数可能不合法）" end
  return { set = true, name = name }
end

-- 删除 cookie
function M.delete_cookie(endpoint, id, name, opts)
  if not name or name == "" then return nil, "缺少 name" end
  opts = opts or json.object()
  local params = { name = name }
  if opts.url and opts.url ~= "" then params.url = opts.url end
  if opts.domain and opts.domain ~= "" then params.domain = opts.domain end
  if opts.path and opts.path ~= "" then params.path = opts.path end
  local res, err = M.page_command(endpoint, id, "Network.deleteCookies", params)
  if not res then return nil, err end
  return { deleted = true, name = name }
end

-- ===========================================================================
-- Memory：堆快照采集（原始数据保存到文件；分析类工具在 sandbox 外实现，见 docs）
-- ===========================================================================

-- 采集当前页面 JS 堆快照并保存为 .heapsnapshot 文本文件（超大 JSON）。
-- file_path 省略时保存到 tmp/heap_<ts>_<id>.heapsnapshot。
function M.take_heapsnapshot(endpoint, id, file_path)
  local pg, perr = M.find_page(endpoint, id)
  if not pg then return nil, perr end
  local chunks = json.array()
  local conn, st = ws_connect(pg.wsUrl, 30, function(msg)
    if msg.method == "HeapProfiler.addHeapSnapshotChunk" then
      chunks[#chunks + 1] = msg.params and msg.params.chunk or ""
    end
  end)
  if not conn then return nil, st end
  local e1 = command(conn, st, "HeapProfiler.enable", json.object())
  if not e1 then
    conn:close()
    return nil, e1
  end
  local res, err = command(conn, st, "HeapProfiler.takeHeapSnapshot", { reportProgress = false })
  if not res then
    conn:close()
    return nil, err
  end
  -- chunk 在 takeHeapSnapshot 响应后仍可能流入，等待收尾
  local deadline = fan.gettime() + 15
  local last = #chunks
  while fan.gettime() < deadline do
    fan.sleep(0.2)
    if #chunks == last and #chunks > 0 then break end
    last = #chunks
  end
  conn:close()

  if #chunks == 0 then return nil, "堆快照数据为空" end
  local data = table.concat(chunks)
  local path = file_path and file_path ~= "" and file_path
    or ("tmp/heap_" .. tostring(os.time()) .. "_" .. tostring(id) .. ".heapsnapshot")
  local f, ferr = io.open(path, "wb")
  if not f then return nil, "无法写入文件: " .. tostring(ferr) end
  f:write(data)
  f:close()
  return { savedTo = path, bytes = #data, chunks = #chunks }
end

-- ===========================================================================
-- Extensions（CDP Extensions 域；Chrome 149+ browserUrl 连接可用）
-- ===========================================================================


-- 安装未打包扩展（等价 loadUnpacked；记录 id→path 便于 reload）
function M.install_extension(endpoint, path)
  if not path or path == "" then return nil, "缺少 path" end
  local res, err = M.browser_command(endpoint, "Extensions.loadUnpacked", { path = path })
  if not res then return nil, err end
  if not ext_paths then ext_paths = {} end
  local targets, terr = M.browser_command(endpoint, "Target.getTargets", json.object())
  if targets then
    for _, t in ipairs(targets.targetInfos or json.array()) do
      local eid = t.url and t.url:match("^chrome%-extension://([^/]+)")
      if eid then ext_paths[eid] = path end
    end
  end
  return { installed = true, path = path }
end

-- 列出已安装扩展（从 Target 列表推导 id；name/version 需扩展 SW evaluate，休眠时不可得）
function M.list_extensions(endpoint)
  local targets, terr = M.browser_command(endpoint, "Target.getTargets", json.object())
  if not targets then return nil, terr end
  local exts = json.array()
  for _, t in ipairs(targets.targetInfos or json.array()) do
    if t.type == "service_worker" or t.type == "extension" then
      local eid = t.url and t.url:match("^chrome%-extension://([^/]+)")
      if eid then
        exts[#exts + 1] = { id = eid, url = t.url or "", type = t.type, title = t.title or "" }
      end
    end
  end
  return { extensions = exts, total = #exts }
end

-- 重载扩展（需扩展路径；优先取调用方传入，否则用 install 时缓存）
function M.reload_extension(endpoint, id, path)
  if not id or id == "" then return nil, "缺少 id" end
  local p = path
  if (not p or p == "") and ext_paths then p = ext_paths[id] end
  if not p or p == "" then
    return nil, "缺少扩展路径（path），且无 install 缓存记录"
  end
  local res, err = M.browser_command(endpoint, "Extensions.loadUnpacked", { path = p })
  if not res then return nil, err end
  return { reloaded = true, id = id }
end

-- 卸载扩展
function M.uninstall_extension(endpoint, id)
  if not id or id == "" then return nil, "缺少 id" end
  local res, err = M.browser_command(endpoint, "Extensions.uninstall", { id = id })
  if not res then return nil, err end
  return { uninstalled = true, id = id }
end

-- 触发扩展默认 action：CDP 沙箱内无法模拟用户点击工具栏图标（chrome.action.onClicked 不能由协议派发）。
-- 受限实现：返回明确指引；sandbox 外可用 CDP Input 点击工具栏坐标或扩展内自行暴露触发入口。
function M.trigger_extension_action(endpoint, id)
  return nil, "trigger_extension_action 需模拟用户点击扩展图标，CDP 沙箱内无法派发 chrome.action.onClicked。"
    .. "替代方案：1) 扩展 SW 内暴露触发入口后用 Runtime.evaluate 调用；"
    .. "2) 在 sandbox 外通过 CDP 对工具栏坐标发 Input.dispatchMouseEvent。详见 docs/cdp-outside-sandbox.md。"
end

-- ===========================================================================
-- Third-party / WebMCP（实验性；经页面 evaluate 桥接，需页面注入相应全局）
-- ===========================================================================

function M.list_3p_developer_tools(endpoint, id)
  local res, err = M.evaluate(endpoint, id, [[(() => {
    const w = window.__dtmcp;
    if (!w || typeof w.listTools !== 'function') return { error: 'window.__dtmcp 未注入（页面未启用第三方便于开发者工具）' };
    return w.listTools();
  })()]])
  if not res then return nil, err end
  return { tools = res.value }
end

function M.execute_3p_developer_tool(endpoint, id, tool_name, params_json)
  if not tool_name or tool_name == "" then return nil, "缺少 toolName" end
  local js = "(() => { const w = window.__dtmcp; if (!w || typeof w.executeTool !== 'function')"
    .. " return { error: 'window.__dtmcp 未注入' }; try { return w.executeTool("
    .. json.encode(tool_name) .. ", " .. (params_json or "{}") .. "); }"
    .. " catch (e) { return { error: String(e && e.message || e) }; } })()"
  local res, err = M.evaluate(endpoint, id, js)
  if not res then return nil, err end
  return { result = res.value }
end

-- WebMCP 探测（Chrome 150+，--enable-features=WebMCP）
function M.list_webmcp_tools(endpoint, id)
  local res, err = M.evaluate(endpoint, id, [[(() => {
    const names = ["__webmcp", "webmcp", "WebMCP"];
    for (const n of names) {
      const w = window[n];
      if (w && typeof w === 'object') {
        const tools = typeof w.listTools === 'function' ? w.listTools() : (w.tools || null);
        return { exposedAs: n, tools: tools };
      }
    }
    return { error: '未发现 WebMCP 全局对象（需 Chrome 150+ 且启用 --enable-features=WebMCP）' };
  })()]])
  if not res then return nil, err end
  return { tools = res.value }
end

function M.execute_webmcp_tool(endpoint, id, tool_name, input_json)
  if not tool_name or tool_name == "" then return nil, "缺少 toolName" end
  local js = [[(() => {
    const names = ["__webmcp", "webmcp", "WebMCP"];
    for (const n of names) {
      const w = window[n];
      if (w && typeof w === 'object') {
        const fn = typeof w.executeTool === 'function' ? w.executeTool
          : (typeof w.execute === 'function' ? w.execute : null);
        if (!fn) return { error: 'WebMCP 全局缺少 executeTool/execute' };
        try { return fn(]] .. json.encode(tool_name) .. [[, ]] .. (input_json or "{}") .. [[); }
        catch (e) { return { error: String(e && e.message || e) }; }
      }
    }
    return { error: '未发现 WebMCP 全局对象' };
  })()]]
  local res, err = M.evaluate(endpoint, id, js)
  if not res then return nil, err end
  return { result = res.value }
end


-- ===========================================================================
-- Chrome auto-launch helpers (used by the `launch_chrome` MCP tool)
-- ===========================================================================

local lfs = require("lfs")

-- Detect an installed Chrome/Chromium binary. Returns absolute path or nil, err.
function M.detect_chrome_executable()
  local uname_run = process_manager.run({
    command = {"uname", "-s"},
    timeout = 2,
    capture_limit = 128,
    process_group = true,
    owner = {kind = "cdp-detect"},
  })
  local uname = (uname_run and uname_run.stdout or ""):gsub("%s+$", "")

  local candidates = {}
  if uname == "Darwin" then
    candidates = {
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
      "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
      "/Applications/Chromium.app/Contents/MacOS/Chromium",
      "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    }
  elseif uname == "Linux" then
    local names = { "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "microsoft-edge" }
    local env_path = os.getenv("PATH") or ""
    for dir in env_path:gmatch("[^:]+") do
      for _, name in ipairs(names) do
        candidates[#candidates + 1] = dir .. "/" .. name
      end
    end
  else
    return nil, "unsupported platform: " .. uname .. " (macOS / Linux only in v1)"
  end

  for _, path in ipairs(candidates) do
    local attr = lfs.attributes(path)
    if attr and attr.mode == "file" then
      return path
    end
  end
  return nil, "Chrome executable not found (checked common install locations)"
end

-- Parse endpoint into { scheme, host, port }.
local function parse_endpoint(endpoint)
  local scheme, host, port = endpoint:match("^(https?)://([^:/]+):?(%d*)")
  if not scheme then return nil, "endpoint must start with http:// or https://" end
  port = (port ~= "" and tonumber(port)) or (scheme == "https" and 443 or 80)
  return { scheme = scheme, host = host, port = port }
end

-- Probe endpoint /json/version until it responds 200 or timeout (ms).
function M.probe_endpoint(endpoint, timeout_ms)
  timeout_ms = timeout_ms or 10000
  local deadline = fan.gettime() + (timeout_ms / 1000)
  local last_err
  while fan.gettime() < deadline do
    local data, err = http_json(endpoint .. "/json/version", 2)
    if data then return data end
    last_err = err
    fan.sleep(0.25)
  end
  return nil, "probe timeout: " .. tostring(last_err or "no response")
end

-- Launch Chrome in remote-debugging mode if not already listening.
-- opts.endpoint (default http://127.0.0.1:9222), opts.executable, opts.user_data_dir,
-- opts.headless (bool), opts.extra_args (array).
function M.launch_chrome(opts)
  opts = opts or {}
  local endpoint = opts.endpoint or "http://127.0.0.1:9222"
  local ep, eperr = parse_endpoint(endpoint)
  if not ep then return nil, eperr end
  if ep.host ~= "127.0.0.1" and ep.host ~= "localhost" then
    return nil, "launch_chrome only supports loopback endpoints (127.0.0.1 / localhost); got host=" .. ep.host
  end

  -- Already running?
  local existing = http_json(endpoint .. "/json/version", 2)
  if existing then
    return {
      already_running = true,
      launched_new = false,
      endpoint = endpoint,
      browser = existing.Browser or "unknown",
      protocolVersion = existing["Protocol-Version"] or "",
    }
  end

  local exe = opts.executable
  if not exe or exe == "" then
    local d, derr = M.detect_chrome_executable()
    if not d then return nil, derr end
    exe = d
  end
  local attr = lfs.attributes(exe)
  if not attr or attr.mode ~= "file" then
    return nil, "executable not found: " .. tostring(exe)
  end

  local user_data_dir = opts.user_data_dir
  if not user_data_dir or user_data_dir == "" then
    local home = os.getenv("HOME") or "/tmp"
    user_data_dir = home .. "/.cache/luan-chrome-devtools/profile"
  end

  local function mkdir_p(path)
    local parts = {}
    for part in path:gmatch("[^/]+") do parts[#parts + 1] = part end
    local cur = path:sub(1, 1) == "/" and "" or "."
    for _, part in ipairs(parts) do
      cur = cur .. "/" .. part
      local a = lfs.attributes(cur)
      if not a then
        lfs.mkdir(cur)
        local a2 = lfs.attributes(cur)
        if not (a2 and a2.mode == "directory") then
          return false, "mkdir failed: " .. cur
        end
      end
    end
    return true
  end
  local mkok, mkerr = mkdir_p(user_data_dir)
  if not mkok then return nil, mkerr end

  local argv = {
    exe,
    "--remote-debugging-port=" .. tostring(ep.port),
    "--user-data-dir=" .. user_data_dir,
    "--enable-automation",
    "--hide-crash-restore-bubble",
    "--no-first-run",
    "--no-default-browser-check",
  }
  if opts.headless then
    argv[#argv + 1] = "--headless=new"
  end
  if type(opts.extra_args) == "table" then
    for _, a in ipairs(opts.extra_args) do
      argv[#argv + 1] = tostring(a)
    end
  end

  -- Spawn chrome detached in background via fan.popen.spawn (io.popen unavailable in sandbox).
  -- We keep the process handle alive on _S so GC won't close the parent-side pipes prematurely,
  -- and we intentionally drop stdout/stderr on the floor (onread no-op).
  local proc, spawn_err = popen.spawn{
    command = argv,
    onread = function(_) end,
    ondisconnected = function(_msg, _code) end,
  }
  if not proc then
    return nil, "failed to spawn chrome: " .. tostring(spawn_err)
  end
  local pid = nil
  if proc.getpid then
    local ok_pid, got = pcall(function() return proc:getpid() end)
    if ok_pid then pid = got end
  end
  -- Detach: close our end of stdin so chrome doesn't block on it if it ever reads.
  pcall(function() proc:close_stdin() end)
  -- Retain the handle on _S so the ondisconnected callback + pipes stay valid
  -- across requests, and so close_chrome can look it up by endpoint to send
  -- SIGTERM via proc:close(). Keyed by endpoint; replaces any previous entry
  -- for the same endpoint (stale handle from a prior relaunch).
  _S = _S or {}
  _S.cdp_launched_procs = _S.cdp_launched_procs or {}
  if _S.cdp_launched_procs[endpoint] then
    pcall(function() _S.cdp_launched_procs[endpoint]:close() end)
  end
  _S.cdp_launched_procs[endpoint] = proc

  local data, perr = M.probe_endpoint(endpoint, 10000)
  if not data then
    return nil, "chrome spawned (pid=" .. tostring(pid or "?") .. ") but " .. tostring(perr)
  end

  return {
    launched_new = true,
    already_running = false,
    pid = pid,
    endpoint = endpoint,
    browser = data.Browser or "unknown",
    protocolVersion = data["Protocol-Version"] or "",
    executable = exe,
    user_data_dir = user_data_dir,
  }
end


-- Shut down a Chrome instance started with (or compatible with) launch_chrome.
--
-- opts:
--   endpoint       (string, default "http://127.0.0.1:9222")
--   force          (bool,   default false)  — SIGTERM the proc we spawned
--                                             instead of asking Chrome
--                                             politely via CDP Browser.close
--   wait_sec       (number, default 3)      — how long to wait for the
--                                             endpoint to go quiet after the
--                                             close request is sent
--
-- Behavior:
--   1. If the endpoint is already not reachable, return early with
--      {closed=true, method="not_running"}. Still drop any stale proc handle.
--   2. force=true AND we have a proc handle for this endpoint:
--        proc:close() — SIGTERM, 10ms grace, SIGKILL, waitpid blocking.
--      method = "kill".
--   3. Otherwise:
--        send CDP Browser.close via browser_command, then poll /json/version
--        until it stops responding (bounded by wait_sec). If it never goes
--        quiet, fall back to proc:close() when we have a handle so a stuck
--        Chrome doesn't leak.
--      method = "cdp" (clean), "cdp+kill" (fallback), or "cdp" with
--      closed=false if we have no handle and Chrome is still answering.
--
-- Returns a table on success; nil, err on parameter / endpoint errors.
function M.close_chrome(opts)
  opts = opts or {}
  local endpoint = opts.endpoint or "http://127.0.0.1:9222"
  local wait_sec = tonumber(opts.wait_sec) or 3
  if wait_sec < 0 then wait_sec = 0 end

  local ep, eperr = parse_endpoint(endpoint)
  if not ep then return nil, eperr end
  if ep.host ~= "127.0.0.1" and ep.host ~= "localhost" then
    return nil, "close_chrome only supports loopback endpoints; got host=" .. ep.host
  end

  local procs = (_S and _S.cdp_launched_procs) or {}
  local proc = procs[endpoint]
  local pid = nil
  if proc and proc.getpid then
    local ok_pid, got = pcall(function() return proc:getpid() end)
    if ok_pid then pid = got end
  end

  -- 1. Already down?
  local pre = http_json(endpoint .. "/json/version", 1)
  if not pre then
    if proc then
      pcall(function() proc:close() end)
      procs[endpoint] = nil
    end
    return {
      closed = true,
      was_launched_by_us = proc ~= nil,
      was_running = false,
      pid = pid,
      endpoint = endpoint,
      method = "not_running",
    }
  end

  -- 2. Force kill when we own the process.
  if opts.force and proc then
    pcall(function() proc:close() end)
    procs[endpoint] = nil
    -- proc:close() blocks via waitpid so the subprocess is already gone when
    -- we return; probe at least once so `closed` is accurate even when the
    -- caller passed wait_sec=0.
    local gone = not http_json(endpoint .. "/json/version", 1)
    local deadline = fan.gettime() + wait_sec
    while not gone and fan.gettime() < deadline do
      fan.sleep(0.1)
      if not http_json(endpoint .. "/json/version", 1) then gone = true end
    end
    return {
      closed = gone,
      was_launched_by_us = true,
      was_running = true,
      pid = pid,
      endpoint = endpoint,
      method = "kill",
    }
  end

  -- 3. Graceful: ask Chrome itself to shut down via browser-level CDP.
  --    Browser.close returns an empty result almost immediately and the
  --    socket drops shortly after; we tolerate a transport error from the
  --    one-shot command (connection closed by peer counts as success too).
  local _res, berr = M.browser_command(endpoint, "Browser.close", json.object())
  local gone = false
  local deadline = fan.gettime() + wait_sec
  while fan.gettime() < deadline do
    if not http_json(endpoint .. "/json/version", 1) then
      gone = true
      break
    end
    wait_poll.pause(deadline)
  end

  local method = "cdp"
  if not gone and proc then
    -- Chrome is wedged after Browser.close — SIGTERM it so we don't orphan
    -- the proc and its pipes. proc:close() blocks on waitpid, so the first
    -- post-kill probe is already authoritative.
    pcall(function() proc:close() end)
    method = "cdp+kill"
    gone = not http_json(endpoint .. "/json/version", 1)
    for _ = 1, 5 do
      if gone then break end
      wait_poll.pause()
      if not http_json(endpoint .. "/json/version", 1) then gone = true end
    end
  end
  if proc and gone then
    procs[endpoint] = nil
  end

  return {
    closed = gone,
    was_launched_by_us = proc ~= nil,
    was_running = true,
    pid = pid,
    endpoint = endpoint,
    method = method,
    browser_close_error = berr and tostring(berr) or nil,
  }
end


return M
