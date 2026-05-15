#!/bin/bash
set -e

WEBROOT="${1:-/root/web}"

for dir in "$WEBROOT"/_admin "$WEBROOT"/_agent; do
  [ -d "$dir" ] || continue
  [ -f "$dir/index.html" ] || continue
  for file in "$dir"/*.js "$dir"/*.css; do
    [ -f "$file" ] || continue
    basename=$(basename "$file")
    name="${basename%.*}"
    ext="${basename##*.}"
    hash=$(md5sum "$file" | cut -c1-8)
    newname="${name}.${hash}.${ext}"
    mv "$file" "$dir/$newname"
    sed -i "s|${basename}|${newname}|g" "$dir/index.html"
  done
done
