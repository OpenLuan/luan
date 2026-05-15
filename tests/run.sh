#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

DOCKERFILE="${1:-Dockerfile}"
IMAGE_NAME="luan-test"
NETWORK_NAME="luan-test-net"
MARIADB_CONTAINER="luan-test-mariadb"
REDIS_CONTAINER="luan-test-redis"
APP_CONTAINER="luan-test-app"
MARIADB_ROOT_PASSWORD="testpass"
MARIADB_DATABASE="luan"
TEST_WORKSPACES="${TEST_WORKSPACES:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/luan-test-workspaces}"
CONTAINER_PORT=8080
MAX_WAIT_MARIADB=60
MAX_WAIT_APP=30

FILE_SCAN_FIXTURE="$TEST_WORKSPACES/qa/test-fixtures/file_scan_symlink"
FILE_SCAN_TARGETS="${FILE_SCAN_FIXTURE}.targets"

cleanup() {
    echo ""
    echo "=== Cleanup ==="
    rm -rf "$FILE_SCAN_FIXTURE" "$FILE_SCAN_TARGETS"
    docker stop "$APP_CONTAINER" 2>/dev/null || true
    docker stop "$MARIADB_CONTAINER" 2>/dev/null || true
    docker stop "$REDIS_CONTAINER" 2>/dev/null || true
    docker rm -fv "$APP_CONTAINER" 2>/dev/null || true
    docker rm -fv "$MARIADB_CONTAINER" 2>/dev/null || true
    docker rm -fv "$REDIS_CONTAINER" 2>/dev/null || true
    docker network rm "$NETWORK_NAME" 2>/dev/null || true
    echo "  Done."
}
trap cleanup EXIT

mkdir -p "$TEST_WORKSPACES"
echo "=== Cleaning up previous test environment ==="
cleanup
docker run --rm -v "$TEST_WORKSPACES:/mnt/ws" alpine rm -rf /mnt/ws 2>/dev/null || true
mkdir -p "$TEST_WORKSPACES"

# The scanner regression is required in CI. Build the symlink fixture before
# starting the app so the mounted /root/workspaces/qa path contains real links.
bash "$SCRIPT_DIR/create_file_scan_symlink_fixture.sh" "$FILE_SCAN_FIXTURE"

echo "=== Building luan image (${DOCKERFILE}) ==="
# The standalone luan repository is the Docker build context in both
# standalone CI and the parent checkout; all web runtime files are
# bundled in the repository.
docker build -t "$IMAGE_NAME" -f "$PROJECT_DIR/$DOCKERFILE" "$PROJECT_DIR"

echo ""
echo "=== Starting infrastructure ==="

docker network create "$NETWORK_NAME"

docker run -d \
    --name "$MARIADB_CONTAINER" \
    --network "$NETWORK_NAME" \
    -e MYSQL_ROOT_PASSWORD="$MARIADB_ROOT_PASSWORD" \
    -e MYSQL_DATABASE="$MARIADB_DATABASE" \
    --tmpfs /var/lib/mysql \
    mariadb:10

echo "  Waiting for MariaDB..."
elapsed=0
while [ $elapsed -lt $MAX_WAIT_MARIADB ]; do
    if docker exec "$MARIADB_CONTAINER" mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "SELECT 1" >/dev/null 2>&1; then
        echo "  MariaDB ready (${elapsed}s)"
        break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
done
if [ $elapsed -ge $MAX_WAIT_MARIADB ]; then
    echo "  ERROR: MariaDB failed to start within ${MAX_WAIT_MARIADB}s"
    docker logs --tail 20 "$MARIADB_CONTAINER"
    exit 1
fi

docker run -d \
    --name "$REDIS_CONTAINER" \
    --network "$NETWORK_NAME" \
    redis:7-alpine

elapsed=0
while [ $elapsed -lt 30 ]; do
    if docker exec "$REDIS_CONTAINER" redis-cli ping 2>/dev/null | grep -q '^PONG$'; then
        echo "  Redis ready (${elapsed}s)"
        break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
