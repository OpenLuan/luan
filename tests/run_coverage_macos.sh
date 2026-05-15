#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_ROOT="$(cd "$ROOT/../.." && pwd)"
DERIVED_DATA_ROOT="${DERIVED_DATA:-$HOME/SAPDevelop/Xcode/DerivedData}"

find_luan() {
    local candidate found
    for candidate in \
        "${LUAN_BIN:-}" \
        "$ROOT/../build/Debug/luan" \
        "$ROOT/../build/Release/luan" \
        "$DERIVED_DATA_ROOT"/LuanMac-*/Build/Products/Debug/luan \
        "$DERIVED_DATA_ROOT"/LuanMac-*/Build/Products/Release/luan
    do
        [ -n "$candidate" ] || continue
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    found="$(find "$DERIVED_DATA_ROOT" -type f -path '*/Build/Products/*/luan' -perm -111 -print 2>/dev/null | head -n 1 || true)"
    [ -n "$found" ] || return 1
    printf '%s\n' "$found"
}

if [ "${TEST_UNIT_MODE:-cli}" = "http" ]; then
    : "${BASE_URL:=http://127.0.0.1:18081}"
    export BASE_URL
    export TEST_UNIT_MODE=http
    export TEST_UNIT_INCLUDE_INTEGRATION=1
    exec "$SCRIPT_DIR/run_unit.sh" "${1:-}"
fi

LUAN_BIN="$(find_luan)" || {
    echo "error: macOS luan CLI not found; set LUAN_BIN or DERIVED_DATA" >&2
    exit 2
}

if [ -z "${LUAN_LUACOV_PATH:-}" ]; then
    echo "error: macOS LuaCov is not configured; set LUAN_LUACOV_PATH to a directory containing luacov/runner.lua" >&2
    echo "hint: install LuaCov for the Lua 5.3 toolchain used by luan, then export LUAN_LUACOV_PATH" >&2
    exit 2
fi
if [ "${LUAN_LUACOV_PATH#/}" = "${LUAN_LUACOV_PATH}" ]; then
    LUAN_LUACOV_PATH="$PROJECT_ROOT/$LUAN_LUACOV_PATH"
fi
[ -f "$LUAN_LUACOV_PATH/luacov/runner.lua" ] || {
    echo "error: LuaCov runner not found at $LUAN_LUACOV_PATH/luacov/runner.lua" >&2
    exit 2
}
export LUAN_LUACOV_PATH
if [ -x "$LUAN_LUACOV_PATH/bin/luacov" ]; then
    PATH="$LUAN_LUACOV_PATH/bin:$PATH"
elif [ -x "$LUAN_LUACOV_PATH/../bin/luacov" ]; then
    PATH="$LUAN_LUACOV_PATH/../bin:$PATH"
fi
export PATH
export LUA_PATH="${LUAN_LUACOV_PATH}/?.lua;${LUAN_LUACOV_PATH}/?/init.lua;${LUA_PATH:-}"

if [ -z "${TEST_RUNTIME:-}" ]; then
    if [ -f "$PROJECT_ROOT/luan_mac/runtime/core.lua" ]; then
        TEST_RUNTIME="$PROJECT_ROOT/luan_mac/runtime"
    else
        echo "error: macOS runtime not found; set TEST_RUNTIME" >&2
        exit 2
    fi
fi

export LUAN_BIN
export TEST_RUNTIME
export LUAN_UNIT_LAUNCH="${LUAN_UNIT_LAUNCH:-luan}"
exec bash "$SCRIPT_DIR/run_coverage.sh" "${1:-}"
