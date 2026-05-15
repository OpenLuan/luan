#!/usr/bin/env bash
set -uo pipefail

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); echo "  PASS: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; }

echo "=== WebSocket Tests ==="

# Determine container name from BASE_URL port
PORT=$(echo "$BASE_URL" | grep -oP ':\K[0-9]+$')
CONTAINER_NAME=$(docker ps --format '{{.Names}}' --filter "publish=$PORT" | head -1)

if [ -z "$CONTAINER_NAME" ]; then
    echo "  SKIP: Cannot determine container for WebSocket test"
    exit 77
fi

# Login to get token for slug tests
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d '{"username":"admin","password":"admin123"}' "$BASE_URL/_api/auth/login")
TOKEN=$(echo "$login_resp" | python3 -c "import json,sys; print(json.load(sys.stdin)['token'])" 2>/dev/null || echo "")

# Create test site for slug WebSocket
curl -s -o /dev/null -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"name":"WS Test","slug":"ws_test"}' "$BASE_URL/_api/sites"

# Create WebSocket echo handler in slug
file_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -H "Cookie: luan_token=$TOKEN" \
    -d '{"path":"handle/ws_echo.lua","content":"function onWebSocket(req, resp)\n  req:websocket_accept()\n  while req:websocket_state() == \"open\" do\n    local data, opcode = req:websocket_receive()\n    if data then\n      req:websocket_send(data, opcode)\n    else\n      break\n    end\n  end\nend"}' \
    "$BASE_URL/_api/sites/ws_test/files")

if [ "$file_code" = "201" ]; then
    pass "Create slug WebSocket handler"
else
    fail "Create slug WebSocket handler" "got $file_code"
fi

# Copy Lua test client into container and run it
docker cp "$(dirname "$0")/test_websocket.lua" "$CONTAINER_NAME:/root/test_websocket.lua"

# Detect ASan library path (needed because luafan is compiled with -fsanitize=address in Dockerfile.local)
ASAN_LIB=$(docker exec "$CONTAINER_NAME" sh -c 'ls /usr/lib/$(uname -m)-linux-gnu/libasan.so.* 2>/dev/null | tail -1' || echo "")

if [ -n "$ASAN_LIB" ]; then
    OUTPUT=$(docker exec -e BASE_URL="http://127.0.0.1:8080" \
        -e SERVICE_PORT=8080 \
        -e TEST_EXISTING_USER=admin \
        -e TEST_EXISTING_PASSWORD=admin123 \
        -e WS_TOKEN="$TOKEN" \
        -e LD_PRELOAD="$ASAN_LIB" "$CONTAINER_NAME" fan /root/test_websocket.lua 2>&1)
else
    OUTPUT=$(docker exec -e BASE_URL="http://127.0.0.1:8080" \
        -e SERVICE_PORT=8080 \
        -e TEST_EXISTING_USER=admin \
        -e TEST_EXISTING_PASSWORD=admin123 \
        -e WS_TOKEN="$TOKEN" "$CONTAINER_NAME" fan /root/test_websocket.lua 2>&1)
fi
echo "$OUTPUT"

# Check ASan logs via docker cp (works even if container crashed)
docker cp "$CONTAINER_NAME:/root/" /tmp/asan_check 2>/dev/null || true
if ls /tmp/asan_check/asan.log* >/dev/null 2>&1; then
    echo "  [ASan logs]:"
    cat /tmp/asan_check/asan.log*
fi
rm -rf /tmp/asan_check

# Count failures from Lua output
LUA_FAILS=$(echo "$OUTPUT" | grep -oP '\d+ failed' | grep -oP '^\d+' || echo "0")
FAILED=$((FAILED + LUA_FAILS))
LUA_PASSES=$(echo "$OUTPUT" | grep -oP '\d+ passed' | grep -oP '^\d+' || echo "0")
PASSED=$((PASSED + LUA_PASSES))

# Cleanup
curl -s -o /dev/null -X DELETE -H "Cookie: luan_token=$TOKEN" "$BASE_URL/_api/sites/ws_test"

echo ""
echo "  Total: $((PASSED + FAILED)) | Passed: $PASSED | Failed: $FAILED"
exit $FAILED
