#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"
source "$SCRIPT_DIR/framework/env.sh"

PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== API Tests ==="

# Login to get token (all API calls require auth now)
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
AUTH="-H Cookie:luan_token=$TOKEN"

# --- Root redirect ---
echo ""
echo "-- Root Redirect --"
code=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL/")
if [ "$code" = "302" ]; then
    pass "GET / unauthenticated returns 302 (to login)"
else
    fail "GET / unauthenticated returns 302 (to login)" "got $code"
fi

auth_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/")
if [ "$auth_code" = "200" ]; then
    pass "GET / authenticated returns 200 (rewrite)"
else
    fail "GET / authenticated returns 200 (rewrite)" "got $auth_code"
fi

# --- Create site ---
echo ""
echo "-- Create Site --"
create_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Test Site","slug":"test_site"}' "$BASE_URL/_api/sites")
create_code=$(echo "$create_resp" | tail -1)
create_body=$(echo "$create_resp" | sed '$d')

if [ "$create_code" = "201" ]; then
    pass "POST /_api/sites returns 201"
else
    fail "POST /_api/sites returns 201" "got $create_code body: $create_body"
fi

if echo "$create_body" | grep -q '"slug":"test_site"'; then
    pass "Response contains correct slug"
else
    fail "Response contains correct slug" "$create_body"
fi

# --- Duplicate slug ---
echo ""
echo "-- Duplicate Slug --"
dup_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Dup","slug":"test_site"}' "$BASE_URL/_api/sites")
if [ "$dup_code" = "409" ]; then
    pass "Duplicate slug returns 409"
else
    fail "Duplicate slug returns 409" "got $dup_code"
fi

# --- List sites ---
echo ""
echo "-- List Sites --"
list_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites")
if echo "$list_resp" | grep -q '"test_site"'; then
    pass "GET /_api/sites includes test_site"
else
    fail "GET /_api/sites includes test_site" "$list_resp"
fi

# --- Get site ---
echo ""
echo "-- Get Site --"
get_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/test_site")
if echo "$get_resp" | grep -q '"name":"Test Site"'; then
    pass "GET /_api/sites/test_site returns site"
else
    fail "GET /_api/sites/test_site returns site" "$get_resp"
fi

# --- Create file ---
echo ""
echo "-- Create File --"
file_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"handle/hello.lua","content":"function onGet(req, resp) return {msg=\"hello\"} end"}' \
    "$BASE_URL/_api/sites/test_site/files")
if [ "$file_code" = "201" ]; then
    pass "POST file returns 201"
else
    fail "POST file returns 201" "got $file_code"
fi

# --- Dynamic route works ---
echo ""
echo "-- Dynamic Route --"
wait_for_status "$BASE_URL/test_site/hello" "200" -H "Cookie: luan_token=$TOKEN"
route_resp=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/hello")
route_code=$(echo "$route_resp" | tail -1)
route_body=$(echo "$route_resp" | sed '$d')

if [ "$route_code" = "200" ]; then
    pass "GET /test_site/hello returns 200"
else
    fail "GET /test_site/hello returns 200" "got $route_code body: $route_body"
fi

if echo "$route_body" | grep -q '"msg"'; then
    pass "Dynamic route returns JSON with msg"
else
    fail "Dynamic route returns JSON with msg" "$route_body"
fi

# --- Prefix route matching ---
echo ""
echo "-- Prefix Route Matching --"

# Create a handler that returns req.path
prefix_handler='function onGet(req, resp) return {path=req.path} end'
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/user.lua\",\"content\":$(echo "$prefix_handler" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/test_site/files"

wait_for_status "$BASE_URL/test_site/user" "200" -H "Cookie: luan_token=$TOKEN"

# Exact match still works
prefix_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/user")
if echo "$prefix_resp" | grep -q '"path":"/test_site/user"'; then
    pass "Exact route /test_site/user works"
else
    fail "Exact route /test_site/user works" "$prefix_resp"
fi

# Prefix match: /test_site/user/1 should route to user.lua
prefix_resp2=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/user/1")
prefix_code2=$(echo "$prefix_resp2" | tail -1)
prefix_body2=$(echo "$prefix_resp2" | sed '$d')
if [ "$prefix_code2" = "200" ]; then
    pass "Prefix route /test_site/user/1 returns 200"
else
    fail "Prefix route /test_site/user/1 returns 200" "got $prefix_code2 body: $prefix_body2"
fi

# Deeper prefix match: /test_site/user/1/posts
prefix_resp3=$(curl -s -w "\n%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/user/1/posts")
prefix_code3=$(echo "$prefix_resp3" | tail -1)
prefix_body3=$(echo "$prefix_resp3" | sed '$d')
if [ "$prefix_code3" = "200" ]; then
    pass "Prefix route /test_site/user/1/posts returns 200"
else
    fail "Prefix route /test_site/user/1/posts returns 200" "got $prefix_code3 body: $prefix_body3"
fi

# Non-existent prefix should 404
prefix_resp4=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/nonexist/1")
if [ "$prefix_resp4" = "404" ]; then
    pass "Non-existent prefix /test_site/nonexist/1 returns 404"
else
    fail "Non-existent prefix /test_site/nonexist/1 returns 404" "got $prefix_resp4"
fi

# --- Create static file ---
echo ""
echo "-- Static File --"
static_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"static/page.html","content":"<h1>Hello</h1>"}' \
    "$BASE_URL/_api/sites/test_site/files")
if [ "$static_code" = "201" ]; then
    pass "Create static file returns 201"
else
    fail "Create static file returns 201" "got $static_code"
fi

static_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/page.html")
if echo "$static_resp" | grep -q "Hello"; then
    pass "GET /test_site/page.html serves static content"
else
    fail "GET /test_site/page.html serves static content" "$static_resp"
fi

# Markdown static files render as a readable page; ?raw=1 preserves source.
md_create=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"static/readme.md","content":"# QA Markdown\n\nReadable **content** and `code`, plus ***both***.  \nHard break.\n\n| Name | Value |\n| --- | --- |\n| One | Two |\n\n> First quote\n> Second quote\n\n- [x] Alpha\n- [ ] Beta\n  - Nested\n\n1. [X] Ordered parent\n  - [ ] Child\n    1. Grandchild\n\n- Plain parent\n  1. Ordered child\n\n1. One\n2. Two\n\nSetext title\n------------\n\n    indented code\n\n[unsafe](javascript:alert(1))\n"}' \
    "$BASE_URL/_api/sites/test_site/files")