done
if [ $elapsed -ge 30 ]; then
    echo "  ERROR: Redis failed to start within 30s"
    docker logs --tail 20 "$REDIS_CONTAINER"
    exit 1
fi

# LUAN_TEST_ENV=1 enables the /_test/unit and /_test/exit test routes inside
# the container; without it the File Scanner Symlink Depth suite gets HTTP 404.
docker run -d \
    --name "$APP_CONTAINER" \
    --network "$NETWORK_NAME" \
    -v "$TEST_WORKSPACES:/root/workspaces" \
    -p "8081:$CONTAINER_PORT" \
    -e MARIA_HOST="$MARIADB_CONTAINER" \
    -e MARIA_USER=root \
    -e MARIA_PASSWORD="$MARIADB_ROOT_PASSWORD" \
    -e MARIA_DATABASE_NAME="$MARIADB_DATABASE" \
    -e ACTIVATION_KEY=testkey123 \
    -e JWT_SECRET=test_jwt_secret_key_for_ci \
    -e REDIS_HOST="$REDIS_CONTAINER" \
    -e LUAN_TEST_ENV=1 \
    -e FILE_SCAN_TEST_ROOT=/root/workspaces/qa/test-fixtures/file_scan_symlink \
    -e MAX_INSTRUCTIONS=1000000 \
    "$IMAGE_NAME"

HOST_PORT=$(docker port "$APP_CONTAINER" "$CONTAINER_PORT" | head -1 | cut -d: -f2)
BASE_URL="http://127.0.0.1:$HOST_PORT"
PROVIDER_BASE_URL="http://$APP_CONTAINER:$CONTAINER_PORT"

echo "  Waiting for app at $BASE_URL ..."
elapsed=0
while [ $elapsed -lt $MAX_WAIT_APP ]; do
    code=$(curl -s -o /dev/null -w "%{http_code}" "$BASE_URL/" 2>/dev/null || echo "000")
    if echo "$code" | grep -qE "^[2345]"; then
        echo "  App ready (${elapsed}s)"
        break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
done
if [ $elapsed -ge $MAX_WAIT_APP ]; then
    echo "  ERROR: App failed to start within ${MAX_WAIT_APP}s"
    docker logs --tail 30 "$APP_CONTAINER"
    exit 1
fi

echo ""
echo "=== Running test suites ==="

