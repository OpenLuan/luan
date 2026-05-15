#!/usr/bin/env bash
# Agent tools via POST /_api/sites/:slug/execute_tool (live HTTP event loop).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/framework/env.sh"

PASSED=0
FAILED=0
SLUG="agent_tools"

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Agent Tools Tests ==="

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
    -d "{\"name\":\"Agent Tools Test\",\"slug\":\"$SLUG\"}" "$BASE_URL/_api/sites"

# name + JSON args object; optional context_length as 3rd arg (tool result spill budget).
# Use --data-binary @- so large/special JSON is never mangled by curl -d parsing.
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

echo ""
echo "-- http_request transport --"

http_default=$(run_tool "http_request" '{"url":"/_api/auth/status"}')
if echo "$http_default" | grep -q '"status":200' && ! echo "$http_default" | grep -q '"transport":"curlimp"'; then
    pass "http_request defaults to fan.http transport"
else
    fail "http_request defaults to fan.http transport" "$http_default"
fi

http_fp=$(run_tool "http_request" '{"url":"/_api/auth/status","fingerprint":"chrome150"}')
if echo "$http_fp" | grep -q '"transport":"curlimp"' && echo "$http_fp" | grep -q '"fingerprint":"chrome150"'; then
    pass "http_request fingerprint uses curlimp transport"
elif echo "$http_fp" | grep -q 'curlimp not available'; then
    echo "  SKIP: http_request fingerprint uses curlimp transport (curlimp not available)"
else
    fail "http_request fingerprint uses curlimp transport" "$http_fp"
fi

echo ""
echo "-- read_file truncation --"

# Build large file via execute_tool (service loop).
# Line 1 is 600 chars (must fit fully); many short lines hit MAX_TOTAL_BYTES (~40KB).
big_content=$(python3 -c "print('A'*600 + '\\n' + '\\n'.join('line %d %s'%(i,'x'*20) for i in range(1,2001)) + '\\n')")
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'big.txt','content':sys.argv[1]}))" "$big_content")" >/dev/null

rf_out=$(run_tool "read_file" '{"path":"big.txt"}')
# First data line is "1\t" + 600 A's — full line kept (under overall budget at start).
if echo "$rf_out" | grep -qE '^1	A{600}$' && ! echo "$rf_out" | grep -q '\[!\] line 1 truncated'; then
    pass "read_file returns full long lines when under budget"
else
    fail "read_file returns full long lines when under budget" "$(echo "$rf_out" | head -c 400)"
fi
if echo "$rf_out" | grep -q '\[!\] output truncated'; then
    pass "read_file truncates large output with [!] marker"
else
    fail "read_file truncates large output with [!] marker" "$(echo "$rf_out" | tail -c 400)"
fi

rf_range=$(run_tool "read_file" '{"path":"big.txt","from_line":1,"to_line":1}')
if echo "$rf_range" | grep -q 'lines 1-1' \
    && echo "$rf_range" | grep -qE '^1	A{600}$' \
    && ! echo "$rf_range" | grep -q '\[!\]'; then
    pass "read_file from_line/to_line returns full long line"
else
    fail "read_file from_line/to_line returns full long line" "$(echo "$rf_range" | head -c 400)"
fi

# Single line larger than MAX_TOTAL_BYTES (~40KB): keep a prefix of line 1, not drop entirely.
huge_line=$(python3 -c "print('H'*50000)")
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'huge_line.txt','content':sys.argv[1]+'\\n'}))" "$huge_line")" >/dev/null
rf_huge=$(run_tool "read_file" '{"path":"huge_line.txt","from_line":1,"to_line":1}')
if echo "$rf_huge" | grep -qE '^1	H{100,}' \
    && echo "$rf_huge" | grep -q 'line prefix only' \
    && ! echo "$rf_huge" | grep -qE '^1	H{50000}$'; then
    pass "read_file mid-line over-budget keeps line prefix"
else
    fail "read_file mid-line over-budget keeps line prefix" "$(echo "$rf_huge" | head -c 500)"
fi

run_tool "create_file" '{"path":"short.txt","content":"hello\nworld\n"}' >/dev/null
rf_short=$(run_tool "read_file" '{"path":"short.txt"}')
if echo "$rf_short" | grep -q 'hello' && echo "$rf_short" | grep -q 'world' && ! echo "$rf_short" | grep -q '\[!\]'; then
    pass "read_file short file has no truncation markers"
else
    fail "read_file short file has no truncation markers" "$rf_short"
fi

nested_create=$(run_tool "create_file" '{"path":"nested/dir/file.txt","content":"nested ok\n"}')
if echo "$nested_create" | grep -q '"ok":true'; then
    pass "create_file creates nested parent directories"
else
    fail "create_file creates nested parent directories" "$nested_create"
fi
nested_read=$(run_tool "read_file" '{"path":"nested/dir/file.txt"}')
if echo "$nested_read" | grep -q 'nested ok'; then
    pass "create_file nested content readable"
else
    fail "create_file nested content readable" "$nested_read"
fi

echo ""
echo "-- edit_file content search --"

run_tool "create_file" '{"path":"edit_me.txt","content":"alpha\nbeta\ngamma\ndelta\n"}' >/dev/null
edit_out=$(run_tool "edit_file" '{"path":"edit_me.txt","from_line":2,"to_line":2,"old_content":"gamma","new_content":"GAMMA"}')
if echo "$edit_out" | grep -q '"ok":true'; then
    pass "edit_file relocates via unique old_content"
else
    fail "edit_file relocates via unique old_content" "$edit_out"
fi
after=$(run_tool "read_file" '{"path":"edit_me.txt"}')
if echo "$after" | grep -q 'GAMMA' && ! echo "$after" | grep -qw 'gamma'; then
    pass "edit_file content search applied replacement"
else
    fail "edit_file content search applied replacement" "$after"
fi

# Radius by #old: 1-line old only searches ±50 around from..to (not whole file).
# 120-line file, unique marker at line 120; from_line=1 must fail; from_line=80 ok.
radius_body=$(python3 -c 'print("\n".join(["pad %d"%i for i in range(1,120)]+["UNIQUE_FAR_MARKER"])+"\n")')
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'radius_far.txt','content':sys.argv[1]}))" "$radius_body")" >/dev/null
rad_far=$(run_tool "edit_file" '{"path":"radius_far.txt","from_line":1,"to_line":1,"old_content":"UNIQUE_FAR_MARKER","new_content":"UNIQUE_FAR_OK"}')
if ! echo "$rad_far" | grep -q '"ok":true'; then
    pass "edit_file 1-line relocate refuses beyond ±50"
else
    fail "edit_file 1-line relocate refuses beyond ±50" "$rad_far"
fi
rad_near=$(run_tool "edit_file" '{"path":"radius_far.txt","from_line":80,"to_line":80,"old_content":"UNIQUE_FAR_MARKER","new_content":"UNIQUE_FAR_OK"}')
if echo "$rad_near" | grep -q '"ok":true'; then
    pass "edit_file 1-line relocate allows within ±50"
else
    fail "edit_file 1-line relocate allows within ±50" "$rad_near"
fi

# CRLF file: match LF old_content; write-back must keep CRLF (matched file EOL).
# Put raw CRLF inside JSON (not via $(...) capturing the body) — bash command
# substitution strips trailing newlines and would drop the final \n of \r\n.
crlf_create=$(python3 - <<'PY'
import json
print(json.dumps({"path": "crlf_edit.txt", "content": "keep\r\ntarget\r\ntail\r\n"}))
PY
)
run_tool "create_file" "$crlf_create" >/dev/null
crlf_edit=$(run_tool "edit_file" '{"path":"crlf_edit.txt","from_line":1,"to_line":3,"old_content":"keep\ntarget\ntail","new_content":"keep\nTARGET\ntail"}')
if echo "$crlf_edit" | grep -q '"ok":true'; then
    pass "edit_file matches LF old_content against CRLF file"
else
    fail "edit_file matches LF old_content against CRLF file" "$crlf_edit"
