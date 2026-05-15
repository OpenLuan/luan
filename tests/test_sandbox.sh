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

echo "=== Sandbox Tests ==="

# Setup: create a test site
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Sandbox Test","slug":"sandbox_test"}' "$BASE_URL/_api/sites"

# --- io.open write and read ---
echo ""
echo "-- Sandbox io.open --"

IO_HANDLER='function onGet(req, resp)
  local f, err = io.open("data.txt", "w")
  if not f then return {error = err} end
  f:write("hello sandbox")
  f:close()
  local r = io.open("data.txt", "r")
  if not r then return {error = "cannot read"} end
  local content = r:read("*a")
  r:close()
  return {content = content}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/io_test.lua\",\"content\":$(echo "$IO_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/io_test" "200" -H "Cookie: luan_token=$TOKEN"

io_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/io_test")
if echo "$io_resp" | grep -q '"content":"hello sandbox"'; then
    pass "io.open write/read within sandbox works"
else
    fail "io.open write/read within sandbox works" "$io_resp"
fi

# --- io.open with leading slash (absolute within sandbox) ---
echo ""
echo "-- Sandbox io.open absolute path --"

IO_ABS_HANDLER='function onGet(req, resp)
  local f, err = io.open("/data_abs.txt", "w")
  if not f then return {error = err} end
  f:write("absolute path")
  f:close()
  local r = io.open("/data_abs.txt", "r")
  if not r then return {error = "cannot read"} end
  local content = r:read("*a")
  r:close()
  return {content = content}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/io_abs.lua\",\"content\":$(echo "$IO_ABS_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/io_abs" "200" -H "Cookie: luan_token=$TOKEN"

io_abs_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/io_abs")
if echo "$io_abs_resp" | grep -q '"content":"absolute path"'; then
    pass "io.open with leading slash resolves within sandbox"
else
    fail "io.open with leading slash resolves within sandbox" "$io_abs_resp"
fi

# --- io.open .env access ---
echo ""
echo "-- Sandbox io.open .env --"

# Create .env file first
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":".env","content":"SANDBOX_KEY=secret123"}' \
    "$BASE_URL/_api/sites/sandbox_test/files"

IO_ENV_HANDLER='function onGet(req, resp)
  local f = io.open(".env", "r")
  if not f then return {error = "cannot open .env"} end
  local content = f:read("*a")
  f:close()
  return {content = content}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/io_env.lua\",\"content\":$(echo "$IO_ENV_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/io_env" "200" -H "Cookie: luan_token=$TOKEN"

io_env_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/io_env")
if echo "$io_env_resp" | grep -q "SANDBOX_KEY=secret123"; then
    pass "io.open .env reads slug .env file"
else
    fail "io.open .env reads slug .env file" "$io_env_resp"
fi

# --- io.open /.env also works ---
IO_ENV2_HANDLER='function onGet(req, resp)
  local f = io.open("/.env", "r")
  if not f then return {error = "cannot open /.env"} end
  local content = f:read("*a")
  f:close()
  return {content = content}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/io_env2.lua\",\"content\":$(echo "$IO_ENV2_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/io_env2" "200" -H "Cookie: luan_token=$TOKEN"

io_env2_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/io_env2")
if echo "$io_env2_resp" | grep -q "SANDBOX_KEY=secret123"; then
    pass "io.open /.env reads slug .env file"
else
    fail "io.open /.env reads slug .env file" "$io_env2_resp"
fi

# --- io.open path traversal blocked ---
echo ""
echo "-- Sandbox io.open path traversal --"

IO_ESCAPE_HANDLER='function onGet(req, resp)
  local f, err = io.open("../../etc/passwd", "r")
  if f then
    f:close()
    return {error = "escape succeeded"}
  end
  return {blocked = true, reason = err}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/io_escape.lua\",\"content\":$(echo "$IO_ESCAPE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/io_escape" "200" -H "Cookie: luan_token=$TOKEN"

io_escape_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/io_escape")
if echo "$io_escape_resp" | grep -q '"blocked":true'; then
    pass "io.open path traversal is blocked"
