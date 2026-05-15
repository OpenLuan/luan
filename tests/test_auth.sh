#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Auth Tests ==="

# --- Auth status (no users) ---
echo ""
echo "-- Auth Status (no users) --"
status_resp=$(curl -s "$BASE_URL/_api/auth/status")
if echo "$status_resp" | grep -q '"has_users":false'; then
    pass "auth/status shows no users"
else
    fail "auth/status shows no users" "$status_resp"
fi

if echo "$status_resp" | grep -q '"needs_activation_key":true'; then
    pass "auth/status needs activation key"
else
    fail "auth/status needs activation key" "$status_resp"
fi

# --- Register without activation key ---
echo ""
echo "-- Register without activation key --"
reg_no_key=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/register")
reg_no_key_code=$(echo "$reg_no_key" | tail -1)
if [ "$reg_no_key_code" = "403" ]; then
    pass "Register without activation key returns 403"
else
    fail "Register without activation key returns 403" "got $reg_no_key_code"
fi

# --- Register with wrong activation key ---
echo ""
echo "-- Register with wrong activation key --"
reg_wrong_key=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123","activation_key":"wrong"}' "$BASE_URL/_api/auth/register")
reg_wrong_code=$(echo "$reg_wrong_key" | tail -1)
if [ "$reg_wrong_code" = "403" ]; then
    pass "Register with wrong activation key returns 403"
else
    fail "Register with wrong activation key returns 403" "got $reg_wrong_code"
fi

# --- Register with correct activation key ---
echo ""
echo "-- Register with correct activation key --"
reg_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123","activation_key":"testkey123"}' "$BASE_URL/_api/auth/register")
reg_code=$(echo "$reg_resp" | tail -1)
reg_body=$(echo "$reg_resp" | sed '$d')
if [ "$reg_code" = "201" ]; then
    pass "Register with correct key returns 201"
else
    fail "Register with correct key returns 201" "got $reg_code body: $reg_body"
fi

if echo "$reg_body" | grep -q '"role":"root"'; then
    pass "First user has root role"
else
    fail "First user has root role" "$reg_body"
fi

# --- Auth status (has users) ---
echo ""
echo "-- Auth Status (has users) --"
status_resp2=$(curl -s "$BASE_URL/_api/auth/status")
if echo "$status_resp2" | grep -q '"has_users":true'; then
    pass "auth/status now shows has_users=true"
else
    fail "auth/status now shows has_users=true" "$status_resp2"
fi

if echo "$status_resp2" | grep -q '"needs_activation_key":false'; then
    pass "auth/status no longer needs activation key"
else
    fail "auth/status no longer needs activation key" "$status_resp2"
fi

# --- Login ---
echo ""
echo "-- Login --"
login_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
login_code=$(echo "$login_resp" | tail -1)
login_body=$(echo "$login_resp" | sed '$d')
if [ "$login_code" = "200" ]; then
    pass "Login returns 200"
else
    fail "Login returns 200" "got $login_code body: $login_body"
fi

TOKEN=$(echo "$login_body" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
if [ -n "$TOKEN" ]; then
    pass "Login returns token"
else
    fail "Login returns token" "$login_body"
fi

# --- Login with wrong password ---
echo ""
echo "-- Login wrong password --"
bad_login_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"wrong"}' "$BASE_URL/_api/auth/login")
if [ "$bad_login_code" = "401" ]; then
    pass "Wrong password returns 401"
else
    fail "Wrong password returns 401" "got $bad_login_code"
fi

# --- Auth me ---
echo ""
echo "-- Auth Me --"
me_resp=$(curl -s -w "\n%{http_code}" -H "Authorization: Bearer $TOKEN" "$BASE_URL/_api/auth/me")
me_code=$(echo "$me_resp" | tail -1)
me_body=$(echo "$me_resp" | sed '$d')
if [ "$me_code" = "200" ]; then
    pass "GET auth/me with token returns 200"
else
    fail "GET auth/me with token returns 200" "got $me_code"
fi

if echo "$me_body" | grep -q '"username":"admin"'; then
    pass "auth/me returns correct user"
else
    fail "auth/me returns correct user" "$me_body"
fi

# --- Auth me without token ---
me_no_token=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL/_api/auth/me")
if [ "$me_no_token" = "401" ]; then
    pass "auth/me without token returns 401"
else
    fail "auth/me without token returns 401" "got $me_no_token"
fi

# --- Register second user (requires registration_open) ---
echo ""
echo "-- Register second user --"
# Enable open registration (default is closed since root exists)
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Authorization: Bearer $TOKEN" \
    -d '{"registration_open":true}' "$BASE_URL/_api/config"