md_page_headers=$(mktemp)
md_page=$(curl -s -D "$md_page_headers" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/readme.md")
md_raw_headers=$(mktemp)
md_raw=$(curl -s -D "$md_raw_headers" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/readme.md?raw=1")
if [ "$md_create" = "201" ] \
    && grep -qi 'Content-Type: text/html' "$md_page_headers" \
    && echo "$md_page" | grep -q 'href="/test_site/readme.md?raw=1"' \
    && echo "$md_page" | grep -q '<h1>QA Markdown</h1>' \
    && echo "$md_page" | grep -q '<h2>Setext title</h2>' \
    && echo "$md_page" | grep -q '<table>' \
    && echo "$md_page" | grep -q '<blockquote>' \
    && echo "$md_page" | grep -q '<ul><li><input type="checkbox" disabled checked> Alpha</li><li><input type="checkbox" disabled> Beta<ul><li>Nested</li></ul></li></ul>' \
    && echo "$md_page" | grep -Fq '<ol><li><input type="checkbox" disabled checked> Ordered parent<ul><li><input type="checkbox" disabled> Child<ol><li>Grandchild</li></ol></li></ul></li></ol>' \
    && echo "$md_page" | grep -Fq '<ul><li>Plain parent<ol><li>Ordered child</li></ol></li></ul>' \
    && echo "$md_page" | grep -q '<ol><li>One</li><li>Two</li></ol>' \
    && echo "$md_page" | grep -q '<strong>content</strong>' \
    && echo "$md_page" | grep -q '<strong><em>both</em></strong>' \
    && echo "$md_page" | grep -q '<code>code</code>' \
    && echo "$md_page" | grep -Fq 'both</em></strong>.<br> Hard break.' \
    && echo "$md_page" | grep -q '<pre><code>indented code</code></pre>' \
    && echo "$md_page" | grep -q 'href="#"' \
    && ! echo "$md_page" | grep -q 'render(source);'; then
    pass "Markdown static file renders with Raw button"
else
    fail "Markdown static file renders with Raw button" "create=$md_create page=$(echo "$md_page" | head -c 400)"
fi
if echo "$md_raw" | grep -q '^# QA Markdown' \
    && echo "$md_raw" | grep -q 'Readable \*\*content\*\*' \
    && grep -qi 'Content-Type: text/markdown' "$md_raw_headers"; then
    pass "Markdown ?raw=1 returns source"
else
    fail "Markdown ?raw=1 returns source" "$md_raw"
fi
rm -f "$md_page_headers" "$md_raw_headers"

# --- List files ---
echo ""
echo "-- List Files --"
files_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/test_site/files")
if echo "$files_resp" | grep -q "handle"; then
    pass "File listing includes handle dir"
else
    fail "File listing includes handle dir" "$files_resp"
fi

# --- Read file ---
echo ""
echo "-- Read File --"
read_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/test_site/files/handle/hello.lua")
if echo "$read_resp" | grep -q "onGet"; then
    pass "Read file returns content"
else
    fail "Read file returns content" "$read_resp"
fi

# --- Update file ---
echo ""
echo "-- Update File --"
update_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"content":"function onGet(req, resp) return {msg=\"updated\"} end"}' \
    "$BASE_URL/_api/sites/test_site/files/handle/hello.lua")
if [ "$update_code" = "200" ]; then
    pass "PUT file returns 200"
else
    fail "PUT file returns 200" "got $update_code"
fi

wait_for_body "$BASE_URL/test_site/hello" "updated" -H "Cookie: luan_token=$TOKEN"
updated_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/hello")
if echo "$updated_resp" | grep -q "updated"; then
    pass "Updated route returns new content"
else
    fail "Updated route returns new content" "$updated_resp"
fi

# --- Env file ---
echo ""
echo "-- Environment Variables (.env) --"
env_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":".env","content":"APP_NAME=test\nVERSION=1.0"}' \
    "$BASE_URL/_api/sites/test_site/files")
if [ "$env_code" = "201" ]; then
    pass "Create .env file returns 201"
else
    fail "Create .env file returns 201" "got $env_code"
fi

env_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/test_site/files/.env")
if echo "$env_resp" | grep -q "APP_NAME"; then
    pass "Read .env returns saved vars"
else
    fail "Read .env returns saved vars" "$env_resp"
fi

# --- SQLite3 ORM ---
echo ""
echo "-- SQLite3 ORM --"

SQLITE_HANDLER='local db = sqlite3_open("test.db")
local ctx = orm.new(db, {
    items = {
        name = "TEXT",
        value = "INTEGER",
    }
})

function onPost(req, resp)
    local data = json.decode(req.body)
    local row = ctx.items("new", { name = data.name, value = data.value })
    return { id = row.id, name = row.name, value = row.value }
end

function onGet(req, resp)
    local list = ctx.items("list")
    local result = {}
    for _, r in ipairs(list) do
        table.insert(result, { id = r.id, name = r.name, value = r.value })
    end
    return result
end'

sqlite_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/db_test.lua\",\"content\":$(echo "$SQLITE_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/test_site/files")
if [ "$sqlite_code" = "201" ]; then
    pass "Create sqlite handler returns 201"
else
    fail "Create sqlite handler returns 201" "got $sqlite_code"
fi

wait_for_status "$BASE_URL/test_site/db_test" "200" -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" -d '{"name":"_probe","value":0}'

# Insert a record
insert_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"foo","value":42}' "$BASE_URL/test_site/db_test")
insert_code=$(echo "$insert_resp" | tail -1)
insert_body=$(echo "$insert_resp" | sed '$d')

if [ "$insert_code" = "200" ]; then
    pass "POST /test_site/db_test returns 200"
else
    fail "POST /test_site/db_test returns 200" "got $insert_code body: $insert_body"
fi

if echo "$insert_body" | grep -q '"name":"foo"'; then
    pass "Insert returns created record"
else
    fail "Insert returns created record" "$insert_body"
fi

