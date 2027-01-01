#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BASE_URL="${BASE_URL:-http://127.0.0.1:8081}"
FILTER="${TEST_UNIT_FILTER:-}"
MODE="${TEST_UNIT_MODE:-cli}"
RUNTIME_DIR="${LUAN_UNIT_RUNTIME:-${TEST_RUNTIME:-$PROJECT_ROOT/runtime}}"
DOCROOT="${LUAN_UNIT_DOCROOT:-${TEST_DOCROOT:-${TMPDIR:-/tmp}/luan-unit-ws}}"
LUAN_BIN="${LUAN_UNIT_LUAN_BIN:-${LUAN_BIN:-}}"
INCLUDE_INTEGRATION="${TEST_UNIT_INCLUDE_INTEGRATION:-0}"
HOST_OS="${LUAN_UNIT_OS:-$(uname -s)}"
FAILED=0
TOTAL=0
PASSED=0
SKIPPED=0

usage() {
    cat <<'EOF'
Usage: run_unit.sh [filter]

Run Lua tests through the embedded luan CLI runtime by default.
Set TEST_UNIT_MODE=http to use the test app /_test/unit endpoint instead.
TEST_UNIT_FILTER may contain a comma-separated list of test filenames.
Optional: LUAN_BIN, TEST_RUNTIME, TEST_DOCROOT.
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 0
fi
if [ $# -gt 1 ]; then
    echo "error: expected zero or one filter" >&2
    usage >&2
    exit 2
fi
[ $# -eq 0 ] || FILTER="$1"


matches_filter() {
    local value="$1" item
    [ -z "$FILTER" ] && return 0
    IFS=',' read -r -a items <<< "$FILTER"
    for item in "${items[@]}"; do
        [ "$item" = "$value" ] && return 0
    done
    return 1
}

find_luan_bin() {
    local candidate root found
    if [ -n "$LUAN_BIN" ]; then
        [ -x "$LUAN_BIN" ] || return 1
        echo "$LUAN_BIN"
        return 0
    fi
    for candidate in \
        "$PROJECT_ROOT/build/Debug/luan" \
        "$PROJECT_ROOT/build/Release/luan" \
        "$PROJECT_ROOT/DerivedData/Build/Products/Debug/luan" \
        "$PROJECT_ROOT/DerivedData/Build/Products/Release/luan"
    do
        [ -x "$candidate" ] && { echo "$candidate"; return 0; }
    done
    for root in "${DERIVED_DATA:-}" "$HOME/SAPDevelop/Xcode/DerivedData" "$HOME/Library/Developer/Xcode/DerivedData"; do
        [ -d "$root" ] || continue
        found="$(ls -t "$root"/LuanMac-*/Build/Products/Debug/luan \
            "$root"/LuanMac-*/Build/Products/Release/luan \
            "$root"/LuanMac-*/Build/Products/Debug/LuanMac.app/Contents/MacOS/luan \
            "$root"/LuanMac-*/Build/Products/Release/LuanMac.app/Contents/MacOS/luan \
            2>/dev/null | head -1 || true)"
        [ -x "$found" ] && { echo "$found"; return 0; }
    done
    return 1
}

if [ "$MODE" = "cli" ]; then
    if ! LUAN_BIN="$(find_luan_bin)"; then
        echo "error: cannot find luan CLI binary; set LUAN_BIN or TEST_UNIT_MODE=http" >&2
        exit 2
    fi
    [ -f "$RUNTIME_DIR/core.lua" ] || {
        echo "error: missing $RUNTIME_DIR/core.lua" >&2
        exit 2
    }
    mkdir -p "$DOCROOT"
    if [ -L "$DOCROOT/runtime" ]; then
        rm -f "$DOCROOT/runtime"
        ln -s "$RUNTIME_DIR" "$DOCROOT/runtime"
    elif [ ! -e "$DOCROOT/runtime/core.lua" ]; then
        rm -f "$DOCROOT/runtime"
        ln -s "$RUNTIME_DIR" "$DOCROOT/runtime"
    fi
    # Some legacy Lua unit files load sibling source files by relative path.
    # Run from the luan source root while keeping all paths absolute.
    cd "$PROJECT_ROOT/luan"
fi

# LUAN_UNIT_ENV_* is an explicit Docker-friendly environment injection
# convention: LUAN_UNIT_ENV_BASE_URL becomes BASE_URL inside the Lua process.
UNIT_ENV_ARGS=()
while IFS='=' read -r key value; do
    case "$key" in
        LUAN_UNIT_ENV_*) UNIT_ENV_ARGS+=("${key#LUAN_UNIT_ENV_}=$value") ;;
    esac
done < <(env)
if [ -n "${LUAN_UNIT_ARGS:-}" ]; then
    read -r -a UNIT_SCRIPT_ARGS <<< "$LUAN_UNIT_ARGS"
else
    UNIT_SCRIPT_ARGS=()
fi

run_unit() {
    local file="$1" unit="$2" status body script
    local -a script_args=()
    script="$SCRIPT_DIR/$file"
    case "$file" in
        test_health.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(health) ;;
        test_global_process.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(global_process) ;;
        test_process_completion_integration.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(process_completion_integration) ;;
        test_process_completion.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(process_completion) ;;
        test_file_history.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(file_history) ;;
        test_ai_skills.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(ai_skills) ;;
        test_yaml.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(yaml) ;;
        test_manifest.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(manifest) ;;
        test_global_http_proxy.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(global_http_proxy) ;;
        test_ssl_ca.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(ssl_ca) ;;
        test_sqlite_journal_mode.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(sqlite_journal_mode) ;;
        test_api.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(api) ;;
        test_json.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(json) ;;
        test_native_digest.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(native_digest) ;;
        test_cache_manager.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cache_manager) ;;
        test_cache_adapters.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cache_adapters) ;;
        test_cache_api.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cache_api) ;;
        test_file_manager_patterns.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(file_manager_patterns) ;;
        test_file_scan_cancel.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(file_scan_cancel) ;;
        test_wait_poll.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(wait_poll) ;;
        test_lua_exec_cancel.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(lua_exec_cancel) ;;
        test_process_memory.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(process_memory) ;;
        test_cache_auth.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cache_auth) ;;
        test_orchestration_stream.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(orchestration_stream) ;;
        test_ssh_process.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(ssh_process) ;;
        test_site_static.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(site_static) ;;
        test_site_static_http.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(site_static_http) ;;
        test_git_process.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(git_process) ;;
        test_git_process_real.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(git_process_real) ;;
        test_ssh_sync_resume.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(ssh_sync_resume) ;;
        test_ssh_sync_interrupt.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(ssh_sync_interrupt) ;;
        test_cdp_cache.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cdp_cache) ;;
        test_cdp_receive.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cdp_receive) ;;
        test_im_caches.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(im_caches) ;;
        test_cron_timezones.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cron_timezones) ;;
        test_edit_file_plan_indent.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(edit_file_plan_indent) ;;
        test_embedded_runtime.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(embedded_runtime) ;;
        test_auth.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(auth) ;;
        test_cron.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cron) ;;
        test_trash.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(trash) ;;
        test_shared.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(shared) ;;
        test_user_config.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(user_config) ;;
        test_anonymous.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(anonymous) ;;
        test_chat.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(chat) ;;
        test_websocket.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(websocket) ;;
        test_redis_client.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(redis_client) ;;
        test_retry.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(retry) ;;
        test_stream.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(stream) ;;
        test_sse.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(sse) ;;
        test_module.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(module) ;;
        test_providers.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(providers) ;;
        test_openai_embedded_thinking.lua) script="$SCRIPT_DIR/test_openai_embedded_thinking.lua" ;;
        test_provider_errors.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(provider_errors) ;;
        test_mcp_gh.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(mcp_gh) ;;
        test_mcp_git.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(mcp_git) ;;
        test_openssl.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(openssl) ;;
        test_memory_todo.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(memory_todo) ;;
        test_maintenance.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(maintenance) ;;
        test_site_agent.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(site_agent) ;;
        test_sandbox.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(sandbox) ;;
        test_redis.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(redis) ;;
        test_cli_runtime.lua) script="$SCRIPT_DIR/test_main.lua"; script_args=(cli_runtime cli-arg) ;;
        *)
            if [ "${#UNIT_SCRIPT_ARGS[@]}" -gt 0 ]; then
                script_args=("${UNIT_SCRIPT_ARGS[@]}")
            fi
            ;;
    esac
    TOTAL=$((TOTAL + 1))
    echo ""
    echo "--- [$TOTAL] $file ($MODE) ---"
    if [ "$MODE" = "cli" ]; then
        set +e
        if [ "${LUAN_UNIT_LAUNCH:-luan}" = "fan" ]; then
            if [ "${#UNIT_ENV_ARGS[@]}" -gt 0 ] && [ "${#script_args[@]}" -gt 0 ]; then
                env "BASE_URL=$BASE_URL" "${UNIT_ENV_ARGS[@]}" \
                    "$LUAN_BIN" "$script" "${script_args[@]}" 2>&1
            elif [ "${#UNIT_ENV_ARGS[@]}" -gt 0 ]; then
                env "BASE_URL=$BASE_URL" "${UNIT_ENV_ARGS[@]}" \
                    "$LUAN_BIN" "$script" 2>&1
            elif [ "${#script_args[@]}" -gt 0 ]; then
                env "BASE_URL=$BASE_URL" \
                    "$LUAN_BIN" "$script" "${script_args[@]}" 2>&1
            else
                env "BASE_URL=$BASE_URL" "$LUAN_BIN" "$script" 2>&1
            fi
        elif [ "${#UNIT_ENV_ARGS[@]}" -gt 0 ] && [ "${#script_args[@]}" -gt 0 ]; then
            env "BASE_URL=$BASE_URL" "${UNIT_ENV_ARGS[@]}" \
                "$LUAN_BIN" --document-root "$DOCROOT" \
                --script "$script" -- "${script_args[@]}" 2>&1
        elif [ "${#UNIT_ENV_ARGS[@]}" -gt 0 ]; then
            env "BASE_URL=$BASE_URL" "${UNIT_ENV_ARGS[@]}" \
                "$LUAN_BIN" --document-root "$DOCROOT" \
                --script "$script" 2>&1
        elif [ "${#script_args[@]}" -gt 0 ]; then
            env "BASE_URL=$BASE_URL" \
                "$LUAN_BIN" --document-root "$DOCROOT" \
                --script "$script" -- "${script_args[@]}" 2>&1
        else
            env "BASE_URL=$BASE_URL" \
                "$LUAN_BIN" --document-root "$DOCROOT" \
                --script "$script" 2>&1
        fi
        status=$?
        set -e
        if [ "$status" -eq 0 ]; then
            echo "PASS $file"
            PASSED=$((PASSED + 1))
        else
            echo "FAIL $file (exit $status)"
            FAILED=$((FAILED + 1))
        fi
    else
        body="$(curl -sS --max-time 120 -w '\n%{http_code}' "$BASE_URL/_test/unit?unit=$unit" 2>/dev/null || printf '\n000')"
        status="${body##*$'\n'}"
        body="${body%$'\n'*}"
        if [ "$status" = "200" ]; then
            echo "$body"
            echo "PASS $file"
            PASSED=$((PASSED + 1))
        else
            echo "$body"
            echo "FAIL $file (HTTP $status)"
            FAILED=$((FAILED + 1))
        fi
    fi
}

