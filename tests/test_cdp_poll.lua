-- Optional headed Chrome smoke for the direct Lua CDP polling transport.
return function()
    local cdp = require "cdp"
    local json = require "fan.json"
    for _, timeout in ipairs({0, -1, 301, "30", false, math.huge, 0/0}) do
        local value, invalid = cdp.evaluate("unused", "unused", "1", timeout)
        assert(not value and invalid:find("evaluate timeout", 1, true), "invalid timeout accepted")
    end
    print("PASS invalid evaluate timeout rejected before network")
    local fake = {set_native_backend = function() end, evaluate = function(_, _, _, timeout)
        assert(timeout == 45, "MCP must forward timeout")
        return nil, "CDP 命令超时: Runtime.evaluate"
    end}
    local env = setmetatable({require = function(name)
        if name == "cdp" then return fake end
        if name == "native_chrome_backend" then return {connect = function() error("unexpected native connection") end} end
        return require(name)
    end}, {__index = _G})
    local factory = assert(loadfile((WORKDIR or "") .. "mcp_client_chrome_devtools.lua", "t", env))()
    local mock = assert(factory.connect({default_endpoint = "http://127.0.0.1:9236"}))
    local declared = false
    for _, tool in ipairs(mock:list_tools()) do
        if tool.name == "evaluate" then declared = tool.inputSchema.properties.timeout.default == 30 end
    end
    assert(declared, "evaluate timeout schema missing")
    for _, error_text in ipairs({"CDP 命令超时: Runtime.evaluate", "连接已关闭: timeout"}) do
        fake.evaluate = function(_, _, _, timeout) assert(timeout == 45); return nil, error_text end
        local response = mock:call_tool("evaluate", {id = "mock", expression = "1", timeout = 45})
        assert(response.content[1].text:find(error_text, 1, true) and not response.content[1].text:find("launch_chrome", 1, true))
    end
    fake.evaluate = function() return nil, "无法连接 localhost" end
    assert(mock:call_tool("evaluate", {id = "mock", expression = "1"}).content[1].text:find("launch_chrome", 1, true))
    print("PASS MCP timeout schema/forwarding and accurate launch hints")
    local endpoint = os.getenv("TEST_CDP_ENDPOINT") or "http://127.0.0.1:9236"
    local version, err = cdp.version(endpoint)
    if not version then print("SKIP headed Chrome endpoint unavailable: " .. tostring(err)); return true end
    assert(version.browser, "Chrome version missing")
    local page = assert(cdp.new_page(endpoint, "about:blank"))
    local ok, failure = pcall(function()
        local result, eval_err = cdp.evaluate(endpoint, page.id, "1 + 1")
        assert(result and result.value == 2, eval_err or "CDP evaluation failed")
        local targets, target_err = cdp.browser_command(endpoint, "Target.getTargets", json.object())
        assert(targets and type(targets.targetInfos) == "table", target_err or "CDP browser command failed")
        local attached, attach_err = cdp.browser_command(endpoint, "Target.attachToTarget", {
            targetId = page.id, flatten = true,
        })
        assert(attached and attached.sessionId, attach_err or "CDP attach failed")
        local attached_eval, attached_eval_err = cdp.browser_command(endpoint, "Runtime.evaluate", {
            expression = "6 * 7", returnByValue = true,
        }, attached.sessionId)
        assert(attached_eval and attached_eval.result and attached_eval.result.value == 42,
            attached_eval_err or "persistent flat session evaluation failed")
        local detached, detach_err = cdp.browser_command(endpoint, "Target.detachFromTarget", {}, attached.sessionId)
        assert(detached, detach_err or "persistent flat session detach failed")
        local stale, stale_err = cdp.browser_command(endpoint, "Runtime.evaluate", {
            expression = "1", returnByValue = true,
        }, attached.sessionId)
        assert(not stale and stale_err and stale_err:find("未知或已关闭的 CDP sessionId", 1, true),
            "detached flat session remained routable")
        print("PASS persistent flat session attach/evaluate/detach routing")
        print("PASS headed direct CDP version/new_page/evaluate/browser_command")
        local client = assert(require("mcp_client_chrome_devtools").connect({default_endpoint = endpoint}))
        local long = client:call_tool("evaluate", {id = page.id,
            expression = "new Promise(resolve => setTimeout(() => resolve('default-long'), 26000))"})
        assert(long and long.content[1].text:find("default-long", 1, true), "default evaluate must survive 25s idle")
        print("PASS default MCP evaluate survives 26s silent Promise")
        local extended = client:call_tool("evaluate", {id = page.id, timeout = 35,
            expression = "new Promise(resolve => setTimeout(() => resolve('extended-long'), 31000))"})
        assert(extended and extended.content[1].text:find("extended-long", 1, true), "explicit timeout must extend 30s deadline")
        print("PASS explicit MCP timeout allows 31s Promise")
        local timed = client:call_tool("evaluate", {id = page.id, timeout = 0.2,
            expression = "new Promise(resolve => setTimeout(() => resolve('late'), 1000))"})
        local message = timed and timed.content[1].text or ""
        assert(message:find("CDP 命令超时: Runtime.evaluate", 1, true) and not message:find("launch_chrome", 1, true), message)
        print("PASS command timeout does not suggest launching Chrome")
        local healthy = assert(cdp.evaluate(endpoint, page.id, "1 + 1"))
        assert(healthy.value == 2, "execution after timeout remains healthy")
        print("PASS execution after command timeout remains healthy")
    end)
    local closed, close_err = cdp.close_page(endpoint, page.id)
    assert(closed and closed.closed, close_err or "CDP page cleanup failed")
    if not ok then error(failure, 0) end
    print("PASS headed CDP temporary page cleanup")
    return true
end
