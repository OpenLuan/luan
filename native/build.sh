#!/bin/sh
set -eu
OUT="${1:-/out}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
mkdir -p "$OUT/lib/lua/5.3"
if [ -f /usr/include/lua5.3/lua.h ]; then
  LUAINC=/usr/include/lua5.3
elif [ -f /usr/local/include/lua5.3/lua.h ]; then
  LUAINC=/usr/local/include/lua5.3
else
  LUAINC=/tmp/lua-5.3.6/src
  if [ ! -f "$LUAINC/lua.h" ]; then
    wget -q https://www.lua.org/ftp/lua-5.3.6.tar.gz -O /tmp/lua.tar.gz
    tar xzf /tmp/lua.tar.gz -C /tmp
  fi
fi
gcc -shared -fPIC -O2 \
  -I"$LUAINC" \
  -o "$OUT/lib/lua/5.3/file_scan.so" \
  "$SCRIPT_DIR/file_scan.c"
rm -f /tmp/lua.tar.gz