fi
# Count \r\n via exec_lua raw read (read_file is display-oriented).
# Build script via python so nested quotes stay valid Lua source.
crlf_script='local f=io.open("crlf_edit.txt","rb"); if not f then return {error="open"} end; local s=f:read("*a"); f:close(); local n=0; for _ in s:gmatch("\r\n") do n=n+1 end; return {ok=true, crlf=n, has_target=s:find("TARGET",1,true)~=nil}'
crlf_check=$(run_tool "exec_lua" "$(python3 -c "import json,sys; print(json.dumps({'script':sys.argv[1]}))" "$crlf_script")")
if echo "$crlf_check" | grep -q '"ok":true' && echo "$crlf_check" | grep -q '"crlf":3' && echo "$crlf_check" | grep -q '"has_target":true'; then
    pass "edit_file write-back preserves CRLF on matched file"
else
    fail "edit_file write-back preserves CRLF on matched file" "$crlf_check"
fi

# LF file must not gain CR from write-back.
run_tool "create_file" '{"path":"lf_edit.txt","content":"a\nb\nc\n"}' >/dev/null
lf_edit=$(run_tool "edit_file" '{"path":"lf_edit.txt","from_line":2,"to_line":2,"old_content":"b","new_content":"B"}')
lf_script='local f=io.open("lf_edit.txt","rb"); if not f then return {error="open"} end; local s=f:read("*a"); f:close(); return {ok=true, has_cr=s:find("\r",1,true)~=nil, has_B=s:find("B",1,true)~=nil}'
lf_check=$(run_tool "exec_lua" "$(python3 -c "import json,sys; print(json.dumps({'script':sys.argv[1]}))" "$lf_script")")
if echo "$lf_edit" | grep -q '"ok":true' && echo "$lf_check" | grep -q '"has_cr":false' && echo "$lf_check" | grep -q '"has_B":true'; then
    pass "edit_file write-back keeps LF file without CR"
else
    fail "edit_file write-back keeps LF file without CR" "edit=$lf_edit check=$lf_check"
fi

run_tool "create_file" '{"path":"dup.txt","content":"same\nmiddle\nsame\n"}' >/dev/null
dup_out=$(run_tool "edit_file" '{"path":"dup.txt","from_line":2,"to_line":2,"old_content":"same","new_content":"DIFF"}')
if echo "$dup_out" | grep -qi 'not unique\|match_count'; then
    pass "edit_file rejects non-unique old_content"
else
    fail "edit_file rejects non-unique old_content" "$dup_out"
fi

# Mid-line / truncated old must fail (not partial rewrite with ok:true).
run_tool "create_file" '{"path":"range_first.txt","content":"aaa X bbb\nother\naaa X bbb\n"}' >/dev/null
rf_edit=$(run_tool "edit_file" '{"path":"range_first.txt","from_line":1,"to_line":1,"old_content":"X","new_content":"Y"}')
if ! echo "$rf_edit" | grep -q '"ok":true' && echo "$rf_edit" | grep -qiE 'not found|byte-for-byte|truncat|does not match|mismatch|not unique'; then
    pass "edit_file rejects mid-line old_content (no partial rewrite)"
else
    fail "edit_file rejects mid-line old_content (no partial rewrite)" "$rf_edit"
fi
rf_after=$(run_tool "read_file" '{"path":"range_first.txt"}')
if echo "$rf_after" | grep -q 'aaa X bbb' && ! echo "$rf_after" | grep -q 'aaa Y bbb'; then
    pass "edit_file mid-line reject leaves file unchanged"
else
    fail "edit_file mid-line reject leaves file unchanged" "$rf_after"
fi

# Whole-line old with correct span; wrong from_line still relocates via unique content.
run_tool "create_file" '{"path":"range_line.txt","content":"keep\ntarget\nkeep\nother\ntarget\n"}' >/dev/null
rl_edit=$(run_tool "edit_file" '{"path":"range_line.txt","from_line":2,"to_line":2,"old_content":"target","new_content":"TARGET"}')
if echo "$rl_edit" | grep -q '"ok":true'; then
    pass "edit_file whole-line exact at range"
else
    fail "edit_file whole-line exact at range" "$rl_edit"
fi
rl_after=$(run_tool "read_file" '{"path":"range_line.txt"}')
rl_t=$(echo "$rl_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\n').split('\t',1)[-1]=='target'))" 2>/dev/null || echo 0)
rl_T=$(echo "$rl_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\n').split('\t',1)[-1]=='TARGET'))" 2>/dev/null || echo 0)
if [ "$rl_T" = "1" ] && [ "$rl_t" = "1" ]; then
    pass "edit_file whole-line only one target changed"
else
    fail "edit_file whole-line only one target changed" "T=$rl_T t=$rl_t body=$rl_after"
fi

# Multi-line window + shorter whole-line old: unique match inside range is OK (partial window).
rl2=$(run_tool "edit_file" '{"path":"range_line.txt","from_line":1,"to_line":3,"old_content":"TARGET","new_content":"TARGET2","allow_range_anchor":true}')
if echo "$rl2" | grep -q '"ok":true'; then
    pass "edit_file partial-window unique whole-line old inside multi-line range"
else
    fail "edit_file partial-window unique whole-line old inside multi-line range" "$rl2"
fi
rl2_after=$(run_tool "read_file" '{"path":"range_line.txt"}')
rl2_T2=$(echo "$rl2_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\\n').split('\\t',1)[-1]=='TARGET2'))" 2>/dev/null || echo 0)
rl2_t=$(echo "$rl2_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\\n').split('\\t',1)[-1]=='target'))" 2>/dev/null || echo 0)
if [ "$rl2_T2" = "1" ] && [ "$rl2_t" = "1" ]; then
    pass "edit_file partial-window only one TARGET line changed"
else
    fail "edit_file partial-window only one TARGET line changed" "T2=$rl2_T2 t=$rl2_t body=$rl2_after"
fi

# Truncated long-line prefix must not partially rewrite (wide-line bug).
run_tool "create_file" '{"path":"wide_line.txt","content":"W | c01=1,c02=2,c03=3,c04=4,c05=5,TAIL\nnext\n"}' >/dev/null
wl_edit=$(run_tool "edit_file" '{"path":"wide_line.txt","from_line":1,"to_line":1,"old_content":"W | c01=1,c02=2,c03=3","new_content":"W | REPLACED_FULL"}')
if ! echo "$wl_edit" | grep -q '"ok":true'; then
    pass "edit_file rejects truncated long-line prefix old_content"
else
    fail "edit_file rejects truncated long-line prefix old_content" "$wl_edit"
fi
wl_after=$(run_tool "read_file" '{"path":"wide_line.txt"}')
if echo "$wl_after" | grep -q 'c01=1,c02=2,c03=3,c04=4,c05=5,TAIL' && ! echo "$wl_after" | grep -q 'REPLACED_FULL'; then
    pass "edit_file truncated prefix leaves wide line unchanged"
else
    fail "edit_file truncated prefix leaves wide line unchanged" "$wl_after"
fi

# Per-line leading/trailing whitespace is ignored when matching old_content.
# Write rebases onto file leading indent so omitted agent indent is not applied.
run_tool "create_file" '{"path":"ws_trim.txt","content":"  hello  \nnext\n"}' >/dev/null
ws_edit=$(run_tool "edit_file" '{"path":"ws_trim.txt","from_line":1,"to_line":1,"old_content":"hello","new_content":"HELLO"}')
if echo "$ws_edit" | grep -q '"ok":true'; then
    pass "edit_file matches after trimming line whitespace"
else
    fail "edit_file matches after trimming line whitespace" "$ws_edit"
fi
ws_after=$(run_tool "read_file" '{"path":"ws_trim.txt"}')
# Leading two spaces from file kept; body becomes HELLO.
if echo "$ws_after" | grep -qE '^1	  HELLO' && ! echo "$ws_after" | grep -q 'hello'; then
    pass "edit_file ws-trim match keeps file leading indent"