# Single source of truth: adding/removing suites here updates SUITE_TOTAL
# automatically. Format per line: "<script>|<name>|<timeout_seconds>".
# timeout defaults to 60 when omitted.
SUITES=(
    "test_auth.sh|Auth|60"
    "test_api.sh|API|90"
    "test_sandbox.sh|Sandbox|60"
    "test_openssl.sh|OpenSSL|60"
    "test_chat.sh|Chat|60"
    "test_sse.sh|SSE|60"
    "test_providers.sh|Providers|60"
    "test_user_config.sh|User Config|60"
    "test_site_agent.sh|Site Agent|60"
    "test_conn_stability.sh|Connection Stability|60"
    "test_redis.sh|Redis|60"
    "test_websocket.sh|WebSocket|60"
    "test_mcp_git.sh|Git MCP|60"
    "test_mcp_gh.sh|GitHub CLI MCP|60"
    "test_agent_tools.sh|Agent Tools|90"
    "test_file_scan_symlink.sh|File Scanner Symlink Depth|60"
    "test_memory_todo.sh|Memory & Todo|90"
    "test_chat_pending.sh|Chat Pending|90"
)
SUITE_TOTAL=${#SUITES[@]}

# Test-framework contract:
#   exit 0   -> PASS
#   exit 77  -> SKIP (autotools convention; suite lacked a runtime capability)
#   exit 124 -> TIMEOUT (bash's `timeout` exit code)
#   other    -> FAIL
# Suites must call `exit 77` when they cannot run (e.g. no auth token, no
# container name, no AI key) so this runner reports SKIP separately from PASS
# and never silently hides a broken suite behind exit 0.
SKIP_EXIT=77
TIMEOUT_EXIT=124

TOTAL_PASSED=0
TOTAL_FAILED=0
TOTAL_SKIPPED=0
TOTAL_TIMEOUT=0
SUITE_NUM=0
SKIPPED_NAMES=()
FAILED_NAMES=()
TIMEOUT_NAMES=()

run_suite() {
    local script="$1"
    local name="$2"
    local limit="${3:-60}"
    SUITE_NUM=$((SUITE_NUM + 1))
    echo ""
    echo ">>> [$SUITE_NUM/$SUITE_TOTAL] START: $name <<<"
    set +e
    timeout "$limit" bash -c 'BASE_URL="$1" REDIS_CONTAINER="$2" PROVIDER_BASE_URL="$3" bash "$4"' _ "$BASE_URL" "$REDIS_CONTAINER" "$PROVIDER_BASE_URL" "$script"
    local rc=$?
    set -e
    if [ $rc -eq $TIMEOUT_EXIT ]; then
        TOTAL_TIMEOUT=$((TOTAL_TIMEOUT + 1))
        TIMEOUT_NAMES+=("$name")
        echo "  TIMEOUT: $name exceeded ${limit}s"
        echo "<<< [$SUITE_NUM/$SUITE_TOTAL] TIMEOUT: $name >>> (limit=${limit}s)"
    elif [ $rc -eq $SKIP_EXIT ]; then
        TOTAL_SKIPPED=$((TOTAL_SKIPPED + 1))
        SKIPPED_NAMES+=("$name")
        echo "<<< [$SUITE_NUM/$SUITE_TOTAL] SKIPPED: $name >>> (exit=77)"
    elif [ $rc -eq 0 ]; then
        TOTAL_PASSED=$((TOTAL_PASSED + 1))
        echo "<<< [$SUITE_NUM/$SUITE_TOTAL] PASSED: $name >>> (exit=0)"
    else
        TOTAL_FAILED=$((TOTAL_FAILED + 1))
        FAILED_NAMES+=("$name")
        echo "<<< [$SUITE_NUM/$SUITE_TOTAL] FAILED: $name >>> (exit=$rc)"
    fi
}

for entry in "${SUITES[@]}"; do
    IFS='|' read -r script name limit <<< "$entry"
    run_suite "$SCRIPT_DIR/$script" "$name" "$limit"
done


echo ""
echo "=== Container logs ==="
docker logs "$APP_CONTAINER" 2>&1
echo ""
echo "==============================="
echo "  SUMMARY  total=$SUITE_TOTAL"
echo "  passed=$TOTAL_PASSED  failed=$TOTAL_FAILED  skipped=$TOTAL_SKIPPED  timeout=$TOTAL_TIMEOUT"
if [ $TOTAL_SKIPPED -gt 0 ]; then
    echo "  SKIPPED: ${SKIPPED_NAMES[*]}"
fi
if [ $TOTAL_TIMEOUT -gt 0 ]; then
    echo "  TIMEOUT: ${TIMEOUT_NAMES[*]}"
fi
if [ $TOTAL_FAILED -gt 0 ]; then
    echo "  FAILED:  ${FAILED_NAMES[*]}"
fi
# Non-zero when any suite failed OR timed out. Skips do NOT fail the run
# (autotools convention) — a required-capability profile should convert its
# skips into failures before invoking this runner.
FINAL_FAIL=$((TOTAL_FAILED + TOTAL_TIMEOUT))
if [ $FINAL_FAIL -eq 0 ]; then
    if [ $TOTAL_SKIPPED -eq 0 ]; then
        echo "  ALL TESTS PASSED"
    else
        echo "  ALL RUN TESTS PASSED ($TOTAL_SKIPPED skipped)"
    fi
else
    echo "  RUN FAILED: $FINAL_FAIL suite(s)"
fi
echo "==============================="

exit $FINAL_FAIL
