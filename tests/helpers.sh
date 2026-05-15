#!/usr/bin/env bash

# Poll a URL until it returns the expected HTTP status code
# Usage: wait_for_status URL EXPECTED_CODE [CURL_OPTS...]
wait_for_status() {
    local url="$1" expected="$2"
    shift 2
    for i in $(seq 1 30); do
        code=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$@" "$url" 2>/dev/null)
        [ "$code" = "$expected" ] && return 0
        sleep 0.1
    done
    return 1
}

# Poll a URL until response body contains a string
# Usage: wait_for_body URL PATTERN [CURL_OPTS...]
wait_for_body() {
    local url="$1" pattern="$2"
    shift 2
    for i in $(seq 1 30); do
        body=$(curl -s --max-time 10 "$@" "$url" 2>/dev/null)
        echo "$body" | grep -q "$pattern" && return 0
        sleep 0.1
    done
    return 1
}

# Poll a file until it contains a pattern
# Usage: wait_for_file FILE PATTERN
wait_for_file() {
    local file="$1" pattern="$2"
    for i in $(seq 1 30); do
        [ -f "$file" ] && grep -q "$pattern" "$file" 2>/dev/null && return 0
        sleep 0.1
    done
    return 1
}