else
    fail "edit_file ws-trim match keeps file leading indent" "$ws_after"
fi

# Multi-line: padded old still matches; leading indent/tabs preserved on write.
run_tool "create_file" '{"path":"ws_multi.txt","content":"\tfoo\n  bar  \n"}' >/dev/null
wsm=$(run_tool "edit_file" '{"path":"ws_multi.txt","from_line":1,"to_line":2,"old_content":"foo\nbar","new_content":"FOO\nBAR"}')
if echo "$wsm" | grep -q '"ok":true'; then
    pass "edit_file multi-line match ignores per-line padding"
else
    fail "edit_file multi-line match ignores per-line padding" "$wsm"
fi
wsm_after=$(run_tool "read_file" '{"path":"ws_multi.txt"}')
if echo "$wsm_after" | grep -qE $'^1\t\tFOO$' \
    && echo "$wsm_after" | grep -qE '^2	  BAR' \
    && ! echo "$wsm_after" | grep -q 'foo'; then
    pass "edit_file multi-line ws-trim keeps file indents"
else
    fail "edit_file multi-line ws-trim keeps file indents" "$wsm_after"
fi

# 839bca03-style: unindented old/new must not strip class-member indent.
run_tool "create_file" '{"path":"indent_repro.swift","content":"class Demo {\n    /// old label\n    func x() {}\n}\n"}' >/dev/null
ind_edit=$(run_tool "edit_file" '{"path":"indent_repro.swift","from_line":2,"to_line":2,"old_content":"/// old label","new_content":"/// new label"}')
if echo "$ind_edit" | grep -q '"ok":true'; then
    pass "edit_file omit-indent single line succeeds"
else
    fail "edit_file omit-indent single line succeeds" "$ind_edit"
fi
ind_after=$(run_tool "read_file" '{"path":"indent_repro.swift"}')
if echo "$ind_after" | grep -qE '^2	    /// new label$' && ! echo "$ind_after" | grep -qE '^2	/// new label$'; then
    pass "edit_file omit-indent single line keeps 4 spaces"
else
    fail "edit_file omit-indent single line keeps 4 spaces" "$ind_after"
fi

run_tool "create_file" '{"path":"overlap.txt","content":"block\nmiddle\nblock\nend\nblock\n"}' >/dev/null
ov_edit=$(run_tool "edit_file" '{"path":"overlap.txt","from_line":3,"to_line":3,"old_content":"block","new_content":"BLOCK"}')
if echo "$ov_edit" | grep -q '"ok":true'; then
    pass "edit_file prefers whole-file match overlapping range"
else
    fail "edit_file prefers whole-file match overlapping range" "$ov_edit"
fi
ov_after=$(run_tool "read_file" '{"path":"overlap.txt"}')
ov_block_count=$(echo "$ov_after" | grep -c 'block' || true)
ov_BLOCK_count=$(echo "$ov_after" | grep -c 'BLOCK' || true)
if [ "$ov_BLOCK_count" = "1" ] && [ "$ov_block_count" = "2" ]; then
    pass "edit_file overlap preference rewrites only one match"
else
    fail "edit_file overlap preference rewrites only one match" "BLOCK=$ov_BLOCK_count block=$ov_block_count body=$ov_after"
fi

echo ""
echo "-- edit_file sparse delta --"

# S1: identical old/new edges trim first; remaining single line exact-matches at trimmed range
# (file context kept because only the delta line is rewritten).
run_tool "create_file" '{"path":"sparse1.txt","content":"ctx_ACTUAL\ntarget\ntail_ACTUAL\n"}' >/dev/null
s1=$(run_tool "edit_file" '{"path":"sparse1.txt","from_line":1,"to_line":3,"old_content":"ctx_OLD\ntarget\ntail_OLD","new_content":"ctx_OLD\nTARGET\ntail_OLD"}')
if echo "$s1" | grep -q '"ok":true' && echo "$s1" | grep -q '"trimmed":true'; then
    pass "edit_file edge-trim then exact match on delta line"
else
    fail "edit_file edge-trim then exact match on delta line" "$s1"
fi
s1_after=$(run_tool "read_file" '{"path":"sparse1.txt"}')
if echo "$s1_after" | grep -q 'ctx_ACTUAL' && echo "$s1_after" | grep -q 'TARGET' && echo "$s1_after" | grep -q 'tail_ACTUAL' && ! echo "$s1_after" | grep -qw 'target'; then
    pass "edit_file edge-trim keeps actual context lines"
else
    fail "edit_file edge-trim keeps actual context lines" "$s1_after"
fi

# S2: after edge-trim, match is strict at trimmed line numbers — no relocate/sparse fallback.
# Stale from..to that land on the wrong line must fail (batch reorder / re-read instead).
run_tool "create_file" '{"path":"sparse2.txt","content":"pad\nctx_ACTUAL\ntarget\nend\n"}' >/dev/null
s2=$(run_tool "edit_file" '{"path":"sparse2.txt","from_line":1,"to_line":3,"old_content":"ctx_OLD\ntarget\nend","new_content":"ctx_OLD\nTARGET\nend"}')
if ! echo "$s2" | grep -q '"ok":true' && echo "$s2" | grep -q 'strict_after_trim\|does not match the file'; then
    pass "edit_file strict-after-trim rejects stale line numbers"
else
    fail "edit_file strict-after-trim rejects stale line numbers" "$s2"
fi
s2_after=$(run_tool "read_file" '{"path":"sparse2.txt"}')
if echo "$s2_after" | grep -q 'pad' && echo "$s2_after" | grep -q 'target' && ! echo "$s2_after" | grep -q 'TARGET'; then
    pass "edit_file strict-after-trim leaves file unchanged on stale lines"
else
    fail "edit_file strict-after-trim leaves file unchanged on stale lines" "$s2_after"
fi

# S3: multi-delta sparse without shared old/new edges (so edge-trim does not fire).
# Middle context may drift in the file; only delta lines must match.
run_tool "create_file" '{"path":"sparse3.txt","content":"old1\nCTX_ACTUAL\nold2\n"}' >/dev/null
s3=$(run_tool "edit_file" '{"path":"sparse3.txt","from_line":1,"to_line":3,"old_content":"old1\nCTX_OLD\nold2","new_content":"new1\nCTX_OLD\nnew2"}')
if echo "$s3" | grep -q '"ok":true' && echo "$s3" | grep -q '"sparse_delta":true'; then
    pass "edit_file sparse multi-delta with context drift"
else
    fail "edit_file sparse multi-delta with context drift" "$s3"
fi
s3_after=$(run_tool "read_file" '{"path":"sparse3.txt"}')
if echo "$s3_after" | grep -q 'new1' && echo "$s3_after" | grep -q 'new2' && echo "$s3_after" | grep -q 'CTX_ACTUAL' && ! echo "$s3_after" | grep -q 'old1' && ! echo "$s3_after" | grep -q 'old2'; then
    pass "edit_file sparse multi-delta result content"
else
    fail "edit_file sparse multi-delta result content" "$s3_after"
fi

# S4: ambiguous sparse windows (context drifted so whole-block exact fails; two delta hits)
run_tool "create_file" '{"path":"sparse4.txt","content":"a_ctx\ntarget\nb_ctx\ntarget\n"}' >/dev/null
s4=$(run_tool "edit_file" '{"path":"sparse4.txt","from_line":99,"to_line":100,"old_content":"old\ntarget","new_content":"old\nTARGET"}')
if echo "$s4" | grep -qi 'sparse delta match is not unique\|not unique'; then
    pass "edit_file sparse delta rejects ambiguous windows"
else
    fail "edit_file sparse delta rejects ambiguous windows" "$s4"
fi

# S5: two windows; edge-trim shrinks to the delta line at caller's range (strict line match).
run_tool "create_file" '{"path":"sparse5.txt","content":"a\ntarget\nb\ntarget\n"}' >/dev/null
s5=$(run_tool "edit_file" '{"path":"sparse5.txt","from_line":3,"to_line":4,"old_content":"old\ntarget","new_content":"old\nTARGET"}')
if echo "$s5" | grep -q '"ok":true' && echo "$s5" | grep -q '"trimmed":true'; then
    pass "edit_file trim+strict range disambiguates"
