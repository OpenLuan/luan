local fan = require "fan"
local tcp = fan.tcp
local utils = require "fan.utils"
local base64 = require "base64"
local json = require "fan.json"
local fan_http = require "fan.http"

local base_url = os.getenv("BASE_URL") or "http://127.0.0.1:8080"
local host = base_url:match("^[^:]+://([^:/]+)") or "127.0.0.1"
local PORT = tonumber(base_url:match(":(%d+)") or os.getenv("SERVICE_PORT") or "8080")

local pass_count = 0
local fail_count = 0

local function pass(msg)
  print("  PASS: " .. msg)
  pass_count = pass_count + 1
end

local function fail(msg)
  print("  FAIL: " .. msg)
  fail_count = fail_count + 1
end

local function check(name, condition, detail)
  if condition then
    pass(name)
  else
    fail(name .. (detail and (" :: " .. tostring(detail)) or ""))
  end
end

local function ws_encode_frame(data, opcode, fin)
  opcode = opcode or 0x1
  fin = fin == nil and true or fin

  local first_byte = (fin and 0x80 or 0x00) + (opcode % 0x10)
  local len = #data
  local header

  local mask_bit = 0x80

  if len < 126 then
    header = string.char(first_byte, mask_bit + len)
  elseif len < 65536 then
    header = string.char(first_byte, mask_bit + 126,
      math.floor(len / 256) % 256, len % 256)
  else
    header = string.char(first_byte, mask_bit + 127,
      0, 0, 0, 0,
      math.floor(len / 16777216) % 256,
      math.floor(len / 65536) % 256,
      math.floor(len / 256) % 256,
      len % 256)
  end

  local mask = string.char(
    math.random(0, 255), math.random(0, 255),
    math.random(0, 255), math.random(0, 255))

  local masked = {}
  for i = 1, #data do
    local j = ((i - 1) % 4) + 1
    masked[i] = string.char(string.byte(data, i) ~ string.byte(mask, j))
  end

  return header .. mask .. table.concat(masked)
end

local function ws_decode_frame(raw)
  if #raw < 2 then return nil end

  local b1 = string.byte(raw, 1)
  local b2 = string.byte(raw, 2)

  local opcode = b1 & 0x0F
  local masked = (b2 & 0x80) ~= 0
  local payload_len = b2 & 0x7F

  local offset = 2

  if payload_len == 126 then
    if #raw < 4 then return nil end
    payload_len = string.byte(raw, 3) * 256 + string.byte(raw, 4)
    offset = 4
  elseif payload_len == 127 then
    if #raw < 10 then return nil end
    payload_len = 0
    for i = 3, 10 do
      payload_len = payload_len * 256 + string.byte(raw, i)
    end
    offset = 10
  end

  if masked then
    if #raw < offset + 4 then return nil end
    offset = offset + 4
  end

  if #raw < offset + payload_len then return nil end

  local payload = raw:sub(offset + 1, offset + payload_len)

  if masked then
    local mask_key = raw:sub(offset - 3, offset)
    local unmasked = {}
    for i = 1, #payload do
      local j = ((i - 1) % 4) + 1
      unmasked[i] = string.char(string.byte(payload, i) ~ string.byte(mask_key, j))
    end
    payload = table.concat(unmasked)
  end

  return {
    opcode = opcode,
    payload = payload,
    total_len = offset + payload_len
  }
end

local function generate_ws_key()
  local bytes = {}
  for i = 1, 16 do
    bytes[i] = string.char(math.random(0, 255))
  end
  return base64.encode(table.concat(bytes))
end

local USER_TOKEN = nil

local function login_user()
  local username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
  local password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
  local response = fan_http.post({
    url = base_url .. "/_api/auth/login",
    timeout = 20,
    headers = {["Content-Type"] = "application/json; charset=utf-8"},
    body = json.encode({username = username, password = password}),
  })
  if not response or response.error or not response.body then return nil end
  local ok, data = pcall(json.decode, response.body)
  return ok and data and data.token or nil
end

