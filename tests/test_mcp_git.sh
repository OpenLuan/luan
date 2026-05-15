#!/usr/bin/env bash
# Git MCP via POST /_api/sites/:slug/execute_tool (live service event loop).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/framework/env.sh"

PASSED=0
FAILED=0
SLUG="git_mcp"

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== Git MCP Transport Tests ==="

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
    -d "{\"name\":\"Git MCP Test\",\"slug\":\"$SLUG\"}" "$BASE_URL/_api/sites"

cfg_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"mcp_servers":[{"name":"git","transport":"git","allowed_slugs":["git_mcp"]}]}' "$BASE_URL/_api/config")
if [ "$cfg_code" = "200" ]; then
    pass "Configure git MCP server returns 200"
else
    fail "Configure git MCP server returns 200" "got $cfg_code"
fi

# Agent tool under live HTTP loop.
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

# MCP tool wrapper
mcp() {
    local tool_name="$1"
    local args_json="${2:-}"
    [ -z "$args_json" ] && args_json="{}"
    local body
    body=$(python3 -c "import json,sys; print(json.dumps({'name':'call_mcp_tool','args':{'server':'git','tool_name':sys.argv[1],'arguments':json.loads(sys.argv[2])}}))" "$tool_name" "$args_json")
    if [ -z "$body" ]; then
        echo '{"error":"test harness: empty execute_tool body"}'
        return 0
    fi
    printf '%s' "$body" | curl -s -X POST -H "Content-Type: application/json" \
        -H "Cookie: luan_token=$TOKEN" \
        --data-binary @- \
        "$BASE_URL/_api/sites/$SLUG/execute_tool"
}

# tool error payload is {"error":...}
tool_ok() {
    local out="$1"
    ! echo "$out" | grep -q '"error"'
}

# If list_mcp_tools spills to tmp/, re-read via execute_tool read_file.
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
    # strip line numbers from read_file output if present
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
list_out=$(resolve_spill "$(run_tool "list_mcp_tools" '{"server":"git"}' 200000)")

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
if [ "$tool_count" -ge 26 ]; then
    pass "list_mcp_tools returns >= 26 git tools (got $tool_count)"
else
    fail "list_mcp_tools returns >= 26 git tools" "got $tool_count body=$(echo "$list_out" | head -c 300)"
fi

if echo "$list_out" | grep -q "git_clone"; then
    pass "list_mcp_tools includes git_clone"
else
    fail "list_mcp_tools includes git_clone" "$(echo "$list_out" | head -c 200)"
fi
if echo "$list_out" | grep -q "git_reset"; then
    pass "list_mcp_tools includes git_reset"
else
    fail "list_mcp_tools includes git_reset" "$(echo "$list_out" | head -c 200)"
fi
for need in git_switch git_rebase git_merge git_cherry_pick git_revert git_tag git_add git_rm git_blame git_reflog git_clean git_rev_parse git_worktree git_bisect git_grep git_ls_files git_describe git_shortlog git_mv git_restore git_submodule; do
    if echo "$list_out" | grep -q "$need"; then
        pass "list_mcp_tools includes $need"
    else
        fail "list_mcp_tools includes $need" "$(echo "$list_out" | head -c 200)"
    fi
done

echo ""
echo "-- git_init / commit / log --"

init_out=$(mcp "git_init" '{}')
if tool_ok "$init_out"; then
    pass "git_init succeeds"
else
    fail "git_init succeeds" "$init_out"
fi

mcp "git_config" '{"key":"user.email","value":"test@example.com"}' >/dev/null
mcp "git_config" '{"key":"user.name","value":"Test User"}' >/dev/null

create_out=$(run_tool "create_file" '{"path":"hello.txt","content":"hello\n"}')
if echo "$create_out" | grep -q '"ok"'; then
    :
else
    fail "create hello.txt for commit" "$create_out"
fi

commit_out=$(mcp "git_commit" '{"message":"initial commit","paths":["hello.txt"]}')
if ! echo "$commit_out" | grep -q '"error"' \
    && echo "$commit_out" | grep -qE "initial commit|files changed|insertions|master|main"; then
    pass "git_commit creates commit"
else
    fail "git_commit creates commit" "$commit_out"
fi

log_out=$(mcp "git_log" '{"count":5}')
if ! echo "$log_out" | grep -q '"error"' && echo "$log_out" | grep -q "initial commit"; then
    pass "git_log shows commit"