reg2_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"user2","password":"pass1234"}' "$BASE_URL/_api/auth/register")
reg2_code=$(echo "$reg2_resp" | tail -1)
reg2_body=$(echo "$reg2_resp" | sed '$d')
if [ "$reg2_code" = "201" ]; then
    pass "Second user registers (registration_open=true)"
else
    fail "Second user registers (registration_open=true)" "got $reg2_code body: $reg2_body"
fi

if echo "$reg2_body" | grep -q '"role":"user"'; then
    pass "Second user has 'user' role"
else
    fail "Second user has 'user' role" "$reg2_body"
fi

# Close registration again
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Authorization: Bearer $TOKEN" \
    -d '{"registration_open":false}' "$BASE_URL/_api/config"

# Verify registration is now blocked
reg_closed_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"user3","password":"pass9999"}' "$BASE_URL/_api/auth/register")
if [ "$reg_closed_code" = "403" ]; then
    pass "Registration blocked after closing"
else
    fail "Registration blocked after closing" "got $reg_closed_code"
fi

# Re-open registration so subsequent test suites can register users
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Authorization: Bearer $TOKEN" \
    -d '{"registration_open":true}' "$BASE_URL/_api/config"

# --- List users (admin) ---
echo ""
echo "-- List Users (admin) --"
users_resp=$(curl -s -w "\n%{http_code}" -H "Authorization: Bearer $TOKEN" "$BASE_URL/_api/users")
users_code=$(echo "$users_resp" | tail -1)
users_body=$(echo "$users_resp" | sed '$d')
if [ "$users_code" = "200" ]; then
    pass "List users returns 200"
else
    fail "List users returns 200" "got $users_code"
fi

if echo "$users_body" | grep -q '"user2"'; then
    pass "User list contains user2"
else
    fail "User list contains user2" "$users_body"
fi

# --- List users (non-admin) ---
echo ""
echo "-- List Users (non-admin forbidden) --"
login2_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"user2","password":"pass1234"}' "$BASE_URL/_api/auth/login")
TOKEN2=$(echo "$login2_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

users_nonadmin=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN2" "$BASE_URL/_api/users")
if [ "$users_nonadmin" = "403" ]; then
    pass "Non-admin cannot list users"
else
    fail "Non-admin cannot list users" "got $users_nonadmin"
fi

# --- Delete user ---
echo ""
echo "-- Delete User --"
user2_id=$(echo "$users_body" | python3 -c "import json,sys; users=json.load(sys.stdin); print([u['id'] for u in users if u['username']=='user2'][0])" 2>/dev/null || echo "")
if [ -n "$user2_id" ]; then
    del_user_code=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
        -H "Authorization: Bearer $TOKEN" "$BASE_URL/_api/users/$user2_id")
    if [ "$del_user_code" = "200" ]; then
        pass "Delete user returns 200"
    else
        fail "Delete user returns 200" "got $del_user_code"
    fi
else
    fail "Delete user" "could not find user2 id"
fi

# --- Logout ---
echo ""
echo "-- Logout --"
logout_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Authorization: Bearer $TOKEN" "$BASE_URL/_api/auth/logout")
if [ "$logout_code" = "200" ]; then
    pass "Logout returns 200"
else
    fail "Logout returns 200" "got $logout_code"
fi

me_after_logout=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN" "$BASE_URL/_api/auth/me")
if [ "$me_after_logout" = "200" ]; then
    pass "Token still valid after simple logout (JWT not invalidated)"
else
    fail "Token still valid after simple logout (JWT not invalidated)" "got $me_after_logout"
fi

# --- Logout All (invalidates token) ---
echo ""
echo "-- Logout All --"
logout_all_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
    -d '{"all":true}' "$BASE_URL/_api/auth/logout")
if [ "$logout_all_code" = "200" ]; then
    pass "Logout all returns 200"
else
    fail "Logout all returns 200" "got $logout_all_code"
fi

me_after_logout_all=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN" "$BASE_URL/_api/auth/me")
if [ "$me_after_logout_all" = "401" ]; then
    pass "Token invalid after logout all"
else
    fail "Token invalid after logout all" "got $me_after_logout_all"
fi

