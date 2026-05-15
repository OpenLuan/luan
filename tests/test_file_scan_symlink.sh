#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${BASE_URL:?BASE_URL is required}"
response=$(curl -sS --max-time 60 -w '\n%{http_code}' \
    "$BASE_URL/_test/unit?unit=file_scan_symlink")
status="${response##*$'\n'}"
body="${response%$'\n'*}"

if [ "$status" != "200" ]; then
    echo "$body"
    echo "file scanner symlink unit failed with HTTP $status" >&2
    exit 1
fi

printf '%s\n' "$body"
if printf '%s' "$body" | grep -q '"ok":true' \
    && printf '%s' "$body" | grep -q 'five symlink-directory levels are traversed' \
    && printf '%s' "$body" | grep -q 'sixth symlink-directory level is not traversed' \
    && printf '%s' "$body" | grep -q 'normal directories remain recursively traversable'; then
    exit 0
fi

echo "file scanner symlink unit did not report all required passes" >&2
exit 1
