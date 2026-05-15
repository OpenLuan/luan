#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"
source "$SCRIPT_DIR/framework/env.sh"

PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

# Login to get token
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

echo "=== Chat Architecture Tests ==="

SLUG="test_site"

# Setup: create a test site
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Test Site","slug":"test_site"}' "$BASE_URL/_api/sites"

# --- Connect returns SSE with packetized history ---
echo ""
echo "-- Connect SSE --"

sse1=$(mktemp)
curl -s -N --max-time 5 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/$SLUG/chat" > "$sse1" 2>/dev/null &
SSE1_PID=$!

wait_for_file "$sse1" '"type":"history_end"'

if grep -q '"type":"history_begin"' "$sse1" && grep -q '"type":"history_end"' "$sse1"; then
    pass "Connect returns history_begin/history_end"
else
    fail "Connect returns history_begin/history_end" "$(cat "$sse1")"
fi

# Empty conversation: begin+end only (no type=message rows).
if ! grep -q '"type":"message"' "$sse1"; then
    pass "Empty history has no message packets"
else
    fail "Empty history has no message packets" "$(cat "$sse1")"
fi

# --- Second client connects ---
echo ""
echo "-- Multi-client Connect --"

sse2=$(mktemp)
curl -s -N --max-time 5 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/$SLUG/chat" > "$sse2" 2>/dev/null &
SSE2_PID=$!

wait_for_file "$sse2" '"type":"history_end"'

if grep -q '"type":"history_begin"' "$sse2" && grep -q '"type":"history_end"' "$sse2"; then
    pass "Second client receives history packets"
else
    fail "Second client receives history packets" "$(cat "$sse2")"
fi

# --- Clear broadcasts to both clients ---
echo ""
echo "-- Clear Broadcasts --"

clear_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"clear":true}' "$BASE_URL/_api/sites/$SLUG/chat")
clear_code=$(echo "$clear_resp" | tail -1)

if [ "$clear_code" = "200" ]; then
    pass "Clear returns 200"
else
    fail "Clear returns 200" "got $clear_code"
fi

# connect + clear each emit history_begin (poll count; wait_for_file matches the first)
begin1=0
for _ in $(seq 1 30); do
    begin1=$(grep -c '"type":"history_begin"' "$sse1" 2>/dev/null || echo "0")
    [ "$begin1" -ge 2 ] && break
    sleep 0.1
done
if [ "$begin1" -ge 2 ]; then
    pass "First client receives clear broadcast (2+ history_begin)"
else
    fail "First client receives clear broadcast (2+ history_begin)" "got $begin1 history_begin"
fi

begin2=0
for _ in $(seq 1 30); do
    begin2=$(grep -c '"type":"history_begin"' "$sse2" 2>/dev/null || echo "0")
    [ "$begin2" -ge 2 ] && break
    sleep 0.1
done
if [ "$begin2" -ge 2 ]; then
    pass "Second client receives clear broadcast"
else
    fail "Second client receives clear broadcast" "got $begin2 history_begin"
fi

kill $SSE1_PID 2>/dev/null || true
kill $SSE2_PID 2>/dev/null || true
wait $SSE1_PID 2>/dev/null || true
wait $SSE2_PID 2>/dev/null || true
rm -f "$sse1" "$sse2"

# --- Messages returns JSON (not SSE) ---
echo ""
echo "-- Messages Returns JSON --"

msg_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"messages":[{"role":"user","content":"hi"}]}' "$BASE_URL/_api/sites/$SLUG/chat")
msg_code=$(echo "$msg_resp" | tail -1)
msg_body=$(echo "$msg_resp" | sed '$d')

if [ "$msg_code" = "400" ]; then
    pass "Messages without AI config returns 400"
else
    if [ "$msg_code" = "200" ] && echo "$msg_body" | grep -q '"ok":true'; then
        pass "Messages returns JSON {ok: true}"
    else
        fail "Messages returns expected response" "code=$msg_code body=$msg_body"
    fi
fi

if echo "$msg_body" | grep -q "application/json\|error\|ok"; then
    pass "Messages response is JSON (not SSE stream)"
else
    fail "Messages response is JSON (not SSE stream)" "$msg_body"
fi

# --- Connect with history after save ---
echo ""
echo "-- Connect Shows Saved History --"

curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"save":true,"messages":[{"role":"user","content":"test msg"},{"role":"assistant","content":"reply"}]}' \
    "$BASE_URL/_api/sites/$SLUG/chat" > /dev/null

sse3=$(mktemp)
curl -s -N --max-time 3 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/$SLUG/chat" > "$sse3" 2>/dev/null &
SSE3_PID=$!

wait_for_file "$sse3" '"test msg"'

if grep -q '"type":"message"' "$sse3" && grep -q '"test msg"' "$sse3"; then
    pass "Connect returns saved history with user message"
else
    fail "Connect returns saved history with user message" "$(cat "$sse3")"
fi

if grep -q '"reply"' "$sse3"; then
    pass "Connect returns saved history with assistant message"
else
    fail "Connect returns saved history with assistant message" "$(cat "$sse3")"
fi

kill $SSE3_PID 2>/dev/null || true
wait $SSE3_PID 2>/dev/null || true
rm -f "$sse3"

# --- Save broadcasts to connected clients ---
echo ""
echo "-- Save Broadcasts --"

sse4=$(mktemp)
curl -s -N --max-time 5 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/$SLUG/chat" > "$sse4" 2>/dev/null &
SSE4_PID=$!

wait_for_file "$sse4" '"type":"history_end"'

curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"save":true,"messages":[{"role":"user","content":"rollback msg"},{"role":"assistant","content":"rollback reply"}]}' \
    "$BASE_URL/_api/sites/$SLUG/chat" > /dev/null

wait_for_file "$sse4" '"rollback msg"'

if grep -q '"rollback msg"' "$sse4"; then
    pass "Save broadcasts updated history to connected client"
else
    fail "Save broadcasts updated history to connected client" "$(cat "$sse4")"
fi

count=0
for _ in $(seq 1 30); do
    count=$(grep -c '"type":"history_begin"' "$sse4" 2>/dev/null || echo "0")
    [ "$count" -ge 2 ] && break
    sleep 0.1
done
if [ "$count" -ge 2 ]; then
    pass "Connected client receives 2 history_begin (connect + save)"
else
    fail "Connected client receives 2 history_begin (connect + save)" "got $count"
fi

kill $SSE4_PID 2>/dev/null || true
wait $SSE4_PID 2>/dev/null || true
rm -f "$sse4"

# --- Clean up ---
curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"clear":true}' "$BASE_URL/_api/sites/$SLUG/chat" > /dev/null
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG"

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
