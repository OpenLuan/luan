#!/bin/sh
# build.sh - compile curlimp.so (Lua binding for curl-impersonate) in Docker build stage.
#
# Designed to run inside a luafan2-based image so fan, libevent runtime, and
# Lua 5.3 are already present. The builder also needs a C toolchain,
# libevent-dev, wget, and the small LuaFan v2 header facade in native/.
#
# Downloads the matching prebuilt libcurl-impersonate from
# lexiforest/curl-impersonate releases (arch x libc), plus the Lua 5.3
# headers from lua.org, then compiles curlimp.so against it.
#
# curlimp.so is the coroutine-friendly (curl_multi + libevent) binding; it
# keeps LuaFan event-loop and coroutine symbols unresolved at link time.
# The production fan executable exports those symbols with -rdynamic, so
# loading curlimp through fan resolves them without a separate fan.so.
#
# The output dir is laid out relative to /usr/local so the Dockerfile can
# do `COPY --from=... /out/ /usr/local/` in a single symlink-preserving step:
#   lib/lua/5.3/curlimp.so         (Lua module,
#                                   NEEDED: libcurl-impersonate.so.4,
#                                           libevent-2.1.so.7)
#   lib/libcurl-impersonate.so.* (prebuilt lib)
#   lib/libcurl-impersonate.so.4  -> prebuilt lib (soname symlink)
#   lib/libcurl-impersonate.so    -> prebuilt lib (generic symlink)
#
# Usage:
#   sh build.sh <TARGETARCH|amd64|arm64> <outdir>
#   e.g. sh build.sh amd64 /out
#
set -e

ARCH_ARG="$1"
OUT="$2"
[ -z "$OUT" ] && OUT=/out

# ---- arch: buildx TARGETARCH (amd64/arm64), fallback to uname -m ----
if [ -z "$ARCH_ARG" ]; then
  case "$(uname -m)" in
    x86_64)  ARCH_ARG=amd64 ;;
    aarch64) ARCH_ARG=arm64 ;;
    *) echo "cannot detect arch" >&2; exit 1 ;;
  esac
fi
case "$ARCH_ARG" in
  amd64) ARCH="x86_64"  ;;
  arm64) ARCH="aarch64" ;;
  *) echo "unsupported arch: $ARCH_ARG" >&2; exit 1 ;;
esac

# ---- libc: ubuntu -> gnu, alpine -> musl ----
if grep -qi alpine /etc/os-release 2>/dev/null; then
  LIBC="musl"
else
  LIBC="gnu"
fi
echo ">> curlimp build: arch=$ARCH libc=$LIBC"

# LuaFan v2 headers are supplied by the Luan build context.
LUAFAN_SRC="${LUAFAN_SRC:-/usr/local/include/luafan2}"
if [ ! -f "$LUAFAN_SRC/runtime/loop.h" ] || [ ! -f "$LUAFAN_SRC/runtime/coro.h" ]; then
  echo "!! LuaFan v2 headers not found in $LUAFAN_SRC" >&2
  exit 1
fi

# ---- 1. prebuilt libcurl-impersonate (has include/curl/curl.h) ----
VERSION="v2.2.3"
BASE="https://github.com/lexiforest/curl-impersonate/releases/download/${VERSION}"
PKG="libcurl-impersonate-${VERSION}.${ARCH}-linux-${LIBC}.tar.gz"

echo ">> downloading ${PKG}"
wget -q "${BASE}/${PKG}" -O /tmp/ci.tar.gz
mkdir -p /tmp/ci
tar xzf /tmp/ci.tar.gz -C /tmp/ci

# ---- 2. Lua 5.3 headers (platform independent, from source) ----
if [ ! -f /tmp/lua-5.3.6/src/lua.h ]; then
  echo ">> downloading lua-5.3.6 headers"
  wget -q https://www.lua.org/ftp/lua-5.3.6.tar.gz -O /tmp/lua.tar.gz
  tar xzf /tmp/lua.tar.gz -C /tmp
fi
LUAINC="/tmp/lua-5.3.6/src"

# ---- 3. compile curlimp.so ----
# Link against the standalone LuaFan v2 fan.so module, the impersonate
# libcurl, and libevent. M15 deliberately keeps the heavy HTTP/SSL dependency
# graph inside fan.so, which is dlopen()ed RTLD_LOCAL by the thin fan executable.
# This restores the v1 webase isolation model: curlimp's libcurl-impersonate
# symbols are resolved in its own dependency group instead of interposing the
# host's fan.http libcurl. Do not rename curl_* symbols or use LD_PRELOAD.
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
CURLIMP_LIB="$(find /tmp/ci -maxdepth 1 -type f -name 'libcurl-impersonate.so.*' | sort | tail -n 1)"
if [ -z "$CURLIMP_LIB" ]; then
  echo "!! libcurl-impersonate.so.* not found in release archive" >&2
  exit 1
fi
CURLIMP_LIB_BASENAME="$(basename "$CURLIMP_LIB")"
FAN_SO_DIR="/usr/local/bin"
if [ ! -f "$FAN_SO_DIR/fan.so" ]; then
  echo "!! fan.so not found at $FAN_SO_DIR — luafan2 M15 dual-form image required" >&2
  exit 1
fi
mkdir -p "$OUT/lib/lua/5.3"
# Alpine's lua5.3-dev installs liblua.so under /usr/lib/lua5.3,
# while Debian/Ubuntu expose liblua5.3.so through the normal library path.
LUA_LIB_FLAGS="-llua5.3"
if [ -f /usr/lib/lua5.3/liblua.so ]; then
  LUA_LIB_FLAGS="-L/usr/lib/lua5.3 -llua"
fi
gcc -shared -fPIC -O2 \
    -I"$LUAINC" -I/tmp/ci/include -I"$LUAFAN_SRC" \
    -o "$OUT/lib/lua/5.3/curlimp.so" "$SRC_DIR/luacurlimp.c" \
    -L/tmp/ci -l:"$CURLIMP_LIB_BASENAME" \
    -L"$FAN_SO_DIR" -l:fan.so \
    $LUA_LIB_FLAGS \
    -levent \
    -Wl,-Bgroup \
    -Wl,-rpath,/usr/local/bin:/usr/local/lib:/usr/local/lib/lua/5.3

# ---- 4. install prebuilt lib + soname links into out dir ----
cp -f "$CURLIMP_LIB" "$OUT/lib/"
ln -sf "$CURLIMP_LIB_BASENAME" "$OUT/lib/libcurl-impersonate.so.4"
ln -sf "$CURLIMP_LIB_BASENAME" "$OUT/lib/libcurl-impersonate.so"

rm -rf /tmp/ci /tmp/ci.tar.gz /tmp/lua.tar.gz
echo ">> built:"
ls -laR "$OUT"
