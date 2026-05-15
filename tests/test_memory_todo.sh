#!/usr/bin/env bash
# Durable agent memory (HTTP + tools) and session todo tools.
# Tools use POST /_api/sites/:slug/execute_tool (live service event loop).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Memory & Session Todo Tests ==="

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123","activation_key":"testkey123"}' \
    "$BASE_URL/_api/auth/register" 2>/dev/null || true
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
if [ -z "$TOKEN" ]; then
    echo "  SKIP: Could not get auth token"
    exit 77
fi

SLUG="mem_todo_test"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"name\":\"Memory Todo Test\",\"slug\":\"$SLUG\"}" "$BASE_URL/_api/sites"

# Agent tools under live HTTP event loop (no docker-exec bare lua).
run_tool() {
    local tool="$1"
    local args_json="${2:-}"
    [ -z "$args_json" ] && args_json="{}"
    local body
    body=$(python3 -c "import json,sys; print(json.dumps({'name':sys.argv[1],'args':json.loads(sys.argv[2])}))" "$tool" "$args_json")
    if [ -z "$body" ]; then
        echo '{"error":"test harness: empty execute_tool body"}'
        return 0
    fi
    printf '%s' "$body" | curl -s -X POST -H "Content-Type: application/json" \
        -H "Cookie: luan_token=$TOKEN" \
        --data-binary @- \
        "$BASE_URL/_api/sites/$SLUG/execute_tool"
}

# ---------------------------------------------------------------------------
# HTTP: site memory CRUD
# ---------------------------------------------------------------------------
echo ""
echo "-- Site memory HTTP CRUD --"

create_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"key":"deploy-policy","category":"constraint","importance":5,"content":"Never push without review"}' \
    "$BASE_URL/_api/sites/$SLUG/memory")
create_code=$(echo "$create_resp" | tail -1)
create_body=$(echo "$create_resp" | sed '$d')
MEM_ID=$(echo "$create_body" | python3 -c "import json,sys; d=json.load(sys.stdin); print((d.get('item') or {}).get('id',''))" 2>/dev/null || echo "")

if [ "$create_code" = "200" ] && [ -n "$MEM_ID" ] && echo "$create_body" | grep -q '"ok":true'; then
    pass "POST /sites/:slug/memory creates entry"
else
    fail "POST /sites/:slug/memory creates entry" "code=$create_code body=$create_body"
fi

list_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG/memory")
if echo "$list_resp" | grep -q "Never push without review" && echo "$list_resp" | grep -q "deploy-policy"; then
    pass "GET /sites/:slug/memory lists entry"
else
    fail "GET /sites/:slug/memory lists entry" "$list_resp"
fi

# Stable key upsert
upsert_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"key":"deploy-policy","category":"constraint","importance":5,"content":"Never push without explicit request"}' \
    "$BASE_URL/_api/sites/$SLUG/memory")
upsert_id=$(echo "$upsert_resp" | python3 -c "import json,sys; d=json.load(sys.stdin); print((d.get('item') or {}).get('id',''))" 2>/dev/null || echo "")
if [ -n "$upsert_id" ] && [ "$upsert_id" = "$MEM_ID" ]; then
    pass "memory key upsert keeps same id"
else
    fail "memory key upsert keeps same id" "old=$MEM_ID new=$upsert_id body=$upsert_resp"
fi

get_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG/memory/$MEM_ID")
if echo "$get_resp" | grep -q "explicit request"; then
    pass "GET memory by id returns updated content"
else
    fail "GET memory by id returns updated content" "$get_resp"
fi

# Partial metadata update (no content) should not require compress
put_resp=$(curl -s -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"category":"constraint","importance":3}' \
    "$BASE_URL/_api/sites/$SLUG/memory/$MEM_ID")
if echo "$put_resp" | grep -q '"ok":true' && echo "$put_resp" | grep -q "explicit request"; then
    pass "PUT memory metadata-only preserves content"
else
    fail "PUT memory metadata-only preserves content" "$put_resp"
fi

# Budget fields on list
budget=$(echo "$list_resp" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('budget',0))" 2>/dev/null || echo "0")
if [ "$budget" -ge 256 ] 2>/dev/null; then
    pass "memory list includes injection budget (>=256)"
else
    fail "memory list includes injection budget (>=256)" "budget=$budget list=$list_resp"
fi