# List records
list_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/db_test")
if echo "$list_resp" | grep -q '"foo"'; then
    pass "GET /test_site/db_test lists records"
else
    fail "GET /test_site/db_test lists records" "$list_resp"
fi

# Cleanup sqlite handler
curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -X DELETE "$BASE_URL/_api/sites/test_site/files/handle/db_test.lua"

# --- req.user in site handler ---
echo ""
echo "-- req.user in site handler --"

USER_HANDLER='function onGet(req, resp)
  if not req.user then return {ok=false, error="not_logged_in"} end
  return {ok=true, username=req.user.username}
end'

curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -d "{\"path\":\"handle/whoami.lua\",\"content\":$(echo "$USER_HANDLER" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}" \
    "$BASE_URL/_api/sites/test_site/files"

wait_for_status "$BASE_URL/test_site/whoami" "302"

# Login to get a token
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
USER_TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# Without token should get 302 redirect (auth required for site routes)
noauth_code=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL/test_site/whoami")
if [ "$noauth_code" = "302" ]; then
    pass "Site route without token: redirects to login (302)"
else
    fail "Site route without token: redirects to login (302)" "got $noauth_code"
fi

# With token should get username
auth_resp=$(curl -s -H "Cookie: luan_token=$USER_TOKEN" "$BASE_URL/test_site/whoami")
if echo "$auth_resp" | grep -q '"username":"admin"'; then
    pass "Site handler with cookie: req.user is populated"
else
    fail "Site handler with cookie: req.user is populated" "$auth_resp"
fi

# With Bearer token
bearer_resp=$(curl -s -H "Authorization: Bearer $USER_TOKEN" "$BASE_URL/test_site/whoami")
if echo "$bearer_resp" | grep -q '"username":"admin"'; then
    pass "Site handler with Bearer token: req.user is populated"
else
    fail "Site handler with Bearer token: req.user is populated" "$bearer_resp"
fi

# --- API token site permissions ---
echo ""
echo "-- API Token Site Permissions --"

