#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/framework/env.sh"
source "$SCRIPT_DIR/helpers.sh"

PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== User Config & Provider Tests ==="

# Register admin if needed, then login as root
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123","activation_key":"testkey123"}' \
    "$BASE_URL/_api/auth/register" 2>/dev/null || true
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
ROOT_TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# Create a regular user
curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"username":"uc_user","password":"pass123","role":"user"}' "$BASE_URL/_api/users"
user_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"uc_user","password":"pass123"}' "$BASE_URL/_api/auth/login")
USER_TOKEN=$(echo "$user_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# --- User prefs read/write ---
echo ""
echo "-- User Prefs CRUD --"

prefs_resp=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/user/prefs")
if echo "$prefs_resp" | python3 -c "import sys,json; d=json.load(sys.stdin); assert isinstance(d, dict)" 2>/dev/null; then
    pass "GET /user/prefs returns object"
else
    fail "GET /user/prefs returns object" "$prefs_resp"
fi

put_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"timezone":"Asia/Tokyo","agent_max_iterations":25}' "$BASE_URL/_api/user/prefs")
if [ "$put_code" = "200" ]; then
    pass "PUT /user/prefs returns 200"
else
    fail "PUT /user/prefs returns 200" "got $put_code"
fi

prefs2=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/user/prefs")
tz=$(echo "$prefs2" | python3 -c "import sys,json; print(json.load(sys.stdin).get('timezone',''))" 2>/dev/null || echo "")
if [ "$tz" = "Asia/Tokyo" ]; then
    pass "User prefs timezone persisted"
else
    fail "User prefs timezone persisted" "got: $tz"
fi

iter=$(echo "$prefs2" | python3 -c "import sys,json; print(json.load(sys.stdin).get('agent_max_iterations',0))" 2>/dev/null || echo "0")
if [ "$iter" = "25" ]; then
    pass "User prefs agent_max_iterations persisted"
else
    fail "User prefs agent_max_iterations persisted" "got: $iter"
fi

# --- Config reflects user prefs ---
echo ""
echo "-- GET /config reflects per-user values --"

cfg=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/config")
cfg_tz=$(echo "$cfg" | python3 -c "import sys,json; print(json.load(sys.stdin).get('timezone',''))" 2>/dev/null || echo "")
if [ "$cfg_tz" = "Asia/Tokyo" ]; then
    pass "GET /config returns user's timezone"
else
    fail "GET /config returns user's timezone" "got: $cfg_tz"
fi

cfg_iter=$(echo "$cfg" | python3 -c "import sys,json; print(json.load(sys.stdin).get('agent_max_iterations',0))" 2>/dev/null || echo "0")
if [ "$cfg_iter" = "25" ]; then
    pass "GET /config returns user's agent_max_iterations"
else
    fail "GET /config returns user's agent_max_iterations" "got: $cfg_iter"
fi

# --- Default values when no user prefs set ---
echo ""
echo "-- Config defaults --"