# Over-budget create: each entry is <=128 chars, but accumulated content
# exceeds the fallback minimum budget (context_length=1 -> 256 chars).
fill_payload=$(python3 - <<'PY'
import json
print(json.dumps({"key": "budget-fill", "content": "X" * 120, "context_length": 1, "confirm_compress": True}))
PY
)
curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "$fill_payload" \
    "$BASE_URL/_api/sites/$SLUG/memory" >/dev/null
big_payload=$(python3 - <<'PY'
import json
print(json.dumps({"key": "big-note", "content": "Y" * 120, "context_length": 1}))
PY
)
big_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "$big_payload" \
    "$BASE_URL/_api/sites/$SLUG/memory")
if echo "$big_resp" | grep -q 'needs_compress_confirm'; then
    pass "over-budget memory create needs_compress_confirm"
else
    fail "over-budget memory create needs_compress_confirm" "$big_resp"
fi

# confirm_compress=true allows write
ok_big=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"key":"compressed-note","content":"short after compress","confirm_compress":true}' \
    "$BASE_URL/_api/sites/$SLUG/memory")
if echo "$ok_big" | grep -q '"ok":true'; then
    pass "confirm_compress=true allows over-budget path write"
else
    fail "confirm_compress=true allows over-budget path write" "$ok_big"
fi

del_code=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
    -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/$SLUG/memory/$MEM_ID")
if [ "$del_code" = "200" ]; then
    pass "DELETE memory returns 200"
else
    fail "DELETE memory returns 200" "got $del_code"
fi

list_after=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG/memory")
if echo "$list_after" | grep -q "deploy-policy"; then
    fail "deleted memory no longer listed" "$list_after"
else
    pass "deleted memory no longer listed"
fi

# WA memory via unified sites/__workspace_agent__/memory (+ legacy alias)
echo ""
echo "-- WA memory HTTP (sites/__workspace_agent__/memory) --"
WA_SLUG="__workspace_agent__"
ws_create=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"key":"ws-pref","category":"preference","content":"Prefer Chinese replies"}' \
    "$BASE_URL/_api/sites/$WA_SLUG/memory")
if echo "$ws_create" | grep -q '"ok":true'; then
    pass "POST sites/__workspace_agent__/memory creates entry"
else
    fail "POST sites/__workspace_agent__/memory creates entry" "$ws_create"
fi
ws_list=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$WA_SLUG/memory")
if echo "$ws_list" | grep -q "Prefer Chinese replies"; then
    pass "GET sites/__workspace_agent__/memory lists entry"
else
    fail "GET sites/__workspace_agent__/memory lists entry" "$ws_list"
fi
# Legacy alias still works
ws_legacy=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/workspace-agent/memory")
if echo "$ws_legacy" | grep -q "Prefer Chinese replies"; then
    pass "GET workspace-agent/memory legacy alias lists entry"
else
    fail "GET workspace-agent/memory legacy alias lists entry" "$ws_legacy"
fi

# ---------------------------------------------------------------------------
# Tools via POST /_api/sites/:slug/execute_tool (memory / todo action tools)
# ---------------------------------------------------------------------------
echo ""
echo "-- memory action tool --"
add_out=$(run_tool "memory" '{"action":"add","key":"tool-key","category":"fact","content":"tool wrote this","importance":4}')
if echo "$add_out" | grep -q '"ok":true' && echo "$add_out" | grep -q '"id"' \
    && ! echo "$add_out" | grep -q 'tool wrote this'; then
    pass "memory add action returns slim {ok,id}"
else
    fail "memory add action returns slim {ok,id}" "$add_out"