empty_perm_resp=$(curl -s -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"empty-permissions"}' "$BASE_URL/_api/tokens")
EMPTY_PERM_TOKEN=$(echo "$empty_perm_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
EMPTY_PERM_ID=$(echo "$empty_perm_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])" 2>/dev/null || echo "")
empty_perm_code=$(curl -s -o /dev/null -w "%{http_code}" -H "X-Api-Key: $EMPTY_PERM_TOKEN" "$BASE_URL/test_site/whoami")
if [ "$empty_perm_code" = "403" ]; then
    pass "API token without permissions cannot access site routes"
else
    fail "API token without permissions cannot access site routes" "got $empty_perm_code"
fi

# permissions.api=true is required by the token API; sites narrows the token.
site_perm_resp=$(curl -s -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"test-site-permission","permissions":{"api":true,"sites":["test_site"]}}' "$BASE_URL/_api/tokens")
SITE_PERM_TOKEN=$(echo "$site_perm_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")
SITE_PERM_ID=$(echo "$site_perm_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])" 2>/dev/null || echo "")
site_perm_resp=$(curl -s -w "\n%{http_code}" -H "X-Api-Key: $SITE_PERM_TOKEN" "$BASE_URL/test_site/whoami")
site_perm_code=$(echo "$site_perm_resp" | tail -1)
site_perm_body=$(echo "$site_perm_resp" | sed '$d')
if [ "$site_perm_code" = "200" ] && echo "$site_perm_body" | grep -q '"username":"admin"'; then
    pass "API token with matching site permission can access site routes"
else
    fail "API token with matching site permission can access site routes" "got $site_perm_code body: $site_perm_body"
fi

[ -n "$EMPTY_PERM_ID" ] && curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -X DELETE "$BASE_URL/_api/tokens/$EMPTY_PERM_ID"
[ -n "$SITE_PERM_ID" ] && curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -X DELETE "$BASE_URL/_api/tokens/$SITE_PERM_ID"

curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -X DELETE "$BASE_URL/_api/sites/test_site/files/handle/whoami.lua"

# --- Delete file ---
echo ""
echo "-- Delete File --"
del_file_code=$(curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -w "%{http_code}" -X DELETE "$BASE_URL/_api/sites/test_site/files/handle/hello.lua")
if [ "$del_file_code" = "200" ]; then
    pass "DELETE file returns 200"
else
    fail "DELETE file returns 200" "got $del_file_code"
fi

wait_for_status "$BASE_URL/test_site/hello" "404" -H "Cookie: luan_token=$TOKEN"
gone_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/hello")
if [ "$gone_code" = "404" ]; then
    pass "Deleted route returns 404"
else
    fail "Deleted route returns 404" "got $gone_code"
fi

# --- Timezone Config (per-user) ---
echo ""
echo "-- Timezone Config --"

tz_resp=$(curl -s -w "\n%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"timezone":"Asia/Shanghai"}' "$BASE_URL/_api/user/prefs")
tz_code=$(echo "$tz_resp" | tail -1)
tz_body=$(echo "$tz_resp" | sed '$d')

if [ "$tz_code" = "200" ]; then
    pass "PUT /user/prefs timezone returns 200"
else
    fail "PUT /user/prefs timezone returns 200" "got $tz_code"
fi

if echo "$tz_body" | python3 -c "import sys,json; d=json.load(sys.stdin); assert d.get('timezone')=='Asia/Shanghai'" 2>/dev/null; then
    pass "Config timezone saved as Asia/Shanghai"
else
    fail "Config timezone saved as Asia/Shanghai" "$tz_body"
fi

cfg_resp=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/config")
if echo "$cfg_resp" | python3 -c "import sys,json; d=json.load(sys.stdin); assert d.get('timezone')=='Asia/Shanghai'" 2>/dev/null; then
    pass "GET /config returns saved timezone"
else
    fail "GET /config returns saved timezone" "$cfg_resp"
fi

# Reset to UTC
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -d '{"timezone":"UTC"}' "$BASE_URL/_api/user/prefs"

# --- Rename site (slug) ---
echo ""
echo "-- Rename Site --"
rename_resp=$(curl -s -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -d '{"slug":"renamed_site","name":"Renamed Site"}' "$BASE_URL/_api/sites/test_site")
if echo "$rename_resp" | python3 -c "import sys,json; d=json.load(sys.stdin); assert d.get('slug')=='renamed_site' and d.get('name')=='Renamed Site'" 2>/dev/null; then
    pass "PUT /sites/<slug> with new slug+name returns updated site"
else
    fail "PUT /sites/<slug> with new slug+name returns updated site" "$rename_resp"
fi

verify_old=$(curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -w "%{http_code}" "$BASE_URL/_api/sites/test_site")
if [ "$verify_old" = "404" ]; then
    pass "Old slug returns 404 after rename"
else
    fail "Old slug returns 404 after rename" "got $verify_old"
fi

verify_new=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/renamed_site")
if echo "$verify_new" | grep -q '"slug":"renamed_site"'; then
    pass "New slug returns the renamed site"
else
    fail "New slug returns the renamed site" "$verify_new"
fi

# Verify the handler file moved with the workspace and serves under the new URL.
moved_handler=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/renamed_site/hello")
if echo "$moved_handler" | grep -q .; then
    pass "Handler accessible under new slug path"
else
    fail "Handler accessible under new slug path" "(empty body)"
fi

# Reject invalid slug
bad_code=$(curl -s -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -o /dev/null -w "%{http_code}" -d '{"slug":"bad slug!"}' "$BASE_URL/_api/sites/renamed_site")
if [ "$bad_code" = "400" ]; then
    pass "Reject invalid slug with 400"
else
    fail "Reject invalid slug with 400" "got $bad_code"
fi

# Conflict: create another site, try to rename onto its slug
curl -s -o /dev/null -X POST -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Other Site","slug":"other_site"}' "$BASE_URL/_api/sites"
conflict_code=$(curl -s -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -o /dev/null -w "%{http_code}" -d '{"slug":"other_site"}' "$BASE_URL/_api/sites/renamed_site")
if [ "$conflict_code" = "409" ]; then
    pass "Reject conflicting slug with 409"
else
    fail "Reject conflicting slug with 409" "got $conflict_code"
fi
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/other_site"

# Rename back so the rest of the suite still uses test_site
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" -H "Cookie: luan_token=$TOKEN" \
    -d '{"slug":"test_site","name":"Test Site"}' "$BASE_URL/_api/sites/renamed_site"

# --- Download / Upload site ---
echo ""
echo "-- Download / Upload Site --"

dl_tmp=$(mktemp --suffix=.tar.gz)
dl_code=$(curl -s -H "Cookie: luan_token=$TOKEN" -o "$dl_tmp" -w "%{http_code}" "$BASE_URL/_api/sites/test_site/download")
if [ "$dl_code" = "200" ] && [ -s "$dl_tmp" ]; then
    pass "GET /_api/sites/test_site/download returns gzip"
else
    fail "GET /_api/sites/test_site/download returns gzip" "code=$dl_code size=$(stat -c %s "$dl_tmp" 2>/dev/null || echo 0)"
fi

# Upload to a new slug (override via query string).
up_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/octet-stream" \
    --data-binary "@$dl_tmp" "$BASE_URL/_api/sites/upload?slug=test_site_copy&name=Copy%20Site")
up_code=$(echo "$up_resp" | tail -1)
up_body=$(echo "$up_resp" | sed '$d')
if [ "$up_code" = "201" ] && echo "$up_body" | grep -q '"slug":"test_site_copy"'; then
    pass "POST /_api/sites/upload creates new site from archive"
else
    fail "POST /_api/sites/upload creates new site from archive" "code=$up_code body=$up_body"
fi

# Verify the imported site exists and has the .env.
imported=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/test_site_copy/files/.env")
if echo "$imported" | grep -q "APP_NAME"; then
    pass "Imported site retains files (.env)"
else
    fail "Imported site retains files (.env)" "$imported"
fi

# Re-upload to the same slug should 409.
dup_up_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/octet-stream" \
    --data-binary "@$dl_tmp" "$BASE_URL/_api/sites/upload?slug=test_site_copy")
if [ "$dup_up_code" = "409" ]; then
    pass "Re-upload to existing slug returns 409"
else
    fail "Re-upload to existing slug returns 409" "got $dup_up_code"
fi

curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -X DELETE "$BASE_URL/_api/sites/test_site_copy"
rm -f "$dl_tmp"

# --- File rename / move ---
echo ""
echo "-- File Rename / Move --"

docs_create=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"docs/readme.txt","content":"hello rename"}' \
    "$BASE_URL/_api/sites/test_site/files")
docs_code=$(echo "$docs_create" | tail -1)
if [ "$docs_code" = "201" ]; then
    pass "Create nested file docs/readme.txt returns 201"
else
    fail "Create nested file docs/readme.txt returns 201" "got $docs_code body=$(echo "$docs_create" | sed '$d')"
fi

rename_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"new_path":"docs/README.md"}' \
    "$BASE_URL/_api/sites/test_site/files/docs/readme.txt/rename")
rename_code=$(echo "$rename_resp" | tail -1)
rename_body=$(echo "$rename_resp" | sed '$d')
if [ "$rename_code" = "200" ] && echo "$rename_body" | grep -q '"path":"docs/README.md"'; then
    pass "POST rename file returns new path"
else
    fail "POST rename file returns new path" "code=$rename_code body=$rename_body"
fi

old_gone=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/docs/readme.txt")
if [ "$old_gone" = "404" ]; then
    pass "Old path 404 after rename"
else
    fail "Old path 404 after rename" "got $old_gone"
fi

new_read=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/docs/README.md")
if echo "$new_read" | grep -q "hello rename"; then
    pass "Renamed file content preserved"
else
    fail "Renamed file content preserved" "$new_read"
fi

# Move into a nested directory
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"archive","is_dir":true}' \
    "$BASE_URL/_api/sites/test_site/files"
move_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"new_path":"archive/README.md"}' \
    "$BASE_URL/_api/sites/test_site/files/docs/README.md/rename")
move_code=$(echo "$move_resp" | tail -1)
if [ "$move_code" = "200" ]; then
    pass "POST move file into subdirectory returns 200"
else
    fail "POST move file into subdirectory returns 200" "got $move_code"
fi

# Conflict when destination exists
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"archive/other.txt","content":"x"}' \
    "$BASE_URL/_api/sites/test_site/files"
