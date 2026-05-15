#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="${LUAN_COVERAGE_DIR:-$ROOT/build-coverage}"
CONFIG="$ROOT/.luacov"

: "${TEST_UNIT_MODE:=cli}"
: "${TEST_UNIT_INCLUDE_INTEGRATION:=1}"
: "${PER_TEST_TIMEOUT:=300}"

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

export LUAN_COVERAGE=1
export LUAN_LUACOV_CONFIG="$CONFIG"
export TEST_UNIT_MODE
export TEST_UNIT_INCLUDE_INTEGRATION
export PER_TEST_TIMEOUT

cd "$ROOT"
set +e
"$SCRIPT_DIR/run_unit.sh" "${1:-}"
TEST_RC=$?
bash "$(dirname "${BASH_SOURCE[0]}")/coverage_summary.sh" "$BUILD_DIR" "${LUAN_COVERAGE_ENFORCE:-1}"
SUMMARY_RC=$?
set -e

if [ "$TEST_RC" -ne 0 ]; then
    exit "$TEST_RC"
fi
exit "$SUMMARY_RC"
