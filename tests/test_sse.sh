#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== SSE Tests ==="

# --- Basic SSE streaming ---
echo ""
echo "-- SSE Stream --"
tmpfile=$(mktemp)

curl -s -N --max-time 35 "$BASE_URL/_test/sse" > "$tmpfile" 2>/dev/null &
SSE_PID=$!

# Wait for pending_tool event
wait_for_file "$tmpfile" "pending_tool" || true

if grep -q '"type":"connected"' "$tmpfile"; then
    pass "SSE sends connected event"
else
    fail "SSE sends connected event"
fi

if grep -q '"type":"tool_call"' "$tmpfile"; then
    pass "SSE sends server tool_call event"
else
    fail "SSE sends server tool_call event"
fi

if grep -q '"type":"tool_result"' "$tmpfile"; then
    pass "SSE sends tool_result event"
else
    fail "SSE sends tool_result event"
fi

if grep -q '"type":"pending_tool"' "$tmpfile"; then
    pass "SSE sends pending_tool for client execution"
else
    fail "SSE sends pending_tool for client execution"
    kill $SSE_PID 2>/dev/null || true
    wait $SSE_PID 2>/dev/null || true
    rm -f "$tmpfile"
    echo ""
    echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
    exit $FAILED
fi

# --- Cross-request communication ---
echo ""
echo "-- Client Tool Result via POST --"

TOOL_ID=$(grep "pending_tool" "$tmpfile" | head -1 | sed 's/^data: //' | python3 -c "import sys,json; print(json.load(sys.stdin)['tool_call_id'])" 2>/dev/null || echo "")

if [ -z "$TOOL_ID" ]; then
    fail "Extract tool_call_id from pending_tool" "could not parse"
    kill $SSE_PID 2>/dev/null || true
    wait $SSE_PID 2>/dev/null || true
    rm -f "$tmpfile"
    echo ""
    echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
    exit $FAILED
fi

pass "Extract tool_call_id: $TOOL_ID"

# POST the tool result
post_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -d "{\"tool_call_id\":\"$TOOL_ID\",\"content\":\"My Page Title\"}" \
    "$BASE_URL/_test/sse")
post_code=$(echo "$post_resp" | tail -1)
post_body=$(echo "$post_resp" | sed '$d')

if [ "$post_code" = "200" ] && echo "$post_body" | grep -q '"ok":true'; then
    pass "POST tool result returns 200 ok"
else
    fail "POST tool result returns 200 ok" "code=$post_code body=$post_body"
fi

# Wait for SSE stream to complete
wait_for_file "$tmpfile" '"type":"done"' || true
kill $SSE_PID 2>/dev/null || true
wait $SSE_PID 2>/dev/null || true

# --- Verify full flow ---
echo ""
echo "-- Full Flow Verification --"

if grep -q '"type":"client_tool_result"' "$tmpfile"; then
    pass "SSE receives client_tool_result after POST"
else
    fail "SSE receives client_tool_result after POST"
fi

if grep -q '"My Page Title"' "$tmpfile"; then
    pass "Client result content propagated correctly"
else
    fail "Client result content propagated correctly"
fi

if grep -q '"type":"done"' "$tmpfile"; then
    pass "SSE stream completes with done event"
else
    fail "SSE stream completes with done event"
fi

rm -f "$tmpfile"

# --- POST validation ---
echo ""
echo "-- POST Validation --"

empty_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$BASE_URL/_test/sse")
if [ "$empty_code" = "400" ]; then
    pass "POST with empty body returns 400"
else
    fail "POST with empty body returns 400" "got $empty_code"
fi

invalid_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -d '{"bad":"data"}' "$BASE_URL/_test/sse")
if [ "$invalid_code" = "400" ]; then
    pass "POST without tool_call_id returns 400"
else
    fail "POST without tool_call_id returns 400" "got $invalid_code"
fi

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