# --- Exclusive Login ---
echo ""
echo "-- Exclusive Login --"
login_excl1=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
TOKEN_A=$(echo "$login_excl1" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

login_excl2=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123","exclusive":true}' "$BASE_URL/_api/auth/login")
TOKEN_B=$(echo "$login_excl2" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

me_old=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN_A" "$BASE_URL/_api/auth/me")
if [ "$me_old" = "401" ]; then
    pass "Exclusive login invalidates previous token"
else
    fail "Exclusive login invalidates previous token" "got $me_old"
fi

me_new=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN_B" "$BASE_URL/_api/auth/me")
if [ "$me_new" = "200" ]; then
    pass "Exclusive login new token is valid"
else
    fail "Exclusive login new token is valid" "got $me_new"
fi

# --- API Tokens ---
echo ""
echo "-- API Tokens --"

# Need a valid login token for token management
api_login=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
API_AUTH_TOKEN=$(echo "$api_login" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# Create API token
create_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"name":"test-token","permissions":{"api":true}}' "$BASE_URL/_api/tokens")
API_TOKEN=$(echo "$create_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
TOKEN_ID=$(echo "$create_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])" 2>/dev/null || echo "")

if [ -n "$API_TOKEN" ] && [ ${#API_TOKEN} -eq 64 ]; then
    pass "Create API token returns 64-char token"
else
    fail "Create API token returns 64-char token" "got: $API_TOKEN"
fi

# List tokens
list_resp=$(curl -s -H "Cookie: luan_token=$API_AUTH_TOKEN" "$BASE_URL/_api/tokens")
if echo "$list_resp" | grep -q "test-token"; then
    pass "List tokens includes created token"
else
    fail "List tokens includes created token" "got: $list_resp"
fi

# Use API token with Authorization Bearer header
me_bearer=$(curl -s -H "Authorization: Bearer $API_TOKEN" "$BASE_URL/_api/auth/me")
if echo "$me_bearer" | grep -q '"username":"admin"'; then
    pass "API token works with Authorization: Bearer"
else
    fail "API token works with Authorization: Bearer" "got: $me_bearer"
fi

# Use API token with X-API-Key header
me_apikey=$(curl -s -H "X-Api-Key: $API_TOKEN" "$BASE_URL/_api/auth/me")
if echo "$me_apikey" | grep -q '"username":"admin"'; then
    pass "API token works with X-Api-Key header"
else
    fail "API token works with X-Api-Key header" "got: $me_apikey"
fi

# Invalid API token returns 401
me_invalid=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer invalidtoken123" "$BASE_URL/_api/auth/me")
if [ "$me_invalid" = "401" ]; then
    pass "Invalid API token returns 401"
else
    fail "Invalid API token returns 401" "got $me_invalid"
fi

# Delete API token
del_resp=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" "$BASE_URL/_api/tokens/$TOKEN_ID")
if [ "$del_resp" = "200" ]; then
    pass "Delete API token returns 200"
else
    fail "Delete API token returns 200" "got $del_resp"
fi

# Deleted token no longer works
me_deleted=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $API_TOKEN" "$BASE_URL/_api/auth/me")
if [ "$me_deleted" = "401" ]; then
    pass "Deleted API token returns 401"
else
    fail "Deleted API token returns 401" "got $me_deleted"
fi

# --- Password Change ---
echo ""
echo "-- Password Change --"

# Create a user to change password for
cp_user_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"username":"cp_user","password":"oldpass123","role":"user"}' "$BASE_URL/_api/users")
cp_token=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"cp_user","password":"oldpass123"}' "$BASE_URL/_api/auth/login" \
    | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")

# Change password (unauthenticated should fail)
chg_noauth=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"password":"newpass456"}' "$BASE_URL/_api/auth/change-password")
if [ "$chg_noauth" = "401" ]; then
    pass "Change password without auth returns 401"
else
    fail "Change password without auth returns 401" "got $chg_noauth"
fi

# Change password (short password should fail)
chg_short=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$cp_token" \
    -d '{"password":"ab"}' "$BASE_URL/_api/auth/change-password")
if [ "$chg_short" = "400" ]; then
    pass "Change password with short password returns 400"
else
    fail "Change password with short password returns 400" "got $chg_short"
fi

# Change password (valid)
chg_ok=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$cp_token" \
    -d '{"password":"newpass456"}' "$BASE_URL/_api/auth/change-password")
chg_ok_code=$(echo "$chg_ok" | tail -1)
if [ "$chg_ok_code" = "200" ]; then
    pass "Change password returns 200"
else
    fail "Change password returns 200" "got $chg_ok_code"
fi

# Old password no longer works
old_login=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"cp_user","password":"oldpass123"}' "$BASE_URL/_api/auth/login")
if [ "$old_login" = "401" ]; then
    pass "Old password rejected after change"
else
    fail "Old password rejected after change" "got $old_login"
fi

# New password works
new_login=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"username":"cp_user","password":"newpass456"}' "$BASE_URL/_api/auth/login")
if [ "$new_login" = "200" ]; then
    pass "New password works after change"