run_selected() {
    local file="$1" unit="$2"
    if matches_filter "$file"; then
        run_unit "$file" "$unit"
    fi
}

run_selected test_json.lua json
run_selected test_cache_manager.lua cache_manager
run_selected test_cache_adapters.lua cache_adapters
run_selected test_cache_api.lua cache_api
run_selected test_file_manager_patterns.lua file_manager_patterns
run_selected test_file_scan_cancel.lua file_scan_cancel
run_selected test_wait_poll.lua wait_poll
if matches_filter test_lua_exec_cancel.lua; then
    if [ "$MODE" = "http" ]; then
        run_unit test_lua_exec_cancel.lua lua_exec_cancel
    else
        echo "SKIP test_lua_exec_cancel.lua (requires service runtime; use TEST_UNIT_MODE=http)"
        TOTAL=$((TOTAL + 1))
        SKIPPED=$((SKIPPED + 1))
    fi
fi
run_selected test_process_memory.lua process_memory
run_selected test_cache_auth.lua cache_auth
run_selected test_auth_identity.lua auth_identity
run_selected test_auth_cache.lua auth_cache
run_selected test_utf8_util.lua utf8_util
run_selected test_channel_auth.lua channel_auth
run_selected test_redis_errors.lua redis_errors
run_selected test_orchestration_stream.lua orchestration_stream
run_selected test_ssh_process.lua ssh_process
run_selected test_site_static.lua site_static
if matches_filter test_site_static_http.lua; then
    if [ "$MODE" = "http" ]; then
        run_unit test_site_static_http.lua site_static_http
    else
        echo "SKIP test_site_static_http.lua (requires service runtime; use TEST_UNIT_MODE=http)"
        TOTAL=$((TOTAL + 1))
        SKIPPED=$((SKIPPED + 1))
    fi
