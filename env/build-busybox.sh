#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

BB_VER="${BB_VER:-1.36.1}"
SRC="$FC_RV_ROOT/src-deps/busybox-${BB_VER}"
OUT="$FC_RV_ROOT/tools/busybox-riscv64"
JOBS="${JOBS:-32}"
CROSS_COMPILE="${CROSS_COMPILE:-riscv64-buildroot-linux-musl-}"

if [ -x "$OUT/bin/busybox" ]; then
  echo "BusyBox already built at $OUT/bin/busybox"
  exit 0
fi

mkdir -p "$OUT"
if [ ! -d "$SRC" ]; then
  tar -xf "$FC_RV_ROOT/src-deps/busybox-${BB_VER}.tar.bz2" -C "$FC_RV_ROOT/src-deps"
fi

cd "$SRC"
make distclean >/dev/null 2>&1 || true
make ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" defconfig

# Enable static build, disable tc (incompatible with Linux 6.8+ headers) and sha hardware accel issues
sed -i "s/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/" .config
sed -i "s/^CONFIG_TC=y/# CONFIG_TC is not set/" .config
sed -i "s/^CONFIG_SHA1_HWACCEL=y/# CONFIG_SHA1_HWACCEL is not set/" .config
sed -i "s/^CONFIG_SHA256_HWACCEL=y/# CONFIG_SHA256_HWACCEL is not set/" .config

yes "" | make ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" oldconfig >/dev/null 2>&1 || true
make ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS"
make ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" CONFIG_PREFIX="$OUT" install

file "$OUT/bin/busybox"
ls -lh "$OUT/bin/busybox"