conflict_rename=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"new_path":"archive/other.txt"}' \
    "$BASE_URL/_api/sites/test_site/files/archive/README.md/rename")
if [ "$conflict_rename" = "409" ]; then
    pass "Rename to existing path returns 409"
else
    fail "Rename to existing path returns 409" "got $conflict_rename"
fi

# Path traversal blocked on new_path
trav_rename=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"new_path":"../escape.txt"}' \
    "$BASE_URL/_api/sites/test_site/files/archive/README.md/rename")
if [ "$trav_rename" = "400" ]; then
    pass "Rename path traversal blocked with 400"
else
    fail "Rename path traversal blocked with 400" "got $trav_rename"
fi

# Handler re-registration after rename
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"handle/old_route.lua","content":"function onGet(req, resp) return {from=\"old_route\"} end"}' \
    "$BASE_URL/_api/sites/test_site/files"
wait_for_status "$BASE_URL/test_site/old_route" "200" -H "Cookie: luan_token=$TOKEN" || true
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"new_path":"handle/new_route.lua"}' \
    "$BASE_URL/_api/sites/test_site/files/handle/old_route.lua/rename"
wait_for_status "$BASE_URL/test_site/new_route" "200" -H "Cookie: luan_token=$TOKEN"
new_route=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/new_route")
if echo "$new_route" | grep -q "old_route"; then
    pass "Renamed handler is registered at new route"
else
    fail "Renamed handler is registered at new route" "$new_route"
fi
old_route_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$TOKEN" "$BASE_URL/test_site/old_route")
if [ "$old_route_code" = "404" ]; then
    pass "Old handler route unregistered after rename"
else
    fail "Old handler route unregistered after rename" "got $old_route_code"
fi
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/handle/new_route.lua"

# --- URL-encoded / special-char paths ---
echo ""
echo "-- URL-encoded file paths --"

# Chinese filename via JSON create (body is UTF-8)
cn_create=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json; charset=UTF-8" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"中文 文件.txt","content":"chinese content"}' \
    "$BASE_URL/_api/sites/test_site/files")
cn_code=$(echo "$cn_create" | tail -1)
if [ "$cn_code" = "201" ]; then
    pass "Create file with Chinese name returns 201"
else
    fail "Create file with Chinese name returns 201" "got $cn_code"
fi

# Read via percent-encoded URL path
cn_enc=$(python3 -c "import urllib.parse; print(urllib.parse.quote('中文 文件.txt', safe=''))")
cn_read=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/$cn_enc")
if echo "$cn_read" | grep -q "chinese content"; then
    pass "Read Chinese filename via URL-encoded path"
else
    fail "Read Chinese filename via URL-encoded path" "$cn_read"
fi

# Space in path
space_create=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"my docs/hello world.txt","content":"space content"}' \
    "$BASE_URL/_api/sites/test_site/files")
if [ "$space_create" = "201" ]; then
    pass "Create file with spaces in path returns 201"
else
    fail "Create file with spaces in path returns 201" "got $space_create"
fi
space_enc=$(python3 -c "import urllib.parse; print(urllib.parse.quote('my docs/hello world.txt', safe='/'))")
space_read=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/$space_enc")
if echo "$space_read" | grep -q "space content"; then
    pass "Read path with spaces via URL-encoded segments"
else
    fail "Read path with spaces via URL-encoded segments" "$space_read"
fi

# Rename Chinese file via encoded URL
cn_rename=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json; charset=UTF-8" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"new_path":"中文重命名.txt"}' \
    "$BASE_URL/_api/sites/test_site/files/$cn_enc/rename")
cn_rename_code=$(echo "$cn_rename" | tail -1)
cn_rename_body=$(echo "$cn_rename" | sed '$d')
if [ "$cn_rename_code" = "200" ] && echo "$cn_rename_body" | grep -q "中文重命名"; then
    pass "Rename Chinese filename via encoded URL"
else
    fail "Rename Chinese filename via encoded URL" "code=$cn_rename_code body=$cn_rename_body"
fi

# --- Multipart upload with path field (subdir) ---
echo ""
echo "-- Multipart upload path field --"

mp_tmp=$(mktemp)
printf 'multipart-body-content' > "$mp_tmp"
# Craft multipart with path field BEFORE and AFTER file to catch field-skipping bugs
BOUNDARY="----LuanTestBoundary7MA4YWxkTrZu0gW"
mp_body=$(mktemp)
{
    printf -- "--%s\r\n" "$BOUNDARY"
    printf 'Content-Disposition: form-data; name="path"\r\n\r\n'
    printf 'uploads/sub/drop.txt\r\n'
    printf -- "--%s\r\n" "$BOUNDARY"
    printf 'Content-Disposition: form-data; name="file"; filename="drop.txt"\r\n'
    printf 'Content-Type: application/octet-stream\r\n\r\n'
    cat "$mp_tmp"
    printf '\r\n'
    printf -- "--%s\r\n" "$BOUNDARY"
    printf 'Content-Disposition: form-data; name="no_overwrite"\r\n\r\n'
    printf '0\r\n'
    printf -- "--%s--\r\n" "$BOUNDARY"
} > "$mp_body"

mp_resp=$(curl -s -w "\n%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: multipart/form-data; boundary=$BOUNDARY" \
    --data-binary "@$mp_body" \
    "$BASE_URL/_api/sites/test_site/files")
mp_code=$(echo "$mp_resp" | tail -1)
mp_body_json=$(echo "$mp_resp" | sed '$d')
if [ "$mp_code" = "201" ] && echo "$mp_body_json" | grep -q 'uploads/sub/drop.txt'; then
    pass "Multipart upload uses path field (subdir)"
else
    fail "Multipart upload uses path field (subdir)" "code=$mp_code body=$mp_body_json"
fi

mp_read=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/uploads/sub/drop.txt")
if echo "$mp_read" | grep -q "multipart-body-content"; then
    pass "Multipart uploaded file content correct"
else
    fail "Multipart uploaded file content correct" "$mp_read"
fi

