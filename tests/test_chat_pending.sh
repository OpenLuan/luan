#!/usr/bin/env bash
# Chat pending user message: queue while busy, cancel_pending, connect history.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"
source "$SCRIPT_DIR/framework/env.sh"

PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Chat Pending Message Tests ==="

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123","activation_key":"testkey123"}' \
    "$BASE_URL/_api/auth/register" 2>/dev/null || true
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
if [ -z "$TOKEN" ]; then
    echo "  SKIP: no token"
    exit 77
fi

SLUG="pending_chat"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"name\":\"Pending Chat\",\"slug\":\"$SLUG\"}" "$BASE_URL/_api/sites"

# Configure slow mock provider so first turn stays busy ~2.5s
provider_base_url="${PROVIDER_BASE_URL:-$BASE_URL}"
slow_provider_body="{\"ai_providers\":[{\"name\":\"slow_prov\",\"type\":\"openai\",\"api_key\":\"test\",\"model\":\"slow-model\",\"base_url\":\"$provider_base_url/_test/providers/slow_model\",\"max_tokens\":256,\"context_length\":8000}]}"
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "$slow_provider_body" \
    "$BASE_URL/_api/config"
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"default_provider_slug_agent":"slow_prov","default_model_slug_agent":"slow-model"}' \
    "$BASE_URL/_api/user/prefs"

# Start a turn (async: returns {ok,session_id} immediately)
echo ""
echo "-- Queue while busy --"
start_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"first slow turn"}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
start_code=$(echo "$start_resp" | tail -1)
start_body=$(echo "$start_resp" | sed '$d')
if [ "$start_code" = "200" ] && echo "$start_body" | grep -q '"session_id"'; then
    pass "first message starts session (200 + session_id)"
else
    fail "first message starts session (200 + session_id)" "code=$start_code body=$start_body"
fi

# Wait until session is marked busy (connect history active / second POST queues)
queued=0
q_body=""
q_code=""
for _ in $(seq 1 40); do
    q_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
        -H "Cookie: luan_token=$TOKEN" \
        -d '{"message":"queued follow-up"}' \
        "$BASE_URL/_api/sites/$SLUG/chat")
    q_code=$(echo "$q_resp" | tail -1)
    q_body=$(echo "$q_resp" | sed '$d')
    if [ "$q_code" = "200" ] && echo "$q_body" | grep -q '"queued":true'; then
        queued=1
        break
    fi
    # If previous turn already finished, start another slow turn and retry
    if [ "$q_code" = "200" ] && echo "$q_body" | grep -q '"session_id"'; then
        sleep 0.1
        continue
    fi
    sleep 0.1
done
if [ "$queued" = "1" ] && echo "$q_body" | grep -q "queued follow-up"; then
    pass "busy session queues message (not 409)"
else
    fail "busy session queues message (not 409)" "code=$q_code body=$q_body"
fi

# Append merges into same pending blob
q2_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"second chunk"}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
if echo "$q2_resp" | grep -q '"queued":true' && echo "$q2_resp" | grep -q "second chunk"; then
    pass "second queue appends to pending blob"
else
    fail "second queue appends to pending blob" "$q2_resp"
fi

# connect history includes pending
sse=$(mktemp)
curl -s -N --max-time 3 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/$SLUG/chat" > "$sse" 2>/dev/null &
SSE_PID=$!
wait_for_file "$sse" 'pending' || true
kill $SSE_PID 2>/dev/null || true
wait $SSE_PID 2>/dev/null || true
if grep -q 'queued follow-up' "$sse" || grep -q '"pending"' "$sse"; then
    pass "connect history/SSE exposes pending text"
else
    fail "connect history/SSE exposes pending text" "$(head -c 500 "$sse")"
fi
rm -f "$sse"

# cancel_pending withdraws
echo ""
echo "-- cancel_pending --"
cancel_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"cancel_pending":true}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
if echo "$cancel_resp" | grep -q '"ok":true' \
    && echo "$cancel_resp" | grep -q "queued follow-up\|second chunk"; then
    pass "cancel_pending returns withdrawn text"