# Create another user with no prefs
curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"username":"uc_fresh","password":"pass123","role":"user"}' "$BASE_URL/_api/users"
fresh_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"uc_fresh","password":"pass123"}' "$BASE_URL/_api/auth/login")
FRESH_TOKEN=$(echo "$fresh_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

fresh_cfg=$(curl -s -H "Cookie: luan_token=$FRESH_TOKEN" "$BASE_URL/_api/config")
fresh_iter=$(echo "$fresh_cfg" | python3 -c "import sys,json; print(json.load(sys.stdin).get('agent_max_iterations',0))" 2>/dev/null || echo "0")
if [ "$fresh_iter" = "50" ]; then
    pass "Default agent_max_iterations is 50"
else
    fail "Default agent_max_iterations is 50" "got: $fresh_iter"
fi

fresh_timeout=$(echo "$fresh_cfg" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ai_timeout',0))" 2>/dev/null || echo "0")
if [ "$fresh_timeout" = "300" ]; then
    pass "Default ai_timeout is 300"
else
    fail "Default ai_timeout is 300" "got: $fresh_timeout"
fi

fresh_retries=$(echo "$fresh_cfg" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ai_retries',0))" 2>/dev/null || echo "0")
if [ "$fresh_retries" = "10" ]; then
    pass "Default ai_retries is 10"
else
    fail "Default ai_retries is 10" "got: $fresh_retries"
fi

fresh_retry_delay=$(echo "$fresh_cfg" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ai_retry_delay_ms',-1))" 2>/dev/null || echo "-1")
if [ "$fresh_retry_delay" = "0" ]; then
    pass "Default ai_retry_delay_ms is 0"
else
    fail "Default ai_retry_delay_ms is 0" "got: $fresh_retry_delay"
fi

retry_delay_resp=$(curl -s -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$FRESH_TOKEN" \
    -d '{"ai_retry_delay_ms":1250}' "$BASE_URL/_api/user/prefs")
retry_delay_cfg=$(curl -s -H "Cookie: luan_token=$FRESH_TOKEN" "$BASE_URL/_api/config")
retry_delay_value=$(echo "$retry_delay_cfg" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ai_retry_delay_ms',-1))" 2>/dev/null || echo "-1")
if [ "$retry_delay_value" = "1250" ] && echo "$retry_delay_resp" | grep -q '1250'; then
    pass "ai_retry_delay_ms accepts integer milliseconds"
else
    fail "ai_retry_delay_ms accepts integer milliseconds" "got: $retry_delay_value / $retry_delay_resp"
fi
retry_delay_bad=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$FRESH_TOKEN" \
    -d '{"ai_retry_delay_ms":1.5}' "$BASE_URL/_api/user/prefs")
if [ "$retry_delay_bad" = "400" ]; then
    pass "ai_retry_delay_ms rejects fractional milliseconds"
else
    fail "ai_retry_delay_ms rejects fractional milliseconds" "got HTTP $retry_delay_bad"
fi

# --- Per-user AI providers ---
echo ""
echo "-- Per-user AI Providers --"

# Add a global provider (root only)
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"ai_providers":[{"name":"global_prov","type":"openai","api_key":"sk-test","model":"gpt-4o","base_url":"https://api.openai.com/v1","max_tokens":4096}]}' \
    "$BASE_URL/_api/config"

# Add a user provider
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"timezone":"Asia/Tokyo","agent_max_iterations":25,"ai_providers":[{"name":"my_prov","type":"anthropic","api_key":"sk-ant-test","model":"claude-sonnet-4-20250514","base_url":"https://api.anthropic.com","max_tokens":8192}]}' \
    "$BASE_URL/_api/user/prefs"

# GET /config should return merged providers
merged_cfg=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/config")
prov_count=$(echo "$merged_cfg" | python3 -c "import sys,json; print(len(json.load(sys.stdin).get('ai_providers',[])))" 2>/dev/null || echo "0")
if [ "$prov_count" = "2" ]; then
    pass "Merged providers count is 2 (1 global + 1 user)"
else
    fail "Merged providers count is 2" "got: $prov_count"
fi

# Global provider has global flag
global_flag=$(echo "$merged_cfg" | python3 -c "import sys,json; ps=json.load(sys.stdin).get('ai_providers',[]); print(ps[0].get('global', False))" 2>/dev/null || echo "")
if [ "$global_flag" = "True" ]; then
    pass "Global provider has global=true flag"
else
    fail "Global provider has global=true flag" "got: $global_flag"
fi

# User provider does NOT have global flag
user_global=$(echo "$merged_cfg" | python3 -c "import sys,json; ps=json.load(sys.stdin).get('ai_providers',[]); print(ps[1].get('global', 'none'))" 2>/dev/null || echo "")
if [ "$user_global" = "none" ] || [ "$user_global" = "None" ]; then
    pass "User provider has no global flag"
else
    fail "User provider has no global flag" "got: $user_global"
fi

# Sanitized providers don't expose api_key
has_key=$(echo "$merged_cfg" | python3 -c "import sys,json; ps=json.load(sys.stdin).get('ai_providers',[]); print('api_key' in ps[0])" 2>/dev/null || echo "")
if [ "$has_key" = "False" ]; then
    pass "Sanitized providers don't expose api_key"
else
    fail "Sanitized providers don't expose api_key" "got: $has_key"
fi

# --- PUT /config only accepts ai_providers (root only) ---
echo ""
echo "-- PUT /config restricted --"

# Non-root cannot PUT /config
nonroot_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"ai_providers":[]}' "$BASE_URL/_api/config")
if [ "$nonroot_code" = "403" ]; then
    pass "Non-root PUT /config returns 403"
else
    fail "Non-root PUT /config returns 403" "got $nonroot_code"
fi

# Root can PUT /config but only ai_providers field is written
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"ai_providers":[{"name":"global_prov","type":"openai","api_key":"sk-test","model":"gpt-4o","base_url":"https://api.openai.com/v1","max_tokens":4096}],"timezone":"should_be_ignored"}' \
    "$BASE_URL/_api/config"

# Verify timezone was NOT written to global config (fresh user should still see default)
fresh_cfg2=$(curl -s -H "Cookie: luan_token=$FRESH_TOKEN" "$BASE_URL/_api/config")
fresh_tz2=$(echo "$fresh_cfg2" | python3 -c "import sys,json; print(json.load(sys.stdin).get('timezone',''))" 2>/dev/null || echo "MISSING")
if [ "$fresh_tz2" = "" ]; then
    pass "PUT /config ignores non-ai_providers fields"
else
    fail "PUT /config ignores non-ai_providers fields" "timezone=$fresh_tz2"
fi

# --- Default provider settings ---
echo ""
echo "-- Default Provider Prefs --"

curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"default_provider_ws_agent":"my_prov","default_provider_slug_agent":"global_prov","default_provider_cron":"my_prov"}' \
    "$BASE_URL/_api/user/prefs"

prefs3=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/user/prefs")
dp_site=$(echo "$prefs3" | python3 -c "import sys,json; print(json.load(sys.stdin).get('default_provider_ws_agent',''))" 2>/dev/null || echo "")
if [ "$dp_site" = "my_prov" ]; then
    pass "default_provider_ws_agent persisted"
else
    fail "default_provider_ws_agent persisted" "got: $dp_site"
fi

dp_slug=$(echo "$prefs3" | python3 -c "import sys,json; print(json.load(sys.stdin).get('default_provider_slug_agent',''))" 2>/dev/null || echo "")
if [ "$dp_slug" = "global_prov" ]; then
    pass "default_provider_slug_agent persisted"
else
    fail "default_provider_slug_agent persisted" "got: $dp_slug"
fi

dp_cron=$(echo "$prefs3" | python3 -c "import sys,json; print(json.load(sys.stdin).get('default_provider_cron',''))" 2>/dev/null || echo "")
if [ "$dp_cron" = "my_prov" ]; then
    pass "default_provider_cron persisted"
else
    fail "default_provider_cron persisted" "got: $dp_cron"
fi

# --- Root redirect rewrite ---
echo ""
echo "-- Root Redirect Rewrite --"

# Set root_redirect to _agent
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"root_redirect":"_agent"}' "$BASE_URL/_api/user/prefs"