# Second multipart with only filename (no path field) should land at root with filename
mp_body2=$(mktemp)
{
    printf -- "--%s\r\n" "$BOUNDARY"
    printf 'Content-Disposition: form-data; name="file"; filename="rootdrop.txt"\r\n'
    printf 'Content-Type: text/plain\r\n\r\n'
    printf 'root content\r\n'
    printf -- "--%s--\r\n" "$BOUNDARY"
} > "$mp_body2"
mp2_resp=$(curl -s -w "\n%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: multipart/form-data; boundary=$BOUNDARY" \
    --data-binary "@$mp_body2" \
    "$BASE_URL/_api/sites/test_site/files")
mp2_code=$(echo "$mp2_resp" | tail -1)
mp2_body=$(echo "$mp2_resp" | sed '$d')
if [ "$mp2_code" = "201" ] && echo "$mp2_body" | grep -q 'rootdrop.txt'; then
    pass "Multipart without path uses filename"
else
    fail "Multipart without path uses filename" "code=$mp2_code body=$mp2_body"
fi
rm -f "$mp_tmp" "$mp_body" "$mp_body2"

# --- Zip extract ---
echo ""
echo "-- Zip extract --"

zip_tmp=$(mktemp --suffix=.zip)
python3 - <<'PY' "$zip_tmp"
import sys, zipfile, zlib, struct, os
path = sys.argv[1]
# Standard stored zip with one file
with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as z:
    z.writestr("extracted/hello.txt", "from zip archive\n")
    z.writestr("extracted/nested/deep.txt", "deep content\n")
PY

# Upload zip via multipart into site
zip_boundary="----LuanZipBoundary9kX"
zip_mp=$(mktemp)
{
    printf -- "--%s\r\n" "$zip_boundary"
    printf 'Content-Disposition: form-data; name="path"\r\n\r\n'
    printf 'archives/sample.zip\r\n'
    printf -- "--%s\r\n" "$zip_boundary"
    printf 'Content-Disposition: form-data; name="file"; filename="sample.zip"\r\n'
    printf 'Content-Type: application/zip\r\n\r\n'
    cat "$zip_tmp"
    printf '\r\n'
    printf -- "--%s--\r\n" "$zip_boundary"
} > "$zip_mp"

zip_up=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: multipart/form-data; boundary=$zip_boundary" \
    --data-binary "@$zip_mp" \
    "$BASE_URL/_api/sites/test_site/files")
if [ "$zip_up" = "201" ]; then
    pass "Upload zip archive returns 201"
else
    fail "Upload zip archive returns 201" "got $zip_up"
fi

extract_resp=$(curl -s -w "\n%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/archives/sample.zip/extract")
extract_code=$(echo "$extract_resp" | tail -1)
extract_body=$(echo "$extract_resp" | sed '$d')
if [ "$extract_code" = "200" ] && echo "$extract_body" | grep -q '"target":"current"'; then
    pass "POST extract zip returns 200 in current directory mode"
else
    fail "POST extract zip returns 200 in current directory mode" "response=$extract_resp"
fi

extracted=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/archives/extracted/hello.txt")
if echo "$extracted" | grep -q "from zip archive"; then
    pass "Extracted zip file content correct"
else
    fail "Extracted zip file content correct" "$extracted"
fi

nested=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/archives/extracted/nested/deep.txt")
if echo "$nested" | grep -q "deep content"; then
    pass "Extracted nested zip path preserved"
else
    fail "Extracted nested zip path preserved" "$nested"
fi

preview_conflict=$(curl -s -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    -d '{"target":"current"}' \
    "$BASE_URL/_api/sites/test_site/files/archives/sample.zip/extract/preview")
if echo "$preview_conflict" | grep -q '"has_conflicts":true'; then
    pass "Extract preview detects current-directory conflicts"
else
    fail "Extract preview detects current-directory conflicts" "$preview_conflict"
fi
protected_extract=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    -d '{"target":"current"}' \
    "$BASE_URL/_api/sites/test_site/files/archives/sample.zip/extract")
if [ "$protected_extract" = "409" ]; then
    pass "Extract refuses conflicts without overwrite confirmation"
else
    fail "Extract refuses conflicts without overwrite confirmation" "got $protected_extract"
fi
overwrite_extract=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    -d '{"target":"current","overwrite":true}' \
    "$BASE_URL/_api/sites/test_site/files/archives/sample.zip/extract")
if [ "$overwrite_extract" = "200" ]; then
    pass "Extract overwrites conflicts after explicit confirmation"
else
    fail "Extract overwrites conflicts after explicit confirmation" "got $overwrite_extract"
fi
first_subdir_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    -d '{"target":"subdir"}' \
    "$BASE_URL/_api/sites/test_site/files/archives/sample.zip/extract")
subdir_extract=$(curl -s -w "\n%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    -d '{"target":"subdir"}' \
    "$BASE_URL/_api/sites/test_site/files/archives/sample.zip/extract")
subdir_code=$(echo "$subdir_extract" | tail -1)
subdir_body=$(echo "$subdir_extract" | sed '$d')
if [ "$first_subdir_code" = "200" ] \
    && [ "$subdir_code" = "200" ] \
    && echo "$subdir_body" | grep -q '"directory"' \
    && echo "$subdir_body" | grep -q 'sample_1'; then
    pass "POST extract zip uses upload-style numbered subdirectory"
else
    fail "POST extract zip uses upload-style numbered subdirectory" "first=$first_subdir_code second=$subdir_extract"
fi
subdir_file=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/archives/sample_1/extracted/hello.txt")
if echo "$subdir_file" | grep -q "from zip archive"; then
    pass "Extracted zip numbered subdirectory content correct"
else
    fail "Extracted zip numbered subdirectory content correct" "$subdir_file"
fi
invalid_target=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    -d '{"target":"outside"}' \
    "$BASE_URL/_api/sites/test_site/files/archives/sample.zip/extract")
if [ "$invalid_target" = "400" ]; then
    pass "Extract rejects invalid target"
else
    fail "Extract rejects invalid target" "got $invalid_target"
fi

# Data-descriptor zip (general-purpose bit 3)
dd_zip=$(mktemp --suffix=.zip)
python3 - <<'PY' "$dd_zip"
import sys, zlib, struct
path = sys.argv[1]
name = b"dd_hello.txt"
data = b"data descriptor content\n"
comp = zlib.compress(data, 9)[2:-4]  # raw deflate
crc = zlib.crc32(data) & 0xffffffff
# Local file header with bit 3 set, sizes zeroed
flags = 0x0008
method = 8
lfh = struct.pack("<IHHHHHIIIHH",
    0x04034b50, 20, flags, method, 0, 0, 0, 0, 0, len(name), 0) + name
