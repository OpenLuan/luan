#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

# Login to get token
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

echo "=== OpenSSL Module Tests ==="

# Setup: create a test site
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"OpenSSL Test","slug":"openssl_test"}' "$BASE_URL/_api/sites"

upload_handler() {
    local path="$1"
    local code="$2"
    curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
        -H "Cookie: luan_token=$TOKEN" \
        -d "{\"path\":\"$path\",\"content\":$(echo "$code" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
        "$BASE_URL/_api/sites/openssl_test/files"
}

get_handler() {
    curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/openssl_test/$1"
}

# --- openssl.hex ---
echo ""
echo "-- openssl.hex --"

HEX_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local raw = "\x01\x02\x03\xff"
  local hex = openssl.hex(raw)
  local back = openssl.hex(hex, false)
  return {
    hex = hex,
    hex_correct = (hex == "010203ff"),
    roundtrip = (back == raw),
    decode_len = #back
  }
end'
upload_handler "handle/hex.lua" "$HEX_HANDLER"
wait_for_status "$BASE_URL/openssl_test/hex" "200" -H "Cookie: luan_token=$TOKEN"

hex_resp=$(get_handler "hex")
if echo "$hex_resp" | grep -q '"hex_correct":true' && echo "$hex_resp" | grep -q '"roundtrip":true'; then
    pass "openssl.hex encode/decode roundtrip"
else
    fail "openssl.hex encode/decode roundtrip" "$hex_resp"
fi

# --- openssl.base64 ---
echo ""
echo "-- openssl.base64 --"

B64_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local raw = "hello world"
  local encoded = openssl.base64(raw)
  local decoded = openssl.base64(encoded, false)
  local long = string.rep("A", 200)
  local long_enc = openssl.base64(long)
  return {
    encoded = encoded,
    encoded_correct = (encoded == "aGVsbG8gd29ybGQ="),
    roundtrip = (decoded == raw),
    no_newlines = (long_enc:find("\n") == nil)
  }
end'
upload_handler "handle/b64.lua" "$B64_HANDLER"
wait_for_status "$BASE_URL/openssl_test/b64" "200" -H "Cookie: luan_token=$TOKEN"

b64_resp=$(get_handler "b64")
if echo "$b64_resp" | grep -q '"encoded_correct":true' && echo "$b64_resp" | grep -q '"roundtrip":true' && echo "$b64_resp" | grep -q '"no_newlines":true'; then
    pass "openssl.base64 encode/decode, no linebreaks"
else
    fail "openssl.base64 encode/decode, no linebreaks" "$b64_resp"
fi

# --- openssl.random ---
echo ""
echo "-- openssl.random --"

RANDOM_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local r1 = openssl.random(16)
  local r2 = openssl.random(16)
  return {
    len = #r1,
    is_string = (type(r1) == "string"),
    not_same = (r1 ~= r2)
  }
end'
upload_handler "handle/rng.lua" "$RANDOM_HANDLER"
wait_for_status "$BASE_URL/openssl_test/rng" "200" -H "Cookie: luan_token=$TOKEN"

rng_resp=$(get_handler "rng")
if echo "$rng_resp" | grep -q '"len":16' && echo "$rng_resp" | grep -q '"not_same":true'; then
    pass "openssl.random generates 16 unique bytes"
else
    fail "openssl.random generates 16 unique bytes" "$rng_resp"
fi

# --- openssl.digest ---
echo ""
echo "-- openssl.digest --"

DIGEST_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local d = openssl.digest.new("sha256")
  d:update("hello")
  local hex = d:final()

  d:reset()
  d:update("hello")
  local raw = d:final(true)

  local oneshot = openssl.digest.digest("sha256", "hello")

  local expected = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
  return {
    hex_len = #hex,
    hex_correct = (hex == expected),
    raw_len = #raw,
    raw_to_hex = (openssl.hex(raw) == hex),
    oneshot_match = (oneshot == hex),
    sha1_len = #openssl.digest.digest("sha1", "test"),
    md5_len = #openssl.digest.digest("md5", "test")
  }
end'
upload_handler "handle/digest.lua" "$DIGEST_HANDLER"
wait_for_status "$BASE_URL/openssl_test/digest" "200" -H "Cookie: luan_token=$TOKEN"

digest_resp=$(get_handler "digest")
if echo "$digest_resp" | grep -q '"hex_len":64' && echo "$digest_resp" | grep -q '"hex_correct":true' && echo "$digest_resp" | grep -q '"raw_len":32' && echo "$digest_resp" | grep -q '"oneshot_match":true'; then
    pass "openssl.digest sha256 hex/raw/oneshot"
else
    fail "openssl.digest sha256 hex/raw/oneshot" "$digest_resp"
fi

if echo "$digest_resp" | grep -q '"sha1_len":40' && echo "$digest_resp" | grep -q '"md5_len":32'; then
    pass "openssl.digest sha1 and md5 output lengths"