local function build_upgrade_request(path, key, cookie, authorization)
  local extra_headers = ""
  if cookie then
    extra_headers = extra_headers .. string.format("Cookie: %s\r\n", cookie)
  end
  if authorization then
    extra_headers = extra_headers .. string.format("Authorization: %s\r\n", authorization)
  end
  return string.format(
    "GET %s HTTP/1.1\r\n" ..
    "Host: %s:%d\r\n" ..
    "Upgrade: websocket\r\n" ..
    "Connection: Upgrade\r\n" ..
    "Sec-WebSocket-Key: %s\r\n" ..
    "Sec-WebSocket-Version: 13\r\n" ..
    "%s" ..
    "\r\n", path, host, PORT, key, extra_headers)
end

local function read_http_response(apt)
  local buf = ""
  while true do
    local chunk = apt:receive(1)
    if not chunk then return nil end
    buf = buf .. chunk
    local endpos = buf:find("\r\n\r\n", 1, true)
    if endpos then
      return buf:sub(1, endpos + 3), buf:sub(endpos + 4)
    end
  end
end

local function read_ws_frame(apt, initial_buf)
  local buf = initial_buf or ""
  while true do
    local frame = ws_decode_frame(buf)
    if frame then
      return frame, buf:sub(frame.total_len + 1)
    end
    local chunk = apt:receive(1)
    if not chunk then return nil, "" end
    buf = buf .. chunk
  end
end

print("=== WebSocket Tests (Lua Client) ===")
    
  print(string.format("  Target: %s:%d", host, PORT))
math.randomseed(utils.gettime() * 1000)

