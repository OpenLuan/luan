-- ssl_ca.lua: process-wide SSL CA bundle management (builtin / append / replace).
-- Managed PEM files live under <documentRoot>/workspaces/.ssl/ so runtime/
-- rebuilds never wipe user-configured certificates.

local lfs = require "lfs"
local json = require "fan.json"
local openssl = require "openssl"
local config_utils = require "config_utils"

local M = {}

local MAX_PEM_BYTES = 2 * 1024 * 1024
local MAX_CERT_COUNT = 256
local VALID_MODES = {
    builtin = true,
    append = true,
    replace = true,
}

local overrides = {
    ssl_dir = nil,
    builtin_path = nil,
    read_config = nil,
    write_config = nil,
    set_http_cainfo = nil,
}

local state = {
    mode = "builtin",
    effective_mode = "builtin",
    effective_cainfo = nil,
    custom_present = false,
    custom_sha256 = nil,
    certs = json.array(),
    fallback_warning = nil,
}

local function sha256_hex(data)
    return openssl.digest.digest("sha256", data or "")
end

local function file_exists(path)
    return type(path) == "string" and path ~= "" and lfs.attributes(path, "mode") == "file"
end

local function read_file(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local content = f:read("*a")
    f:close()
    return content
end

local function ensure_dir(dir)
    if lfs.attributes(dir, "mode") == "directory" then return true end
    local parent = dir:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and lfs.attributes(parent, "mode") ~= "directory" then
        local ok, perr = ensure_dir(parent)
        if not ok then return nil, perr end
    end
    local ok, err = lfs.mkdir(dir)
    if not ok and lfs.attributes(dir, "mode") ~= "directory" then
        return nil, err or ("failed to create directory: " .. dir)
    end
    return true
end

local function atomic_write(path, content)
    local dir = path:match("^(.*)/[^/]+$")
    if dir and dir ~= "" then
        local ok, derr = ensure_dir(dir)
        if not ok then return nil, derr end
    end
    local tmp = path .. ".tmp." .. tostring(math.floor((os.time() or 0))) .. "." .. tostring(math.random(100000, 999999))
    local f, err = io.open(tmp, "wb")
    if not f then return nil, err end
    local wok, werr = f:write(content)
    f:close()
    if not wok then
        os.remove(tmp)
        return nil, werr
    end
    local rok, rerr = os.rename(tmp, path)
    if not rok then
        os.remove(tmp)
        return nil, rerr
    end
    return true
end

function M.ssl_dir()
    if overrides.ssl_dir then return overrides.ssl_dir end
    local root = documentRoot or ""
    if root ~= "" and root:sub(-1) ~= "/" then root = root .. "/" end
    return root .. "workspaces/.ssl"
end

function M.custom_pem_path()
    return M.ssl_dir() .. "/custom-ca.pem"
end

function M.builtin_cainfo_path()
    if overrides.builtin_path then return overrides.builtin_path end
    local base = WORKDIR or ""
    if base ~= "" and base:sub(-1) ~= "/" then base = base .. "/" end
    return base .. "cacert.pem"
end

local function read_global_config()
    if overrides.read_config then return overrides.read_config() end
    return config_utils.read_global_config()
end

local function write_global_config(cfg)
    if overrides.write_config then return overrides.write_config(cfg) end
    return config_utils.write_global_config(cfg)
end

local function apply_http_cainfo(path)
    if overrides.set_http_cainfo then
        overrides.set_http_cainfo(path)
        return
    end
    if not path or path == "" then return end
    local ok_http, http = pcall(require, "fan.http")
    if ok_http and type(http) == "table" and type(http.cainfo) == "function" then
        http.cainfo(path)
    end
end

local function cleanup_old_effective_bundles(keep_filename)
    local dir = M.ssl_dir()
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    for entry in lfs.dir(dir) do
        if entry ~= keep_filename and entry:match("^effective%-ca%-%x+%.pem$") then
            os.remove(dir .. "/" .. entry)
        end
    end
end

local function safe_x509_call(fn, ...)
    local ok, res = pcall(fn, ...)
    if ok and res ~= nil then return tostring(res) end
    return ""
end

local function summarize_cert(cert)
    local subject = safe_x509_call(function() return cert:subject():oneline() end)
    local issuer = safe_x509_call(function() return cert:issuer():oneline() end)
    local not_before = safe_x509_call(function() return cert:notbefore():toprint() end)
    local not_after = safe_x509_call(function() return cert:notafter():toprint() end)
    local serial = safe_x509_call(function() return cert:serial() end)
    return {
        subject = subject,
        issuer = issuer,
        not_before = not_before,
        not_after = not_after,
        serial = serial,
    }
end

--- Validate and normalize PEM certificate bundle.
-- Returns normalized_pem, certs_array (or nil, err).
function M.parse_pem_certificates(pem)
    if type(pem) ~= "string" then
        return nil, "PEM certificates must be a string"
    end
    if #pem > MAX_PEM_BYTES then
        return nil, "PEM certificates exceed maximum size (2 MB)"
    end
    local normalized = pem:gsub("\r\n", "\n"):gsub("\r", "\n")
    if normalized:find("%-%-%-%-%-BEGIN [^%-\n]*PRIVATE KEY%-%-%-%-%-") then
        return nil, "PEM input must not contain private keys"
    end

    -- Reject any non-certificate PEM blocks (e.g. CSR, PUBLIC KEY, ENCRYPTED).
    for label in normalized:gmatch("%-%-%-%-%-BEGIN ([^%-\n]+)%-%-%-%-%-") do
        if label ~= "CERTIFICATE" and label ~= "TRUSTED CERTIFICATE" and label ~= "X509 CERTIFICATE" then
            return nil, "Unsupported PEM block: " .. label
        end
    end

    local blocks = {}
    local certs = json.array()
    for block in normalized:gmatch("(%-%-%-%-%-BEGIN [^\n]*CERTIFICATE%-%-%-%-%-\n.-%-%-%-%-%-END [^\n]*CERTIFICATE%-%-%-%-%-)") do
        if #blocks >= MAX_CERT_COUNT then
            return nil, "Too many certificates (max " .. tostring(MAX_CERT_COUNT) .. ")"
        end
        local ok_read, cert = pcall(openssl.x509.read, block)
        if not ok_read or not cert then
            return nil, "Invalid X.509 certificate at index " .. tostring(#blocks + 1)
        end
        blocks[#blocks + 1] = block
        certs[#certs + 1] = summarize_cert(cert)
    end

    if #blocks == 0 then
        return nil, "No valid PEM certificates found (expected -----BEGIN CERTIFICATE-----)"
    end

    return table.concat(blocks, "\n") .. "\n", certs
end

local function normalize_mode(mode)
    if mode == nil or mode == "" then return "builtin" end
    if type(mode) ~= "string" or not VALID_MODES[mode] then
        return nil, "ssl_ca_mode must be builtin, append, or replace"
    end
    return mode
end

local function activate_bundle(mode, custom_pem, custom_certs)
    local builtin_path = M.builtin_cainfo_path()
    local builtin_exists = file_exists(builtin_path)

    state.mode = mode
    state.fallback_warning = nil

    if custom_pem and custom_pem ~= "" then
        state.custom_present = true
        state.custom_sha256 = sha256_hex(custom_pem)
        state.certs = custom_certs or json.array()
    else
        state.custom_present = false
        state.custom_sha256 = nil
        state.certs = json.array()
    end

    if mode == "builtin" then
        cleanup_old_effective_bundles(nil)
        state.effective_mode = "builtin"
        state.effective_cainfo = builtin_exists and builtin_path or nil
        if state.effective_cainfo then
            apply_http_cainfo(state.effective_cainfo)
        end
        return true
    end

    if not custom_pem or custom_pem == "" then
        return nil, "Custom CA certificates are required for " .. mode .. " mode"
    end

    local effective_content
    if mode == "replace" then
        effective_content = custom_pem
    else
        -- append mode: combine builtin Mozilla bundle with custom certificates
        if builtin_exists then
            local builtin_content, rerr = read_file(builtin_path)
            if not builtin_content then
                return nil, "Failed to read builtin cacert.pem: " .. tostring(rerr)
            end
            if #builtin_content > 0 and builtin_content:sub(-1) ~= "\n" then
                builtin_content = builtin_content .. "\n"
            end
            effective_content = builtin_content .. "\n" .. custom_pem
        else
            effective_content = custom_pem
        end
    end

    -- Include a content hash in the filename so luafan2's path-keyed SSL_CTX
    -- cache builds a fresh context immediately on certificate updates.
    local hash = sha256_hex(effective_content):sub(1, 12)
    local filename = "effective-ca-" .. hash .. ".pem"
    local effective_path = M.ssl_dir() .. "/" .. filename

    if not file_exists(effective_path) then
        local wok, werr = atomic_write(effective_path, effective_content)
        if not wok then
            return nil, "Failed to write effective CA bundle: " .. tostring(werr)
        end
    end
    cleanup_old_effective_bundles(filename)

    state.effective_mode = mode
    state.effective_cainfo = effective_path
    apply_http_cainfo(effective_path)
    return true
end

--- Initialize process-wide SSL CA state from persisted config + managed PEM.
-- Falls back safely to builtin cacert.pem if custom certificates are missing or corrupt.
function M.init()
    local cfg = read_global_config() or {}
    local mode = normalize_mode(cfg.ssl_ca_mode) or "builtin"
    local custom_path = M.custom_pem_path()
    local custom_pem, custom_certs = nil, json.array()

    if file_exists(custom_path) then
        local raw, rerr = read_file(custom_path)
        if raw and raw ~= "" then
            local parsed, certs = M.parse_pem_certificates(raw)
            if parsed then
                custom_pem = parsed
                custom_certs = certs
            else
                print("[ssl-ca] warning: ignoring corrupt custom-ca.pem: " .. tostring(certs))
            end
        else
            print("[ssl-ca] warning: failed to read custom-ca.pem: " .. tostring(rerr))
        end
    end

    if mode ~= "builtin" and not custom_pem then
        local warn = "Configured mode '" .. mode .. "' has no valid custom certificates; falling back to builtin cacert.pem"
        print("[ssl-ca] warning: " .. warn)
        activate_bundle("builtin", nil, json.array())
        state.mode = mode
        state.fallback_warning = warn
        return true, warn
    end

    local ok, err = activate_bundle(mode, custom_pem, custom_certs)
    if not ok then
        local warn = "Failed to activate mode '" .. mode .. "' (" .. tostring(err) .. "); falling back to builtin cacert.pem"
        print("[ssl-ca] warning: " .. warn)
        activate_bundle("builtin", custom_pem, custom_certs)
        state.mode = mode
        state.fallback_warning = warn
        return true, warn
    end
    return true
end

--- Save SSL CA mode and optional custom PEM certificates, then hot-apply.
-- @param mode  "builtin" | "append" | "replace"
-- @param pem   optional PEM string; nil keeps existing custom-ca.pem; "" clears it
function M.save(mode, pem)
    local norm_mode, merr = normalize_mode(mode)
    if not norm_mode then return nil, merr end

    local custom_path = M.custom_pem_path()
    local new_pem, new_certs = nil, json.array()
    local write_custom = false
    local remove_custom = false

    if pem ~= nil then
        if type(pem) ~= "string" then
            return nil, "pem must be a string"
        end
        local trimmed = pem:match("^%s*(.-)%s*$") or ""
        if trimmed == "" then
            if norm_mode ~= "builtin" then
                return nil, "Custom CA certificates are required for " .. norm_mode .. " mode"
            end
            remove_custom = true
        else
            local parsed, certs_or_err = M.parse_pem_certificates(trimmed)
            if not parsed then return nil, certs_or_err end
            new_pem = parsed
            new_certs = certs_or_err
            write_custom = true
        end
    else
        -- Keep existing custom-ca.pem if present
        if file_exists(custom_path) then
            local raw = read_file(custom_path)
            if raw and raw ~= "" then
                local parsed, certs = M.parse_pem_certificates(raw)
                if parsed then
                    new_pem = parsed
                    new_certs = certs
                end
            end
        end
        if norm_mode ~= "builtin" and not new_pem then
            return nil, "Custom CA certificates are required for " .. norm_mode .. " mode"
        end
    end

    if write_custom then
        local wok, werr = atomic_write(custom_path, new_pem)
        if not wok then return nil, "Failed to save custom CA file: " .. tostring(werr) end
    elseif remove_custom and file_exists(custom_path) then
        os.remove(custom_path)
    end

    local aok, aerr = activate_bundle(norm_mode, new_pem, new_certs)
    if not aok then return nil, aerr end

    local cfg = read_global_config() or {}
    cfg.ssl_ca_mode = norm_mode == "builtin" and nil or norm_mode
    local cok, cerr = write_global_config(cfg)
    if not cok then return nil, cerr or "Failed to persist global config" end

    return M.get_status(true)
end

--- Reset to builtin CA bundle and remove managed custom CA files.
function M.clear()
    local custom_path = M.custom_pem_path()
    if file_exists(custom_path) then
        os.remove(custom_path)
    end
    activate_bundle("builtin", nil, json.array())
    local cfg = read_global_config() or {}
    cfg.ssl_ca_mode = nil
    local cok, cerr = write_global_config(cfg)
    if not cok then return nil, cerr or "Failed to persist global config" end
    return M.get_status(true)
end

--- Return the currently effective CA bundle path (custom/merged or builtin).
function M.get_effective_cainfo()
    if state.effective_cainfo and file_exists(state.effective_cainfo) then
        return state.effective_cainfo
    end
    local builtin_path = M.builtin_cainfo_path()
    if file_exists(builtin_path) then
        return builtin_path
    end
    return nil
end

--- Return environment variables for Bash/Git child processes when custom CA is active.
function M.bash_env()
    if state.effective_mode == "builtin" then return nil end
    local path = M.get_effective_cainfo()
    if not path then return nil end
    return {
        SSL_CERT_FILE = path,
        CURL_CA_BUNDLE = path,
        GIT_SSL_CAINFO = path,
        REQUESTS_CA_BUNDLE = path,
    }
end

--- Return status object for Settings -> Sandbox API.
function M.get_status(include_pem)
    local builtin_path = M.builtin_cainfo_path()
    local res = {
        mode = state.mode,
        effective_mode = state.effective_mode,
        builtin_available = file_exists(builtin_path),
        custom_configured = state.custom_present == true,
        custom_cert_count = #(state.certs or {}),
        custom_sha256 = state.custom_sha256 or "",
        certificates = state.certs or json.array(),
        fallback_warning = state.fallback_warning or "",
    }
    if include_pem then
        if state.custom_present and file_exists(M.custom_pem_path()) then
            res.pem = read_file(M.custom_pem_path()) or ""
        else
            res.pem = ""
        end
    end
    return res
end

--- Test helper to override paths/hooks without touching live workspace files.
function M._configure_for_test(opts)
    opts = opts or {}
    overrides.ssl_dir = opts.ssl_dir
    overrides.builtin_path = opts.builtin_path
    overrides.read_config = opts.read_config
    overrides.write_config = opts.write_config
    overrides.set_http_cainfo = opts.set_http_cainfo
    state = {
        mode = "builtin",
        effective_mode = "builtin",
        effective_cainfo = nil,
        custom_present = false,
        custom_sha256 = nil,
        certs = json.array(),
        fallback_warning = nil,
    }
end

return M