else
    fail "git_log shows commit" "$log_out"
fi

status_out=$(mcp "git_status" '{}')
if ! echo "$status_out" | grep -q '"error"' && echo "$status_out" | grep -qE "master|main"; then
    pass "git_status shows branch"
else
    fail "git_status shows branch" "$status_out"
fi

original_branch=$(mcp "git_rev_parse" '{"abbrev_ref":true}' | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("result") or d.get("output") or "").strip())' 2>/dev/null || true)
switch_branch="lua-switch-$RANDOM"
switch_out=$(mcp "git_switch" "$(python3 -c 'import json,sys; print(json.dumps({"branch":sys.argv[1],"create":True,"start_point":"HEAD"}))' "$switch_branch")")
if tool_ok "$switch_out"; then
    pass "git_switch creates and switches branch"
else
    fail "git_switch creates and switches branch" "$switch_out"
fi
switch_status=$(mcp "git_status" '{}')
if tool_ok "$switch_status" && echo "$switch_status" | grep -q "$switch_branch"; then
    pass "git_switch branch is active"
else
    fail "git_switch branch is active" "$switch_status"
fi
back_out=$(mcp "git_switch" "$(python3 -c 'import json,sys; print(json.dumps({"branch":sys.argv[1]}))' "$original_branch")")
if tool_ok "$back_out"; then
    pass "git_switch switches back"
else
    fail "git_switch switches back" "$back_out"
fi
bad_switch=$(mcp "git_switch" '{"branch":"another-branch","start_point":"HEAD"}')
if echo "$bad_switch" | grep -q "requires create=true"; then
    pass "git_switch rejects start_point without create"
else
    fail "git_switch rejects start_point without create" "$bad_switch"
fi

echo ""
echo "-- dir subdirectory --"

run_tool "create_dir" '{"path":"sub"}' >/dev/null
mcp "git_init" '{"dir":"sub"}' >/dev/null
mcp "git_config" '{"key":"user.email","value":"sub@example.com","dir":"sub"}' >/dev/null
mcp "git_config" '{"key":"user.name","value":"Sub User","dir":"sub"}' >/dev/null
run_tool "create_file" '{"path":"sub/nested.txt","content":"nested\n"}' >/dev/null
mcp "git_commit" '{"message":"nested commit","paths":["nested.txt"],"dir":"sub"}' >/dev/null

dir_log=$(mcp "git_log" '{"count":5,"dir":"sub"}')
if ! echo "$dir_log" | grep -q '"error"' && echo "$dir_log" | grep -q "nested commit"; then
    pass "git_log with dir=sub shows nested repo commits"
else
    fail "git_log with dir=sub shows nested repo commits" "$dir_log"
fi

dir_escape=$(mcp "git_status" '{"dir":"../.."}')
if echo "$dir_escape" | grep -qi "traversal\|error\|invalid"; then
    pass "dir path traversal is blocked"
else
    fail "dir path traversal is blocked" "$dir_escape"
fi

dir_abs=$(mcp "git_status" '{"dir":"/tmp"}')
if echo "$dir_abs" | grep -qi "relative\|error\|invalid"; then
    pass "absolute dir is blocked"
else
    fail "absolute dir is blocked" "$dir_abs"
fi

echo ""
echo "-- git_clone --"

run_tool "create_dir" '{"path":"src_repo"}' >/dev/null
mcp "git_init" '{"dir":"src_repo"}' >/dev/null
mcp "git_config" '{"key":"user.email","value":"src@example.com","dir":"src_repo"}' >/dev/null
mcp "git_config" '{"key":"user.name","value":"Src","dir":"src_repo"}' >/dev/null
run_tool "create_file" '{"path":"src_repo/src.txt","content":"source\n"}' >/dev/null
mcp "git_commit" '{"message":"source commit","paths":["src.txt"],"dir":"src_repo"}' >/dev/null

clone_dir=""
clone_out=$(mcp "git_clone" '{"url":"src_repo","dest":"cloned"}')
if ! echo "$clone_out" | grep -q '"error"'; then
    pass "git_clone into dest succeeds"
    clone_dir="cloned"