else
    fail "io.open path traversal is blocked" "$io_escape_resp"
fi

# --- lfs.mkdir and lfs.attributes ---
echo ""
echo "-- Sandbox lfs --"

LFS_HANDLER='function onGet(req, resp)
  local ok, err = lfs.mkdir("testdir")
  if not ok and err and not err:find("exists") then return {error = "mkdir: " .. err} end
  local attr = lfs.attributes("testdir")
  if not attr then return {error = "attributes failed"} end
  return {mode = attr.mode}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/lfs_test.lua\",\"content\":$(echo "$LFS_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/lfs_test" "200" -H "Cookie: luan_token=$TOKEN"

lfs_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/lfs_test")
if echo "$lfs_resp" | grep -q '"mode":"directory"'; then
    pass "lfs.mkdir and lfs.attributes work in sandbox"
else
    fail "lfs.mkdir and lfs.attributes work in sandbox" "$lfs_resp"
fi

# --- lfs path traversal blocked ---
LFS_ESCAPE_HANDLER='function onGet(req, resp)
  local attr, err = lfs.attributes("../../../etc")
  if attr then return {error = "escape succeeded"} end
  return {blocked = true, reason = err}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/lfs_escape.lua\",\"content\":$(echo "$LFS_ESCAPE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/lfs_escape" "200" -H "Cookie: luan_token=$TOKEN"

lfs_escape_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/lfs_escape")
if echo "$lfs_escape_resp" | grep -q '"blocked":true'; then
    pass "lfs path traversal is blocked"
else
    fail "lfs path traversal is blocked" "$lfs_escape_resp"
fi

# --- os.time / os.date safe; os.clock blocked ---
echo ""
echo "-- Sandbox os (safe functions and blocked CPU clock) --"

OS_SAFE_HANDLER='function onGet(req, resp)
  local t = os.time()
  local d = os.date("%Y-%m-%d", t)
  local ok, err = pcall(os.clock)
  return {time = t, date = d, clock_blocked = (not ok and tostring(err):find("utils.gettime", 1, true) ~= nil)}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/os_safe.lua\",\"content\":$(echo "$OS_SAFE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/os_safe" "200" -H "Cookie: luan_token=$TOKEN"

os_safe_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/os_safe")
if echo "$os_safe_resp" | grep -q '"clock_blocked":true'; then
    pass "os.clock errors with utils.gettime guidance in sandbox"
else
    fail "os.clock errors with utils.gettime guidance in sandbox" "$os_safe_resp"
fi

# --- os.execute blocked ---
echo ""
echo "-- Sandbox os (blocked functions) --"

OS_EXEC_HANDLER='function onGet(req, resp)
  if os.execute then
    return {error = "os.execute is accessible"}
  end
  return {blocked = true}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/os_exec.lua\",\"content\":$(echo "$OS_EXEC_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/os_exec" "200" -H "Cookie: luan_token=$TOKEN"

os_exec_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/os_exec")
if echo "$os_exec_resp" | grep -q '"blocked":true'; then
    pass "os.execute is not accessible in sandbox"
else
    fail "os.execute is not accessible in sandbox" "$os_exec_resp"
fi

# --- os.remove sandboxed ---
echo ""
echo "-- Sandbox os.remove/os.rename --"

OS_REMOVE_HANDLER='function onGet(req, resp)
  local f = io.open("to_delete.txt", "w")
  f:write("temp"); f:close()
  local ok, err = os.remove("to_delete.txt")
  if not ok then return {error = err} end
  local f2 = io.open("to_delete.txt", "r")
  if f2 then f2:close(); return {error = "file still exists"} end
  return {deleted = true}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/os_remove.lua\",\"content\":$(echo "$OS_REMOVE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/os_remove" "200" -H "Cookie: luan_token=$TOKEN"

os_remove_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/os_remove")
if echo "$os_remove_resp" | grep -q '"deleted":true'; then
    pass "os.remove works within sandbox"
else
    fail "os.remove works within sandbox" "$os_remove_resp"
fi