fi
run_selected test_git_process.lua git_process
run_selected test_git_process_real.lua git_process_real
run_selected test_ssh_sync_resume.lua ssh_sync_resume
run_selected test_ssh_sync_interrupt.lua ssh_sync_interrupt
run_selected test_cdp_cache.lua cdp_cache
if matches_filter test_cdp_poll.lua; then
    if [ "$MODE" = "http" ]; then
        run_unit test_cdp_poll.lua cdp_poll
    else
        echo "SKIP test_cdp_poll.lua (optional headed Chrome smoke; use TEST_UNIT_MODE=http)"
        TOTAL=$((TOTAL + 1))
        SKIPPED=$((SKIPPED + 1))
    fi
fi
if matches_filter test_cdp_receive.lua; then
    if [ "$MODE" = "http" ]; then
        run_unit test_cdp_receive.lua cdp_receive
    else
        echo "SKIP test_cdp_receive.lua (headed Chrome required; use TEST_UNIT_MODE=http)"
        TOTAL=$((TOTAL + 1))
        SKIPPED=$((SKIPPED + 1))
    fi
fi
run_selected test_im_caches.lua im_caches
run_selected test_cron_timezones.lua cron_timezones
if [ "$HOST_OS" = "Darwin" ] || [ -n "$FILTER" ]; then
    run_selected test_native_digest.lua native_digest