else
    fail "New password works after change" "got $new_login"
fi

# --- API Token Site Permissions ---
echo ""
echo "-- API Token Site Permissions --"

# Create a site for permission tests
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"name":"Perm Test","slug":"perm_test"}' "$BASE_URL/_api/sites"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"name":"Perm Other","slug":"perm_other"}' "$BASE_URL/_api/sites"

# Create a site-only token. api=false is valid when sites narrows the token
# to at least one slug; it must not grant Management API access.
site_token_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"name":"site-token","permissions":{"api":false,"sites":["perm_test"]}}' "$BASE_URL/_api/tokens")
SITE_TOKEN=$(echo "$site_token_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
SITE_TOKEN_ID=$(echo "$site_token_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])" 2>/dev/null || echo "")

if [ -n "$SITE_TOKEN" ]; then
    pass "Create API token with site permission"
else
    fail "Create API token with site permission" "got: $site_token_resp"
fi

# Token can access allowed site
allowed_code=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $SITE_TOKEN" "$BASE_URL/perm_test/")
if [ "$allowed_code" = "200" ] || [ "$allowed_code" = "302" ] || [ "$allowed_code" = "404" ]; then
    pass "Token can access allowed site (perm_test)"
else
    fail "Token can access allowed site (perm_test)" "got $allowed_code"
fi

# Token is denied from other site
denied_code=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $SITE_TOKEN" "$BASE_URL/perm_other/")
if [ "$denied_code" = "403" ]; then
    pass "Token denied from unauthorized site (perm_other)"
else
    fail "Token denied from unauthorized site (perm_other)" "got $denied_code"
fi

# Site-only tokens must not access Management API routes.
site_api_code=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $SITE_TOKEN" "$BASE_URL/_api/sites")
if [ "$site_api_code" = "401" ] || [ "$site_api_code" = "403" ]; then
    pass "Site-only token denied from Management API"
else
    fail "Site-only token denied from Management API" "got $site_api_code"
fi

# Update token to add perm_other permission. The token-management API replaces
# the whole permissions object, so the complete site-only permission set is sent.
upd_resp=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"permissions":{"api":false,"sites":["perm_test","perm_other"]}}' "$BASE_URL/_api/tokens/$SITE_TOKEN_ID")
if [ "$upd_resp" = "200" ]; then
    pass "Update API token permissions returns 200"
else
    fail "Update API token permissions returns 200" "got $upd_resp"
fi

# Now token can access both sites
both_code=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $SITE_TOKEN" "$BASE_URL/perm_other/")
if [ "$both_code" = "200" ] || [ "$both_code" = "302" ] || [ "$both_code" = "404" ]; then
    pass "Updated token can access previously denied site"
else
    fail "Updated token can access previously denied site" "got $both_code"
fi

# Token without sites permission is denied
nosite_token_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"name":"nosite-token","permissions":{"api":true}}' "$BASE_URL/_api/tokens")
NOSITE_TOKEN=$(echo "$nosite_token_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
NOSITE_ID=$(echo "$nosite_token_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])" 2>/dev/null || echo "")

nosite_code=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $NOSITE_TOKEN" "$BASE_URL/perm_test/")
if [ "$nosite_code" = "403" ]; then
    pass "Token without sites permission is denied"
else
    fail "Token without sites permission is denied" "got $nosite_code"
fi

# Wildcard site permission
wild_token_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$API_AUTH_TOKEN" \
    -d '{"name":"wildcard-token","permissions":{"api":true,"sites":["*"]}}' "$BASE_URL/_api/tokens")
WILD_TOKEN=$(echo "$wild_token_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
WILD_ID=$(echo "$wild_token_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])" 2>/dev/null || echo "")

wild_code=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $WILD_TOKEN" "$BASE_URL/perm_test/")
if [ "$wild_code" = "200" ] || [ "$wild_code" = "302" ] || [ "$wild_code" = "404" ]; then
    pass "Wildcard site permission grants access to any site"
else
    fail "Wildcard site permission grants access to any site" "got $wild_code"
fi

# Cleanup permission test tokens and sites
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$API_AUTH_TOKEN" "$BASE_URL/_api/tokens/$SITE_TOKEN_ID"
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$API_AUTH_TOKEN" "$BASE_URL/_api/tokens/$NOSITE_ID"
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$API_AUTH_TOKEN" "$BASE_URL/_api/tokens/$WILD_ID"
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$API_AUTH_TOKEN" "$BASE_URL/_api/sites/perm_test"
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$API_AUTH_TOKEN" "$BASE_URL/_api/sites/perm_other"

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