return function()
  USER_TOKEN = login_user()
  if USER_TOKEN then
    pass("login for slug WebSocket authentication")
  else
    fail("login for slug WebSocket authentication")
  end

  local fixture_headers = {
    ["Content-Type"] = "application/json; charset=utf-8",
    Cookie = "luan_token=" .. tostring(USER_TOKEN or ""),
  }
  fan_http.delete({url = base_url .. "/_api/sites/ws_test", timeout = 20, headers = fixture_headers})
  local site_response = fan_http.post({
    url = base_url .. "/_api/sites",
    timeout = 20,
    headers = fixture_headers,
    body = json.encode({name = "WS Test", slug = "ws_test"}),
  })
  check("create slug WebSocket site", site_response and (site_response.responseCode == 201 or site_response.responseCode == 200), site_response and site_response.body)
  local handler_source = [[function onWebSocket(req, resp)
  req:websocket_accept()
  while req:websocket_state() == "open" do
    local data, opcode = req:websocket_receive()
    if data then
      req:websocket_send(data, opcode)
    else
      break
    end
  end
end]]
  local file_response = fan_http.post({
    url = base_url .. "/_api/sites/ws_test/files",
    timeout = 20,
    headers = fixture_headers,
    body = json.encode({path = "handle/ws_echo.lua", content = handler_source}),
  })
  check("create slug WebSocket handler", file_response and (file_response.responseCode == 201 or file_response.responseCode == 200), file_response and file_response.body)

  -- Test 1: WebSocket upgrade
  local apt = tcp.connect(host, PORT)
  if not apt then
    fail("TCP connect failed")
    return false
  end

  local key = generate_ws_key()
  apt:send(build_upgrade_request("/_test/ws/echo", key))

  local response, extra = read_http_response(apt)
  if not response then
    fail("no upgrade response")
    apt:close()
    return false
  end

  if response:find("101") then
    pass("WebSocket upgrade accepted (101 Switching Protocols)")
  else
    fail("WebSocket upgrade rejected: " .. response:sub(1, 80))
    apt:close()
    return false
  end

  -- Test 2: Echo text message
  apt:send(ws_encode_frame("hello websocket", 0x1))
  local frame, remaining = read_ws_frame(apt, extra or "")
  if frame and frame.payload == "hello websocket" and frame.opcode == 0x1 then
    pass("echo text message")
  else
    fail("echo text message (got: " .. tostring(frame and frame.payload) .. ")")
  end

  -- Test 3: Echo multiple messages
  apt:send(ws_encode_frame("msg1", 0x1))
  frame, remaining = read_ws_frame(apt, remaining or "")
  local ok1 = frame and frame.payload == "msg1"

  apt:send(ws_encode_frame("msg2", 0x1))
  frame, remaining = read_ws_frame(apt, remaining or "")
  local ok2 = frame and frame.payload == "msg2"

  apt:send(ws_encode_frame("msg3", 0x1))
  frame, remaining = read_ws_frame(apt, remaining or "")
  local ok3 = frame and frame.payload == "msg3"

  if ok1 and ok2 and ok3 then
    pass("echo multiple sequential messages")
  else
    fail("echo multiple sequential messages")
  end

  -- Test 4: Echo binary data
  local bindata = "\x00\x01\x02\x03\xfe\xff"
  apt:send(ws_encode_frame(bindata, 0x2))
  frame, remaining = read_ws_frame(apt, remaining or "")
  if frame and frame.payload == bindata and frame.opcode == 0x2 then
    pass("echo binary data preserves opcode and content")
  else
    fail("echo binary data")
  end

  -- Test 5: Close handshake
  apt:send(ws_encode_frame("\x03\xe8", 0x8))
  frame, remaining = read_ws_frame(apt, remaining or "")
  if frame and frame.opcode == 0x8 then
    pass("close handshake (server sent close frame)")
  elseif not frame then
    pass("close handshake (connection terminated)")
  else
    fail("close handshake (unexpected opcode=" .. tostring(frame.opcode) .. ")")
  end
  apt:close()

  -- Test 6: Slug WebSocket (dynamic route with auth)
  if USER_TOKEN then
    print("")
    print("  -- Slug WebSocket --")
    local ok_slug, err_slug = pcall(function()
      local apt3 = tcp.connect(host, PORT)
      if not apt3 then
        fail("slug: TCP connect failed")
        return
      end

      local key3 = generate_ws_key()
      apt3:send(build_upgrade_request("/ws_test/ws_echo", key3, "luan_token=" .. USER_TOKEN, "Bearer " .. USER_TOKEN))

      local resp3, extra3 = read_http_response(apt3)
      if not resp3 then
        fail("slug: no upgrade response")
        apt3:close()
        return
      elseif resp3:find("101") then
        pass("slug: WebSocket upgrade accepted")

        -- Echo text
        apt3:send(ws_encode_frame("slug hello", 0x1))
        local f3, rem3 = read_ws_frame(apt3, extra3 or "")
        if f3 and f3.payload == "slug hello" then
          pass("slug: echo text message")
        else
          fail("slug: echo text message (got: " .. tostring(f3 and f3.payload) .. ")")
        end

        -- Echo binary
        local bin3 = "\xaa\xbb\xcc"
        apt3:send(ws_encode_frame(bin3, 0x2))
        f3, rem3 = read_ws_frame(apt3, rem3 or "")
        if f3 and f3.payload == bin3 and f3.opcode == 0x2 then
          pass("slug: echo binary data")
        else
          fail("slug: echo binary data")
        end

        -- Close
        apt3:send(ws_encode_frame("\x03\xe8", 0x8))
        f3, rem3 = read_ws_frame(apt3, rem3 or "")
        if f3 and f3.opcode == 0x8 then
          pass("slug: close handshake")
        elseif not f3 then
          pass("slug: close handshake (connection terminated)")
        else
          fail("slug: close handshake")
        end
      else
        fail("slug: WebSocket upgrade rejected: " .. resp3:sub(1, 80))
      end
      apt3:close()
    end)
    if not ok_slug then
      fail("slug: error: " .. tostring(err_slug))
    end

    -- Test 7: Slug WebSocket without auth should not upgrade
    local ok_noauth, err_noauth = pcall(function()
      local apt4 = tcp.connect(host, PORT)
      if not apt4 then
        fail("slug: no-auth TCP connect failed")
        return
      end
      local key4 = generate_ws_key()
      apt4:send(build_upgrade_request("/ws_test/ws_echo", key4))

      local resp4 = read_http_response(apt4)
      if resp4 and resp4:find("302") then
        pass("slug: no auth returns 302 (not upgraded)")
      elseif resp4 and not resp4:find("101") then
        pass("slug: no auth rejected (not upgraded)")
      else
        fail("slug: no auth should not get 101")
      end
      apt4:close()
    end)
    if not ok_noauth then
      fail("slug: no-auth error: " .. tostring(err_noauth))
    end
  end

  print("")
  print(string.format("  Results: %d passed, %d failed", pass_count, fail_count))
  return fail_count == 0
end