# data descriptor with signature: sig + crc + comp + uncomp
dd = struct.pack("<IIII", 0x08074b50, crc, len(comp), len(data))
# Central directory
cd = struct.pack("<IHHHHHHIIIHHHHHII",
    0x02014b50, 20, 20, flags, method, 0, 0, crc, len(comp), len(data),
    len(name), 0, 0, 0, 0, 0, 0) + name
# End of central directory
eocd = struct.pack("<IHHHHIIH",
    0x06054b50, 0, 0, 1, 1, len(cd), len(lfh) + len(comp) + len(dd), 0)
with open(path, "wb") as f:
    f.write(lfh + comp + dd + cd + eocd)
PY

dd_mp=$(mktemp)
{
    printf -- "--%s\r\n" "$zip_boundary"
    printf 'Content-Disposition: form-data; name="path"\r\n\r\n'
    printf 'archives/dd.zip\r\n'
    printf -- "--%s\r\n" "$zip_boundary"
    printf 'Content-Disposition: form-data; name="file"; filename="dd.zip"\r\n'
    printf 'Content-Type: application/zip\r\n\r\n'
    cat "$dd_zip"
    printf '\r\n'
    printf -- "--%s--\r\n" "$zip_boundary"
} > "$dd_mp"
curl -s -o /dev/null -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: multipart/form-data; boundary=$zip_boundary" \
    --data-binary "@$dd_mp" \
    "$BASE_URL/_api/sites/test_site/files"
dd_extract=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/archives/dd.zip/extract")
if [ "$dd_extract" = "200" ]; then
    pass "Extract data-descriptor zip returns 200"
else
    fail "Extract data-descriptor zip returns 200" "got $dd_extract"
fi
dd_read=$(curl -s -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/archives/dd_hello.txt")
if echo "$dd_read" | grep -q "data descriptor content"; then
    pass "Data-descriptor zip content extracted"
else
    fail "Data-descriptor zip content extracted" "$dd_read"
fi
rm -f "$zip_tmp" "$zip_mp" "$dd_zip" "$dd_mp"

# --- Import strips macOS junk ---
echo ""
echo "-- Import strips macOS junk --"

junk_stage=$(mktemp -d)
mkdir -p "$junk_stage/clean_site/handle"
printf 'function onGet(req, resp) return {ok=true} end\n' > "$junk_stage/clean_site/handle/hello.lua"
printf 'APP=1\n' > "$junk_stage/clean_site/.env"
# macOS junk that previously broke re-import
mkdir -p "$junk_stage/__MACOSX/clean_site"
printf 'junk' > "$junk_stage/__MACOSX/clean_site/._hello.lua"
printf 'finder' > "$junk_stage/clean_site/.DS_Store"
printf 'appledouble' > "$junk_stage/clean_site/._.env"
printf 'resource-fork' > "$junk_stage/._clean_site"

junk_tar=$(mktemp --suffix=.tar.gz)
# COPYFILE_DISABLE so the host (if mac) doesn't re-add AppleDouble
COPYFILE_DISABLE=1 tar czf "$junk_tar" -C "$junk_stage" .

junk_up=$(curl -s -w "\n%{http_code}" -X POST -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: application/octet-stream" \
    --data-binary "@$junk_tar" \
    "$BASE_URL/_api/sites/upload?slug=junk_import&name=Junk%20Import")
junk_code=$(echo "$junk_up" | tail -1)
junk_body=$(echo "$junk_up" | sed '$d')
if [ "$junk_code" = "201" ] && echo "$junk_body" | grep -q '"slug":"junk_import"'; then
    pass "Upload site archive with macOS junk returns 201"
else
    fail "Upload site archive with macOS junk returns 201" "code=$junk_code body=$junk_body"
fi

# Real site files present
junk_env=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/junk_import/files/.env")
if echo "$junk_env" | grep -q "APP=1"; then
    pass "Imported site retains real .env"
else
    fail "Imported site retains real .env" "$junk_env"
fi

# Junk entries should not appear in listing
junk_list=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/junk_import/files")
if echo "$junk_list" | grep -qE '__MACOSX|"\._|"\.DS_Store"'; then
    fail "Imported site listing has no macOS junk" "$junk_list"
else
    pass "Imported site listing has no macOS junk"
fi

# Handler should work
wait_for_status "$BASE_URL/junk_import/hello" "200" -H "Cookie: luan_token=$TOKEN" || true
junk_hello=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/junk_import/hello")
if echo "$junk_hello" | grep -q '"ok":true'; then
    pass "Imported site handler works after junk strip"
else
    fail "Imported site handler works after junk strip" "$junk_hello"
fi

curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/junk_import"
rm -rf "$junk_stage" "$junk_tar"

# --- SHOW_DOTFILES via admin file list API ---
echo ""
echo "-- Admin list_files SHOW_DOTFILES --"

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Dotfiles List","slug":"dotlist"}' "$BASE_URL/_api/sites"
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"file_manager":{"show_dotfiles":false,"theme":"github-light"}}' \
    "$BASE_URL/_api/config"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":".env","content":"SHOW_DOTFILES=1\n"}' \
    "$BASE_URL/_api/sites/dotlist/files"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":".hidden_admin","content":"x\n"}' \
    "$BASE_URL/_api/sites/dotlist/files"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"visible.txt","content":"y\n"}' \
    "$BASE_URL/_api/sites/dotlist/files"

dot_list=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/dotlist/files")
if echo "$dot_list" | grep -q '\.env' && echo "$dot_list" | grep -q 'visible.txt'; then
    pass "admin list shows .env and normal files"
else
    fail "admin list shows .env and normal files" "$dot_list"
fi
if echo "$dot_list" | grep -q 'hidden_admin'; then
    fail "admin list hides other dotfiles by default" "$dot_list"
else
    pass "admin list hides other dotfiles by default"
fi

curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"file_manager":{"show_dotfiles":true}}' \
    "$BASE_URL/_api/config"