# --- os.rename sandboxed ---
OS_RENAME_HANDLER='function onGet(req, resp)
  local f = io.open("old_name.txt", "w")
  f:write("rename test"); f:close()
  local ok, err = os.rename("old_name.txt", "new_name.txt")
  if not ok then return {error = err} end
  local f2 = io.open("new_name.txt", "r")
  if not f2 then return {error = "renamed file not found"} end
  local content = f2:read("*a"); f2:close()
  os.remove("new_name.txt")
  return {content = content}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/os_rename.lua\",\"content\":$(echo "$OS_RENAME_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/os_rename" "200" -H "Cookie: luan_token=$TOKEN"

os_rename_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/os_rename")
if echo "$os_rename_resp" | grep -q '"content":"rename test"'; then
    pass "os.rename works within sandbox"
else
    fail "os.rename works within sandbox" "$os_rename_resp"
fi

# --- os.remove path traversal blocked ---
OS_REMOVE_ESCAPE_HANDLER='function onGet(req, resp)
  local ok, err = os.remove("../../etc/passwd")
  if ok then return {error = "escape succeeded"} end
  return {blocked = true, reason = err}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/os_rm_escape.lua\",\"content\":$(echo "$OS_REMOVE_ESCAPE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/os_rm_escape" "200" -H "Cookie: luan_token=$TOKEN"

os_rm_escape_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/os_rm_escape")
if echo "$os_rm_escape_resp" | grep -q '"blocked":true'; then
    pass "os.remove path traversal is blocked"
else
    fail "os.remove path traversal is blocked" "$os_rm_escape_resp"
fi

# --- error/assert available ---
echo ""
echo "-- Sandbox error/assert --"

ERROR_HANDLER='function onGet(req, resp)
  local ok, err = pcall(function() error("test error") end)
  local ok2, err2 = pcall(function() assert(false, "assert msg") end)
  return {error_works = (not ok and err:find("test error") ~= nil), assert_works = (not ok2 and err2:find("assert msg") ~= nil)}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/error_test.lua\",\"content\":$(echo "$ERROR_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/error_test" "200" -H "Cookie: luan_token=$TOKEN"

error_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/error_test")
if echo "$error_resp" | grep -q '"error_works":true' && echo "$error_resp" | grep -q '"assert_works":true'; then
    pass "error() and assert() work in sandbox"
else
    fail "error() and assert() work in sandbox" "$error_resp"
fi

# --- Handler method errors ---
echo ""
echo "-- Handler Method Errors --"

POST_ONLY_HANDLER='function onPost(req, resp)
  return {ok = true}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/post_only.lua\",\"content\":$(echo "$POST_ONLY_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/post_only" "405" -H "Cookie: luan_token=$TOKEN" || true

method_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/post_only")
method_code=$(echo "$method_resp" | tail -1)
method_body=$(echo "$method_resp" | sed '$d')

if [ "$method_code" = "405" ]; then
    pass "GET on POST-only handler returns 405"
else
    fail "GET on POST-only handler returns 405" "got $method_code body: $method_body"
fi

if echo "$method_body" | grep -q "onGet Not Found"; then
    pass "405 body contains 'onGet Not Found'"
else
    fail "405 body contains 'onGet Not Found'" "$method_body"
fi

# --- No methods handler ---
NO_METHODS_HANDLER='local x = 42'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/no_methods.lua\",\"content\":$(echo "$NO_METHODS_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/no_methods" "501" -H "Cookie: luan_token=$TOKEN" || true

no_method_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/no_methods")
no_method_code=$(echo "$no_method_resp" | tail -1)
no_method_body=$(echo "$no_method_resp" | sed '$d')

if [ "$no_method_code" = "501" ]; then
    pass "Handler with no methods returns 501"
else
    fail "Handler with no methods returns 501" "got $no_method_code body: $no_method_body"
fi

if echo "$no_method_body" | grep -q "No handler methods defined"; then
    pass "501 body contains descriptive message"
else
    fail "501 body contains descriptive message" "$no_method_body"
fi

