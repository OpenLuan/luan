#!/usr/bin/env bash
# GitHub CLI (gh) MCP via POST /_api/sites/:slug/execute_tool (live service event loop).
# Offline-safe: does not require GH_TOKEN for list_tools / path safety checks.
# Live API tools (gh_pr_list, etc.) need host `gh` + auth and are optional.
set -euo pipefail

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
PASSED=0
FAILED=0
SLUG="gh_mcp"

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== GitHub CLI MCP Transport Tests ==="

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

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"name\":\"GH MCP Test\",\"slug\":\"$SLUG\"}" "$BASE_URL/_api/sites"

# allowed_slugs authorizes this slug to use the gh transport; without it every
# tool call is rejected with "MCP server 'gh' is not authorized for this slug".
cfg_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"mcp_servers":[{"name":"gh","transport":"gh","allowed_slugs":["gh_mcp"]}]}' "$BASE_URL/_api/config")
if [ "$cfg_code" = "200" ]; then
    pass "Configure gh MCP server returns 200"
else
    fail "Configure gh MCP server returns 200" "got $cfg_code"
fi

run_tool() {
    local tool="$1"
    local args_json="${2:-}"
    [ -z "$args_json" ] && args_json="{}"
    local ctx="${3:-}"
    local body
    if [ -n "$ctx" ]; then
        body=$(python3 -c "import json,sys; print(json.dumps({'name':sys.argv[1],'args':json.loads(sys.argv[2]),'context_length':int(sys.argv[3])}))" "$tool" "$args_json" "$ctx")
    else
        body=$(python3 -c "import json,sys; print(json.dumps({'name':sys.argv[1],'args':json.loads(sys.argv[2])}))" "$tool" "$args_json")
    fi
    if [ -z "$body" ]; then
        echo '{"error":"test harness: empty execute_tool body"}'
        return 0
    fi
    printf '%s' "$body" | curl -s -X POST -H "Content-Type: application/json" \
        -H "Cookie: luan_token=$TOKEN" \
        --data-binary @- \
        "$BASE_URL/_api/sites/$SLUG/execute_tool"
}

mcp() {
    local tool_name="$1"
    local args_json="${2:-}"
    [ -z "$args_json" ] && args_json="{}"
    local body
    body=$(python3 -c "import json,sys; print(json.dumps({'name':'call_mcp_tool','args':{'server':'gh','tool_name':sys.argv[1],'arguments':json.loads(sys.argv[2])}}))" "$tool_name" "$args_json")
    if [ -z "$body" ]; then
        echo '{"error":"test harness: empty execute_tool body"}'
        return 0
    fi
    printf '%s' "$body" | curl -s -X POST -H "Content-Type: application/json" \
        -H "Cookie: luan_token=$TOKEN" \
        --data-binary @- \
        "$BASE_URL/_api/sites/$SLUG/execute_tool"
}

resolve_spill() {
    local raw="$1"
    if ! echo "$raw" | grep -q '"type":"path"'; then
        echo "$raw"
        return
    fi
    local spill
    spill=$(echo "$raw" | python3 -c "import json,sys; print(json.load(sys.stdin).get('path',''))" 2>/dev/null || echo "")
    if [ -z "$spill" ]; then
        echo "$raw"
        return
    fi
    local body
    body=$(run_tool "read_file" "$(python3 -c "import json,sys; print(json.dumps({'path':sys.argv[1]}))" "$spill")")
    echo "$body" | python3 -c "
import sys,re
t=sys.stdin.read()
lines=[]
for line in t.splitlines():
    m=re.match(r'^\\s*\\d+\\t(.*)$', line)
    lines.append(m.group(1) if m else line)
print('\\n'.join(lines))
" 2>/dev/null || echo "$body"
}

echo ""
echo "-- list_mcp_tools --"

# Large context_length keeps tools JSON inline (avoid tmp spill of list_mcp_tools).
list_out=$(resolve_spill "$(run_tool "list_mcp_tools" '{"server":"gh"}' 200000)")