root_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/")
if [ "$root_code" = "200" ]; then
    pass "GET / with root_redirect=_agent returns 200 (rewrite)"
else
    fail "GET / with root_redirect=_agent returns 200 (rewrite)" "got $root_code"
fi

root_ct=$(curl -s -D- -o /dev/null -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/" 2>/dev/null | grep -i "content-type" | tr -d '\r')
if echo "$root_ct" | grep -qi "text/html"; then
    pass "GET / serves HTML content directly"
else
    fail "GET / serves HTML content directly" "got: $root_ct"
fi

# --- Root redirect fallthrough for unknown slug paths ---
echo ""
echo "-- Root Redirect Fallthrough --"

# Create a site with a v1 handler
curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"name":"Root Site","slug":"rootsite"}' "$BASE_URL/_api/sites"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"path":"handle/v1.lua","content":"function onGet(req, resp) return {ok=true, path=req.path} end"}' \
    "$BASE_URL/_api/sites/rootsite/files"

for _ in $(seq 1 50); do
    code=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/rootsite/v1")
    if [ "$code" = "200" ]; then break; fi
    sleep 0.1
done

# Set root_redirect to rootsite
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"root_redirect":"rootsite"}' "$BASE_URL/_api/user/prefs"

# Direct slug path still works
direct_resp=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/rootsite/v1/foo")
if echo "$direct_resp" | grep -q '"path":"/rootsite/v1/foo"'; then
    pass "Direct slug path /rootsite/v1/foo still works"
else
    fail "Direct slug path /rootsite/v1/foo still works" "$direct_resp"
fi

# Slug-stripped path falls through to root_redirect site
fall_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/v1/foo")
fall_code=$(echo "$fall_resp" | tail -1)
fall_body=$(echo "$fall_resp" | sed '$d')
if [ "$fall_code" = "200" ] && echo "$fall_body" | grep -q '"path":"/v1/foo"'; then
    pass "GET /v1/foo falls through to root_redirect site (rootsite/v1)"
else
    fail "GET /v1/foo falls through to root_redirect site (rootsite/v1)" "code=$fall_code body=$fall_body"
fi

# Reset root_redirect and clean up
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"root_redirect":""}' "$BASE_URL/_api/user/prefs"
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/sites/rootsite"

