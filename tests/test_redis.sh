#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
REDIS_CONTAINER="${REDIS_CONTAINER:-}"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Redis Tests ==="

REDIS_USER="redis_user_$$"

# --- Register and verify session works through Redis ---
echo ""
echo "-- Redis-backed auth --"

reg_resp=$(curl -s -X POST "$BASE_URL/_api/auth/register" \
    -H "Content-Type: application/json" \
    -d "{\"username\":\"$REDIS_USER\",\"password\":\"pass123456\"}")

TOKEN=$(echo "$reg_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
if [ -n "$TOKEN" ]; then
    pass "Register returns token (Redis SET)"
else
    fail "Register returns token (Redis SET)" "$reg_resp"
fi

# Verify token works (Redis GET)
me_resp=$(curl -s -H "Authorization: Bearer $TOKEN" "$BASE_URL/_api/auth/me")
if echo "$me_resp" | grep -q "\"username\":\"$REDIS_USER\""; then
    pass "Token valid via Redis GET"
else
    fail "Token valid via Redis GET" "$me_resp"
fi

# --- Login and verify ---
echo ""
echo "-- Login with Redis --"

login_resp=$(curl -s -X POST "$BASE_URL/_api/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"username\":\"$REDIS_USER\",\"password\":\"pass123456\"}")

TOKEN2=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
if [ -n "$TOKEN2" ]; then
    pass "Login returns token"
else
    fail "Login returns token" "$login_resp"
fi

me2_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN2" "$BASE_URL/_api/auth/me")
if [ "$me2_code" = "200" ]; then
    pass "Login token valid"
else
    fail "Login token valid" "got $me2_code"
fi

# --- Exclusive login invalidates via Redis ---
echo ""
echo "-- Exclusive login with Redis --"

excl_resp=$(curl -s -X POST "$BASE_URL/_api/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"username\":\"$REDIS_USER\",\"password\":\"pass123456\",\"exclusive\":true}")

TOKEN3=$(echo "$excl_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
if [ -n "$TOKEN3" ]; then
    pass "Exclusive login returns token"
else
    fail "Exclusive login returns token" "$excl_resp"
fi

old_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN2" "$BASE_URL/_api/auth/me")
if [ "$old_code" = "401" ]; then
    pass "Exclusive login invalidates old tokens (Redis del_prefix)"
else
    fail "Exclusive login invalidates old tokens (Redis del_prefix)" "got $old_code"
fi

new_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN3" "$BASE_URL/_api/auth/me")
if [ "$new_code" = "200" ]; then
    pass "Exclusive login new token valid"
else
    fail "Exclusive login new token valid" "got $new_code"
fi

# --- Logout all via Redis ---
echo ""
echo "-- Logout all with Redis --"

login4_resp=$(curl -s -X POST "$BASE_URL/_api/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"username\":\"$REDIS_USER\",\"password\":\"pass123456\"}")
TOKEN4=$(echo "$login4_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")

logout_resp=$(curl -s -X POST "$BASE_URL/_api/auth/logout" \
    -H "Authorization: Bearer $TOKEN4" \
    -H "Content-Type: application/json" \
    -d '{"all":true}')

if echo "$logout_resp" | grep -q '"ok"'; then
    pass "Logout all succeeds"
else
    fail "Logout all succeeds" "$logout_resp"
fi

after_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN4" "$BASE_URL/_api/auth/me")
if [ "$after_code" = "401" ]; then
    pass "Token invalid after logout all"
else
    fail "Token invalid after logout all" "got $after_code"
fi

# --- Redis fallback test ---
echo ""
echo "-- Redis fallback to memory --"

if [ -n "$REDIS_CONTAINER" ]; then
    # Login before stopping Redis
    login5_resp=$(curl -s -X POST "$BASE_URL/_api/auth/login" \
        -H "Content-Type: application/json" \
        -d "{\"username\":\"$REDIS_USER\",\"password\":\"pass123456\"}")
    TOKEN5=$(echo "$login5_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")

    if [ -n "$TOKEN5" ]; then
        pass "Login before Redis stop"
    else
        fail "Login before Redis stop" "$login5_resp"
    fi

    # Stop Redis
    docker stop "$REDIS_CONTAINER" >/dev/null 2>&1 || true
    sleep 4

    # Token should still work via memory fallback (first request triggers timeout + fallback)
    fallback_code=$(curl -s -m 10 -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN5" "$BASE_URL/_api/auth/me")
    if [ "$fallback_code" = "200" ]; then
        pass "Token valid via memory fallback after Redis down"
    else
        fail "Token valid via memory fallback after Redis down" "got $fallback_code"
    fi

    # New login should also work (writes to memory)
    login6_resp=$(curl -s -m 10 -X POST "$BASE_URL/_api/auth/login" \
        -H "Content-Type: application/json" \
        -d "{\"username\":\"$REDIS_USER\",\"password\":\"pass123456\"}")
    TOKEN6=$(echo "$login6_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
    if [ -n "$TOKEN6" ]; then
        pass "Login works with Redis down (memory fallback)"
    else
        fail "Login works with Redis down (memory fallback)" "$login6_resp"
    fi

    # Restart Redis
    docker start "$REDIS_CONTAINER" >/dev/null 2>&1 || true
    sleep 2

    # New login should work again with Redis
    login7_resp=$(curl -s -X POST "$BASE_URL/_api/auth/login" \
        -H "Content-Type: application/json" \
        -d "{\"username\":\"$REDIS_USER\",\"password\":\"pass123456\"}")
    TOKEN7=$(echo "$login7_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
    if [ -n "$TOKEN7" ]; then
        pass "Login works after Redis restored"
    else
        fail "Login works after Redis restored" "$login7_resp"
    fi
else
    echo "  SKIP: REDIS_CONTAINER not set, skipping fallback tests"
fi

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
