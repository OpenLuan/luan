-- Luan Lua coverage hook, modeled on luafan2's coverage plumbing.
-- Enabled only when LUAN_COVERAGE=1; safe to load from every unit process.
if os.getenv("LUAN_COVERAGE") == "1" then
    local luacov_path = os.getenv("LUAN_LUACOV_PATH")
    if luacov_path and luacov_path ~= "" then
        package.path = luacov_path .. "/?.lua;" .. luacov_path .. "/?/init.lua;" .. package.path
    end
    local ok, runner = pcall(require, "luacov.runner")
    if not ok then
        io.stderr:write("[coverage] luacov.runner unavailable: " .. tostring(runner) .. "\n")
    else
        local config_path = os.getenv("LUAN_LUACOV_CONFIG")
        local config
        if config_path and config_path ~= "" then
            local loaded, value = pcall(dofile, config_path)
            if loaded and type(value) == "table" then
                config = value
                if type(config.statsfile) == "string" and config.statsfile:sub(1, 1) ~= "/" then
                    local root = config_path:match("(.*)/[^/]+$") or "."
                    config.statsfile = root .. "/" .. config.statsfile
                    config.reportfile = root .. "/" .. config.reportfile
                end
            else
                io.stderr:write("[coverage] cannot load config: " .. tostring(value) .. "\n")
            end
        end
        local initialized, err = pcall(runner.init, config)
        if not initialized then
            io.stderr:write("[coverage] runner.init failed: " .. tostring(err) .. "\n")
        else
            _G.__luan_coverage_shutdown = function()
                runner.shutdown()
            end
            local fan_ok, fan = pcall(require, "fan")
            if fan_ok and type(fan) == "table" and type(fan.spawn) == "function" then
                local raw_spawn = fan.spawn
                fan.spawn = function(fn, ...)
                    return raw_spawn(runner.with_luacov(fn), ...)
                end
            end
            if fan_ok and type(fan) == "table" and type(fan.tcp) == "table"
                and type(fan.tcp.bind) == "function" then
                local raw_bind = fan.tcp.bind
                fan.tcp.bind = function(host, port, callback, opts)
                    if type(callback) == "function" then
                        callback = runner.with_luacov(callback)
                    end
                    return raw_bind(host, port, callback, opts)
                end
            end
            if fan_ok and type(fan) == "table" and type(fan.httpd_c) == "table"
                and type(fan.httpd_c.bind) == "function" then
                local raw_httpd_bind = fan.httpd_c.bind
                fan.httpd_c.bind = function(opts)
                    if type(opts) == "table" and type(opts.handler) == "function" then
                        local wrapped = {}
                        for key, value in pairs(opts) do wrapped[key] = value end
                        wrapped.handler = runner.with_luacov(opts.handler)
                        opts = wrapped
                    end
                    return raw_httpd_bind(opts)
                end
            end
        end
    end
end