# --- ai_client default model resolution ---
echo ""
echo "-- ai_client Default Model --"

# Configure a provider pointing to the echo_model mock on this test service.
echo_provider_base_url="${PROVIDER_BASE_URL:-$BASE_URL}"
echo_provider_body="{\"ai_providers\":[{\"name\":\"echo_prov\",\"type\":\"openai\",\"api_key\":\"test\",\"model\":\"default-model\",\"base_url\":\"$echo_provider_base_url/_test/providers/echo_model\",\"max_tokens\":4096}]}"
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d "$echo_provider_body" \
    "$BASE_URL/_api/config"

# Set user prefs: use echo_prov with a specific model override
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"default_provider_ai_client":"echo_prov","default_model_ai_client":"custom-model-42"}' \
    "$BASE_URL/_api/user/prefs"

# Create a test site with a handler that calls ai_client
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"name":"AI Client Test","slug":"aiclient_test"}' "$BASE_URL/_api/sites"

HANDLER_CODE='function onGet(req, resp)
  local client = ai_client()
  local result, err = client:chat({{role="user", content="hello"}})
  if err then return {error=err} end
  return {content=result.content}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d "{\"path\":\"handle/test.lua\",\"content\":$(echo "$HANDLER_CODE" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read()))")}" \
    "$BASE_URL/_api/sites/aiclient_test/files"

wait_for_status "$BASE_URL/aiclient_test/test" "200" -H "Cookie: luan_token=$ROOT_TOKEN"

# Call the handler — should use custom-model-42
resp_body=$(curl -s -H "Cookie: luan_token=$ROOT_TOKEN" "$BASE_URL/aiclient_test/test")
resp_content=$(echo "$resp_body" | python3 -c "import sys,json; print(json.load(sys.stdin).get('content',''))" 2>/dev/null || echo "")
if echo "$resp_content" | grep -q "custom-model-42"; then
    pass "ai_client uses default_model_ai_client from prefs"
else
    fail "ai_client uses default_model_ai_client from prefs" "got: $resp_content ($resp_body)"
fi

# Clear model pref — should fall back to provider's default model
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"default_model_ai_client":""}' "$BASE_URL/_api/user/prefs"

resp_body2=$(curl -s -H "Cookie: luan_token=$ROOT_TOKEN" "$BASE_URL/aiclient_test/test")
resp_content2=$(echo "$resp_body2" | python3 -c "import sys,json; print(json.load(sys.stdin).get('content',''))" 2>/dev/null || echo "")
if echo "$resp_content2" | grep -q "default-model"; then
    pass "ai_client falls back to provider.model when no default_model set"
else
    fail "ai_client falls back to provider.model when no default_model set" "got: $resp_content2 ($resp_body2)"
fi

# Cleanup
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$ROOT_TOKEN" "$BASE_URL/_api/sites/aiclient_test"
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"ai_providers":[]}' "$BASE_URL/_api/config"

# --- UI Config Language ---
echo ""
echo "-- UI Config --"

ui_resp=$(curl -s "$BASE_URL/_api/ui/config")
ui_lang=$(echo "$ui_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('ui_language',''))" 2>/dev/null || echo "")
if [ -n "$ui_lang" ]; then
    pass "GET /_api/ui/config returns ui_language: $ui_lang"
else
    fail "GET /_api/ui/config returns ui_language" "got: $ui_resp"
fi

# --- Instruction Usage Clear ---
echo ""
echo "-- Instruction Usage Clear --"

# Register a user with some instruction usage
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -d '{"username":"instr_user","password":"pass123","activation_key":"testkey123"}' \
    "$BASE_URL/_api/auth/register" 2>/dev/null || true

clear_instr_resp=$(curl -s -w "\n%{http_code}" -X DELETE \
    -H "Cookie: luan_token=$ROOT_TOKEN" "$BASE_URL/_api/instruction-usage")
clear_instr_code=$(echo "$clear_instr_resp" | tail -1)
if [ "$clear_instr_code" = "200" ]; then
    pass "DELETE /_api/instruction-usage returns 200"
else
    fail "DELETE /_api/instruction-usage returns 200" "got $clear_instr_code: $(echo "$clear_instr_resp" | sed '$d')"
fi

# Non-root should be forbidden
clear_instr_user=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
    -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/instruction-usage")
if [ "$clear_instr_user" = "403" ] || [ "$clear_instr_user" = "401" ]; then
    pass "Non-root DELETE /_api/instruction-usage is forbidden"
else
    fail "Non-root DELETE /_api/instruction-usage is forbidden" "got $clear_instr_user"