else
    fail "edit_file trim+strict range disambiguates" "$s5"
fi
s5_after=$(run_tool "read_file" '{"path":"sparse5.txt"}')
# Count exact line bodies (avoid \t ERE quirks across grep implementations).
s5_t=$(echo "$s5_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\n').split('\t',1)[-1]=='target'))" 2>/dev/null || echo 0)
s5_T=$(echo "$s5_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\n').split('\t',1)[-1]=='TARGET'))" 2>/dev/null || echo 0)
if [ "$s5_T" = "1" ] && [ "$s5_t" = "1" ]; then
    pass "edit_file sparse/trim range disambiguation rewrites one window"
else
    fail "edit_file sparse/trim range disambiguation rewrites one window" "T=$s5_T t=$s5_t body=$s5_after"
fi

# S6: delta line itself missing in file -> still fail (no silent skip)
run_tool "create_file" '{"path":"sparse6.txt","content":"A\nchanged_already\nB\n"}' >/dev/null
s6=$(run_tool "edit_file" '{"path":"sparse6.txt","from_line":1,"to_line":3,"old_content":"A\nold\nB","new_content":"A\nnew\nB"}')
if echo "$s6" | grep -q '"ok":true'; then
    fail "edit_file sparse delta should fail when delta line missing" "$s6"
else
    pass "edit_file sparse delta fails when delta line missing"
fi

# S7: different old/new line counts (insertion) must NOT use sparse; fail if block not exact
run_tool "create_file" '{"path":"sparse7.txt","content":"head\nbody\n"}' >/dev/null
s7=$(run_tool "edit_file" '{"path":"sparse7.txt","from_line":1,"to_line":2,"old_content":"head_OLD\nbody","new_content":"head_OLD\ninsert\nbody"}')
if echo "$s7" | grep -q '"ok":true'; then
    fail "edit_file sparse should not apply on line-count change with drifted context" "$s7"
else
    pass "edit_file rejects drifted context when line counts differ"
fi

echo ""
echo "-- edit_file edge trim --"

# T1: padded identical edges shrink; remaining old span can grow (body → body2+extra)
run_tool "create_file" '{"path":"trim1.txt","content":"head\nbody\ntail\n"}' >/dev/null
t1=$(run_tool "edit_file" '{"path":"trim1.txt","from_line":1,"to_line":3,"old_content":"head\nbody\ntail","new_content":"head\nbody2\nextra\ntail"}')
if echo "$t1" | grep -q '"ok":true' && echo "$t1" | grep -q '"trimmed":true'; then
    pass "edit_file trims identical edges on expand"
else
    fail "edit_file trims identical edges on expand" "$t1"
fi
t1_after=$(run_tool "read_file" '{"path":"trim1.txt"}')
if echo "$t1_after" | grep -q 'head' && echo "$t1_after" | grep -q 'body2' && echo "$t1_after" | grep -q 'extra' && echo "$t1_after" | grep -q 'tail' && ! echo "$t1_after" | grep -qw 'body'; then
    pass "edit_file edge trim expand result content"
else
    fail "edit_file edge trim expand result content" "$t1_after"
fi

# T2: identical old/new is a no-op
run_tool "create_file" '{"path":"trim2.txt","content":"same\nlines\n"}' >/dev/null
t2=$(run_tool "edit_file" '{"path":"trim2.txt","from_line":1,"to_line":2,"old_content":"same\nlines","new_content":"same\nlines"}')
if echo "$t2" | grep -q '"ok":true' && echo "$t2" | grep -q '"noop":true'; then
    pass "edit_file noop when old equals new"
else
    fail "edit_file noop when old equals new" "$t2"
fi

# T2b: indent-only old→new is NOT a no-op (exact edge-trim; file match still ws-equal)
run_tool "create_file" '{"path":"trim2b.txt","content":"foo = 1\n"}' >/dev/null
t2b=$(run_tool "edit_file" '{"path":"trim2b.txt","from_line":1,"to_line":1,"old_content":"foo = 1","new_content":"    foo = 1"}')
if echo "$t2b" | grep -q '"ok":true' && ! echo "$t2b" | grep -q '"noop":true'; then
    pass "edit_file indent-only change is not noop"
else
    fail "edit_file indent-only change is not noop" "$t2b"
fi
t2b_after=$(run_tool "read_file" '{"path":"trim2b.txt"}')
if echo "$t2b_after" | grep -q $'\t    foo = 1' || echo "$t2b_after" | grep -qE $'^[0-9]+\t    foo = 1$'; then
    pass "edit_file indent-only writes new indentation"
else
    # read_file format: "N\tLINE" — accept any line that is four spaces + foo
    if echo "$t2b_after" | grep -q '    foo = 1'; then
        pass "edit_file indent-only writes new indentation"
    else
        fail "edit_file indent-only writes new indentation" "$t2b_after"
    fi
fi

# T3: pure insert with drifted outer context still fails (no false success via trim)
run_tool "create_file" '{"path":"trim3.txt","content":"head\nbody\n"}' >/dev/null
t3=$(run_tool "edit_file" '{"path":"trim3.txt","from_line":1,"to_line":2,"old_content":"head_OLD\nbody","new_content":"head_OLD\ninsert\nbody"}')
if echo "$t3" | grep -q '"ok":true'; then
    fail "edit_file pure-insert with drifted outer context must fail" "$t3"
else
    pass "edit_file pure-insert with drifted outer context fails safely"
fi

# S8: exact match path still preferred over sparse (full new_content applied, including context rewrite)
run_tool "create_file" '{"path":"sparse8.txt","content":"ctx\ntarget\n"}' >/dev/null
s8=$(run_tool "edit_file" '{"path":"sparse8.txt","from_line":1,"to_line":2,"old_content":"ctx\ntarget","new_content":"CTX\nTARGET"}')
if echo "$s8" | grep -q '"ok":true' && ! echo "$s8" | grep -q '"sparse_delta":true'; then
    pass "edit_file exact match does not report sparse_delta"
else
    fail "edit_file exact match does not report sparse_delta" "$s8"
fi
s8_after=$(run_tool "read_file" '{"path":"sparse8.txt"}')
if echo "$s8_after" | grep -q 'CTX' && echo "$s8_after" | grep -q 'TARGET'; then
    pass "edit_file exact match rewrites all new_content lines"
else
    fail "edit_file exact match rewrites all new_content lines" "$s8_after"
fi

# S9: range-first sparse — same delta text twice; trusted from..to window wins without ambiguity error
run_tool "create_file" '{"path":"sparse9.txt","content":"ctx\ntarget\nother\ntarget\n"}' >/dev/null
s9=$(run_tool "edit_file" '{"path":"sparse9.txt","from_line":1,"to_line":2,"old_content":"oldctx\ntarget","new_content":"oldctx\nTARGET"}')
if echo "$s9" | grep -q '"ok":true'; then
    pass "edit_file sparse range-first prefers caller window"
else
    fail "edit_file sparse range-first prefers caller window" "$s9"
fi
s9_after=$(run_tool "read_file" '{"path":"sparse9.txt"}')
s9_t=$(echo "$s9_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\n').split('\t',1)[-1]=='target'))" 2>/dev/null || echo 0)
s9_T=$(echo "$s9_after" | python3 -c "import sys; print(sum(1 for l in sys.stdin if l.rstrip('\n').split('\t',1)[-1]=='TARGET'))" 2>/dev/null || echo 0)
if [ "$s9_T" = "1" ] && [ "$s9_t" = "1" ]; then
    pass "edit_file sparse range-first only one target changed"
else
    fail "edit_file sparse range-first only one target changed" "T=$s9_T t=$s9_t body=$s9_after"
fi

echo ""
echo "-- edit_file skewed span vs old_content (no hard gate) --"