else
    fail "openssl.digest sha1 and md5 output lengths" "$digest_resp"
fi

# --- openssl.hmac ---
echo ""
echo "-- openssl.hmac --"

HMAC_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local h = openssl.hmac.new("sha256", "secret")
  h:update("hello")
  local hex = h:final()

  local h2 = openssl.hmac.new("sha256", "secret")
  h2:update("hello")
  local raw = h2:final(true)

  local oneshot = openssl.hmac.hmac("sha256", "hello", "secret")

  return {
    hex_len = #hex,
    raw_len = #raw,
    raw_to_hex = (openssl.hex(raw) == hex),
    oneshot_match = (oneshot == hex),
    different_key = (openssl.hmac.hmac("sha256", "hello", "other") ~= hex)
  }
end'
upload_handler "handle/hmac.lua" "$HMAC_HANDLER"
wait_for_status "$BASE_URL/openssl_test/hmac" "200" -H "Cookie: luan_token=$TOKEN"

hmac_resp=$(get_handler "hmac")
if echo "$hmac_resp" | grep -q '"hex_len":64' && echo "$hmac_resp" | grep -q '"raw_len":32' && echo "$hmac_resp" | grep -q '"oneshot_match":true' && echo "$hmac_resp" | grep -q '"different_key":true'; then
    pass "openssl.hmac new/final/oneshot"
else
    fail "openssl.hmac new/final/oneshot" "$hmac_resp"
fi

# --- openssl.cipher ---
echo ""
echo "-- openssl.cipher --"