fi

# --- Token Usage Clear ---
echo ""
echo "-- Token Usage Clear --"

# Clear my usage (any logged-in user)
clear_my_resp=$(curl -s -w "\n%{http_code}" -X DELETE \
    -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/my-usage")
clear_my_code=$(echo "$clear_my_resp" | tail -1)
if [ "$clear_my_code" = "200" ]; then
    pass "DELETE /_api/my-usage returns 200"
else
    fail "DELETE /_api/my-usage returns 200" "got $clear_my_code: $(echo "$clear_my_resp" | sed '$d')"
fi

# Clear all token usage (root only)
clear_all_resp=$(curl -s -w "\n%{http_code}" -X DELETE \
    -H "Cookie: luan_token=$ROOT_TOKEN" "$BASE_URL/_api/token-usage")
clear_all_code=$(echo "$clear_all_resp" | tail -1)
if [ "$clear_all_code" = "200" ]; then
    pass "DELETE /_api/token-usage returns 200 (root)"
else
    fail "DELETE /_api/token-usage returns 200 (root)" "got $clear_all_code: $(echo "$clear_all_resp" | sed '$d')"
fi

# Non-root DELETE /_api/token-usage should be forbidden
clear_all_user=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
    -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/token-usage")
if [ "$clear_all_user" = "403" ] || [ "$clear_all_user" = "401" ]; then
    pass "Non-root DELETE /_api/token-usage is forbidden"
else
    fail "Non-root DELETE /_api/token-usage is forbidden" "got $clear_all_user"
fi

# --- Provider opts (temperature/top_p) ---
echo ""
echo "-- Provider opts storage --"

# Add provider with opts (opts are stored internally, not exposed via sanitized API)
opts_resp=$(curl -s -w "\n%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"ai_providers":[{"name":"opts_test","type":"openai","base_url":"http://localhost:1","api_key":"k","model":"m","max_tokens":4096,"opts":{"temperature":0.7,"top_p":0.9}}]}' \
    "$BASE_URL/_api/config")
opts_code=$(echo "$opts_resp" | tail -1)
if [ "$opts_code" = "200" ]; then
    pass "PUT /config with provider opts returns 200"
else
    fail "PUT /config with provider opts returns 200" "got $opts_code: $(echo "$opts_resp" | sed '$d')"
fi

# Verify provider was saved (opts are internal, not exposed via sanitized API)
opts_providers=$(curl -s -H "Cookie: luan_token=$ROOT_TOKEN" "$BASE_URL/_api/config")
opts_found=$(echo "$opts_providers" | python3 -c "
import json,sys
cfg=json.load(sys.stdin)
providers=cfg.get('ai_providers',[])
print('yes' if any(p.get('name')=='opts_test' for p in providers) else 'no')
" 2>/dev/null || echo "no")
if [ "$opts_found" = "yes" ]; then
    pass "Provider with opts persisted in config"
else
    fail "Provider with opts persisted in config" "opts_test not found in providers"
fi

# Cleanup
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"ai_providers":[]}' "$BASE_URL/_api/config"

# --- Quick replies ---
echo ""
echo "-- Quick replies --"

qr_put=$(curl -s -w "\n%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"quick_replies":["  hello  ","world","hello","",{"text":"from obj"}]}' \
    "$BASE_URL/_api/user/quick-replies")
qr_code=$(echo "$qr_put" | tail -1)
qr_body=$(echo "$qr_put" | sed '$d')
if [ "$qr_code" = "200" ] && echo "$qr_body" | grep -q '"ok":true'; then
    pass "PUT /user/quick-replies returns 200"
else
    fail "PUT /user/quick-replies returns 200" "code=$qr_code body=$qr_body"
fi

# Normalized: trim, dedupe, drop empty
qr_list=$(echo "$qr_body" | python3 -c "
import json,sys
d=json.load(sys.stdin)
print('|'.join(d.get('quick_replies') or []))
" 2>/dev/null || echo "")
if [ "$qr_list" = "hello|world|from obj" ]; then
    pass "quick_replies normalized (trim/dedupe/objects)"
else
    fail "quick_replies normalized (trim/dedupe/objects)" "got $qr_list body=$qr_body"
fi

qr_get=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/_api/user/quick-replies")
if echo "$qr_get" | grep -q 'hello' && echo "$qr_get" | grep -q 'from obj'; then
    pass "GET /user/quick-replies returns saved list"
else
    fail "GET /user/quick-replies returns saved list" "$qr_get"
fi

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