# --- sqlite3 + orm ---
echo ""
echo "-- Sandbox sqlite3 + orm --"

ORM_HANDLER='function onGet(req, resp)
  local db = sqlite3_open("test.db")
  local ctx = orm.new(db, {
    items = { name = "TEXT", price = "INTEGER" }
  })

  ctx.items("delete", "where 1=1")
  ctx.items("new", {name = "apple", price = 100})
  ctx.items("new", {name = "banana", price = 50})
  ctx.items("new", {name = "cherry", price = 200})

  local all = ctx.items("list")
  local one = ctx.items("one", "where name = ?", "banana")
  local filtered = ctx.items("list", "where price > ?", 80)

  one.price = 60
  one:update()
  local updated = ctx.items("one", "where name = ?", "banana")

  ctx.items("delete", "where name = ?", "cherry")
  local after_del = ctx.items("list")

  local raw = ctx:select("SELECT name FROM items ORDER BY price")

  return {
    all_count = #all,
    one_name = one.name,
    filtered_count = #filtered,
    updated_price = updated.price,
    after_del_count = #after_del,
    raw_first = raw[1] and raw[1].name
  }
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/orm_test.lua\",\"content\":$(echo "$ORM_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/orm_test" "200" -H "Cookie: luan_token=$TOKEN"

orm_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/orm_test")
if echo "$orm_resp" | grep -q '"all_count":3' && echo "$orm_resp" | grep -q '"one_name":"banana"' && echo "$orm_resp" | grep -q '"filtered_count":2'; then
    pass "orm.new CRUD: insert, list, one, filter"
else
    fail "orm.new CRUD: insert, list, one, filter" "$orm_resp"
fi

if echo "$orm_resp" | grep -q '"updated_price":60' && echo "$orm_resp" | grep -q '"after_del_count":2' && echo "$orm_resp" | grep -q '"raw_first":"banana"'; then
    pass "orm.new CRUD: update, delete, raw select"
else
    fail "orm.new CRUD: update, delete, raw select" "$orm_resp"
fi

# --- invoke (cross-slug RPC) ---
echo ""
echo "-- Sandbox invoke --"

# Create a target site with a module
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Invoke Target","slug":"invoke_target"}' "$BASE_URL/_api/sites"

INVOKE_MODULE='local M = {}
function M.add(a, b) return a + b end
function M.greet(name) return "hello " .. name end
function M.multi() return 1, 2, 3 end
return M'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"module/math_util.lua\",\"content\":$(echo "$INVOKE_MODULE" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/invoke_target/files"

# Handler in sandbox_test that invokes invoke_target's module
INVOKE_HANDLER='function onGet(req, resp)
  local result, err = invoke("invoke_target", "math_util", "add", 3, 4)
  if not result then return {error = err} end
  return {result = result}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/invoke_test.lua\",\"content\":$(echo "$INVOKE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/invoke_test" "200" -H "Cookie: luan_token=$TOKEN"

invoke_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/invoke_test")
if echo "$invoke_resp" | grep -q '"result":7'; then
    pass "invoke cross-slug module method returns correct result"
else
    fail "invoke cross-slug module method returns correct result" "$invoke_resp"
fi

# Test invoke with string return
INVOKE_STR_HANDLER='function onGet(req, resp)
  local result, err = invoke("invoke_target", "math_util", "greet", "world")
  if not result then return {error = err} end
  return {result = result}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/invoke_str.lua\",\"content\":$(echo "$INVOKE_STR_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/invoke_str" "200" -H "Cookie: luan_token=$TOKEN"

invoke_str_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/invoke_str")
if echo "$invoke_str_resp" | grep -q '"result":"hello world"'; then
    pass "invoke cross-slug string return works"
else
    fail "invoke cross-slug string return works" "$invoke_str_resp"
fi

# Test invoke current slug is rejected
INVOKE_SELF_HANDLER='function onGet(req, resp)
  local result, err = invoke("sandbox_test", "math_util", "add", 1, 2)
  return {result = result, error = err}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/invoke_self.lua\",\"content\":$(echo "$INVOKE_SELF_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/invoke_self" "200" -H "Cookie: luan_token=$TOKEN"