# C1: span = #old + 1 — partial-window unique match of shorter old inside range
run_tool "create_file" '{"path":"span1.txt","content":"one\ntwo\nthree\n"}' >/dev/null
c1=$(run_tool "edit_file" '{"path":"span1.txt","from_line":1,"to_line":3,"old_content":"one\ntwo","new_content":"ONE\nTWO","allow_range_anchor":true}')
if echo "$c1" | grep -q '"ok":true'; then
    pass "edit_file skewed span (old+1) applies via partial-window match"
else
    fail "edit_file skewed span (old+1) applies via partial-window match" "$c1"
fi
c1_after=$(run_tool "read_file" '{"path":"span1.txt"}')
if echo "$c1_after" | grep -q 'ONE' && echo "$c1_after" | grep -q 'TWO' && echo "$c1_after" | grep -q 'three' && ! echo "$c1_after" | grep -qw 'one'; then
    pass "edit_file skewed span (old+1) result content"
else
    fail "edit_file skewed span (old+1) result content" "$c1_after"
fi

# C2: span = #old - 1 — may relocate or sparse when content matches
run_tool "create_file" '{"path":"span2.txt","content":"a\nb\nc\n"}' >/dev/null
c2=$(run_tool "edit_file" '{"path":"span2.txt","from_line":1,"to_line":1,"old_content":"a\nb","new_content":"A\nB","allow_range_anchor":true}')
if echo "$c2" | grep -q '"ok":true'; then
    pass "edit_file skewed span (old-1) applies via content match"
else
    fail "edit_file skewed span (old-1) applies via content match" "$c2"
fi
c2_after=$(run_tool "read_file" '{"path":"span2.txt"}')
if echo "$c2_after" | grep -q 'A' && echo "$c2_after" | grep -q 'B' && echo "$c2_after" | grep -q 'c'; then
    pass "edit_file skewed span (old-1) result content"
else
    fail "edit_file skewed span (old-1) result content" "$c2_after"
fi

# C3: large span vs short old — unique consecutive block inside range still OK
run_tool "create_file" '{"path":"span3.txt","content":"x\ny\nz\nw\n"}' >/dev/null
c3=$(run_tool "edit_file" '{"path":"span3.txt","from_line":1,"to_line":4,"old_content":"x\ny","new_content":"X\nY","allow_range_anchor":true}')
if echo "$c3" | grep -q '"ok":true'; then
    pass "edit_file large span vs short old uses partial-window match"
else
    fail "edit_file large span vs short old uses partial-window match" "$c3"
fi
c3_after=$(run_tool "read_file" '{"path":"span3.txt"}')
if echo "$c3_after" | grep -q 'X' && echo "$c3_after" | grep -q 'Y' && echo "$c3_after" | grep -q 'z' && echo "$c3_after" | grep -q 'w' && ! echo "$c3_after" | grep -qw 'x'; then
    pass "edit_file large span vs short old result content"
else
    fail "edit_file large span vs short old result content" "$c3_after"
fi

# C4: skewed to_line + identical old/new is still noop (no range_to_adjusted)
run_tool "create_file" '{"path":"span4.txt","content":"same\nlines\n"}' >/dev/null
c4=$(run_tool "edit_file" '{"path":"span4.txt","from_line":1,"to_line":3,"old_content":"same\nlines","new_content":"same\nlines","allow_range_anchor":true}')
if echo "$c4" | grep -q '"ok":true' && echo "$c4" | grep -q '"noop":true' && ! echo "$c4" | grep -q 'range_to_adjusted'; then
    pass "edit_file noop with skewed to_line (no range_to_adjusted)"
else
    fail "edit_file noop with skewed to_line (no range_to_adjusted)" "$c4"
fi

echo ""
echo "-- edit_file overlapping wide windows (sequential execute_tool) --"

# OW1: two full-file zero-delta edits on different lines; edge-trim shrinks each
# so the second still matches original old_content and both changes apply.
FULL20="L01 alpha
L02 beta
L03 gamma
L04 delta
L05 epsilon
L06 zeta
L07 eta
L08 theta
L09 iota
L10 kappa
L11 lambda
L12 mu
L13 nu
L14 xi
L15 omicron
L16 pi
L17 rho
L18 sigma
L19 tau
L20 upsilon"
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'ow_s1.txt','content':sys.argv[1]+chr(10)}))" "$FULL20")" >/dev/null
ow1a=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L03 gamma','L03 GAMMA'); print(json.dumps({'path':'ow_s1.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$FULL20")")
ow1b=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L12 mu','L12 MU'); print(json.dumps({'path':'ow_s1.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$FULL20")")
if echo "$ow1a" | grep -q '"ok":true' && echo "$ow1a" | grep -q '"trimmed":true' \
    && echo "$ow1b" | grep -q '"ok":true' && echo "$ow1b" | grep -q '"trimmed":true'; then
    pass "wide zero-delta pair both succeed with edge-trim"
else
    fail "wide zero-delta pair both succeed with edge-trim" "a=$ow1a b=$ow1b"
fi
ow1_after=$(run_tool "read_file" '{"path":"ow_s1.txt"}')
if echo "$ow1_after" | grep -q 'L03 GAMMA' && echo "$ow1_after" | grep -q 'L12 MU'; then
    pass "wide zero-delta pair applies both line changes"
else
    fail "wide zero-delta pair applies both line changes" "$ow1_after"
fi

# OW2: same line conflict — second edit must fail (not silent merge) when old lines
# are unique enough that substring/sparse cannot reinterpret the first edit.
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'ow_conflict.txt','content':sys.argv[1]+chr(10)}))" "$FULL20")" >/dev/null
ow2a=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L03 gamma','L03 AAA'); print(json.dumps({'path':'ow_conflict.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$FULL20")")
ow2b=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L03 gamma','L03 BBB'); print(json.dumps({'path':'ow_conflict.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$FULL20")")
if echo "$ow2a" | grep -q '"ok":true' && ! echo "$ow2b" | grep -q '"ok":true'; then
    pass "wide same-line conflict: second edit fails"
else
    fail "wide same-line conflict: second edit fails" "a=$ow2a b=$ow2b"
fi
ow2_after=$(run_tool "read_file" '{"path":"ow_conflict.txt"}')
if echo "$ow2_after" | grep -q 'L03 AAA' && ! echo "$ow2_after" | grep -q 'L03 BBB'; then
    pass "wide same-line conflict keeps first write only"
else
    fail "wide same-line conflict keeps first write only" "$ow2_after"
fi

# OW3: bottom-up batch simulation — lower wide edit first, then top insert (delta)
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'ow_delta.txt','content':sys.argv[1]+chr(10)}))" "$FULL20")" >/dev/null
ow3a=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L12 mu','L12 MU'); print(json.dumps({'path':'ow_delta.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$FULL20")")
ow3b=$(run_tool "edit_file" '{"path":"ow_delta.txt","from_line":1,"to_line":1,"old_content":"L01 alpha","new_content":"INS A\nINS B\nL01 alpha"}')
if echo "$ow3a" | grep -q '"ok":true' && echo "$ow3b" | grep -q '"ok":true'; then
    pass "bottom-up: wide lower edit then top insert both ok"
else
    fail "bottom-up: wide lower edit then top insert both ok" "a=$ow3a b=$ow3b"
fi
ow3_after=$(run_tool "read_file" '{"path":"ow_delta.txt"}')
if echo "$ow3_after" | grep -q 'INS A' && echo "$ow3_after" | grep -q 'L12 MU'; then
    pass "bottom-up delta result has insert and lower change"
else
    fail "bottom-up delta result has insert and lower change" "$ow3_after"
fi

