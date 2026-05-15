-- Real local rsync interruption/retry with generated disposable data only.
-- --no-whole-file exercises the same delta mode as rsync over SSH.
local fan = require "fan"
local lfs = require "lfs"
local pm = require "process_manager"
return function()
    local root = os.tmpname()
    os.remove(root)
    assert(lfs.mkdir(root))
    local paths = {root .. "/source", root .. "/target", root .. "/.luan-rsync-partial/target"}
    local function cleanup()
        for _, path in ipairs(paths) do os.remove(path) end
        lfs.rmdir(root .. "/.luan-rsync-partial")
        lfs.rmdir(root)
    end
    local function read(path)
        local f = assert(io.open(path, "rb")); local data = f:read("*a"); f:close(); return data
    end
    local count = 0
    local function check(name, value) assert(value, name); count = count + 1; print("PASS " .. name) end
    local ok, err = pcall(function()
        local bin
        for _, path in ipairs({"/opt/homebrew/bin/rsync", "/usr/local/bin/rsync", "/usr/bin/rsync"}) do
            if lfs.attributes(path, "mode") == "file" then bin = path; break end
        end
        assert(bin, "rsync required for interruption test")
        local version = assert(pm.run({command = {bin, "--version"}, timeout = 2}))
        assert(version.exit_code == 0, version.stderr)
        print("rsync=" .. version.stdout:match("[^\n]+"))
        local bytes, seed = {}, 7
        for i = 1, 65536 do seed = (seed * 48271) % 2147483647; bytes[i] = string.char(seed % 256) end
        local block = table.concat(bytes)
        local f = assert(io.open(paths[1], "wb"))
        for _ = 1, 256 do f:write(block) end
        f:close()
        f = assert(io.open(paths[2], "wb")); f:write("existing-final-target"); f:close()
        local function run(limit, timeout)
            local argv = {bin, "-a", "--no-whole-file", "--stats", "--partial-dir=.luan-rsync-partial", "--exclude=.luan-rsync-partial/"}
            if limit then argv[#argv + 1] = "--bwlimit=1024" end
            argv[#argv + 1], argv[#argv + 2] = paths[1], paths[2]
            local quoted = {}
            for _, arg in ipairs(argv) do quoted[#quoted + 1] = "'" .. arg:gsub("'", "'\\''") .. "'" end
            -- Match the production shell exec chain and owned leader signal.
            return assert(pm.run({command = {"/bin/sh", "-c", "exec " .. table.concat(quoted, " ") .. " 2>&1"}, timeout = timeout, process_group = true,
                capture_stderr = true, timeout_grace = 2, on_timeout = function(proc)
                    return fan.posix.kill(proc:getpid(), fan.posix.signals.SIGINT)
                end}))
        end
        local interrupted = run(true, 1)
        check("real rsync timed out", interrupted.timed_out)
        local partial_size = lfs.attributes(paths[3], "size") or 0
        check("incomplete partial file retained", partial_size > 0 and partial_size < lfs.attributes(paths[1], "size"))
        print("partial_bytes=" .. partial_size)
        check("interruption preserves formal target", read(paths[2]) == "existing-final-target")
        local retry = run(false, 20)
        check("retry completed", not retry.timed_out and retry.exit_code == 0)
        print(retry.stdout)
        local matched_text = retry.stdout:match("Matched data:%s*([%d,]+)")
            or retry.stdout:match("Number of bytes matched:%s*([%d,]+)")
        local digits = (matched_text or ""):gsub(",", "")
        local matched = tonumber(digits)
        check("retry reused partial bytes", matched and matched > 0)
        print("matched_bytes=" .. tostring(matched))
        check("final bytes match source", read(paths[1]) == read(paths[2]))
        check("completed partial cleaned", lfs.attributes(paths[3]) == nil)
        f = assert(io.open(paths[2], "wb")); f:write("existing-final-target"); f:close()
        local changed_interrupt = run(true, 1)
        check("second interruption retained partial", changed_interrupt.timed_out and lfs.attributes(paths[3]) ~= nil)
        f = assert(io.open(paths[1], "r+b")); f:seek("set", 0); f:write(string.rep("changed-source", 100)); f:close()
        local changed_retry = run(false, 20)
        check("changed source retry completed", changed_retry.exit_code == 0 and not changed_retry.timed_out)
        check("changed source verified rather than blindly appended", read(paths[1]) == read(paths[2]))
        check("changed source partial cleaned", lfs.attributes(paths[3]) == nil)
        -- A surviving descendant holds stdout open after its leader exits.
        -- Grace expiry must still close the owned process group, not leak it.
        local grouped = assert(pm.run({command = {"/bin/sh", "-c", "trap 'exit 0' INT; sleep 30 & echo $!; wait"},
            timeout = 0.2, timeout_grace = 0.2, process_group = true,
            on_timeout = function(proc) return fan.posix.kill(proc:getpid(), fan.posix.signals.SIGINT) end}))
        local child = tonumber(grouped.stdout:match("%d+"))
        check("descendant pipe forces bounded timeout cleanup", grouped.timed_out and child ~= nil)
        local deadline = fan.gettime() + 1
        while fan.posix.kill(child, 0) == true and fan.gettime() < deadline do fan.sleep(0.05) end
        check("timeout cleanup terminates descendant group", fan.posix.kill(child, 0) ~= true)
    end)
    cleanup()
    assert(ok, err)
    print("rsync interruption checks=" .. count)
    return true
end
