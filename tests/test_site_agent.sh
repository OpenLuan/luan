#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Site Agent Tests ==="

# Get root token
root_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
ROOT_TOKEN=$(echo "$root_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# Create admin user via root
curl -s -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"username":"site_admin","password":"admin123","role":"admin"}' "$BASE_URL/_api/users" > /dev/null

# Login as admin
admin_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"site_admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
ADMIN_TOKEN=$(echo "$admin_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# Create regular user and get token
curl -s -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"username":"sa_user","password":"user123","role":"user"}' "$BASE_URL/_api/users" > /dev/null
user_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"sa_user","password":"user123"}' "$BASE_URL/_api/auth/login")
USER_TOKEN=$(echo "$user_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# --- Auth: admin can access ---
echo ""
echo "-- Auth: admin role access --"

admin_sse=$(mktemp)
curl -s -N --max-time 3 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ADMIN_TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/__workspace_agent__/chat" > "$admin_sse" 2>/dev/null &
ADMIN_SSE_PID=$!
wait_for_file "$admin_sse" '"type":"history_end"'

if grep -q '"type":"history_begin"' "$admin_sse" && grep -q '"type":"history_end"' "$admin_sse"; then
    pass "Admin can connect to workspace-agent SSE"
else
    fail "Admin can connect to workspace-agent SSE" "$(cat "$admin_sse")"
fi

kill $ADMIN_SSE_PID 2>/dev/null || true
wait $ADMIN_SSE_PID 2>/dev/null || true
rm -f "$admin_sse"

# --- Auth: root can access ---
echo ""
echo "-- Auth: root role access --"

root_sse=$(mktemp)
curl -s -N --max-time 3 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ROOT_TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/__workspace_agent__/chat" > "$root_sse" 2>/dev/null &
ROOT_SSE_PID=$!
wait_for_file "$root_sse" '"type":"history_end"'

if grep -q '"type":"history_begin"' "$root_sse" && grep -q '"type":"history_end"' "$root_sse"; then
    pass "Root user can connect to workspace-agent SSE"
else
    fail "Root user can connect to workspace-agent SSE" "$(cat "$root_sse")"
fi

kill $ROOT_SSE_PID 2>/dev/null || true
wait $ROOT_SSE_PID 2>/dev/null || true
rm -f "$root_sse"

# --- Auth: regular user can access ---
echo ""
echo "-- Auth: user role access --"

user_sse=$(mktemp)
curl -s -N --max-time 3 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$USER_TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/__workspace_agent__/chat" > "$user_sse" 2>/dev/null &
USER_SSE_PID=$!
wait_for_file "$user_sse" '"type":"history_end"'

if grep -q '"type":"history_begin"' "$user_sse" && grep -q '"type":"history_end"' "$user_sse"; then
    pass "Regular user can connect to workspace-agent SSE"
else
    fail "Regular user can connect to workspace-agent SSE" "$(cat "$user_sse")"
fi

kill $USER_SSE_PID 2>/dev/null || true
wait $USER_SSE_PID 2>/dev/null || true
rm -f "$user_sse"

# --- Auth: no auth denied ---
echo ""
echo "-- Auth: unauthenticated denied --"

noauth_connect=$(curl -s -w "\n%{http_code}" --max-time 3 -X POST -H "Content-Type: application/json" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/__workspace_agent__/chat")
noauth_code=$(echo "$noauth_connect" | tail -1)

if [ "$noauth_code" = "401" ]; then
    pass "Unauthenticated request gets 401"
else
    fail "Unauthenticated request gets 401" "got $noauth_code"
fi

# --- Connect returns SSE with packetized history ---
echo ""
echo "-- Connect SSE stream --"

sse_out=$(mktemp)
curl -s -N --max-time 3 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ADMIN_TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/__workspace_agent__/chat" > "$sse_out" 2>/dev/null &
SSE_PID=$!

wait_for_file "$sse_out" '"type":"history_end"'

if grep -q '"type":"history_begin"' "$sse_out" && grep -q '"type":"history_end"' "$sse_out"; then
    pass "Connect returns history_begin/history_end"
else
    fail "Connect returns history_begin/history_end" "$(cat "$sse_out")"
fi

if ! grep -q '"type":"message"' "$sse_out"; then
    pass "Empty history has no message packets"
else
    fail "Empty history has no message packets" "$(cat "$sse_out")"
fi

kill $SSE_PID 2>/dev/null || true
wait $SSE_PID 2>/dev/null || true
rm -f "$sse_out"

# --- Clear works ---
echo ""
echo "-- Clear --"

clear_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ADMIN_TOKEN" \
    -d '{"clear":true}' "$BASE_URL/_api/sites/__workspace_agent__/chat")
clear_code=$(echo "$clear_resp" | tail -1)

if [ "$clear_code" = "200" ]; then
    pass "Clear returns 200"
else
    fail "Clear returns 200" "got $clear_code"
fi

# --- Messages without AI config returns 400 ---
echo ""
echo "-- Messages without AI returns 400 --"

msg_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ADMIN_TOKEN" \
    -d '{"messages":[{"role":"user","content":"list all sites"}]}' "$BASE_URL/_api/sites/__workspace_agent__/chat")
msg_code=$(echo "$msg_resp" | tail -1)
msg_body=$(echo "$msg_resp" | sed '$d')

if [ "$msg_code" = "400" ]; then
    pass "Messages without AI config returns 400"
else
    fail "Messages without AI config returns 400" "code=$msg_code body=$msg_body"
fi

# --- Stop without session ---
echo ""
echo "-- Stop --"

stop_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$ADMIN_TOKEN" \
    -d '{"session_id":"nonexistent"}' "$BASE_URL/_api/sites/__workspace_agent__/chat/stop")
stop_code=$(echo "$stop_resp" | tail -1)
stop_body=$(echo "$stop_resp" | sed '$d')

if [ "$stop_code" = "200" ]; then
    pass "Stop returns 200 (no-op for non-existent session)"
else
    fail "Stop returns 200" "code=$stop_code body=$stop_body"
fi

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