# OW4: top insert first then wide lower edit (model/top-first order without batch reorder).
# After edge-trim, match is strict at trimmed line numbers — line 12 is no longer L12 mu.
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'ow_delta_topfirst.txt','content':sys.argv[1]+chr(10)}))" "$FULL20")" >/dev/null
ow4a=$(run_tool "edit_file" '{"path":"ow_delta_topfirst.txt","from_line":1,"to_line":1,"old_content":"L01 alpha","new_content":"INS A\nINS B\nL01 alpha"}')
ow4b=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L12 mu','L12 MU'); print(json.dumps({'path':'ow_delta_topfirst.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$FULL20")")
if echo "$ow4a" | grep -q '"ok":true' && ! echo "$ow4b" | grep -q '"ok":true' \
    && echo "$ow4b" | grep -q 'strict_after_trim\|does not match the file'; then
    pass "top-first without reorder: wide lower edit fails strict-after-trim"
else
    fail "top-first without reorder: wide lower edit fails strict-after-trim" "a=$ow4a b=$ow4b"
fi
ow4_after=$(run_tool "read_file" '{"path":"ow_delta_topfirst.txt"}')
if echo "$ow4_after" | grep -q 'INS A' && ! echo "$ow4_after" | grep -q 'L12 MU'; then
    pass "top-first without reorder keeps insert only (no silent MU)"
else
    fail "top-first without reorder keeps insert only (no silent MU)" "$ow4_after"
fi

# OW5: short-line conflict must not silently substring-pollute (L03 → L03_AAA, then L03 → L03_BBB)
SHORT20="L01
L02
L03
L04
L05
L06
L07
L08
L09
L10
L11
L12
L13
L14
L15
L16
L17
L18
L19
L20"
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'ow_short_conflict.txt','content':sys.argv[1]+chr(10)}))" "$SHORT20")" >/dev/null
ow5a=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L03','L03_AAA',1); print(json.dumps({'path':'ow_short_conflict.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$SHORT20")")
ow5b=$(run_tool "edit_file" "$(python3 -c "import json,sys; o=sys.argv[1]; n=o.replace('L03','L03_BBB',1); print(json.dumps({'path':'ow_short_conflict.txt','from_line':1,'to_line':20,'old_content':o,'new_content':n}))" "$SHORT20")")
if echo "$ow5a" | grep -q '"ok":true' && ! echo "$ow5b" | grep -q '"ok":true' \
    && echo "$ow5b" | grep -q 'strict_after_trim\|does not match the file\|not found'; then
    pass "short-line wide conflict rejects second edit (no substring pollution)"
else
    fail "short-line wide conflict rejects second edit (no substring pollution)" "a=$ow5a b=$ow5b"
fi
ow5_after=$(run_tool "read_file" '{"path":"ow_short_conflict.txt"}')
if echo "$ow5_after" | grep -q 'L03_AAA' && ! echo "$ow5_after" | grep -q 'L03_BBB' \
    && ! echo "$ow5_after" | grep -q 'L03_BBB_AAA' && ! echo "$ow5_after" | grep -q 'L03_AAA_BBB'; then
    pass "short-line wide conflict keeps first write only"
else
    fail "short-line wide conflict keeps first write only" "$ow5_after"
fi

echo ""
echo "-- exec_module strict encode attribution --"

EMPTY_MOD='local M = {}
function M.bare() return {} end
function M.enc() return json.encode({}) end
function M.obj() return json.object() end
function M.arr() return json.array() end
return M'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"module/json_empty.lua\",\"content\":$(echo "$EMPTY_MOD" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/$SLUG/files"

mod_empty=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"module_name":"json_empty","method_name":"bare","args":[]}' \
    "$BASE_URL/_api/sites/$SLUG/exec_module")
if echo "$mod_empty" | grep -q 'ambiguous empty table' \
    && echo "$mod_empty" | grep -q 'module=module/json_empty.bare' \
    && echo "$mod_empty" | grep -q 'user=' \
    && echo "$mod_empty" | grep -q "slug=$SLUG"; then
    pass "exec_module return {} reports encode failure with module/user/slug"
else
    fail "exec_module return {} reports encode failure with module/user/slug" "$mod_empty"
fi

mod_enc=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"module_name":"json_empty","method_name":"enc","args":[]}' \
    "$BASE_URL/_api/sites/$SLUG/exec_module")
if echo "$mod_enc" | grep -q 'ambiguous empty table' \
    && ! echo "$mod_enc" | grep -q 'stack traceback'; then
    pass "exec_module json.encode({}) reports short encode error"
else
    fail "exec_module json.encode({}) reports short encode error" "$mod_enc"
fi

mod_obj=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"module_name":"json_empty","method_name":"obj","args":[]}' \
    "$BASE_URL/_api/sites/$SLUG/exec_module")
if echo "$mod_obj" | grep -q '"ok":true'; then
    pass "exec_module return json.object() succeeds"
else
    fail "exec_module return json.object() succeeds" "$mod_obj"
fi

mod_arr=$(curl -s -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"module_name":"json_empty","method_name":"arr","args":[]}' \
    "$BASE_URL/_api/sites/$SLUG/exec_module")
if echo "$mod_arr" | grep -q '"ok":true'; then
    pass "exec_module return json.array() succeeds"
else
    fail "exec_module return json.array() succeeds" "$mod_arr"
fi

echo ""
echo "-- _S across reload --"

S_HANDLER='function onGet(req, resp)
  local action = (req.params and req.params.action) or "get"
  if action == "set" then
    _S.marker = "alive"
    _S.counter = 7
    return {ok=true, marker=_S.marker, counter=_S.counter}
  end
  return {marker=_S.marker, counter=_S.counter}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/s_state.lua\",\"content\":$(echo "$S_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/$SLUG/files"

for i in 1 2 3 4 5; do
    code=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$TOKEN" \
        "$BASE_URL/$SLUG/s_state?action=set")
    [ "$code" = "200" ] && break
    sleep 0.5
done

set_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/$SLUG/s_state?action=set")
if echo "$set_resp" | grep -q '"marker":"alive"'; then
    pass "handler can write _S"
else
    fail "handler can write _S" "$set_resp"
fi

curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"content":"INDEX_PAGE=index.html\nCACHE_STATIC=0\nRELOAD_MARK=1\n"}' \
    "$BASE_URL/_api/sites/$SLUG/files/.env"

sleep 0.5
get_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/$SLUG/s_state?action=get")
if echo "$get_resp" | grep -q '"marker":"alive"' && echo "$get_resp" | grep -q '"counter":7'; then
    pass "_S survives reload_site"
else
    fail "_S survives reload_site" "$get_resp"
fi

echo ""
echo "-- create_file force / static check --"

js_block=$(run_tool "create_file" '{"path":"webapp.js","content":"console.log(1)\n"}')
if echo "$js_block" | grep -qi 'static\|must be placed\|error'; then
    pass "create_file rejects .js outside static/"
else
    fail "create_file rejects .js outside static/" "$js_block"
fi

js_force=$(run_tool "create_file" '{"path":"webapp.js","content":"console.log(1)\n","force":true}')
if echo "$js_force" | grep -q '"ok":true'; then
    pass "create_file force=true allows .js outside static/"
else
    fail "create_file force=true allows .js outside static/" "$js_force"
fi

js_static=$(run_tool "create_file" '{"path":"static/ok.js","content":"console.log(2)\n"}')
if echo "$js_static" | grep -q '"ok":true'; then
    pass "create_file allows .js under static/"
else
    fail "create_file allows .js under static/" "$js_static"
fi

echo ""
echo "-- list_files SHOW_DOTFILES --"

run_tool "create_file" '{"path":".hidden_marker","content":"secret\n"}' >/dev/null
run_tool "create_file" '{"path":".env","content":"SHOW_DOTFILES=0\nAPP=1\n"}' >/dev/null
run_tool "create_dir" '{"path":".shared"}' >/dev/null 2>&1 || true

list_hide=$(run_tool "list_files" '{"path":""}')
if echo "$list_hide" | grep -q '\.env' && echo "$list_hide" | grep -q '\.shared'; then
    pass "list_files always shows .env and .shared"
else
    fail "list_files always shows .env and .shared" "$(echo "$list_hide" | head -c 400)"
fi
if echo "$list_hide" | grep -q 'hidden_marker'; then
    fail "list_files hides other dotfiles by default" "$(echo "$list_hide" | head -c 400)"
