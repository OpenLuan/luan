-- agent_api_docs_crypto.lua: openssl* static docs (split from agent_tools get_lua_api_docs).
return {
    ["openssl"] = [[openssl — OpenSSL crypto library (top-level)

WARNING: All openssl methods are BLOCKING (synchronous CPU-bound). Large
operations (RSA keygen, big data encryption, large digest) will block the
entire process and cause the server to stop responding. Keep inputs small
and avoid calling in hot paths. For heavy crypto work, offload to a
background task or external process.

Submodules (access via openssl.digest, openssl.hmac, etc.):
  openssl.digest  — hash functions (SHA256, SHA1, MD5, etc.)
  openssl.hmac    — HMAC authentication codes
  openssl.cipher  — symmetric encryption (AES, etc.)
  openssl.pkey    — public/private key operations (RSA, EC)
  openssl.x509    — X.509 certificate handling
  openssl.bn      — big number arithmetic
  openssl.random  — random bytes generation

Utility functions:
  openssl.hex(str)          — encode binary string to hex
  openssl.hex(hex, false)   — decode hex string to binary
  openssl.base64(str)       — encode binary to base64 (no linebreaks)
  openssl.base64(str, false) — decode base64 to binary
  openssl.random(n)         — generate n random bytes

Use get_lua_api_docs("openssl.digest") etc. for detailed sub-module API.]],
    ["openssl.digest"] = [[openssl.digest — Hash functions
local d = openssl.digest.new("sha256")   — create digest context
  Algorithms: "sha256", "sha384", "sha512", "sha1", "md5", "sha224"
d:update(data)                            — feed data
d:final()                                 — return hex string (64 chars for sha256)
d:final(true)                             — return raw binary (32 bytes for sha256)
d:reset()                                 — reset for reuse

Shortcut:
  openssl.digest.digest("sha256", data)   — one-shot, returns hex string

Note: final() and digest() return lowercase hex strings by default, NOT raw binary.
Pass true to final() for raw binary output.]],
    ["openssl.hmac"] = [[openssl.hmac — HMAC (Hash-based Message Authentication Code)
local h = openssl.hmac.new("sha256", key)  — create HMAC context
  first arg: algorithm ("sha256", "sha1", "md5", etc.)
  second arg: string secret key
h:update(data)                              — feed data
h:final()                                   — return hex string (64 chars for sha256)
h:final(true)                               — return raw binary (32 bytes for sha256)

Shortcut:
  openssl.hmac.hmac("sha256", data, key)    — one-shot, returns hex string

Note: final() and hmac() return lowercase hex strings by default, NOT raw binary.
Pass true to final() for raw binary output.]],
    ["openssl.cipher"] = [[openssl.cipher — Symmetric encryption
One-shot (simplest):
  local encrypted = openssl.cipher.encrypt("aes-256-cbc", data, key, iv)
  local decrypted = openssl.cipher.decrypt("aes-256-cbc", encrypted, key, iv)
    - key: 32 bytes for aes-256, 16 for aes-128
    - iv: 16 bytes initialization vector

Streaming:
  local c = openssl.cipher.encrypt_new("aes-256-cbc", key, iv)
  local part1 = c:update(data)
  local part2 = c:final()
  local encrypted = part1 .. part2

  local c = openssl.cipher.decrypt_new("aes-256-cbc", key, iv)
  local decrypted = c:update(encrypted) .. c:final()

Common ciphers: "aes-128-cbc", "aes-256-cbc", "aes-128-gcm", "aes-256-gcm"]],
    ["openssl.pkey"] = [[openssl.pkey — Public/private key operations
Generate RSA key:
  local key = openssl.pkey.new("rsa", 2048)
  key:export()                — PEM private key string
  key:get_public()            — get public key object
  key:get_public():export()   — PEM public key string
  key:is_private()            — true if key has private component

Load key from PEM:
  local key = openssl.pkey.read(pem_string, true, "pem")   — private key
  local key = openssl.pkey.read(pem_string, false, "pem")  — public key

Sign/Verify:
  local sig = key:sign(data, "sha256")        — sign with private key
  local ok = key:verify(data, sig, "sha256")  — verify with public key

Encrypt/Decrypt (RSA only):
  local encrypted = key:encrypt(data)      — encrypt with public key
  local decrypted = key:decrypt(encrypted) — decrypt with private key]],
    ["openssl.x509"] = [[openssl.x509 — X.509 certificate handling
Read certificate:
  local cert = openssl.x509.read(pem_string)
  cert:subject():oneline()  — subject DN string (e.g. "/CN=example.com/O=Org")
  cert:issuer():oneline()   — issuer DN string
  cert:serial()             — serial number as hex string
  cert:notbefore():toprint() — validity start as string (e.g. "May 5 09:37:37 2011 GMT")
  cert:notafter():toprint()  — validity end as string
  cert:pubkey()             — extract public key (pkey object)
  cert:extensions()         — certificate extensions table]],
    ["openssl.bn"] = [[openssl.bn — Big number arithmetic
local a = openssl.bn.number(123)     — create from Lua number
local b = openssl.bn.number(0xFFAA)  — hex literal works via Lua
Arithmetic: a + b, a - b, a * b, a / b, a % b, a ^ n
Comparison: a == b, a < b, a > b
Methods: tostring(a) — decimal string, a:tohex() — hex string,
  a:tonumber() — convert to Lua number, a:bits() — bit count]],
    ["gcm"] = [[gcm — AES-GCM authenticated encryption with optional additional authenticated data (AAD)
local ciphertext, tag = gcm.encrypt(key, nonce, plaintext [, aad])
local plaintext = gcm.decrypt(key, nonce, ciphertext, tag [, aad])

Arguments:
  key      — exactly 16 bytes (AES-128) or 32 bytes (AES-256)
  nonce    — exactly 12 bytes
  plaintext/ciphertext/aad — binary Lua strings; aad is optional
  tag      — exactly 16 bytes returned by encrypt

Backed by luafan2's fan.crypto.gcm (require("fan").crypto.gcm); the Luan images
no longer ship a separate gcm native module.

Returns nil when decrypt authentication fails. The native calls are synchronous;
keep inputs bounded because large operations block the calling thread.]],
}
