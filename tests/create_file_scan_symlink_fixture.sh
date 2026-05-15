#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: $0 FIXTURE_ROOT" >&2
    echo "example: $0 /tmp/file_scan_symlink" >&2
    exit 2
fi

root="$1"
if [ -e "$root" ] || [ -L "$root" ]; then
    echo "error: fixture root already exists: $root" >&2
    echo "remove it manually first if you want to recreate it" >&2
    exit 1
fi

target_root="${root}.targets"
if [ -e "$target_root" ] || [ -L "$target_root" ]; then
    echo "error: target fixture root already exists: $target_root" >&2
    echo "remove it manually first if you want to recreate it" >&2
    exit 1
fi

mkdir -p "$root/five" "$root/six" "$root/normal"
mkdir -p "$target_root/five" "$target_root/six"

for depth in 1 2 3 4 5; do
    next=$((depth + 1))
    mkdir -p "$target_root/five/d$depth" "$target_root/six/d$depth"
    if [ "$depth" -lt 5 ]; then
        ln -s "../d$next" "$target_root/five/d$depth/link$next"
    fi
    ln -s "../d$next" "$target_root/six/d$depth/link$next"
done
mkdir -p "$target_root/five/d6" "$target_root/six/d6"
printf '%s\n' 'SYMLINK_DEPTH_FIVE_MARKER' > "$target_root/five/d5/marker.txt"
printf '%s\n' 'SYMLINK_DEPTH_SIX_MARKER' > "$target_root/six/d6/marker.txt"
# The link targets live in the sibling "<root>.targets" tree, so each link
# needs two levels up from "<root>/<case>/" to resolve. One level up points at
# "<root>/file_scan_symlink.targets", which does not exist, and the scanner then
# reports zero files instead of failing loudly.
ln -s "../../file_scan_symlink.targets/five/d1" "$root/five/link1"
ln -s "../../file_scan_symlink.targets/six/d1" "$root/six/link1"

for probe in "$root/five/link1" "$root/six/link1"; do
    if [ ! -d "$probe" ]; then
        echo "error: fixture symlink does not resolve: $probe" >&2
        exit 1
    fi
done

for depth in 1 2 3 4 5; do
    mkdir -p "$root/normal/d$depth"
done
printf '%s\n' 'NORMAL_DIRECTORY_MARKER' > "$root/normal/d5/marker.txt"

printf 'created file-scan symlink fixture at: %s\n' "$root"
printf 'created symlink targets at: %s\n' "$target_root"
printf 'run: GET http://127.0.0.1:8081/_test/unit?unit=file_scan_symlink\n'