tool_count=$(echo "$list_out" | python3 -c "import json,sys,re
t=sys.stdin.read()
m=re.search(r'\\{.*\\}', t, re.S)
if not m:
    print(0); sys.exit(0)
try:
    d=json.loads(m.group(0))
except Exception:
    print(0); sys.exit(0)
tools=d.get('tools') or (d.get('result') or {}).get('tools') or []
print(len(tools))
" 2>/dev/null || echo "0")
if [ "$tool_count" -ge 12 ]; then
    pass "list_mcp_tools returns >= 12 gh tools (got $tool_count)"
else
    fail "list_mcp_tools returns >= 12 gh tools" "got $tool_count body=$(echo "$list_out" | head -c 300)"
fi

for t in gh_auth_status gh_repo_view gh_pr_list gh_pr_view gh_pr_create gh_pr_comment gh_issue_list gh_issue_view gh_issue_create gh_issue_comment gh_run_list gh_api; do
    if echo "$list_out" | grep -q "$t"; then
        pass "list_mcp_tools includes $t"
    else
        fail "list_mcp_tools includes $t" "$(echo "$list_out" | head -c 200)"
    fi
done

echo ""
echo "-- dir safety --"

dir_escape=$(mcp "gh_auth_status" '{"dir":"../.."}')
if echo "$dir_escape" | grep -qi "traversal\|error\|invalid"; then
    pass "dir path traversal is blocked"
else
    fail "dir path traversal is blocked" "$dir_escape"
fi

dir_abs=$(mcp "gh_auth_status" '{"dir":"/tmp"}')
if echo "$dir_abs" | grep -qi "relative\|error\|invalid"; then
    pass "absolute dir is blocked"
else
    fail "absolute dir is blocked" "$dir_abs"
fi

echo ""
echo "-- comment / api body arg validation (offline) --"

pr_cmt_miss=$(mcp "gh_pr_comment" '{"pr":"1"}')
if echo "$pr_cmt_miss" | grep -qi "body required\|error"; then
    pass "gh_pr_comment without body fails"
else
    fail "gh_pr_comment without body fails" "$(echo "$pr_cmt_miss" | head -c 200)"
fi

issue_cmt_miss=$(mcp "gh_issue_comment" '{"issue":"1"}')
if echo "$issue_cmt_miss" | grep -qi "body required\|error"; then
    pass "gh_issue_comment without body fails"
else
    fail "gh_issue_comment without body fails" "$(echo "$issue_cmt_miss" | head -c 200)"
fi

api_get_body=$(mcp "gh_api" '{"path":"user","method":"GET","body":"{}"}')
if echo "$api_get_body" | grep -qi "body not allowed\|error"; then
    pass "gh_api GET with body is rejected"
else
    fail "gh_api GET with body is rejected" "$(echo "$api_get_body" | head -c 200)"
fi

echo ""
echo "-- gh_api query string + paginate (offline) --"

# Query string in path is now accepted (no longer "invalid api path"); on an
# offline host it proceeds to gh execution and fails there instead.
# Code-search style query exercises the + / : characters added to the whitelist.
q_out=$(mcp "gh_api" '{"path":"search/code?q=LlmImageUploadMessage+org:DAS"}')
if echo "$q_out" | grep -qi "invalid api path"; then
    fail "gh_api accepts query string in path (code search)" "$q_out"
else
    pass "gh_api accepts query string in path (code search, proceeds to gh execution)"
fi

api_post_paginate=$(mcp "gh_api" '{"path":"repos/o/r","method":"POST","paginate":true,"body":"{}"}')
if echo "$api_post_paginate" | grep -qi "paginate is only supported with GET/HEAD"; then
    pass "gh_api POST + paginate is rejected"
else
    fail "gh_api POST + paginate is rejected" "$(echo "$api_post_paginate" | head -c 200)"
fi

echo ""
echo "-- optional live gh (needs gh + auth on host) --"

auth_out=$(mcp "gh_auth_status" '{}')
if echo "$auth_out" | grep -qi "not logged into\|authentication\|gh exited\|failed to execute gh\|command not found\|No such file"; then
    pass "gh_auth_status returns usable error when gh missing/unauth (or host message)"
elif echo "$auth_out" | grep -qi "Logged in\|github.com\|✓\|logged in"; then
    pass "gh_auth_status shows logged-in status"
else
    # Still a valid MCP content payload without hard failure shape
    if ! echo "$auth_out" | grep -q '"error"'; then
        pass "gh_auth_status returns tool content"
    else
        fail "gh_auth_status returns tool content or auth hint" "$(echo "$auth_out" | head -c 300)"
    fi
fi

# test-mcp-server endpoint (builtin list only)
test_code=$(curl -s -o /tmp/gh_mcp_test.json -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"gh","transport":"gh"}' "$BASE_URL/_api/config/test-mcp-server")
if [ "$test_code" = "200" ] && grep -q '"ok":true' /tmp/gh_mcp_test.json 2>/dev/null; then
    pass "test-mcp-server transport=gh returns ok with tools"
else
    fail "test-mcp-server transport=gh returns ok with tools" "http=$test_code body=$(head -c 200 /tmp/gh_mcp_test.json 2>/dev/null || true)"
fi

curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG" || true

echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