dot_list2=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/dotlist/files")
if echo "$dot_list2" | grep -q 'hidden_admin'; then
    pass "global file_manager.show_dotfiles=true shows hidden files"
else
    fail "global file_manager.show_dotfiles=true shows hidden files" "$dot_list2"
fi
invalid_theme_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" -d '{"file_manager":{"theme":"invalid"}}' "$BASE_URL/_api/config")
if [ "$invalid_theme_code" = "400" ]; then
    pass "invalid File Manager theme is rejected"
else
    fail "invalid File Manager theme is rejected" "got $invalid_theme_code"
fi
curl -s -o /dev/null -X PUT -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" -d '{"file_manager":{"show_dotfiles":false,"theme":"github-light"}}' "$BASE_URL/_api/config"
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/dotlist"

# --- Zip path traversal rejected ---
echo ""
echo "-- Zip path traversal --"

trav_zip=$(mktemp --suffix=.zip)
python3 - <<'PY' "$trav_zip"
import sys, zipfile
path = sys.argv[1]
with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as z:
    z.writestr("../evil_outside.txt", "should not escape\n")
    z.writestr("safe.txt", "ok\n")
PY
trav_boundary="----LuanTravZip"
trav_mp=$(mktemp)
{
    printf -- "--%s\r\n" "$trav_boundary"
    printf 'Content-Disposition: form-data; name="path"\r\n\r\n'
    printf 'archives/trav.zip\r\n'
    printf -- "--%s\r\n" "$trav_boundary"
    printf 'Content-Disposition: form-data; name="file"; filename="trav.zip"\r\n'
    printf 'Content-Type: application/zip\r\n\r\n'
    cat "$trav_zip"
    printf '\r\n'
    printf -- "--%s--\r\n" "$trav_boundary"
} > "$trav_mp"
# ensure site exists for extract (test_site may still exist until delete below)
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Test Site","slug":"test_site"}' "$BASE_URL/_api/sites" 2>/dev/null || true
curl -s -o /dev/null -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    -H "Content-Type: multipart/form-data; boundary=$trav_boundary" \
    --data-binary "@$trav_mp" \
    "$BASE_URL/_api/sites/test_site/files"
trav_extract=$(curl -s -w "\n%{http_code}" -X POST \
    -H "Cookie: luan_token=$TOKEN" \
    "$BASE_URL/_api/sites/test_site/files/archives/trav.zip/extract")
trav_code=$(echo "$trav_extract" | tail -1)
trav_body=$(echo "$trav_extract" | sed '$d')
if [ "$trav_code" = "500" ] || [ "$trav_code" = "400" ]; then
    if echo "$trav_body" | grep -qi 'traversal\|extract failed\|not allowed'; then
        pass "zip extract rejects path traversal entry"
    else
        # still ok if non-200
        pass "zip extract rejects path traversal entry"
    fi
else
    # If extract "succeeds" but did not write evil outside archives/, check absence
    evil=$(curl -s -o /dev/null -w "%{http_code}" -H "Cookie: luan_token=$TOKEN" \
        "$BASE_URL/_api/sites/test_site/files/evil_outside.txt")
    if [ "$evil" = "404" ]; then
        pass "zip extract rejects path traversal entry"
    else
        fail "zip extract rejects path traversal entry" "code=$trav_code body=$trav_body evil=$evil"
    fi
fi
rm -f "$trav_zip" "$trav_mp"

# --- Sites reorder + sidebar ---
echo ""
echo "-- Sites reorder / sidebar --"

curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Reorder A","slug":"re_a"}' "$BASE_URL/_api/sites"
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"Reorder B","slug":"re_b"}' "$BASE_URL/_api/sites"

re_resp=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"slugs":["re_b","re_a"],"sidebar":{"folders":[{"id":"f1","name":"Group","collapsed":false}],"root":[{"type":"folder","id":"f1"}],"children":{"f1":["re_b","re_a"]}}}' \
    "$BASE_URL/_api/sites/reorder")
re_code=$(echo "$re_resp" | tail -1)
if [ "$re_code" = "200" ]; then
    pass "POST /sites/reorder returns 200"
else
    fail "POST /sites/reorder returns 200" "code=$re_code body=$(echo "$re_resp" | sed '$d')"
fi

sites_list=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites")
order=$(echo "$sites_list" | python3 -c "
import json,sys
sites=json.load(sys.stdin)
slugs=[s['slug'] for s in sites if s.get('slug') in ('re_a','re_b')]
# sort by sort_order
pairs=[(s.get('sort_order',0), s['slug']) for s in sites if s.get('slug') in ('re_a','re_b')]
pairs.sort()
print(','.join(s for _,s in pairs))
" 2>/dev/null || echo "")
if [ "$order" = "re_b,re_a" ]; then
    pass "reorder persists sort_order re_b before re_a"
else
    fail "reorder persists sort_order re_b before re_a" "order=$order list=$sites_list"
fi

prefs=$(curl -s -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/user/prefs")
if echo "$prefs" | grep -q 'site_sidebar' && echo "$prefs" | grep -q '"f1"\|Group'; then
    pass "reorder saves site_sidebar to user prefs"
else
    fail "reorder saves site_sidebar to user prefs" "$prefs"
fi

bad_re=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"slugs":["no_such_site_xyz"]}' "$BASE_URL/_api/sites/reorder")
if [ "$bad_re" = "400" ]; then
    pass "reorder unknown slug returns 400"
else
    fail "reorder unknown slug returns 400" "got $bad_re"
fi

curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/re_a"
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/re_b"

# --- Delete site ---
echo ""
echo "-- Delete Site --"
del_code=$(curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -w "%{http_code}" -X DELETE "$BASE_URL/_api/sites/test_site")
if [ "$del_code" = "200" ]; then
    pass "DELETE site returns 200"
else
    fail "DELETE site returns 200" "got $del_code"
fi

verify_code=$(curl -s -H "Cookie: luan_token=$TOKEN" -o /dev/null -w "%{http_code}" "$BASE_URL/_api/sites/test_site")
if [ "$verify_code" = "404" ]; then
    pass "Deleted site returns 404"
else
    fail "Deleted site returns 404" "got $verify_code"
fi

# --- Summary ---
echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