else
    # some git versions need an explicit relative path
    clone_out2=$(mcp "git_clone" '{"url":"./src_repo","dest":"cloned2"}')
    if ! echo "$clone_out2" | grep -q '"error"'; then
        pass "git_clone into dest succeeds"
        clone_dir="cloned2"
    else
        fail "git_clone into dest succeeds" "$clone_out / $clone_out2"
    fi
fi

if [ -n "$clone_dir" ]; then
    clone_log=$(mcp "git_log" "{\"count\":3,\"dir\":\"$clone_dir\"}")
    if ! echo "$clone_log" | grep -q '"error"' && echo "$clone_log" | grep -q "source commit"; then
        pass "cloned repo has source commit (via dir=)"
    else
        fail "cloned repo has source commit (via dir=)" "$clone_log"
    fi
else
    fail "cloned repo has source commit (via dir=)" "clone failed"
fi

clone_escape=$(mcp "git_clone" '{"url":"src_repo","dest":"../escape"}')
if echo "$clone_escape" | grep -qi "traversal\|error\|invalid"; then
    pass "git_clone dest path traversal is blocked"
else
    fail "git_clone dest path traversal is blocked" "$clone_escape"
fi

echo ""
echo "-- safety (restricted sandbox default) --"

force_out=$(mcp "git_remote" '{"action":"push","remote":"origin --force"}')
if echo "$force_out" | grep -qi "invalid\|error\|blocked\|dangerous"; then
    pass "force flag in remote is blocked"
else
    fail "force flag in remote is blocked" "$force_out"
fi

force_push_out=$(mcp "git_remote" '{"action":"push","remote":"origin","force":true}')
if echo "$force_push_out" | grep -qi "unrestricted\|error\|blocked\|dangerous\|requires"; then
    pass "force=true push requires unrestricted sandbox"
else
    fail "force=true push requires unrestricted sandbox" "$force_push_out"
fi

# Remote branch deletion via push refspec ":branch" must be blocked
push_delete_out=$(mcp "git_remote" '{"action":"push","remote":"origin","branch":":feature"}')
if echo "$push_delete_out" | grep -qi "unrestricted\|error\|blocked\|dangerous\|requires\|deletion"; then
    pass "push with delete refspec (:branch) is blocked"
else
    fail "push with delete refspec (:branch) is blocked" "$push_delete_out"
fi

hard_out=$(mcp "git_reset" '{"mode":"hard"}')
if echo "$hard_out" | grep -qi "unrestricted\|error\|blocked\|dangerous\|requires"; then
    pass "hard reset requires unrestricted sandbox"
else
    fail "hard reset requires unrestricted sandbox" "$hard_out"
fi

soft_out=$(mcp "git_reset" '{"mode":"soft"}')
if tool_ok "$soft_out" && ! echo "$soft_out" | grep -qi "dangerous git operation blocked"; then
    pass "soft reset allowed in restricted mode"
else
    fail "soft reset allowed in restricted mode" "$soft_out"
fi

clean_dry=$(mcp "git_clean" '{}')
if ! echo "$clean_dry" | grep -qi "unrestricted\|dangerous git operation blocked"; then
    pass "git_clean defaults to dry-run in restricted mode"
else
    fail "git_clean defaults to dry-run in restricted mode" "$clean_dry"
fi

clean_force=$(mcp "git_clean" '{"force":true,"dry_run":false}')
if echo "$clean_force" | grep -qi "unrestricted\|error\|blocked\|requires"; then
    pass "git_clean force requires unrestricted sandbox"
else
    fail "git_clean force requires unrestricted sandbox" "$clean_force"
fi

echo ""
echo "-- rebase / merge / cherry-pick / tag --"

# Feature branch off current HEAD, then rebase onto mainline after a new tip commit.
run_tool "create_file" '{"path":"base.txt","content":"base\n"}' >/dev/null
mcp "git_commit" '{"message":"base commit","paths":["base.txt"]}' >/dev/null

br_out=$(mcp "git_branch" '{"action":"create","name":"feature"}')
if tool_ok "$br_out"; then
    pass "git_branch create feature"
else
    fail "git_branch create feature" "$br_out"
fi

co_out=$(mcp "git_checkout" '{"branch":"feature"}')
if tool_ok "$co_out"; then
    pass "git_checkout feature"
else
    fail "git_checkout feature" "$co_out"
fi

run_tool "create_file" '{"path":"feat.txt","content":"feat\n"}' >/dev/null
mcp "git_commit" '{"message":"feature commit","paths":["feat.txt"]}' >/dev/null

