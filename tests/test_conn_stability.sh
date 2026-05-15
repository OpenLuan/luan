#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"
source "$SCRIPT_DIR/framework/env.sh"

PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Connection Stability Tests ==="

# Get auth token (register if needed, or login)
TOKEN=""
register_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"conn_test_user","password":"testpass123","activation_key":"testkey123"}' \
    "$BASE_URL/_api/auth/register" 2>/dev/null || echo "{}")
TOKEN=$(echo "$register_resp" | python3 -c "import sys,json; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")

if [ -z "$TOKEN" ]; then
    login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
        -d '{"username":"conn_test_user","password":"testpass123"}' \
        "$BASE_URL/_api/auth/login" 2>/dev/null || echo "{}")
    TOKEN=$(echo "$login_resp" | python3 -c "import sys,json; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
fi

AUTH_HEADER="Cookie: luan_token=$TOKEN"

# Setup: create test site
curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "$AUTH_HEADER" \
    -d '{"name":"Conn Test","slug":"conn_test"}' "$BASE_URL/_api/sites"

# --- Handler that triggers GC and sleeps (simulates async work) ---
SLOW_HANDLER='function onGet(req, resp)
  fan.sleep(0.5)
  return {ok = true}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "$AUTH_HEADER" \
    -d "{\"path\":\"handle/slow.lua\",\"content\":$(echo "$SLOW_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/conn_test/files"

FAST_GC_HANDLER='function onGet(req, resp)
  return {n = math.random(1000)}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "$AUTH_HEADER" \
    -d "{\"path\":\"handle/fast_gc.lua\",\"content\":$(echo "$FAST_GC_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/conn_test/files"

wait_for_status "$BASE_URL/conn_test/fast_gc" "200" -H "$AUTH_HEADER"

# --- Test 1: Client disconnect during slow handler ---
echo ""
echo "-- Client disconnect during async handler --"

curl -s --max-time 0.2 -H "$AUTH_HEADER" "$BASE_URL/conn_test/slow" >/dev/null 2>&1 || true
sleep 1

# Server should still be alive
health_resp=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL/_api/auth/status" 2>/dev/null || echo "000")
if [ "$health_resp" = "200" ]; then
    pass "Server survives client disconnect during async handler"
else
    fail "Server survives client disconnect during async handler" "status returned $health_resp"
fi

# --- Test 2: Rapid connect/disconnect (keep-alive + GC pressure) ---
echo ""
echo "-- Rapid requests with GC pressure --"

ok_count=0
for i in $(seq 1 50); do
    code=$(curl -s -o /dev/null -w "%{http_code}" -H "$AUTH_HEADER" "$BASE_URL/conn_test/fast_gc" 2>/dev/null || echo "000")
    if [ "$code" = "200" ]; then
        ok_count=$((ok_count + 1))
    fi
done

if [ $ok_count -eq 50 ]; then
    pass "50 rapid requests with GC all returned 200"
else
    fail "50 rapid requests with GC all returned 200" "only $ok_count/50 succeeded"
fi

# --- Test 3: Multiple concurrent client disconnects ---
echo ""
echo "-- Concurrent client disconnects --"

for i in $(seq 1 10); do
    curl -s --max-time 0.1 -H "$AUTH_HEADER" "$BASE_URL/conn_test/slow" >/dev/null 2>&1 &
done
wait
sleep 1

health_resp2=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL/_api/auth/status" 2>/dev/null || echo "000")
if [ "$health_resp2" = "200" ]; then
    pass "Server survives 10 concurrent client disconnects"
else
    fail "Server survives 10 concurrent client disconnects" "status returned $health_resp2"
fi

# --- Test 4: fan.http cookiejar sandboxing ---
echo ""
echo "-- fan.http cookiejar sandboxing --"

HTTP_COOKIEJAR_HANDLER='function onGet(req, resp)
  local r = fan.http.get({url = "/fast_gc"})
  if not r then return {error = "request failed"} end
  local r2, err = fan.http.get({url = "/fast_gc", cookiejar = "../../etc/passwd"})
  if err then
    return {blocked = true, reason = err}
  end
  return {error = "escape not blocked"}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "$AUTH_HEADER" \
    -d "{\"path\":\"handle/http_cookie.lua\",\"content\":$(echo "$HTTP_COOKIEJAR_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/conn_test/files"

wait_for_status "$BASE_URL/conn_test/http_cookie" "200" -H "$AUTH_HEADER"

cookie_resp=$(curl -s -H "$AUTH_HEADER" "$BASE_URL/conn_test/http_cookie")
if echo "$cookie_resp" | grep -q '"blocked":true'; then
    pass "fan.http cookiejar path traversal is blocked"
else
    fail "fan.http cookiejar path traversal is blocked" "$cookie_resp"
fi

# --- Test 5: fan.http relative URL auto-prefix ---
echo ""
echo "-- fan.http relative URL prefix --"

HTTP_REL_HANDLER='function onGet(req, resp)
  local r = fan.http.get({url = "/fast_gc"})
  if not r then return {error = "request failed"} end
  if r.responseCode == 200 then
    return {ok = true, code = r.responseCode}
  end
  return {error = "unexpected code", code = r.responseCode, body = r.body and r.body:sub(1,200)}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "$AUTH_HEADER" \
    -d "{\"path\":\"handle/http_rel.lua\",\"content\":$(echo "$HTTP_REL_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/conn_test/files"

wait_for_status "$BASE_URL/conn_test/http_rel" "200" -H "$AUTH_HEADER"

rel_resp=$(curl -s -H "$AUTH_HEADER" "$BASE_URL/conn_test/http_rel")
if echo "$rel_resp" | grep -q '"ok":true'; then
    pass "fan.http relative URL auto-prefixes with slug path"
else
    fail "fan.http relative URL auto-prefixes with slug path" "$rel_resp"
fi

# --- Test 6: fan.http default cookiejar works ---
echo ""
echo "-- fan.http default cookiejar --"

HTTP_DEFAULT_CJ_HANDLER='function onGet(req, resp)
  local r = fan.http.get({url = "/fast_gc"})
  if not r then return {error = "request failed"} end
  return {ok = true, code = r.responseCode}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "$AUTH_HEADER" \
    -d "{\"path\":\"handle/http_default_cj.lua\",\"content\":$(echo "$HTTP_DEFAULT_CJ_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/conn_test/files"

wait_for_status "$BASE_URL/conn_test/http_default_cj" "200" -H "$AUTH_HEADER"

dcj_resp=$(curl -s -H "$AUTH_HEADER" "$BASE_URL/conn_test/http_default_cj")
if echo "$dcj_resp" | grep -q '"ok":true'; then
    pass "fan.http with default cookiejar works"
else
    fail "fan.http with default cookiejar works" "$dcj_resp"
fi

# --- Test 7: Handler error without reply (no memory leak) ---
echo ""
echo "-- Handler error without reply --"

ERROR_HANDLER='function onGet(req, resp)
  error("intentional crash")
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "$AUTH_HEADER" \
    -d "{\"path\":\"handle/crash.lua\",\"content\":$(echo "$ERROR_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/conn_test/files"

wait_for_status "$BASE_URL/conn_test/crash" "500" -H "$AUTH_HEADER" || true

# Hit the crashing handler 100 times — should not leak memory
for i in $(seq 1 100); do
    curl -s -o /dev/null -H "$AUTH_HEADER" "$BASE_URL/conn_test/crash" 2>/dev/null || true
done

# Server still alive?
post_crash_resp=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL/_api/auth/status" 2>/dev/null || echo "000")
if [ "$post_crash_resp" = "200" ]; then
    pass "Server survives 100 handler errors without reply"
else
    fail "Server survives 100 handler errors without reply" "status returned $post_crash_resp"
fi

# --- Test 8: Check ASAN log for errors ---
echo ""
echo "-- ASAN error check (post all tests) --"

if [ "${CAP_DOCKER:-0}" = "1" ] && [ -n "${APP_CONTAINER:-}" ] && command -v docker >/dev/null 2>&1; then
    if docker exec "$APP_CONTAINER" ls /root/asan.log* >/dev/null 2>&1; then
        asan_content=$(docker exec "$APP_CONTAINER" cat /root/asan.log* 2>/dev/null || echo "")
        if [ -n "$asan_content" ]; then
            fail "No ASAN errors" "ASAN detected memory issues: $(echo "$asan_content" | head -3)"
        else
            pass "No ASAN errors detected"
        fi
    else
        pass "No ASAN log files (no errors)"
    fi
else
    echo "  SKIP: ASAN check requires CAP_DOCKER=1, APP_CONTAINER, and docker"
fi

# --- Cleanup ---
curl -s -o /dev/null -X DELETE -H "$AUTH_HEADER" "$BASE_URL/_api/sites/conn_test"

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