else
    pass "list_files hides other dotfiles by default"
fi

run_tool "create_file" '{"path":".env","content":"SHOW_DOTFILES=1\nAPP=1\n"}' >/dev/null
list_show=$(run_tool "list_files" '{"path":""}')
if echo "$list_show" | grep -q 'hidden_marker'; then
    fail "slug .env SHOW_DOTFILES no longer overrides global setting" "$(echo "$list_show" | head -c 400)"
else
    pass "slug .env SHOW_DOTFILES no longer overrides global setting"
fi
run_tool "create_file" '{"path":".env","content":"SHOW_DOTFILES=0\n"}' >/dev/null

echo ""
echo "-- grep skip conversations_history --"

run_tool "create_dir" '{"path":"conversations_history"}' >/dev/null 2>&1 || true
run_tool "create_file" '{"path":"conversations_history/secret_archive.json","content":"UNIQUE_GREP_TOKEN_ARCHIVE_XYZ\n"}' >/dev/null
run_tool "create_file" '{"path":"visible_grep.txt","content":"UNIQUE_GREP_TOKEN_VISIBLE_XYZ\n"}' >/dev/null

grep_root=$(run_tool "grep" '{"pattern":"UNIQUE_GREP_TOKEN","path":""}')
if echo "$grep_root" | grep -q 'UNIQUE_GREP_TOKEN_VISIBLE_XYZ'; then
    pass "grep finds tokens outside skipped dirs"
else
    fail "grep finds tokens outside skipped dirs" "$(echo "$grep_root" | head -c 400)"
fi
if echo "$grep_root" | grep -q 'UNIQUE_GREP_TOKEN_ARCHIVE_XYZ'; then
    fail "grep skips conversations_history by default" "$(echo "$grep_root" | head -c 400)"
else
    pass "grep skips conversations_history by default"
fi

grep_dir=$(run_tool "grep" '{"pattern":"UNIQUE_GREP_TOKEN","path":"conversations_history"}')
if echo "$grep_dir" | grep -q 'UNIQUE_GREP_TOKEN_ARCHIVE_XYZ'; then
    pass "grep path=conversations_history can search inside"
else
    fail "grep path=conversations_history can search inside" "$(echo "$grep_dir" | head -c 400)"
fi

run_tool "create_file" '{"path":"tmp/grep_skip_marker.txt","content":"TMP_GREP_SKIP_MARKER_XYZ\n"}' >/dev/null
grep_tmp_root=$(run_tool "grep" '{"pattern":"TMP_GREP_SKIP_MARKER","path":""}')
if echo "$grep_tmp_root" | grep -q 'TMP_GREP_SKIP_MARKER_XYZ'; then
    fail "grep skips tmp by default" "$(echo "$grep_tmp_root" | head -c 400)"
else
    pass "grep skips tmp by default"
fi
grep_tmp_explicit=$(run_tool "grep" '{"pattern":"TMP_GREP_SKIP_MARKER","path":"tmp"}')
if echo "$grep_tmp_explicit" | grep -q 'TMP_GREP_SKIP_MARKER_XYZ'; then
    pass "grep path=tmp can search inside"
else
    fail "grep path=tmp can search inside" "$(echo "$grep_tmp_explicit" | head -c 400)"
fi

# Result lines are "type\tpath". Empty searches return "No matches (... name=...)" which
# still contains the filter string — never use bare name grep to detect a hit.
find_hit() { echo "$1" | grep -E '^[fdl]	' | grep -Fq "$2"; }

run_tool "create_file" '{"path":"generated/grep_dynamic_skip.txt","content":"DYNAMIC_GREP_SKIP_MARKER_XYZ\n"}' >/dev/null
run_tool "create_file" '{"path":".env","content":"SHOW_DOTFILES=0\nFILE_SCAN_SKIP_DIRS=generated\n"}' >/dev/null
grep_dynamic_root=$(run_tool "grep" '{"pattern":"DYNAMIC_GREP_SKIP_MARKER","path":""}')
if echo "$grep_dynamic_root" | grep -q 'DYNAMIC_GREP_SKIP_MARKER_XYZ'; then
    fail "FILE_SCAN_SKIP_DIRS dynamically skips grep directory" "$(echo "$grep_dynamic_root" | head -c 400)"
else
    pass "FILE_SCAN_SKIP_DIRS dynamically skips grep directory"
fi
grep_dynamic_explicit=$(run_tool "grep" '{"pattern":"DYNAMIC_GREP_SKIP_MARKER","path":"generated"}')
if echo "$grep_dynamic_explicit" | grep -q 'DYNAMIC_GREP_SKIP_MARKER_XYZ'; then
    pass "explicit grep path searches configured directory"
else
    fail "explicit grep path searches configured directory" "$(echo "$grep_dynamic_explicit" | head -c 400)"
fi
find_dynamic_root=$(run_tool "find" '{"path":"","name":"grep_dynamic_skip.txt","type":"f"}')
if find_hit "$find_dynamic_root" "generated/grep_dynamic_skip.txt"; then
    fail "FILE_SCAN_SKIP_DIRS dynamically skips find directory" "$(echo "$find_dynamic_root" | head -c 400)"
else
    pass "FILE_SCAN_SKIP_DIRS dynamically skips find directory"
fi
find_dynamic_explicit=$(run_tool "find" '{"path":"generated","name":"grep_dynamic_skip.txt","type":"f"}')
if find_hit "$find_dynamic_explicit" "generated/grep_dynamic_skip.txt"; then
    pass "explicit find path searches configured directory"
else
    fail "explicit find path searches configured directory" "$(echo "$find_dynamic_explicit" | head -c 400)"
fi
run_tool "create_file" '{"path":".env","content":"SHOW_DOTFILES=0\n"}' >/dev/null

echo ""
echo "-- find recursive name lookup --"


run_tool "create_file" '{"path":"find_tree/deep/nested/hello_find_marker.lua","content":"-- find probe\n"}' >/dev/null
run_tool "create_file" '{"path":"find_tree/deep/other.txt","content":"x\n"}' >/dev/null
run_tool "create_dir" '{"path":"find_tree/deep/nested_dir"}' >/dev/null 2>&1 || true
run_tool "create_file" '{"path":"find_visible_marker.txt","content":"v\n"}' >/dev/null
run_tool "create_dir" '{"path":"conversations_history"}' >/dev/null 2>&1 || true
run_tool "create_file" '{"path":"conversations_history/find_skip_marker.txt","content":"skipme\n"}' >/dev/null

find_file=$(run_tool "find" '{"path":"","name":"hello_find_marker","type":"f","limit":20}')
if find_hit "$find_file" "find_tree/deep/nested/hello_find_marker.lua"; then
    pass "find locates deep file by name substring"
else
    fail "find locates deep file by name substring" "$(echo "$find_file" | head -c 400)"
fi

find_dir=$(run_tool "find" '{"path":"find_tree","name":"nested_dir","type":"d","limit":20}')
if find_hit "$find_dir" "find_tree/deep/nested_dir"; then
    pass "find type=d matches directories"
else
    fail "find type=d matches directories" "$(echo "$find_dir" | head -c 400)"
fi

find_none=$(run_tool "find" '{"path":"","name":"no_such_find_name_zzz_xyz","limit":10}')
if echo "$find_none" | grep -qi 'No matches'; then
    pass "find returns No matches when empty"
else
    fail "find returns No matches when empty" "$(echo "$find_none" | head -c 400)"
fi

find_skip=$(run_tool "find" '{"path":"","name":"find_skip_marker","type":"f","limit":20}')
if find_hit "$find_skip" "find_skip_marker"; then
    fail "find skips conversations_history by default" "$(echo "$find_skip" | head -c 400)"
else
    pass "find skips conversations_history by default"
fi

# Footer lists skipped dirs only when there is at least one match (empty total returns early).
find_skip_note=$(run_tool "find" '{"path":"","name":"find_","type":"f","limit":50}')
if find_hit "$find_skip_note" "find_visible_marker" \
    && echo "$find_skip_note" | grep -qi 'skipped dirs' \
    && echo "$find_skip_note" | grep -q 'conversations_history' \
    && ! find_hit "$find_skip_note" "find_skip_marker"; then
    pass "find notes skipped conversations_history"
