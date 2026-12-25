#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

CURL_VER="${CURL_VER:-8.11.1}"
SRC="$FC_RV_ROOT/src-deps/curl-${CURL_VER}"
OUT="$FC_RV_ROOT/tools/curl-riscv64"
JOBS="${JOBS:-16}"
CROSS_CC="${CROSS_COMPILE:-riscv64-buildroot-linux-musl-}gcc"

if [ -x "$OUT/bin/curl" ]; then
  echo "curl already built at $OUT/bin/curl"
  exit 0
fi

mkdir -p "$OUT"
if [ ! -d "$SRC" ]; then
  tar -xf "$FC_RV_ROOT/src-deps/curl-${CURL_VER}.tar.xz" -C "$FC_RV_ROOT/src-deps"
fi

cd "$SRC"
make distclean >/dev/null 2>&1 || true
CC="$CROSS_CC" LDFLAGS="-static" CFLAGS="-O2" \
  ./configure \
    --host=riscv64-linux-musl \
    --prefix="$OUT" \
    --disable-shared \
    --enable-static \
    --without-ssl \
    --without-zlib \
    --without-zstd \
    --without-brotli \
    --without-libpsl \
    --without-libidn2 \
    --without-nghttp2 \
    --disable-ldap \
    --disable-ldaps \
    --disable-ftp \
    --disable-file \
    --disable-dict \
    --disable-telnet \
    --disable-tftp \
    --disable-rtsp \
    --disable-pop3 \
    --disable-imap \
    --disable-smb \
    --disable-smtp \
    --disable-gopher \
    --disable-mqtt \
    --disable-manual \
    --disable-docs \
    --enable-unix-sockets \
    >/dev/null

make -j"$JOBS" LDFLAGS="-all-static" >/dev/null
make install >/dev/null
rm -rf "$SRC"

file "$OUT/bin/curl"
ls -lh "$OUT/bin/curl"