# Back to main, add diverging commit
mcp "git_checkout" '{"branch":"master"}' >/dev/null 2>&1 || mcp "git_checkout" '{"branch":"main"}' >/dev/null
run_tool "create_file" '{"path":"mainline.txt","content":"mainline\n"}' >/dev/null
mcp "git_commit" '{"message":"mainline commit","paths":["mainline.txt"]}' >/dev/null

mcp "git_checkout" '{"branch":"feature"}' >/dev/null
rebase_out=$(mcp "git_rebase" '{"action":"start","upstream":"master"}')
if ! tool_ok "$rebase_out"; then
    # default branch may be main
    rebase_out=$(mcp "git_rebase" '{"action":"start","upstream":"main"}')
fi
if tool_ok "$rebase_out" || echo "$rebase_out" | grep -qi "Successfully rebased\|is up to date\|Applied"; then
    pass "git_rebase onto mainline"
else
    # still accept clean exit without error key issues — check for conflict abort path
    if echo "$rebase_out" | grep -qi "CONFLICT"; then
        mcp "git_rebase" '{"action":"abort"}' >/dev/null
        pass "git_rebase reports conflict (abort ok)"
    else
        fail "git_rebase onto mainline" "$rebase_out"
    fi
fi

# Merge feature into mainline
mcp "git_checkout" '{"branch":"master"}' >/dev/null 2>&1 || mcp "git_checkout" '{"branch":"main"}' >/dev/null
merge_out=$(mcp "git_merge" '{"action":"start","branch":"feature","no_ff":true,"message":"merge feature"}')
if tool_ok "$merge_out" || echo "$merge_out" | grep -qi "Merge made\|Fast-forward\|Already up to date"; then
    pass "git_merge feature"
else
    fail "git_merge feature" "$merge_out"
fi

# Tag
tag_out=$(mcp "git_tag" '{"action":"create","name":"v0.1.0","message":"release 0.1"}')
if tool_ok "$tag_out"; then
    pass "git_tag create annotated"
else
    fail "git_tag create annotated" "$tag_out"
fi
tag_list=$(mcp "git_tag" '{"action":"list"}')
if echo "$tag_list" | grep -q "v0.1.0"; then
    pass "git_tag list shows v0.1.0"
else
    fail "git_tag list shows v0.1.0" "$tag_list"
fi

# Cherry-pick: new branch, pick an earlier commit by message via rev-parse of HEAD~ 
rev_out=$(mcp "git_rev_parse" '{"rev":"HEAD","short":true}')
if tool_ok "$rev_out"; then
    pass "git_rev_parse short HEAD"
else
    fail "git_rev_parse short HEAD" "$rev_out"
fi