fi
TOOL_MEM_ID=$(echo "$add_out" | python3 -c "import json,sys; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo "")

list_tool=$(run_tool "memory" '{"action":"list"}')
if echo "$list_tool" | grep -q "tool wrote this"; then
    pass "memory list action sees added entry"
else
    fail "memory list action sees added entry" "$list_tool"
fi

search_tool=$(run_tool "memory" '{"action":"search","q":"tool wrote"}')
if echo "$search_tool" | grep -q "tool wrote this"; then
    pass "memory search action finds entry"
else
    fail "memory search action finds entry" "$search_tool"
fi

# Whitespace tokens are OR'd: any one token matching content/key/tags is enough.
search_or=$(run_tool "memory" '{"action":"search","q":"wiki sync liquid glass tool wrote results"}')
if echo "$search_or" | grep -q "tool wrote this"; then
    pass "memory search action OR-matches any whitespace token"
else
    fail "memory search action OR-matches any whitespace token" "$search_or"
fi

upd_out=$(run_tool "memory" '{"action":"update","key":"tool-key","content":"tool updated content"}')
if echo "$upd_out" | grep -q '"ok":true' && ! echo "$upd_out" | grep -q 'tool updated content'; then
    pass "memory update action returns slim {ok,id}"
else
    fail "memory update action returns slim {ok,id}" "$upd_out"
fi

get_tool=$(run_tool "memory" '{"action":"get","key":"tool-key"}')
if echo "$get_tool" | grep -q "tool updated content"; then
    pass "memory get action by key returns updated content"
else
    fail "memory get action by key returns updated content" "$get_tool"
fi

# prompt_block is service-internal; assert inject-all via tools:
# bulk add short entries, list returns every body (no omit / budget drop).
for i in 1 2 3 4 5; do
    run_tool "memory" "$(python3 -c "import json,sys; print(json.dumps({'action':'add','key':'bulk-'+sys.argv[1],'category':'note','content':'memory body '+sys.argv[1],'importance':3}))" "$i")" >/dev/null
done
bulk_list=$(run_tool "memory" '{"action":"list"}')
bulk_count=$(echo "$bulk_list" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items=d.get('items') or d.get('result') or []
if isinstance(items, dict):
    items=items.get('items') or []
bodies=[(it.get('content') or '') for it in items]
print(sum(1 for b in bodies if b.startswith('memory body ')))
" 2>/dev/null || echo "0")
if [ "$bulk_count" = "5" ] \
    && echo "$bulk_list" | grep -q "memory body 1" \
    && echo "$bulk_list" | grep -q "memory body 5" \
    && ! echo "$bulk_list" | grep -q "more not injected"; then
    pass "memory list retains all bulk entries for prompt inject (no omit)"
else
    fail "memory list retains all bulk entries for prompt inject (no omit)" "count=$bulk_count body=$(echo "$bulk_list" | head -c 400)"
fi

# Per-entry content cap: entries over 128 Unicode characters are rejected.
big_tool=$(run_tool "memory" "$(python3 -c "import json; print(json.dumps({'action':'add','key':'tool-big','content':'Z'*129}))")")
if echo "$big_tool" | grep -qi '128 characters'; then
    pass "memory add action rejects over-128-char write"
else
    fail "memory add action rejects over-128-char write" "$big_tool"
fi

# Tool total budget gate: single entry is under 128 chars, but accumulated
# memory exceeds fallback budget (context_length=1 -> min budget 256).
budget_tool=$(run_tool "memory" "$(python3 -c "import json; print(json.dumps({'action':'add','key':'tool-budget','content':'B'*120,'context_length':1}))")")
if echo "$budget_tool" | grep -qi 'over budget'; then
    pass "memory add action rejects over total budget"
else
    fail "memory add action rejects over total budget" "$budget_tool"
fi

# Metadata-only update on the existing tool-key entry must NOT be gated,
# even if the store is currently near/over budget.
meta_upd=$(run_tool "memory" '{"action":"update","key":"tool-key","importance":2}')
if echo "$meta_upd" | grep -q '"ok":true'; then
    pass "memory update action metadata-only bypasses budget gate"
else
    fail "memory update action metadata-only bypasses budget gate" "$meta_upd"
fi

del_tool=$(run_tool "memory" '{"action":"delete","key":"tool-key"}')
if echo "$del_tool" | grep -q '"ok":true'; then
    pass "memory delete action ok"
else
    fail "memory delete action ok" "$del_tool"
fi

echo ""
echo "-- todo action tool --"
t1=$(run_tool "todo" '{"action":"add","title":"First task","details":"do A"}')
if echo "$t1" | grep -q '"ok":true' && echo "$t1" | grep -q '"id"' \
    && ! echo "$t1" | grep -q 'First task'; then
    pass "todo add action returns slim {ok,id}"
else
    fail "todo add action returns slim {ok,id}" "$t1"
fi
T1_ID=$(echo "$t1" | python3 -c "import json,sys; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo "")

t2=$(run_tool "todo" '{"action":"add","title":"Second task"}')
T2_ID=$(echo "$t2" | python3 -c "import json,sys; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo "")
if [ -n "$T2_ID" ]; then
    pass "todo add action second item"
else
    fail "todo add action second item" "$t2"
fi

tlist=$(run_tool "todo" '{"action":"list"}')
t1_status=$(echo "$tlist" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items=d.get('items') or []
for it in items:
    if it.get('id')=='$T1_ID':
        print(it.get('status','')); break
" 2>/dev/null || echo "")
if [ "$t1_status" = "in_progress" ]; then
    pass "first todo auto-starts as in_progress"
else
    fail "first todo auto-starts as in_progress" "status=$t1_status list=$tlist"
fi

tupd=$(run_tool "todo" "$(python3 -c "import json,sys; print(json.dumps({'action':'update','id':sys.argv[1],'details':'do A updated'}))" "$T1_ID")")
if echo "$tupd" | grep -q '"ok":true'; then
    pass "todo update action returns ok"
else
    fail "todo update action returns ok" "$tupd"
fi

tdone=$(run_tool "todo" "$(python3 -c "import json,sys; print(json.dumps({'action':'update','id':sys.argv[1],'status':'done'}))" "$T1_ID")")
next_id=$(echo "$tdone" | python3 -c "import json,sys; d=json.load(sys.stdin); n=d.get('next') or {}; print(n.get('id',''))" 2>/dev/null || echo "")
msg=$(echo "$tdone" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('message') or '')" 2>/dev/null || echo "")
if echo "$tdone" | grep -q '"ok":true' && [ "$next_id" = "$T2_ID" ] && echo "$msg" | grep -qi 'continue'; then
    pass "todo update action status=done promotes next item with message"
else
    fail "todo update action status=done promotes next item with message" "next=$next_id msg=$msg body=$tdone"
fi

# prompt_block injects only current task; assert via todo action=list ordering/status.
tboard=$(run_tool "todo" '{"action":"list"}')
board_check=$(echo "$tboard" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items=d.get('items') or []
# in_progress first is what prompt_block uses as current
active=[it for it in items if it.get('status')=='in_progress']
print('ok' if (
    len(active)==1
    and active[0].get('id')=='$T2_ID'
    and active[0].get('title')=='Second task'
    and active[0].get('id')
    and not any(it.get('id')=='$T1_ID' and it.get('status')=='in_progress' for it in items)
) else 'bad')
" 2>/dev/null || echo "bad")
if [ "$board_check" = "ok" ]; then
    pass "todo board current task is Second task (prompt inject source)"
else
    fail "todo board current task is Second task (prompt inject source)" "$(echo "$tboard" | head -c 400)"
fi

# Clear conversation wipes todos but not memory
echo ""
echo "-- clear conversation: wipe todos, keep memory --"
run_tool "memory" '{"action":"add","key":"survive-clear","content":"must survive clear"}' >/dev/null
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"clear":true}' "$BASE_URL/_api/sites/$SLUG/chat"

tlist2=$(run_tool "todo" '{"action":"list"}')
tcount=$(echo "$tlist2" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d.get('items') or []))" 2>/dev/null || echo "x")
if [ "$tcount" = "0" ]; then
    pass "clear conversation wipes session todos"
else
    fail "clear conversation wipes session todos" "count=$tcount body=$tlist2"
fi

mlist2=$(run_tool "memory" '{"action":"list"}')
if echo "$mlist2" | grep -q "must survive clear"; then
    pass "clear conversation keeps durable memory"
else
    fail "clear conversation keeps durable memory" "$mlist2"
fi

# connect SSE includes todo_update
echo ""
echo "-- connect SSE todo_update snapshot --"
run_tool "todo" '{"action":"add","title":"After clear"}' >/dev/null
sse=$(mktemp)
curl -s -N --max-time 4 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"connect":true}' "$BASE_URL/_api/sites/$SLUG/chat" > "$sse" 2>/dev/null &
SSE_PID=$!
wait_for_file "$sse" 'todo_update' || true
kill $SSE_PID 2>/dev/null || true
wait $SSE_PID 2>/dev/null || true
if grep -q 'todo_update' "$sse" && grep -q 'After clear' "$sse"; then
    pass "connect SSE sends todo_update snapshot"
else
    fail "connect SSE sends todo_update snapshot" "$(head -c 400 "$sse")"
fi
rm -f "$sse"

# Cleanup
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG" || true

echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
