#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${1:-$ROOT/build-coverage}"
ENFORCE="${2:-1}"
MIN_LUA="${LUAN_COVERAGE_MIN:-80}"
REPORT="$BUILD_DIR/luacov.report.out"

cd "$ROOT"
mkdir -p "$BUILD_DIR"

if [ ! -f "$BUILD_DIR/luacov.stats.out" ]; then
    echo "no luacov.stats.out found -> Lua line coverage: 0%"
    [ "$ENFORCE" = "1" ] && exit 2
    exit 0
fi

if [ -n "${LUAN_LUACOV_PATH:-}" ] && [ -n "${LUAN_BIN:-}" ] && [ -f "$LUAN_LUACOV_PATH/bin/luacov" ]; then
    LUAN_COVERAGE=0 "$LUAN_BIN" --document-root "$ROOT" \
        --script "$ROOT/tests/luacov_report.lua" >/dev/null
else
    luacov >/dev/null
fi
LUA_LINE_PCT="$(awk '
    /^Total[[:space:]]/ {
        for (i = 1; i <= NF; i++) {
            value = $i
            gsub("%", "", value)
            if (value ~ /^[0-9]+([.][0-9]+)?$/) pct = value
        }
    }
    END { if (pct != "") print pct; else print "0" }
' "$REPORT")"

SUMMARY="$BUILD_DIR/summary.txt"
{
    echo "Luan Lua coverage summary"
    echo "Lua line coverage: ${LUA_LINE_PCT}% (target ${MIN_LUA}%)"
    echo "Lua report: $REPORT"
} | tee "$SUMMARY"

if awk -v value="$LUA_LINE_PCT" -v minimum="$MIN_LUA" 'BEGIN { exit !(value + 0 < minimum + 0) }'; then
    echo "coverage gate failed: Lua line coverage ${LUA_LINE_PCT}% < ${MIN_LUA}%" >&2
    [ "$ENFORCE" = "1" ] && exit 2
fi
