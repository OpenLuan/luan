#!/usr/bin/env bash
set -euo pipefail

TEST_PASSED=0
TEST_FAILED=0

pass() {
    TEST_PASSED=$((TEST_PASSED + 1))
    echo "  PASS: $1"
}

fail() {
    TEST_FAILED=$((TEST_FAILED + 1))
    echo "  FAIL: $1${2:+ :: $2}"
}

assert_http_status() {
    local name="$1"
    local url="$2"
    local expected="$3"
    local actual
    actual="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || echo 000)"
    if [ "$actual" = "$expected" ]; then
        pass "$name"
    else
        fail "$name" "expected HTTP $expected, got $actual"
    fi
}

assert_http_success() {
    local name="$1"
    local url="$2"
    local actual
    actual="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || echo 000)"
    if echo "$actual" | grep -qE '^[234][0-9][0-9]$'; then
        pass "$name"
    else
        fail "$name" "expected HTTP 2xx/3xx/4xx, got $actual"
    fi
}