invoke_self_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/invoke_self")
if echo "$invoke_self_resp" | grep -q '"error":"cannot invoke current slug"'; then
    pass "invoke current slug is rejected"
else
    fail "invoke current slug is rejected" "$invoke_self_resp"
fi

# Test invoke invalid slug
INVOKE_BAD_HANDLER='function onGet(req, resp)
  local result, err = invoke("nonexistent_slug", "math_util", "add", 1, 2)
  return {result = result, error = err}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/invoke_bad.lua\",\"content\":$(echo "$INVOKE_BAD_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/invoke_bad" "200" -H "Cookie: luan_token=$TOKEN"

invoke_bad_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/invoke_bad")
if echo "$invoke_bad_resp" | grep -q '"error"'; then
    pass "invoke nonexistent slug returns error"
else
    fail "invoke nonexistent slug returns error" "$invoke_bad_resp"
fi

# Test invoke invalid slug name (path traversal attempt)
INVOKE_ESCAPE_HANDLER='function onGet(req, resp)
  local result, err = invoke("../etc", "math_util", "add", 1, 2)
  return {result = result, error = err}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/invoke_escape.lua\",\"content\":$(echo "$INVOKE_ESCAPE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/invoke_escape" "200" -H "Cookie: luan_token=$TOKEN"

invoke_escape_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/invoke_escape")
if echo "$invoke_escape_resp" | grep -q '"error":"invalid slug"'; then
    pass "invoke path traversal blocked"
else
    fail "invoke path traversal blocked" "$invoke_escape_resp"
fi

# Cleanup invoke_target
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/invoke_target"

# --- Instruction limit ---
echo ""
echo "-- Instruction limit --"

INFINITE_LOOP_HANDLER='function onGet(req, resp)
  while true do end
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/infinite.lua\",\"content\":$(echo "$INFINITE_LOOP_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/infinite" "500" -H "Cookie: luan_token=$TOKEN"