else
    fail "find notes skipped conversations_history" "$(echo "$find_skip_note" | head -c 500)"
fi

find_inside=$(run_tool "find" '{"path":"conversations_history","name":"find_skip_marker","type":"f","limit":20}')
if find_hit "$find_inside" "find_skip_marker"; then
    pass "find path=conversations_history can search inside"
else
    fail "find path=conversations_history can search inside" "$(echo "$find_inside" | head -c 400)"
fi

# depth=0 is start dir only; depth=1 is one level of children (find_tree/*), not deep/nested.
find_depth=$(run_tool "find" '{"path":"find_tree","name":"hello_find_marker","type":"f","max_depth":1,"limit":20}')
if find_hit "$find_depth" "hello_find_marker"; then
    fail "find max_depth limits recursion" "$(echo "$find_depth" | head -c 400)"
else
    pass "find max_depth limits recursion"
fi

find_depth_ok=$(run_tool "find" '{"path":"find_tree","name":"hello_find_marker","type":"f","max_depth":5,"limit":20}')
if find_hit "$find_depth_ok" "hello_find_marker"; then
    pass "find max_depth allows deep match when sufficient"
else
    fail "find max_depth allows deep match when sufficient" "$(echo "$find_depth_ok" | head -c 400)"
fi

# Pagination: create several uniquely named files, limit=1, walk offsets
for i in 1 2 3; do
    run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'find_page/item_%s.txt'%sys.argv[1],'content':'p\\n'}))" "$i")" >/dev/null
done
find_p0=$(run_tool "find" '{"path":"find_page","name":"item_","type":"f","limit":1,"offset":0}')
find_p1=$(run_tool "find" '{"path":"find_page","name":"item_","type":"f","limit":1,"offset":1}')
if echo "$find_p0" | grep -E '^[fdl]	' | grep -q 'item_' \
    && echo "$find_p0" | grep -q 'showing 1-1 of 3' \
    && echo "$find_p0" | grep -q 'next: offset=1'; then
    pass "find limit/offset first page footer"
else
    fail "find limit/offset first page footer" "$(echo "$find_p0" | head -c 400)"
fi
if echo "$find_p1" | grep -E '^[fdl]	' | grep -q 'item_' \
    && echo "$find_p1" | grep -q 'showing 2-2 of 3'; then
    pass "find limit/offset second page"
else
    fail "find limit/offset second page" "$(echo "$find_p1" | head -c 400)"
fi

find_bad_type=$(run_tool "find" '{"path":"","name":"x","type":"z"}')
if echo "$find_bad_type" | grep -qi 'type must be'; then
    pass "find rejects invalid type"
else
    fail "find rejects invalid type" "$(echo "$find_bad_type" | head -c 400)"
fi

find_bad_path=$(run_tool "find" '{"path":"find_tree/deep/nested/hello_find_marker.lua","name":"x"}')
if echo "$find_bad_path" | grep -qi 'not a directory'; then
    pass "find rejects file path as start"
else
    fail "find rejects file path as start" "$(echo "$find_bad_path" | head -c 400)"
fi

# Glob: *.ext on basename; **/*.ext on relative path; plain text stays substring.
run_tool "create_file" '{"path":"find_glob/deep/Foo.swift","content":"// swift\n"}' >/dev/null
run_tool "create_file" '{"path":"find_glob/deep/bar.lua","content":"-- lua\n"}' >/dev/null
run_tool "create_file" '{"path":"find_glob/root.swift","content":"// root\n"}' >/dev/null

find_glob_star=$(run_tool "find" '{"path":"find_glob","name":"*.swift","type":"f","limit":20}')
if find_hit "$find_glob_star" "find_glob/deep/Foo.swift" \
    && find_hit "$find_glob_star" "find_glob/root.swift" \
    && ! find_hit "$find_glob_star" "bar.lua"; then
    pass "find name=*.swift glob matches basenames"
else
    fail "find name=*.swift glob matches basenames" "$(echo "$find_glob_star" | head -c 500)"
fi

find_glob_dd=$(run_tool "find" '{"path":"find_glob","name":"**/*.swift","type":"f","limit":20}')
if find_hit "$find_glob_dd" "find_glob/deep/Foo.swift" \
    && find_hit "$find_glob_dd" "find_glob/root.swift"; then
    pass "find name=**/*.swift matches nested and root"
else
    fail "find name=**/*.swift matches nested and root" "$(echo "$find_glob_dd" | head -c 500)"
fi

find_glob_plain=$(run_tool "find" '{"path":"find_glob","name":"Foo","type":"f","limit":20}')
if find_hit "$find_glob_plain" "find_glob/deep/Foo.swift"; then
    pass "find plain name still substring-matches basename"
else
    fail "find plain name still substring-matches basename" "$(echo "$find_glob_plain" | head -c 400)"
fi

echo ""
echo "-- tool result spill --"

for i in $(seq 1 120); do
    name=$(printf 'spill_dir/file_%03d_with_long_padding_name_xxxxxxxx.txt' "$i")
    run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':sys.argv[1],'content':'c'+sys.argv[2]+'\\n'}))" "$name" "$i")" >/dev/null
done

list_spill=$(run_tool "list_files" '{"path":"spill_dir"}' 30)
if echo "$list_spill" | grep -q '"type":"path"' && echo "$list_spill" | grep -q 'tmp/'; then
    pass "large list_files spills to tmp path pointer"
    spill_path=$(echo "$list_spill" | python3 -c "import json,sys; print(json.load(sys.stdin).get('path',''))" 2>/dev/null || echo "")
    if [ -n "$spill_path" ]; then
        spill_body=$(run_tool "read_file" "$(python3 -c "import json,sys; print(json.dumps({'path':sys.argv[1]}))" "$spill_path")")
        if echo "$spill_body" | grep -q 'file_'; then
            pass "spill path is readable via read_file"
        else
            fail "spill path is readable via read_file" "$(echo "$spill_body" | head -c 300)"
        fi
    else
        fail "spill path is readable via read_file" "no path in $list_spill"
    fi
else
    fail "large list_files spills to tmp path pointer" "$(echo "$list_spill" | head -c 300)"
    fail "spill path is readable via read_file" "skipped"
fi

# A single matching source line can exceed the entire context budget. grep must
# spill raw text instead of returning that line inline.
grep_long_content=$(python3 -c "print('GREP_SPILL_MARKER_' + 'Z' * 12000)")
run_tool "create_file" "$(python3 -c "import json,sys; print(json.dumps({'path':'grep_long_line.txt','content':sys.argv[1]}))" "$grep_long_content")" >/dev/null
grep_spill=$(run_tool "grep" '{"pattern":"GREP_SPILL_MARKER_","path":"grep_long_line.txt"}' 3000)
if echo "$grep_spill" | grep -q '"type":"path"' && echo "$grep_spill" | grep -q 'tmp/grep_'; then
    pass "grep spills an oversized matching line to tmp path"
    grep_spill_path=$(echo "$grep_spill" | python3 -c "import json,sys; print(json.load(sys.stdin).get('path',''))" 2>/dev/null || echo "")
    grep_spill_body=$(run_tool "read_file" "$(python3 -c "import json,sys; print(json.dumps({'path':sys.argv[1]}))" "$grep_spill_path")")
    if echo "$grep_spill_body" | grep -q 'GREP_SPILL_MARKER_' && ! echo "$grep_spill_body" | grep -q '\\n'; then
        pass "grep spill path contains readable raw match text"
    else
        fail "grep spill path contains readable raw match text" "$(echo "$grep_spill_body" | head -c 300)"
    fi
else
    fail "grep spills an oversized matching line to tmp path" "$(echo "$grep_spill" | head -c 300)"
    fail "grep spill path contains readable raw match text" "skipped"
fi

curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG"

echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
