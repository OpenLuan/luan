-- test_ssl_ca.lua: unit tests for process-wide SSL CA bundle management,
-- curlimp cainfo forwarding, Bash env injection, and browser-only write guard.

local lfs = require "lfs"
local json = require "fan.json"

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local c = f:read("*a")
    f:close()
    return c
end

local function write_file(path, content)
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
end

local function rm_rf(dir)
    if lfs.attributes(dir, "mode") ~= "directory" then
        os.remove(dir)
        return
    end
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local p = dir .. "/" .. entry
            if lfs.attributes(p, "mode") == "directory" then
                rm_rf(p)
            else
                os.remove(p)
            end
        end
    end
    lfs.rmdir(dir)
end

local function extract_sample_certs()
    local candidates = {
        (WORKDIR or "") .. "cacert.pem",
        "../runtime/cacert.pem",
        "runtime/cacert.pem",
    }
    local raw = nil
    for _, path in ipairs(candidates) do
        raw = read_file(path)
        if raw and #raw > 0 then break end
    end
    assert(raw and #raw > 0, "cacert.pem fixture not found")
    local list = {}
    for block in raw:gmatch("(%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-\r?\n.-%-%-%-%-%-END CERTIFICATE%-%-%-%-%-)") do
        list[#list + 1] = block:gsub("\r\n", "\n")
        if #list >= 3 then break end
    end
    assert(#list >= 3, "expected at least 3 certificates in cacert.pem")
    return list[1], list[2], list[3]
end

return function()
    local failures = 0
    local function check(name, cond, detail)
        if cond then
            print("PASS " .. name)
        else
            failures = failures + 1
            print("FAIL " .. name .. (detail ~= nil and (" :: " .. tostring(detail)) or ""))
        end
    end

    local cert1, cert2, cert3 = extract_sample_certs()
    local ssl_ca = require "ssl_ca"

    local tmp_root = "/tmp/luan-test-ssl-ca-" .. tostring(os.time()) .. "-" .. tostring(math.random(10000, 99999))
    local ssl_dir = tmp_root .. "/.ssl"
    local builtin_path = tmp_root .. "/builtin-cacert.pem"
    assert(lfs.mkdir(tmp_root))
    write_file(builtin_path, cert3 .. "\n")

    local persisted_cfg = {}
    local applied_cainfo = {}
    ssl_ca._configure_for_test({
        ssl_dir = ssl_dir,
        builtin_path = builtin_path,
        read_config = function() return persisted_cfg end,
        write_config = function(cfg) persisted_cfg = cfg; return true end,
        set_http_cainfo = function(path) applied_cainfo[#applied_cainfo + 1] = path end,
    })

    -- 1. PEM validation
    local norm_one, certs_one = ssl_ca.parse_pem_certificates(cert1)
    check("parse_pem accepts valid single certificate",
        type(norm_one) == "string" and type(certs_one) == "table" and #certs_one == 1
            and type(certs_one[1].subject) == "string" and certs_one[1].subject ~= "")

    local norm_two, certs_two = ssl_ca.parse_pem_certificates("# comment\n" .. cert1 .. "\r\n\r\n" .. cert2)
    check("parse_pem accepts multiple certificates and normalizes CRLF",
        type(norm_two) == "string" and not norm_two:find("\r", 1, true)
            and type(certs_two) == "table" and #certs_two == 2)

    local ok_priv, err_priv = ssl_ca.parse_pem_certificates(
        "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n" .. cert1)
    check("parse_pem rejects private keys",
        ok_priv == nil and tostring(err_priv):find("private key", 1, true) ~= nil, err_priv)

    local ok_bad, err_bad = ssl_ca.parse_pem_certificates(
        "-----BEGIN CERTIFICATE-----\nNOT_VALID_BASE64\n-----END CERTIFICATE-----")
    check("parse_pem rejects corrupt certificate",
        ok_bad == nil and tostring(err_bad):find("Invalid X.509", 1, true) ~= nil, err_bad)

    local ok_pub, err_pub = ssl_ca.parse_pem_certificates(
        "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----")
    check("parse_pem rejects unsupported PEM block",
        ok_pub == nil and tostring(err_pub):find("Unsupported PEM block", 1, true) ~= nil, err_pub)

    local ok_empty, err_empty = ssl_ca.parse_pem_certificates("   \n  ")
    check("parse_pem rejects empty input", ok_empty == nil, err_empty)

    -- 2. Mode transitions, bundle synthesis, hashed filename, Bash env
    ssl_ca.init()
    check("init defaults to builtin",
        ssl_ca.get_effective_cainfo() == builtin_path and ssl_ca.bash_env() == nil)

    local no_cert_status, no_cert_err = ssl_ca.save("append", "")
    check("append mode without certificates is rejected",
        no_cert_status == nil and tostring(no_cert_err):find("required", 1, true) ~= nil, no_cert_err)

    local append_status, append_err = ssl_ca.save("append", cert1)
    check("append mode saves and activates merged bundle",
        append_status ~= nil and append_err == nil
            and append_status.mode == "append"
            and append_status.effective_mode == "append"
            and append_status.custom_cert_count == 1
            and persisted_cfg.ssl_ca_mode == "append", append_err)

    local append_path = ssl_ca.get_effective_cainfo()
    local append_content = read_file(append_path) or ""
    check("append effective bundle contains both builtin and custom cert",
        append_path ~= builtin_path
            and append_path:match("effective%-ca%-%x+%.pem$") ~= nil
            and append_content:find(cert3, 1, true) ~= nil
            and append_content:find(cert1, 1, true) ~= nil, append_path)

    local bash_env = ssl_ca.bash_env()
    check("bash_env injects standard CA env vars when active",
        bash_env ~= nil
            and bash_env.SSL_CERT_FILE == append_path
            and bash_env.CURL_CA_BUNDLE == append_path
            and bash_env.GIT_SSL_CAINFO == append_path
            and bash_env.REQUESTS_CA_BUNDLE == append_path)

    local replace_status, replace_err = ssl_ca.save("replace", cert1 .. "\n" .. cert2)
    local replace_path = ssl_ca.get_effective_cainfo()
    local replace_content = read_file(replace_path) or ""
    check("replace mode uses only custom certificates and rotates hashed filename",
        replace_status ~= nil and replace_err == nil
            and replace_status.effective_mode == "replace"
            and replace_status.custom_cert_count == 2
            and replace_path ~= append_path
            and lfs.attributes(append_path, "mode") == nil
            and replace_content:find(cert1, 1, true) ~= nil
            and replace_content:find(cert2, 1, true) ~= nil
            and replace_content:find(cert3, 1, true) == nil, replace_path)

    -- Switch back to builtin while keeping saved custom certs
    local back_status, back_err = ssl_ca.save("builtin", nil)
    check("switching to builtin keeps saved custom certs and clears bash_env",
        back_status ~= nil and back_err == nil
            and back_status.mode == "builtin"
            and back_status.custom_configured == true
            and back_status.custom_cert_count == 2
            and ssl_ca.get_effective_cainfo() == builtin_path
            and ssl_ca.bash_env() == nil, back_err)

    -- 3. Startup fallback if custom-ca.pem is missing/corrupt
    persisted_cfg.ssl_ca_mode = "replace"
    os.remove(ssl_ca.custom_pem_path())
    local _, init_warn = ssl_ca.init()
    local fallback_status = ssl_ca.get_status(false)
    check("init falls back safely to builtin when custom-ca.pem is missing",
        type(init_warn) == "string" and init_warn ~= ""
            and fallback_status.effective_mode == "builtin"
            and ssl_ca.get_effective_cainfo() == builtin_path
            and fallback_status.fallback_warning ~= "")

    -- 4. curlimp_facade default cainfo forwarding
    local saved_curlimp = package.loaded["curlimp"]
    local saved_facade = package.loaded["curlimp_facade"]
    local captured_ci = nil
    package.loaded["curlimp"] = {
        request = function(args)
            captured_ci = args
            return {status = 200, body = "ok"}
        end,
    }
    package.loaded["curlimp_facade"] = nil
    local curlimp_facade = require "curlimp_facade"
    ssl_ca.save("replace", cert1)
    local active_path = ssl_ca.get_effective_cainfo()
    local input_args = {url = "https://example.invalid"}
    curlimp_facade.request(input_args)
    check("curlimp_facade injects effective cainfo without mutating caller table",
        captured_ci ~= nil and captured_ci.cainfo == active_path and input_args.cainfo == nil)
    curlimp_facade.request({url = "https://example.invalid", cainfo = "/explicit/ca.pem"})
    check("curlimp_facade preserves explicit caller cainfo",
        captured_ci ~= nil and captured_ci.cainfo == "/explicit/ca.pem")
    package.loaded["curlimp"] = saved_curlimp
    package.loaded["curlimp_facade"] = saved_facade

    -- 5. Clear resets files and config
    local clear_status = ssl_ca.clear()
    check("clear removes custom-ca.pem and resets to builtin",
        clear_status ~= nil
            and clear_status.mode == "builtin"
            and clear_status.custom_configured == false
            and lfs.attributes(ssl_ca.custom_pem_path(), "mode") == nil
            and persisted_cfg.ssl_ca_mode == nil)

    -- 6. API path mapping and browser-only write guard (API token must get 403)
    local api_helpers = require "api_helpers"
    local parsed_resource = api_helpers.parse_api_path("/_api/config/ssl-ca")
    check("api_helpers maps /_api/config/ssl-ca to config_ssl_ca",
        parsed_resource == "config_ssl_ca", parsed_resource)

    local Auth = require "api_auth"
    local api_config = require "api_config"
    local old_get_user = Auth.get_current_user

    local function make_req(body)
        return {
            method = "PUT",
            headers = {["content-type"] = "application/json"},
            body = body and json.encode(body) or "",
        }
    end
    local function make_resp()
        local out = {status = nil, body = nil}
        function out:addheader() end
        function out:reply(status, _, body)
            self.status = status
            self.body = body
        end
        return out
    end

    -- Root API token (even with full scopes) must be blocked from PUT and DELETE
    Auth.get_current_user = function()
        return {
            id = 1,
            username = "root",
            role = "root",
            _api_token = true,
            _api_permissions = {api = true, scopes = {"providers:read", "providers:write"}},
        }
    end
    local r_tok_put = make_resp()
    api_config.put_ssl_ca(make_req({mode = "append", pem = cert1}), r_tok_put)
    check("root API token cannot PUT /_api/config/ssl-ca (403)",
        r_tok_put.status == 403 and tostring(r_tok_put.body):find("browser login", 1, true) ~= nil,
        tostring(r_tok_put.status) .. ":" .. tostring(r_tok_put.body))

    local r_tok_del = make_resp()
    api_config.delete_ssl_ca(make_req(nil), r_tok_del)
    check("root API token cannot DELETE /_api/config/ssl-ca (403)",
        r_tok_del.status == 403 and tostring(r_tok_del.body):find("browser login", 1, true) ~= nil,
        tostring(r_tok_del.status) .. ":" .. tostring(r_tok_del.body))

    -- Non-root browser user must also be blocked (403)
    Auth.get_current_user = function()
        return {id = 2, username = "alice", role = "user"}
    end
    local r_user_put = make_resp()
    api_config.put_ssl_ca(make_req({mode = "append", pem = cert1}), r_user_put)
    check("non-root user cannot PUT /_api/config/ssl-ca (403)", r_user_put.status == 403, r_user_put.status)

    -- Root browser session succeeds
    Auth.get_current_user = function()
        return {id = 1, username = "root", role = "root"}
    end
    local r_root_put = make_resp()
    api_config.put_ssl_ca(make_req({mode = "append", pem = cert1}), r_root_put)
    check("root browser session can PUT /_api/config/ssl-ca (200)",
        r_root_put.status == 200 and tostring(r_root_put.body):find('"mode":"append"', 1, true) ~= nil,
        tostring(r_root_put.status) .. ":" .. tostring(r_root_put.body))

    local r_root_get = make_resp()
    api_config.get_ssl_ca(make_req(nil), r_root_get)
    check("root can GET /_api/config/ssl-ca (200)",
        r_root_get.status == 200 and tostring(r_root_get.body):find('"custom_cert_count":1', 1, true) ~= nil,
        tostring(r_root_get.status) .. ":" .. tostring(r_root_get.body))

    local r_root_del = make_resp()
    api_config.delete_ssl_ca(make_req(nil), r_root_del)
    check("root browser session can DELETE /_api/config/ssl-ca (200)",
        r_root_del.status == 200 and tostring(r_root_del.body):find('"mode":"builtin"', 1, true) ~= nil,
        tostring(r_root_del.status) .. ":" .. tostring(r_root_del.body))

    -- Generic PUT /_api/config rejects ssl_ca_mode
    local r_generic = make_resp()
    api_config.put_config(make_req({ssl_ca_mode = "replace"}), r_generic)
    check("generic PUT /_api/config rejects ssl_ca_mode (400)",
        r_generic.status == 400 and tostring(r_generic.body):find("/_api/config/ssl-ca", 1, true) ~= nil,
        tostring(r_generic.status) .. ":" .. tostring(r_generic.body))

    Auth.get_current_user = old_get_user
    ssl_ca._configure_for_test({})
    rm_rf(tmp_root)

    if failures > 0 then
        error("ssl_ca checks failed: " .. tostring(failures))
    end
    return true
end