else
    echo "SKIP test_native_digest.lua (native Apple digest binding required)"
    TOTAL=$((TOTAL + 1))
    SKIPPED=$((SKIPPED + 1))
fi
run_selected test_edit_file_plan_indent.lua edit_file_plan_indent
run_selected test_ui_runtime_popup.lua ui_runtime_popup
run_selected test_chat_history_stats.lua chat_history_stats
if matches_filter test_usage_window.lua; then
    if [ "$MODE" = "http" ]; then
        run_unit test_usage_window.lua usage_window
    else
        echo "SKIP test_usage_window.lua (requires service runtime; use TEST_UNIT_MODE=http)"
        TOTAL=$((TOTAL + 1))
        SKIPPED=$((SKIPPED + 1))
    fi
fi
if matches_filter test_proxy_http.lua; then
    if [ "$MODE" = "http" ]; then
        run_unit test_proxy_http.lua proxy_http
    else
        echo "SKIP test_proxy_http.lua (requires service runtime; use TEST_UNIT_MODE=http)"
        TOTAL=$((TOTAL + 1))
        SKIPPED=$((SKIPPED + 1))
    fi
fi
if matches_filter test_proxy_upload.lua; then
    if [ "$MODE" = "http" ]; then
        run_unit test_proxy_upload.lua proxy_upload
    else
        echo "SKIP test_proxy_upload.lua (requires service runtime; use TEST_UNIT_MODE=http)"
        TOTAL=$((TOTAL + 1))
        SKIPPED=$((SKIPPED + 1))
    fi
