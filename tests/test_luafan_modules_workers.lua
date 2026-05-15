-- test_luafan_modules_workers.lua (cli mode; run via luan CLI with workers >= 2)
-- Worker-affinity contract validation across the luafan modules that accept a
-- `worker` option: fan.fifo, fan.tcpd (connect + bind), fan.udpd, fan.popen
-- and fan.mariadb. Contract (see luafan/docs/api/*.md):
--   * omitted -> module default (main base; popen/mariadb round-robin);
--   * -1      -> main event base;
--   * N in 0..worker_count-1 -> that worker's event base;
--   * anything else (non-integer, < -1, >= worker_count) -> Lua error.
--
-- Exit code 0 == pass (run_unit.sh treats non-zero as fail).

local fan = require 'fan'

local failed = false
local function check(name, cond, extra)
    if cond then
        print("PASS " .. name)
    else
        print("FAIL " .. name .. (extra ~= nil and (": " .. tostring(extra)) or ""))
        failed = true
    end
end

local workers = (fan.worker_count and fan.worker_count()) or 0
if workers < 2 and fan.workers_init then
    pcall(fan.workers_init, 2)
    workers = (fan.worker_count and fan.worker_count()) or 0
end
check("event worker pool enabled (>= 2)", workers >= 2, workers)
if workers < 2 then
    print("RESULT FAIL")
    os.exit(1)
end

local function expect_error(name, fn)
    local ok, err = pcall(fn)
    check("rejects " .. name, not ok, ok and "no error" or nil)
    return ok, err
end

local function expect_ok(name, fn)
    local ok, err = pcall(fn)
    check("accepts " .. name, ok, err)
    return ok, err
end

-- ---------------------------------------------------------------- fan.fifo
local ok_fifo, fifo = pcall(require, 'fan.fifo')
check("fan.fifo available", ok_fifo, fifo)
if ok_fifo then
    local connector = require 'fan.connector'
    expect_error("fifo worker >= pool size", function()
        fifo.connect{ name = connector.tmpfifoname(), worker = workers }
    end)
    expect_error("fifo worker < -1", function()
        fifo.connect{ name = connector.tmpfifoname(), worker = -2 }
    end)
    expect_error("fifo worker non-integer", function()
        fifo.connect{ name = connector.tmpfifoname(), worker = "x" }
    end)

    local fifo_name = connector.tmpfifoname()
    local okc, conn = pcall(fifo.connect, { name = fifo_name, worker = -1 })
    check("accepts fifo worker = -1", okc, conn)
    if okc and conn then pcall(function() conn:close() end) end
    os.remove(fifo_name)
end

-- ---------------------------------------------------------------- fan.tcpd
local ok_tcpd, tcpd = pcall(require, 'fan.tcpd')
check("fan.tcpd available", ok_tcpd, tcpd)
if ok_tcpd then
    expect_error("tcpd.bind worker >= pool size", function()
        tcpd.bind{ host = "127.0.0.1", port = 0, worker = workers }
    end)
    expect_error("tcpd.bind worker < -1", function()
        tcpd.bind{ host = "127.0.0.1", port = 0, worker = -2 }
    end)
    expect_error("tcpd.bind worker non-integer", function()
        tcpd.bind{ host = "127.0.0.1", port = 0, worker = "x" }
    end)

    local okb, serv, port = pcall(tcpd.bind, { host = "127.0.0.1", port = 0, worker = -1 })
    check("accepts tcpd.bind worker = -1", okb and serv ~= nil, serv)
    if okb and serv then
        expect_error("tcpd.connect worker >= pool size", function()
            tcpd.connect{ host = "127.0.0.1", port = port, worker = workers }
        end)
        expect_error("tcpd.connect worker non-integer", function()
            tcpd.connect{ host = "127.0.0.1", port = port, worker = "x" }
        end)

        local okc, cli = pcall(tcpd.connect, { host = "127.0.0.1", port = port, worker = -1 })
        check("accepts tcpd.connect worker = -1", okc, cli)
        if okc and cli then pcall(function() cli:close() end) end
        pcall(function() serv:close() end)
    end

    local okb0, serv0 = pcall(tcpd.bind, { host = "127.0.0.1", port = 0, worker = 0 })
    check("accepts tcpd.bind worker = 0", okb0 and serv0 ~= nil, serv0)
    if okb0 and serv0 then pcall(function() serv0:close() end) end
end

-- ---------------------------------------------------------------- fan.udpd
local ok_udpd, udpd = pcall(require, 'fan.udpd')
check("fan.udpd available", ok_udpd, udpd)
if ok_udpd then
    expect_error("udpd worker >= pool size", function()
        udpd.new{ host = "127.0.0.1", port = 0, worker = workers }
    end)
    expect_error("udpd worker < -1", function()
        udpd.new{ host = "127.0.0.1", port = 0, worker = -2 }
    end)
    expect_error("udpd worker non-integer", function()
        udpd.new{ host = "127.0.0.1", port = 0, worker = "x" }
    end)
    expect_ok("udpd worker = -1", function()
        udpd.new{ host = "127.0.0.1", port = 0, worker = -1 }
    end)
end

-- ---------------------------------------------------------------- fan.popen
local ok_popen, popen = pcall(require, 'fan.popen')
check("fan.popen available", ok_popen, popen)
if ok_popen then
    expect_error("popen worker >= pool size", function()
        popen.spawn{ command = "true", worker = workers }
    end)
    expect_error("popen worker < -1", function()
        popen.spawn{ command = "true", worker = -2 }
    end)
    expect_error("popen worker non-integer", function()
        popen.spawn{ command = "true", worker = "x" }
    end)
    expect_ok("popen worker = -1", function()
        popen.spawn{ command = "true", worker = -1 }
    end)
    expect_ok("popen omitted worker (round-robin)", function()
        popen.spawn{ command = "true" }
    end)
end

-- ---------------------------------------------------------------- fan.mariadb
local ok_mdb, mariadb = pcall(require, 'fan.mariadb')
if ok_mdb then
    check("fan.mariadb available", true)
    expect_error("mariadb worker >= pool size", function()
        mariadb.connect("db", "user", "pass", "127.0.0.1", 3306, workers)
    end)
    expect_error("mariadb worker < -1", function()
        mariadb.connect("db", "user", "pass", "127.0.0.1", 3306, -2)
    end)
else
    print("SKIP fan.mariadb unavailable: " .. tostring(mariadb))
end

print(failed and "RESULT FAIL" or "RESULT PASS")
os.exit(failed and 1 or 0)
