local proxy = require "global_http_proxy"

return function()
    assert(proxy.validate("HTTP://proxy.example:8080") == "HTTP://proxy.example:8080", "proxy scheme matching is case-insensitive")
    assert(proxy.validate("HTTPS://proxy.example:8443") == "HTTPS://proxy.example:8443", "HTTPS proxy scheme matching is case-insensitive")
    assert(proxy.validate("https://[::1]:8443") == "https://[::1]:8443")
    assert(proxy.validate("http://[::1]:70000") == nil, "invalid IPv6 proxy port rejected")
    assert(proxy.validate("socks5://proxy.example:1080") == nil, "unsupported proxy scheme rejected")
    assert(proxy.validate("http://proxy.example/path") == nil, "proxy paths rejected")
    assert(proxy.validate("http://proxy.example:70000") == nil, "invalid proxy port rejected")

    local fan = require "fan"
    local old_http_c = fan.http_c
    fan.http_c = {available = true, request = function() end}
    assert(proxy.set("http://user:secret@proxy.example:8080"))
    local configured_proxy = proxy.get()
    local tested_options
    local test_result = assert(proxy.test_http_proxy("http://test-proxy.example:3128", {
        request = function(options)
            tested_options = options
            return {responseCode = 204}
        end,
    }))
    assert(test_result.ok and test_result.status == 204, "successful proxy probe returns status")
    assert(tested_options.proxy == "http://test-proxy.example:3128", "probe uses the submitted proxy")
    assert(tested_options.proxytunnel == 1, "HTTPS probe uses CONNECT tunnel")
    assert(proxy.get() == configured_proxy, "probe does not change the configured proxy")
    local rejected, _, rejected_status = proxy.test_http_proxy("http://test-proxy.example:3128", {
        request = function() return {responseCode = 407} end,
    })
    assert(rejected == nil and rejected_status == 407, "HTTP 407 is reported as a failed probe")
    assert(proxy.get() == configured_proxy, "failed probe does not change the configured proxy")

    local http_opts = assert(proxy.apply_http_options({url = "http://example.test/data"}))
    assert(http_opts.proxy == "http://user:secret@proxy.example:8080")
    assert(http_opts.proxytunnel == nil, "plain HTTP does not force CONNECT")

    local https_opts = assert(proxy.apply_http_options({url = "https://example.test/data"}))
    assert(https_opts.proxy == "http://user:secret@proxy.example:8080")
    assert(https_opts.proxytunnel == 1, "HTTPS uses CONNECT tunnel")
    local uppercase_https_opts = assert(proxy.apply_http_options({url = "HTTPS://example.test/data"}))
    assert(uppercase_https_opts.proxy == "http://user:secret@proxy.example:8080", "uppercase HTTPS targets use the proxy")
    assert(uppercase_https_opts.proxytunnel == 1, "uppercase HTTPS targets use CONNECT tunnel")
    local uppercase_loopback_opts = assert(proxy.apply_http_options({url = "HTTP://LOCALHOST:8080/private"}))
    assert(uppercase_loopback_opts.proxy == nil, "uppercase localhost targets bypass proxy")

    local loopback_opts = assert(proxy.apply_http_options({url = "http://127.0.0.1:8080/private"}))
    assert(loopback_opts.proxy == nil, "loopback requests bypass proxy")
    assert(proxy.is_loopback("http://[::1]:8080/"), "IPv6 loopback is recognized")
    assert(not proxy.is_loopback("http://127.0.example.test/"), "127 prefix domain is not loopback")
    local localhost_opts = assert(proxy.apply_http_options({url = "http://localhost:8080/private"}))
    assert(localhost_opts.proxy == nil, "localhost requests bypass proxy")

    local lua_opts, lua_err = proxy.apply_http_options({url = "https://example.test", backend = "lua"})
    assert(lua_opts == nil and tostring(lua_err):find("does not support proxies", 1, true),
        "pure Lua backend fails closed")
    local curlimp_opts = assert(proxy.apply_http_options({url = "https://example.test"}, "curlimp"))
    assert(curlimp_opts.proxy == "http://user:secret@proxy.example:8080" and curlimp_opts.proxytunnel == 1,
        "curlimp supports the proxy independently")

    fan.http_c = nil
    local fallback_opts, fallback_err = proxy.apply_http_options({url = "https://example.test"})
    assert(fallback_opts == nil and tostring(fallback_err):find("does not support proxies", 1, true),
        "automatic Lua fallback fails closed")
    fan.http_c = old_http_c

    local env = assert(proxy.bash_env())
    assert(env.http_proxy == "http://user:secret@proxy.example:8080")
    assert(env.https_proxy == env.http_proxy)
    assert(env.HTTP_PROXY == env.http_proxy and env.HTTPS_PROXY == env.http_proxy)
    assert(env.NO_PROXY:find("localhost", 1, true))
    assert(env.NO_PROXY:find("127.0.0.1", 1, true))

    -- Disabled policy keeps the saved URL outside this runtime module; probing remains explicit.
    assert(proxy.set(configured_proxy, false))
    assert(proxy.get() == nil and proxy.bash_env() == nil, "disabled proxy is not injected into Bash")
    local direct = assert(proxy.apply_http_options({url = "https://example.test", backend = "lua"}))
    assert(direct.proxy == nil, "disabled proxy allows direct pure-Lua requests")
    assert(proxy.apply_http_options({url = "https://example.test"}, "curlimp").proxy == nil,
        "disabled proxy is not injected into curlimp")
    assert(proxy.test_http_proxy("http://test-proxy.example:3128", {
        request = function(options)
            assert(options.proxy == "http://test-proxy.example:3128")
            return {responseCode = 204}
        end,
    }), "proxy probe works while disabled")
    assert(proxy.get() == nil, "probe does not enable global policy")
    assert(proxy.set(configured_proxy, true) and proxy.get() == configured_proxy, "saved URL can be re-enabled")
    assert(proxy.set(configured_proxy) and proxy.get() == configured_proxy, "legacy configuration defaults to enabled")

    assert(proxy.set(""))
    assert(proxy.get() == nil)
    assert(proxy.bash_env() == nil)
    assert(proxy.apply_http_options({url = "https://example.test"}).proxy == nil)
    print("PASS global HTTP proxy policy")
    return true
end
