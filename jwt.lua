local json = require "fan.json"
local hmac = require("openssl").hmac
local base64 = require "base64"

local function base64url_encode(s)
    local b = base64.encode(s)
    return b:gsub("+", "-"):gsub("/", "_"):gsub("=+$", "")
end

local function base64url_decode(s)
    s = s:gsub("-", "+"):gsub("_", "/")
    local pad = (4 - #s % 4) % 4
    s = s .. ("="):rep(pad)
    return base64.decode(s)
end

local M = {}

function M.sign(payload, secret)
    local header = base64url_encode(json.encode({alg = "HS256", typ = "JWT"}))
    local body = base64url_encode(json.encode(payload))
    local signing_input = header .. "." .. body
    local sig_bytes = hmac.hmac("sha256", signing_input, secret, true)
    return signing_input .. "." .. base64url_encode(sig_bytes)
end

function M.verify(token, secret)
    if type(token) ~= "string" then return nil end
    local header_b64, body_b64, sig_b64 = token:match("^([^.]+)%.([^.]+)%.([^.]+)$")
    if not header_b64 then return nil end

    local signing_input = header_b64 .. "." .. body_b64
    local expected_bytes = hmac.hmac("sha256", signing_input, secret, true)
    local actual_bytes = base64url_decode(sig_b64)
    if actual_bytes ~= expected_bytes then return nil end

    local ok, payload = pcall(json.decode, base64url_decode(body_b64))
    if not ok or type(payload) ~= "table" then return nil end
    if payload.exp and tonumber(payload.exp) and os.time() >= tonumber(payload.exp) then
        return nil
    end
    return payload
end

return M