else
    fail "cancel_pending returns withdrawn text" "$cancel_resp"
fi

cancel2=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"cancel_pending":true}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
# second cancel: ok with null/empty text
if echo "$cancel2" | grep -q '"ok":true'; then
    pass "cancel_pending when empty still ok"
else
    fail "cancel_pending when empty still ok" "$cancel2"
fi

# Wait for slow session to finish so cleanup is clean
sleep 3

# messages array while busy still 409 — start another turn then try
start2=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"busy again"}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
sleep 0.15
conflict=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"messages":[{"role":"user","content":"rollback"}]}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
c_code=$(echo "$conflict" | tail -1)
if [ "$c_code" = "409" ]; then
    pass "messages mode still 409 while busy"
else
    fail "messages mode still 409 while busy" "code=$c_code body=$(echo "$conflict" | sed '$d')"
fi
sleep 3

# Server owns leftover pending after stop; next idle message merges it
# (client must never auto-POST leftover blobs on reconnect/switch).
echo ""
echo "-- leftover pending after stop merges on next idle send --"
start3=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"stop-pending turn"}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
SESSION3=$(echo "$start3" | python3 -c "import json,sys; print(json.load(sys.stdin).get('session_id',''))" 2>/dev/null || echo "")
sleep 0.15
q3=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"leftover-after-stop"}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
if echo "$q3" | grep -q '"queued":true' && echo "$q3" | grep -q "leftover-after-stop"; then
    pass "queue while busy for stop leftover"
else
    fail "queue while busy for stop leftover" "$q3"
fi
if [ -n "$SESSION3" ]; then
    curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
        -H "Cookie: luan_token=$TOKEN" \
        -d "{\"session_id\":\"$SESSION3\"}" \
        "$BASE_URL/_api/sites/$SLUG/chat/stop" || true
fi
sleep 0.5
# Snapshot: leftover must still be on server after stop (not auto-flushed).
hist_after_stop=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"history":true}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
if echo "$hist_after_stop" | grep -q "leftover-after-stop"; then
    pass "pending survives stop on server (history.pending)"
else
    fail "pending survives stop on server (history.pending)" "$(echo "$hist_after_stop" | head -c 400)"
fi
# Idle send of a different message should prepend leftover server-side.
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"new after stop"}' \
    "$BASE_URL/_api/sites/$SLUG/chat" || true
sleep 0.4
hist=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"history":true}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
if echo "$hist" | grep -q "leftover-after-stop" && echo "$hist" | grep -q "new after stop"; then
    pass "idle send merges leftover pending server-side"
else
    fail "idle send merges leftover pending server-side" "$(echo "$hist" | head -c 400)"
fi

# Delete site while pending exists; recreate same slug must not inherit queue.
echo ""
echo "-- delete/recreate clears pending for slug --"
start4=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"pending-before-delete turn"}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
sleep 0.15
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"message":"must-not-survive-delete"}' \
    "$BASE_URL/_api/sites/$SLUG/chat" || true
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG" || true
sleep 0.2
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"name\":\"Pending Chat 2\",\"slug\":\"$SLUG\"}" "$BASE_URL/_api/sites"
hist_recreate=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"history":true}' \
    "$BASE_URL/_api/sites/$SLUG/chat")
if echo "$hist_recreate" | grep -q "must-not-survive-delete"; then
    fail "recreate same slug does not inherit pending" "$(echo "$hist_recreate" | head -c 400)"
else
    pass "recreate same slug does not inherit pending"
fi

# Cleanup
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"clear":true}' "$BASE_URL/_api/sites/$SLUG/chat" || true
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG" || true
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"ai_providers":[]}' "$BASE_URL/_api/config" || true
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"default_provider_slug_agent":"","default_model_slug_agent":""}' \
    "$BASE_URL/_api/user/prefs" || true

echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
