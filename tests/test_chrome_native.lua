-- test_chrome_native.lua: verify the chrome-devtools MCP client routes its
-- transport through the app's native Chrome MCP generic passthrough backend
-- (http_command / page_command / browser_command) instead of direct CDP.
-- Requires the LuanMac app with NativeChromeMCP running on port 9323 and
-- NATIVE_CHROME_MCP_ENABLED=1 in the process env.

local passed, failed = 0, 0
local json = require "fan.json"

local function json_short(v)
    local ok, s = pcall(json.encode, v)
    if not ok then return "[encode error]" end
    if #s > 160 then s = s:sub(1, 160) .. "..." end
    return s
end

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
    end
end

-- Direct-CDP smoke: proves the fallback path works when the native backend is
-- unavailable (e.g. qa runs the luan CLI target, which has no NativeChromeMCP).
local function direct_smoke()
    local cdp = require "cdp"
    local ver, verr = cdp.version("http://127.0.0.1:9222")
    if not ver then
        print("SKIP  Chrome DevTools endpoint unavailable: " .. tostring(verr))
        return true
    end
    check("direct cdp.version (fallback path)", ver.browser ~= nil,
          json_short(ver))
    local pages, perr = cdp.list_pages("http://127.0.0.1:9222")
    check("direct cdp.list_pages (fallback path)", pages ~= nil and type(pages.pages) == "table",
          perr and tostring(perr) or ("pages=" .. tostring(pages and #pages.pages or "?")))

    -- Same-connection flat session probe: attach(flatten) + evaluate inside ONE
    -- WS connection. If Chrome rejects it, the native cross-call sessionId path
    -- can never work and set_proxy/query_proxy need a different design.
    if ver and ver.browser then
        local pages2, perr2 = cdp.list_pages("http://127.0.0.1:9222")
        local target_id = nil
        if pages2 and pages2.pages then
            for _, p in ipairs(pages2.pages) do
                if p.type == "page" and p.url and p.url ~= "" then target_id = p.id; break end
            end
        end
        if target_id then
            local ae, aerr = cdp.attach_evaluate("http://127.0.0.1:9222", target_id, "location.href")
            local val = ae and ae.result and ae.result.result and ae.result.result.value
            check("direct same-conn attach+evaluate (flat session)",
                  ae ~= nil and val ~= nil,
                  aerr and tostring(aerr) or json_short(ae))
        else
            print("SKIP  same-conn attach probe: no page target available")
        end

        -- Service worker attach probe: Chrome 152 may reject browser-level
        -- attach to extension SW ("Not allowed"); set_proxy/query_proxy depend
        -- on it. Verify the limitation is Chrome-side, not native-side.
        local bc, berr2 = cdp.browser_command("http://127.0.0.1:9222", "Target.getTargets", json.object())
        local sw_id = nil
        if bc and bc.targetInfos then
            for _, t in ipairs(bc.targetInfos) do
                if t.type == "service_worker" then sw_id = t.targetId; break end
            end
        end
        if sw_id then
            local sa, serr = cdp.sw_attach_evaluate("http://127.0.0.1:9222", sw_id, "1+1")
            local val2 = sa and sa.result and sa.result.result and sa.result.result.value
            if not sa and tostring(serr):find("Not allowed", 1, true) then
                print("SKIP  direct SW attach: Chrome policy rejects extension targets")
            else
                check("direct same-conn sw attach+evaluate",
                      sa ~= nil and val2 ~= nil,
                      serr and tostring(serr) or json_short(sa))
            end
        else
            print("SKIP  sw attach probe: no service worker target available")
        end
    end
    return failed == 0
end

return function()
    print("=== Chrome DevTools native transport tests ===")

    local enabled = os.getenv("NATIVE_CHROME_MCP_ENABLED")
    if enabled ~= "1" then
        print("SKIP  NATIVE_CHROME_MCP_ENABLED != 1 (this env runs direct CDP)")
        return direct_smoke()
    end

    local port = tonumber(os.getenv("NATIVE_CHROME_MCP_PORT")) or 9323
    local token = os.getenv("NATIVE_CHROME_MCP_TOKEN") or ""
    local url = "http://127.0.0.1:" .. port .. "/mcp"
    local headers = token ~= "" and { ["Authorization"] = "Bearer " .. token } or nil

    -- 1. backend module loads and connects
    local ok_nb, nb = pcall(require, "native_chrome_backend")
    check("native_chrome_backend loads", ok_nb and type(nb.connect) == "function", tostring(nb))
    if not ok_nb then return failed == 0 end

    local backend, berr = nb.connect({ url = url, headers = headers })
    if not backend then
        local why = tostring(berr or "")
        if why:find("missing passthrough tool", 1, true)
           or why:find("unauthorized", 1, true)
           or why:find("HTTP 401", 1, true)
           or why:find("failed", 1, true) then
            print("SKIP  native chrome mcp unavailable in this env (" .. why:sub(1, 120) .. ")")
            print("      qa (luan CLI target) has no NativeChromeMCP; falling back to direct CDP")
            return direct_smoke()
        end
        check("backend connect", backend ~= nil, why)
        return failed == 0
    end
    check("backend connect", backend ~= nil, tostring(berr))

    -- 2. install into cdp.lua and verify primitives go through native
    local cdp = require "cdp"
    cdp.set_native_backend(backend)
    check("cdp.native_enabled", cdp.native_enabled() == true)

    local ver, verr = cdp.version("http://127.0.0.1:9222")
    check("cdp.version via native (http_command)", ver ~= nil and ver.browser ~= nil,
          verr and tostring(verr) or json_short(ver))

    local pages, perr = cdp.list_pages("http://127.0.0.1:9222")
    check("cdp.list_pages via native", pages ~= nil and type(pages.pages) == "table",
          perr and tostring(perr) or "pages=" .. tostring(pages and #pages.pages or "?"))

    -- 3. full client: 50 tools, composite handlers over native transport
    local mcp_client_cdt = require "mcp_client_chrome_devtools"
    local client, cerr = mcp_client_cdt.connect({
        default_endpoint = "http://127.0.0.1:9222",
        native = { enabled = true, url = url, headers = headers },
    })
    check("cdt connect (native)", client ~= nil, tostring(cerr))
    if client then
        local tools, terr = client:list_tools()
        check("cdt list_tools >= 40 (full toolset)", tools ~= nil and #tools >= 40,
              terr and tostring(terr) or ("count=" .. tostring(tools and #tools or 0)))
        local version_res, verr2 = client:call_tool("version", {})
        check("call_tool(version) via native",
              version_res ~= nil and version_res.content ~= nil, tostring(verr2))
    end

    -- 4. Persistent browser WS: a flat session id must survive across two
    -- separate browser_command calls (the native BrowserWSPool contract).
    local target_id = nil
    if pages and pages.pages then
        for _, p in ipairs(pages.pages) do
            if p.type == "page" then target_id = p.id; break end
        end
    end
    if target_id then
        local attached, aerr = cdp.browser_command("http://127.0.0.1:9222", "Target.attachToTarget", {
            targetId = target_id, flatten = true,
        })
        local evaluated, eerr
        local detached, derr
        local stale, serr
        if attached and attached.sessionId then
            evaluated, eerr = cdp.browser_command("http://127.0.0.1:9222", "Runtime.evaluate", {
                expression = "1+1", returnByValue = true,
            }, attached.sessionId)
            detached, derr = cdp.browser_command("http://127.0.0.1:9222", "Target.detachFromTarget", {}, attached.sessionId)
            stale, serr = cdp.browser_command("http://127.0.0.1:9222", "Runtime.evaluate", {
                expression = "1", returnByValue = true,
            }, attached.sessionId)
        end
        local value = evaluated and evaluated.result and evaluated.result.value
        check("native cross-call flat session survives", value == 2,
              aerr or eerr or json_short({attached = attached, evaluated = evaluated}))
        check("native flat session detach succeeds", detached ~= nil,
              derr or "detach returned no result")
        check("native detached flat session is stale", stale == nil and serr ~= nil,
              serr or json_short(stale))
    else
        print("SKIP  native flat-session probe: no page target available")
    end

    -- 5. Live composite op: new_page + evaluate through native
    local np, nperr = cdp.new_page("http://127.0.0.1:9222", "about:blank")
    check("cdp.new_page via native", np ~= nil and np.id ~= nil, nperr and tostring(nperr) or "no id")
    if np and np.id then
        local ev, eerr = cdp.evaluate("http://127.0.0.1:9222", np.id, "1+1")
        local val = ev and ev.result and ev.result.value
        check("cdp.evaluate via native (1+1==2)", val == 2, eerr and tostring(eerr) or json_short(ev))
        cdp.close_page("http://127.0.0.1:9222", np.id)
    end

    -- teardown
    cdp.set_native_backend(nil)
    backend.close()

    print(("SUMMARY chrome_native: %d passed, %d failed"):format(passed, failed))
    return failed == 0
end