fi
run_selected test_embedded_runtime.lua embedded_runtime
run_selected test_yaml.lua yaml
run_selected test_ai_skills.lua ai_skills
run_selected test_manifest.lua manifest
run_selected test_bash_cwd.lua bash_cwd
run_selected test_global_http_proxy.lua global_http_proxy
run_selected test_ssl_ca.lua ssl_ca
run_selected test_sqlite_journal_mode.lua sqlite_journal_mode
run_selected test_process_completion.lua process_completion
run_selected test_agent_tools_batch.lua agent_tools_batch
run_selected test_openai_embedded_thinking.lua openai_embedded_thinking
run_selected test_ssh_timeout.lua ssh_timeout
if [ "$MODE" = "http" ] || [ "$INCLUDE_INTEGRATION" = "1" ]; then
    run_selected test_health.lua health
    run_selected test_file_history.lua file_history
    run_selected test_process_completion_integration.lua process_completion_integration
    run_selected test_global_process.lua global_process
    run_selected test_auth.lua auth
    run_selected test_api.lua api
    if [ "$HOST_OS" = "Darwin" ]; then
        for redis_suite in test_redis.lua test_redis_client.lua; do
            if matches_filter "$redis_suite"; then
                echo "SKIP $redis_suite (Redis is unavailable on macOS)"
                TOTAL=$((TOTAL + 1))
                SKIPPED=$((SKIPPED + 1))
            fi
        done
    else
        run_selected test_redis.lua redis
        run_selected test_redis_client.lua redis_client
    fi
    run_selected test_sse.lua sse
    run_selected test_stream.lua stream
    run_selected test_retry.lua retry
    run_selected test_compact.lua compact
    run_selected test_agent_expiry_compact.lua agent_expiry_compact
    run_selected test_copilot_usage.lua copilot_usage
    run_selected test_copilot_deferred_save.lua copilot_deferred_save
    run_selected test_process_manager.lua process_manager
    run_selected test_memory_todo.lua memory_todo
    run_selected test_agent_tools.lua agent_tools
    run_selected test_mcp_git.lua mcp_git
    run_selected test_mcp_gh.lua mcp_gh
    run_selected test_providers.lua providers
    run_selected test_provider_errors.lua provider_errors
    run_selected test_openssl.lua openssl
    run_selected test_chat.lua chat
    run_selected test_cron.lua cron
    run_selected test_maintenance.lua maintenance
    run_selected test_site_agent.lua site_agent
    run_selected test_trash.lua trash
    run_selected test_shared.lua shared
    run_selected test_user_config.lua user_config
    run_selected test_anonymous.lua anonymous
    run_selected test_websocket.lua websocket
    run_selected test_module.lua module
    run_selected test_sandbox.lua sandbox
fi
if [ "$MODE" = "cli" ]; then
    run_selected test_cli_runtime.lua cli_runtime
    run_selected test_httpd_teardown.lua httpd_teardown
    run_selected test_curlimp_teardown.lua curlimp_teardown
fi

if [ "$TOTAL" -eq 0 ]; then
    echo "error: no unit tests selected" >&2
    exit 2
fi

echo ""
echo "=== Unit Test Summary ==="
echo "mode=$MODE total=$TOTAL passed=$PASSED skipped=$SKIPPED failed=$FAILED"
exit "$FAILED"
