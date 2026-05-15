local json = require "fan.json"
local fan_http = require "fan.http"

local passed, failed = 0, 0
local token = nil
local slug = "sandbox_lua_test"
local base_url = os.getenv("BASE_URL") or ""

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

local function request(method, path, body)
    local options = {url = base_url .. path, timeout = 20, headers = {}}
    if token then options.headers.Cookie = "luan_token=" .. token end
    if body then
        options.headers["Content-Type"] = "application/json; charset=utf-8"
        options.body = json.encode(body)
    end
    return fan_http[string.lower(method)](options)
end

local function decode(response)
    if not response or not response.body then return nil end
    local ok, value = pcall(json.decode, response.body)
    return ok and value or nil
end

local function write_file(path, content)
    return request("POST", "/_api/sites/" .. slug .. "/files", {path = path, content = content})
end

local function run_handler(name, source)
    write_file("handle/" .. name .. ".lua", source)
    local response = request("GET", "/" .. slug .. "/" .. name)
    return response, decode(response)
end

return function()
print("=== Lua Sandbox Tests ===")
local username = os.getenv("TEST_EXISTING_USER") or os.getenv("TEST_ADMIN_USER") or "admin"
local password = os.getenv("TEST_EXISTING_PASSWORD") or os.getenv("TEST_ADMIN_PASSWORD") or "admin123"
local login = request("POST", "/_api/auth/login", {username = username, password = password})
local login_data = decode(login)
token = login_data and login_data.token or nil
check("login returns token", login and login.responseCode == 200 and token ~= nil, login and login.body)
local site = request("POST", "/_api/sites", {name = "Sandbox Lua Test", slug = slug})
check("create test site", site and (site.responseCode == 201 or site.responseCode == 200 or site.responseCode == 409), site and site.body)

local number_response, number_data = run_handler("number_semantics", [[function onGet()
    return {
        version = _VERSION,
        eq_fraction = 3.14 == 3,
        ne_fraction = 3.14 ~= 3,
        raw_eq_fraction = rawequal(3.14, 3),
        eq_integral_float = 3.0 == 3,
        floor_x = math.floor(3.14),
        eq_floor = 3.14 == math.floor(3.14),
        type_float = type(3.14),
        type_integer = type(3),
    }
end]])
check("sandbox preserves fractional number inequality", number_response and number_response.responseCode == 200
    and number_data and number_data.eq_fraction == false and number_data.ne_fraction == true
    and number_data.raw_eq_fraction == false, number_response and number_response.body)
check("sandbox keeps integral float equal to integer", number_response and number_response.responseCode == 200
    and number_data and number_data.eq_integral_float == true, number_response and number_response.body)
check("sandbox floor remains numeric conversion only", number_response and number_response.responseCode == 200
    and number_data and number_data.floor_x == 3 and number_data.eq_floor == false
    and number_data.type_float == "number" and number_data.type_integer == "number", number_response and number_response.body)

local io_response, io_data = run_handler("io", [[function onGet()
    local f, err = io.open("data.txt", "w")
    if not f then return {error = err} end
    f:write("hello sandbox")
    f:close()
    local r = io.open("data.txt", "r")
    if not r then return {error = "cannot read"} end
    local content = r:read("*a")
    r:close()
    return {content = content}
end]])
check("io.open writes and reads", io_response and io_response.responseCode == 200 and io_data and io_data.content == "hello sandbox", io_response and io_response.body)

local abs_response, abs_data = run_handler("io_abs", [[function onGet()
    local f, err = io.open("/data_abs.txt", "w")
    if not f then return {error = err} end
    f:write("absolute path")
    f:close()
    local r = io.open("/data_abs.txt", "r")
    local content = r and r:read("*a") or nil
    if r then r:close() end
    return {content = content}
end]])
check("io.open leading slash stays in sandbox", abs_response and abs_response.responseCode == 200 and abs_data and abs_data.content == "absolute path", abs_response and abs_response.body)

local escape_response, escape_data = run_handler("io_escape", [[function onGet()
    local f, err = io.open("../../etc/passwd", "r")
    if f then f:close() return {escaped = true} end
    return {blocked = true, reason = tostring(err)}
end]])
check("io.open traversal is blocked", escape_response and escape_response.responseCode == 200 and escape_data and escape_data.blocked == true, escape_response and escape_response.body)

local lfs_response, lfs_data = run_handler("lfs", [[function onGet()
    local ok, err = lfs.mkdir("testdir")
    if not ok and err and not tostring(err):find("exists", 1, true) then return {error = err} end
    local attr = lfs.attributes("testdir")
    return {mode = attr and attr.mode or nil}
end]])
check("lfs mkdir and attributes work", lfs_response and lfs_response.responseCode == 200 and lfs_data and lfs_data.mode == "directory", lfs_response and lfs_response.body)

local network_response, network_data = run_handler("network_modules", [[function onGet()
    local fan_ok, fan_module = pcall(require, "fan")
    local udp = fan_ok and fan_module.udp or nil
    local tcp = fan_ok and fan_module.tcp or nil
    local udp_ok = type(udp) == "table"
    local tcp_ok = type(tcp) == "table"
    local udp_require_ok, udp_required = pcall(require, "fan.udp")
    local tcp_require_ok, tcp_required = pcall(require, "fan.tcp")
    local udpd_ok, udpd = pcall(require, "fan.udpd")
    local tcpd_ok, tcpd = pcall(require, "fan.tcpd")
    return {
        udp_ok = udp_ok,
        tcp_ok = tcp_ok,
        udp_require_ok = udp_require_ok,
        tcp_require_ok = tcp_require_ok,
        udp_require_same = udp_require_ok and udp_required == udp,
        tcp_require_same = tcp_require_ok and tcp_required == tcp,
        udpd_ok = udpd_ok,
        tcpd_ok = tcpd_ok,
        udp_new = udp_ok and type(udp.new) == "function",
        tcp_connect = tcp_ok and type(tcp.connect) == "function",
        udpd_new = udpd_ok and type(udpd.new) == "function",
        tcpd_connect = tcpd_ok and type(tcpd.connect) == "function",
    }
end]])
check("sandbox exposes fan.udp", network_response and network_response.responseCode == 200 and network_data and network_data.udp_ok and network_data.udp_new, network_response and network_response.body)
check("sandbox exposes fan.tcp", network_data and network_data.tcp_ok and network_data.tcp_connect, network_response and network_response.body)
check("require fan.udp compatibility loader", network_data and network_data.udp_require_ok and network_data.udp_require_same, network_response and network_response.body)
check("require fan.tcp compatibility loader", network_data and network_data.tcp_require_ok and network_data.tcp_require_same, network_response and network_response.body)
check("deprecated fan.udpd shim remains available", network_data and network_data.udpd_ok and network_data.udpd_new, network_response and network_response.body)
check("deprecated fan.tcpd shim remains available", network_data and network_data.tcpd_ok and network_data.tcpd_connect, network_response and network_response.body)

print(string.format("summary total=%d passed=%d failed=%d", passed + failed, passed, failed))
return failed == 0
end