infinite_resp=$(curl -s --max-time 30 -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/infinite")
if echo "$infinite_resp" | grep -q "instruction limit"; then
    pass "infinite loop is killed by instruction limit"
else
    fail "infinite loop is killed by instruction limit" "$infinite_resp"
fi

BUSY_MODULE='local M = {}
function M.spin()
  local i = 0
  while true do i = i + 1 end
  return i
end
return M'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"module/busy.lua\",\"content\":$(echo "$BUSY_MODULE" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

exec_resp=$(curl -s --max-time 30 -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"slug":"sandbox_test","module_name":"busy","method_name":"spin","args":[]}' \
    "$BASE_URL/_api/sites/sandbox_test/exec_module")
if echo "$exec_resp" | grep -q "instruction limit"; then
    pass "exec_module infinite loop is killed by instruction limit"
else
    fail "exec_module infinite loop is killed by instruction limit" "$exec_resp"
fi

# --- Instruction usage tracking ---
echo ""
echo "-- Instruction usage tracking --"

# Get current user instruction_count
users_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/users")
count_before=$(echo "$users_resp" | python3 -c "import json,sys; users=json.load(sys.stdin); print(next((u['instruction_count'] for u in users if u['username']=='admin'), 0))" 2>/dev/null || echo "0")

# Run a handler that does enough work to cross instruction step threshold
WORK_HANDLER='function onGet(req, resp)
  local sum = 0
  for i = 1, 100000 do sum = sum + i end
  return {sum = sum}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/work.lua\",\"content\":$(echo "$WORK_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/work" "200" -H "Cookie: luan_token=$TOKEN"

curl -s -o /dev/null -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/work"

# Check instruction_count increased (wait for flush coroutine)
sleep 6
users_resp2=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/users")
count_after=$(echo "$users_resp2" | python3 -c "import json,sys; users=json.load(sys.stdin); print(next((u['instruction_count'] for u in users if u['username']=='admin'), 0))" 2>/dev/null || echo "0")

if [ "$count_after" -gt "$count_before" ]; then
    pass "instruction_count increases after handler execution"
else
    fail "instruction_count increases after handler execution" "before=$count_before after=$count_after"
fi

# --- Strict JSON encode + error attribution ---
echo ""
echo "-- Strict JSON encode / attribution --"

BARE_EMPTY_HANDLER='function onGet(req, resp)
  return {}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/bare_empty.lua\",\"content\":$(echo "$BARE_EMPTY_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/bare_empty" "500" -H "Cookie: luan_token=$TOKEN" || true

bare_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/bare_empty")
bare_code=$(echo "$bare_resp" | tail -1)
bare_body=$(echo "$bare_resp" | sed '$d')

if [ "$bare_code" = "500" ] && echo "$bare_body" | grep -q "ambiguous empty table"; then
    pass "handler return {} yields 500 with ambiguous empty table"
else
    fail "handler return {} yields 500 with ambiguous empty table" "code=$bare_code body=$bare_body"
fi

if echo "$bare_body" | grep -q "handler=handle/bare_empty" \
    && echo "$bare_body" | grep -q "user=" \
    && echo "$bare_body" | grep -q "slug=sandbox_test"; then
    pass "handler return {} error includes handler/user/slug tags"
else
    fail "handler return {} error includes handler/user/slug tags" "$bare_body"
fi

if ! echo "$bare_body" | grep -q "stack traceback"; then
    pass "handler return {} error has no stack traceback"
else
    fail "handler return {} error has no stack traceback" "$bare_body"
fi

ENCODE_EMPTY_HANDLER='function onGet(req, resp)
  return json.encode({})
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/encode_empty.lua\",\"content\":$(echo "$ENCODE_EMPTY_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/encode_empty" "500" -H "Cookie: luan_token=$TOKEN" || true

enc_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/encode_empty")
enc_code=$(echo "$enc_resp" | tail -1)
enc_body=$(echo "$enc_resp" | sed '$d')

if [ "$enc_code" = "500" ] && echo "$enc_body" | grep -q "ambiguous empty table"; then
    pass "handler json.encode({}) yields 500 with ambiguous empty table"
else
    fail "handler json.encode({}) yields 500 with ambiguous empty table" "code=$enc_code body=$enc_body"
fi

if echo "$enc_body" | grep -q "handler=handle/encode_empty" \
    && echo "$enc_body" | grep -q "user=" \
    && echo "$enc_body" | grep -q "slug=sandbox_test"; then
    pass "handler json.encode({}) error includes handler/user/slug tags"
else
    fail "handler json.encode({}) error includes handler/user/slug tags" "$enc_body"
fi

LEGAL_OBJECT_HANDLER='function onGet(req, resp)
  return json.object()
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/legal_object.lua\",\"content\":$(echo "$LEGAL_OBJECT_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/legal_object" "200" -H "Cookie: luan_token=$TOKEN"

obj_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/legal_object")
obj_code=$(echo "$obj_resp" | tail -1)
obj_body=$(echo "$obj_resp" | sed '$d')

if [ "$obj_code" = "200" ] && [ "$obj_body" = "{}" ]; then
    pass "handler return json.object() encodes as {}"
else
    fail "handler return json.object() encodes as {}" "code=$obj_code body=$obj_body"
fi

LEGAL_ARRAY_HANDLER='function onGet(req, resp)
  return json.array()
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/legal_array.lua\",\"content\":$(echo "$LEGAL_ARRAY_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/sandbox_test/files"

wait_for_status "$BASE_URL/sandbox_test/legal_array" "200" -H "Cookie: luan_token=$TOKEN"

arr_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/sandbox_test/legal_array")
arr_code=$(echo "$arr_resp" | tail -1)
arr_body=$(echo "$arr_resp" | sed '$d')

if [ "$arr_code" = "200" ] && [ "$arr_body" = "[]" ]; then
    pass "handler return json.array() encodes as []"
else
    fail "handler return json.array() encodes as []" "code=$arr_code body=$arr_body"
fi

# --- Cleanup ---
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/sandbox_test"

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