CIPHER_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local key = openssl.random(32)
  local iv = openssl.random(16)
  local data = "hello cipher world!"

  local encrypted = openssl.cipher.encrypt("aes-256-cbc", data, key, iv)
  local decrypted = openssl.cipher.decrypt("aes-256-cbc", encrypted, key, iv)

  local c1 = openssl.cipher.encrypt_new("aes-256-cbc", key, iv)
  local p1 = c1:update(data)
  local p2 = c1:final()
  local stream_enc = p1 .. p2

  local c2 = openssl.cipher.decrypt_new("aes-256-cbc", key, iv)
  local stream_dec = c2:update(stream_enc) .. c2:final()

  local key128 = openssl.random(16)
  local enc128 = openssl.cipher.encrypt("aes-128-cbc", data, key128, iv)
  local dec128 = openssl.cipher.decrypt("aes-128-cbc", enc128, key128, iv)

  return {
    oneshot_ok = (decrypted == data),
    stream_ok = (stream_dec == data),
    both_match = (encrypted == stream_enc),
    aes128_ok = (dec128 == data),
    enc_is_binary = (#encrypted > #data)
  }
end'
upload_handler "handle/cipher.lua" "$CIPHER_HANDLER"
wait_for_status "$BASE_URL/openssl_test/cipher" "200" -H "Cookie: luan_token=$TOKEN"

cipher_resp=$(get_handler "cipher")
if echo "$cipher_resp" | grep -q '"oneshot_ok":true' && echo "$cipher_resp" | grep -q '"stream_ok":true' && echo "$cipher_resp" | grep -q '"aes128_ok":true'; then
    pass "openssl.cipher aes-256-cbc and aes-128-cbc encrypt/decrypt"
else
    fail "openssl.cipher aes-256-cbc and aes-128-cbc encrypt/decrypt" "$cipher_resp"
fi

if echo "$cipher_resp" | grep -q '"both_match":true'; then
    pass "openssl.cipher one-shot and streaming produce same output"
else
    fail "openssl.cipher one-shot and streaming produce same output" "$cipher_resp"
fi

# --- openssl.pkey ---
echo ""
echo "-- openssl.pkey --"

PKEY_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local key = openssl.pkey.new("rsa", 1024)

  local priv_pem = key:export()
  local pub = key:get_public()
  local pub_pem = pub:export()

  local priv_loaded = openssl.pkey.read(priv_pem, true, "pem")
  local pub_loaded = openssl.pkey.read(pub_pem, false, "pem")

  local data = "sign me"
  local sig = key:sign(data, "sha256")
  local verified = key:verify(data, sig, "sha256")
  local bad_verify = key:verify("wrong", sig, "sha256")

  local plain = "encrypt me"
  local encrypted = key:encrypt(plain)
  local decrypted = key:decrypt(encrypted)

  return {
    priv_pem_ok = (priv_pem:find("PRIVATE KEY") ~= nil),
    pub_pem_ok = (pub_pem:find("PUBLIC KEY") ~= nil),
    is_private = key:is_private(),
    pub_not_private = (not pub:is_private()),
    read_priv_ok = (priv_loaded ~= nil),
    read_pub_ok = (pub_loaded ~= nil),
    sign_verify = verified,
    bad_verify_fails = (not bad_verify),
    encrypt_decrypt = (decrypted == plain)
  }
end'
upload_handler "handle/pkey.lua" "$PKEY_HANDLER"
wait_for_status "$BASE_URL/openssl_test/pkey" "200" -H "Cookie: luan_token=$TOKEN"

pkey_resp=$(get_handler "pkey")
if echo "$pkey_resp" | grep -q '"priv_pem_ok":true' && echo "$pkey_resp" | grep -q '"pub_pem_ok":true' && echo "$pkey_resp" | grep -q '"is_private":true' && echo "$pkey_resp" | grep -q '"pub_not_private":true'; then
    pass "openssl.pkey generate, export, get_public"
else
    fail "openssl.pkey generate, export, get_public" "$pkey_resp"
fi

if echo "$pkey_resp" | grep -q '"read_priv_ok":true' && echo "$pkey_resp" | grep -q '"read_pub_ok":true'; then
    pass "openssl.pkey.read private and public keys"
else
    fail "openssl.pkey.read private and public keys" "$pkey_resp"
fi

if echo "$pkey_resp" | grep -q '"sign_verify":true' && echo "$pkey_resp" | grep -q '"bad_verify_fails":true'; then
    pass "openssl.pkey sign/verify"
else
    fail "openssl.pkey sign/verify" "$pkey_resp"
fi

if echo "$pkey_resp" | grep -q '"encrypt_decrypt":true'; then
    pass "openssl.pkey encrypt/decrypt"
else
    fail "openssl.pkey encrypt/decrypt" "$pkey_resp"
fi

# --- openssl.bn ---
echo ""
echo "-- openssl.bn --"

BN_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"
  local bn = openssl.bn

  local a = bn.number(123)
  local b = bn.number(456)

  local sum = a + b
  local diff = a - b
  local prod = a * b
  local quot = b / a
  local modv = b % a

  local c = a ^ 3

  return {
    sum = tostring(sum),
    sum_ok = (tostring(sum) == "579"),
    diff_ok = (tostring(diff) == "-333"),
    prod_ok = (tostring(prod) == "56088"),
    quot_ok = (tostring(quot) == "3"),
    mod_ok = (tostring(modv) == "87"),
    pow_ok = (tostring(c) == "1860867"),
    lt = (a < b),
    eq = (a == bn.number(123)),
    tohex = a:tohex(),
    tohex_ok = (a:tohex() == "7B"),
    bits = a:bits(),
    tonumber_ok = (a:tonumber() == 123),
    hex_literal = (bn.number(0xFF):tonumber() == 255)
  }
end'
upload_handler "handle/bn.lua" "$BN_HANDLER"
wait_for_status "$BASE_URL/openssl_test/bn" "200" -H "Cookie: luan_token=$TOKEN"

bn_resp=$(get_handler "bn")
if echo "$bn_resp" | grep -q '"sum_ok":true' && echo "$bn_resp" | grep -q '"prod_ok":true' && echo "$bn_resp" | grep -q '"pow_ok":true'; then
    pass "openssl.bn arithmetic (add, mul, pow)"
else
    fail "openssl.bn arithmetic (add, mul, pow)" "$bn_resp"
fi

if echo "$bn_resp" | grep -q '"lt":true' && echo "$bn_resp" | grep -q '"eq":true'; then
    pass "openssl.bn comparison"
else
    fail "openssl.bn comparison" "$bn_resp"
fi

if echo "$bn_resp" | grep -q '"tohex_ok":true' && echo "$bn_resp" | grep -q '"tonumber_ok":true' && echo "$bn_resp" | grep -q '"hex_literal":true'; then
    pass "openssl.bn tohex, tonumber, hex literal"
else
    fail "openssl.bn tohex, tonumber, hex literal" "$bn_resp"
fi

# --- openssl.x509 (basic) ---
echo ""
echo "-- openssl.x509 --"

X509_HANDLER='function onGet(req, resp)
  local openssl = require "openssl"

  local key = openssl.pkey.new("rsa", 1024)
  local cert = openssl.x509.new()
  if not cert then return {error = "x509.new failed"} end

  local results = {x509_new_ok = true}

  -- Test read with a generated self-signed cert is complex,
  -- just verify the module and methods exist
  results.has_read = (type(openssl.x509.read) == "function")
  results.has_new = (type(openssl.x509.new) == "function")

  return results
end'
upload_handler "handle/x509.lua" "$X509_HANDLER"
wait_for_status "$BASE_URL/openssl_test/x509" "200" -H "Cookie: luan_token=$TOKEN"

x509_resp=$(get_handler "x509")
if echo "$x509_resp" | grep -q '"x509_new_ok":true' && echo "$x509_resp" | grep -q '"has_read":true'; then
    pass "openssl.x509 module available with new/read"
else
    fail "openssl.x509 module available with new/read" "$x509_resp"
fi

# --- Cleanup ---
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/openssl_test"

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