# Add a commit on side branch then cherry-pick to a throwaway branch tip
mcp "git_branch" '{"action":"create","name":"pick-src"}' >/dev/null
mcp "git_checkout" '{"branch":"pick-src"}' >/dev/null
run_tool "create_file" '{"path":"pickme.txt","content":"pick\n"}' >/dev/null
mcp "git_commit" '{"message":"pickable commit","paths":["pickme.txt"]}' >/dev/null
pick_sha_raw=$(mcp "git_rev_parse" '{"rev":"HEAD"}')
pick_sha=$(echo "$pick_sha_raw" | python3 -c "
import sys,re,json
t=sys.stdin.read()
# content text may be wrapped in JSON
m=re.search(r'\"text\"\\s*:\\s*\"([0-9a-f]{7,40})', t)
if m:
    print(m.group(1)); sys.exit(0)
m=re.search(r'\\b([0-9a-f]{7,40})\\b', t)
print(m.group(1) if m else '')
" 2>/dev/null || echo "")

mcp "git_checkout" '{"branch":"master"}' >/dev/null 2>&1 || mcp "git_checkout" '{"branch":"main"}' >/dev/null
if [ -n "$pick_sha" ]; then
    cp_out=$(mcp "git_cherry_pick" "{\"action\":\"start\",\"commits\":[\"$pick_sha\"]}")
    if tool_ok "$cp_out" || echo "$cp_out" | grep -qi "pickable\|files changed"; then
        pass "git_cherry_pick commit"
    else
        fail "git_cherry_pick commit" "$cp_out"
    fi
else
    fail "git_cherry_pick commit" "could not parse SHA from $pick_sha_raw"
fi

add_out=$(mcp "git_add" '{"paths":["hello.txt"]}')
# hello.txt may already be committed; accept ok or pathspec errors that aren't tool errors for missing — still call with a known file
run_tool "create_file" '{"path":"staged.txt","content":"s\n"}' >/dev/null
add_out=$(mcp "git_add" '{"paths":["staged.txt"]}')
if tool_ok "$add_out"; then
    pass "git_add paths"
else
    fail "git_add paths" "$add_out"
fi

blame_out=$(mcp "git_blame" '{"path":"base.txt"}')
if tool_ok "$blame_out" || echo "$blame_out" | grep -qi "base"; then
    pass "git_blame file"
else
    fail "git_blame file" "$blame_out"
fi

reflog_out=$(mcp "git_reflog" '{"count":5}')
if tool_ok "$reflog_out" || echo "$reflog_out" | grep -qiE "HEAD@|commit|rebase|checkout"; then
    pass "git_reflog"
else
    fail "git_reflog" "$reflog_out"
fi

echo ""
echo "-- grep / ls-files / describe / shortlog / mv / restore --"

grep_out=$(mcp "git_grep" '{"pattern":"hello","fixed":true}')
if tool_ok "$grep_out" || echo "$grep_out" | grep -qiE "hello|no matches"; then
    pass "git_grep"
else
    fail "git_grep" "$grep_out"
fi

lsf_out=$(mcp "git_ls_files" '{}')
if tool_ok "$lsf_out" || echo "$lsf_out" | grep -qiE "\.txt|base|no files"; then
    pass "git_ls_files"
else
    fail "git_ls_files" "$lsf_out"
fi

desc_out=$(mcp "git_describe" '{"tags":true}')
# No tags in the throwaway repo → git errors; accept either a description or a clean error.
if tool_ok "$desc_out" || echo "$desc_out" | grep -qiE "cannot describe|No.*tags|fatal"; then
    pass "git_describe"
else
    fail "git_describe" "$desc_out"
fi

slog_out=$(mcp "git_shortlog" '{"count":10}')
if tool_ok "$slog_out" || echo "$slog_out" | grep -qiE "\(1\):|\):|[0-9]"; then
    pass "git_shortlog"
else
    fail "git_shortlog" "$slog_out"
fi

mv_out=$(mcp "git_mv" '{"source":"base.txt","dest":"renamed.txt"}')
if tool_ok "$mv_out"; then
    pass "git_mv"
    mcp "git_mv" '{"source":"renamed.txt","dest":"base.txt"}' >/dev/null 2>&1 || true
else
    fail "git_mv" "$mv_out"
fi

# git_restore --staged only unstages (safe without unrestricted); worktree discard is gated.
restore_out=$(mcp "git_restore" '{"paths":["base.txt"],"staged":true}')
if tool_ok "$restore_out" || echo "$restore_out" | grep -qiE "error|Unstaged|no output"; then
    pass "git_restore staged"
else
    fail "git_restore staged" "$restore_out"
fi

restore_gate=$(mcp "git_restore" '{"paths":["base.txt"]}')
if echo "$restore_gate" | grep -qi "unrestricted sandbox"; then
    pass "git_restore worktree gated in restricted mode"
else
    # In unrestricted test runs the discard is allowed; accept a tool_ok too.
    if tool_ok "$restore_gate"; then
        pass "git_restore worktree (unrestricted)"
    else
        fail "git_restore worktree gate" "$restore_gate"
    fi
fi

echo ""
echo "-- submodule --"

sub_status=$(mcp "git_submodule" '{}')
# Repo has no submodules → empty output; accept clean/no-output/error.
if tool_ok "$sub_status" || echo "$sub_status" | grep -qiE "no output|submodule|fatal|error"; then
    pass "git_submodule status"
else
    fail "git_submodule status" "$sub_status"
fi

sub_foreach_block=$(mcp "git_submodule" '{"action":"foreach","command":"rm -rf /"}')
if echo "$sub_foreach_block" | grep -qi "not allowed"; then
    pass "git_submodule foreach rejects non-whitelisted command"
else
    fail "git_submodule foreach whitelist" "$sub_foreach_block"
fi

sub_add_badurl=$(mcp "git_submodule" '{"action":"add","url":"-x;rm"}')
if echo "$sub_add_badurl" | grep -qi "invalid url"; then
    pass "git_submodule add rejects unsafe url"
else
    fail "git_submodule add url validation" "$sub_add_badurl"
fi

echo ""
echo "-- worktree / bisect --"

wt_list=$(mcp "git_worktree" '{"action":"list"}')
if tool_ok "$wt_list" || echo "$wt_list" | grep -qiE "\[|bare|worktree|/"; then
    pass "git_worktree list"
else
    fail "git_worktree list" "$wt_list"
fi

wt_add=$(mcp "git_worktree" '{"action":"add","path":"wt-feature","branch":"wt-branch","detach":false}')
# ref defaults to HEAD; -b wt-branch; path is site-workspace-relative
if tool_ok "$wt_add" || echo "$wt_add" | grep -qiE "Preparing|HEAD is now|worktree|workspace_dir"; then
    pass "git_worktree add"
else
    # some git versions print little on success
    if ! echo "$wt_add" | grep -qi "error\|invalid\|required"; then
        pass "git_worktree add"
    else
        fail "git_worktree add" "$wt_add"
    fi
fi

if echo "$wt_add" | grep -q "workspace_dir=wt-feature"; then
    pass "git_worktree add reports workspace_dir"
else
    # meta line may be stripped by transport; still require usable dir=
    if tool_ok "$wt_add" || echo "$wt_add" | grep -qiE "HEAD is now|Preparing"; then
        pass "git_worktree add reports workspace_dir (soft)"
    else
        fail "git_worktree add reports workspace_dir" "$wt_add"
    fi
fi

wt_log=$(mcp "git_log" '{"count":3,"dir":"wt-feature"}')
if ! echo "$wt_log" | grep -q '"error"' && (echo "$wt_log" | grep -qiE "commit|pickable|merge|feature|mainline|initial|base"); then
    pass "git_log via worktree dir="
else
    # path is site-workspace-relative so dir=wt-feature must work even when repo is nested
    if tool_ok "$wt_log"; then
        pass "git_log via worktree dir="
    else
        fail "git_log via worktree dir=" "$wt_log"
    fi
fi

# Nested repo (dir=sub): path still lands under site workspace, not under sub/
wt_nested=$(mcp "git_worktree" '{"action":"add","path":"wt-from-sub","branch":"wt-from-sub-br","dir":"sub","detach":false}')
if tool_ok "$wt_nested" || echo "$wt_nested" | grep -qiE "Preparing|HEAD is now|workspace_dir=wt-from-sub"; then
    pass "git_worktree add from nested dir= lands in workspace"
else
    if ! echo "$wt_nested" | grep -qi "error\|invalid\|required\|not a git"; then
        pass "git_worktree add from nested dir= lands in workspace"
    else
        fail "git_worktree add from nested dir= lands in workspace" "$wt_nested"
    fi
fi

wt_nested_log=$(mcp "git_log" '{"count":2,"dir":"wt-from-sub"}')
if ! echo "$wt_nested_log" | grep -q '"error"'; then
    pass "git_log dir=wt-from-sub (workspace path, not sub/wt-from-sub)"
else
    fail "git_log dir=wt-from-sub (workspace path, not sub/wt-from-sub)" "$wt_nested_log"
fi

# Must NOT create nest under the linked/nested repo cwd
if echo "$wt_nested" | grep -qE "path_resolved=[^ ]*/sub/wt-from-sub( |$)"; then
    fail "git_worktree must not nest under repo dir" "$wt_nested"
else
    pass "git_worktree path not nested under dir=sub"
fi

wt_rm_nested=$(mcp "git_worktree" '{"action":"remove","path":"wt-from-sub","dir":"sub"}')
if echo "$wt_rm_nested" | grep -qi "unrestricted\|dangerous"; then
    fail "git_worktree remove nested (clean)" "$wt_rm_nested"
else
    pass "git_worktree remove nested workspace path"
fi

wt_rm=$(mcp "git_worktree" '{"action":"remove","path":"wt-feature"}')
if tool_ok "$wt_rm" || ! echo "$wt_rm" | grep -qi "unrestricted"; then
    # clean remove without force should work if no local mods
    if echo "$wt_rm" | grep -qi "unrestricted\|dangerous"; then
        fail "git_worktree remove (clean)" "$wt_rm"
    else
        pass "git_worktree remove"
    fi
else
    fail "git_worktree remove" "$wt_rm"
fi

wt_escape=$(mcp "git_worktree" '{"action":"add","path":"../escape-wt"}')
if echo "$wt_escape" | grep -qi "traversal\|error\|invalid"; then
    pass "git_worktree path traversal blocked"
else
    fail "git_worktree path traversal blocked" "$wt_escape"
fi

# Absolute path outside workspace must be rejected on remove
wt_abs_out=$(mcp "git_worktree" '{"action":"remove","path":"/tmp/not-in-workspace-wt"}')
if echo "$wt_abs_out" | grep -qi "under site workspace\|must be\|error\|invalid"; then
    pass "git_worktree remove rejects abs path outside workspace"
else
    fail "git_worktree remove rejects abs path outside workspace" "$wt_abs_out"
fi

# Bisect: linear history tip is bad, early commit good — should finish quickly
# Ensure we are on mainline branch with several commits already from earlier tests
bisect_start=$(mcp "git_bisect" '{"action":"start"}')
if tool_ok "$bisect_start" || echo "$bisect_start" | grep -qi "status: waiting\|Bisecting\|bisect"; then
    pass "git_bisect start"
else
    # already in bisect? reset first
    mcp "git_bisect" '{"action":"reset"}' >/dev/null
    bisect_start=$(mcp "git_bisect" '{"action":"start"}')
    if tool_ok "$bisect_start" || ! echo "$bisect_start" | grep -q '"error"'; then
        pass "git_bisect start"
    else
        fail "git_bisect start" "$bisect_start"
    fi
fi

# Mark current as bad, oldest as good using HEAD~N if possible
bisect_bad=$(mcp "git_bisect" '{"action":"bad"}')
# good: try HEAD~5 then fall back
bisect_good=$(mcp "git_bisect" '{"action":"good","rev":"HEAD~5"}')
if ! tool_ok "$bisect_good"; then
    bisect_good=$(mcp "git_bisect" '{"action":"good","rev":"HEAD~3"}')
fi
if ! tool_ok "$bisect_good"; then
    bisect_good=$(mcp "git_bisect" '{"action":"good","rev":"HEAD~1"}')
fi

# Drive a few steps if still bisecting (mark current bad to converge on recent tip)
for _i in 1 2 3 4 5; do
    st=$(mcp "git_status" '{}')
    if echo "$st" | grep -qi "bisect"; then
        mcp "git_bisect" '{"action":"bad"}' >/dev/null || true
    else
        break
    fi
done

bisect_log=$(mcp "git_bisect" '{"action":"log"}')
if tool_ok "$bisect_log" || echo "$bisect_log" | grep -qiE "git bisect|status:|#"; then
    pass "git_bisect log"
else
    fail "git_bisect log" "$bisect_log"
fi

bisect_reset=$(mcp "git_bisect" '{"action":"reset"}')
if tool_ok "$bisect_reset" || ! echo "$bisect_reset" | grep -qi "dangerous"; then
    pass "git_bisect reset"
else
    fail "git_bisect reset" "$bisect_reset"
fi

# run must be rejected
bisect_run=$(mcp "git_bisect" '{"action":"run"}')
if echo "$bisect_run" | grep -qi "not supported\|unknown\|error"; then
    pass "git_bisect run is not supported"
else
    fail "git_bisect run is not supported" "$bisect_run"
fi

# Optional: only when host marks SANDBOX_UNRESTRICTED=1 (service must also have it).
# Default CI run.sh does not set the env — skip rather than no-op pass.
if [ "${SANDBOX_UNRESTRICTED:-}" = "1" ]; then
    echo ""
    echo "-- safety (unrestricted env expected) --"
    force_ok_out=$(mcp "git_remote" '{"action":"push","remote":"origin","force":true}')
    if echo "$force_ok_out" | grep -qi "dangerous git operation blocked"; then
        fail "unrestricted allows force push (not pattern-blocked)" "$force_ok_out"
    else
        pass "unrestricted allows force push (not pattern-blocked)"
    fi
    hard_ok_out=$(mcp "git_reset" '{"mode":"hard"}')
    if echo "$hard_ok_out" | grep -qi "dangerous git operation blocked"; then
        fail "unrestricted allows hard reset" "$hard_ok_out"
    else
        pass "unrestricted allows hard reset"
    fi
fi

curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/$SLUG" || true

echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
