#!/usr/bin/env bash
# Reproducible non-root build of host tools (meson, bison, dtc, libslirp, QEMU 10.2.4)
# The Bootlin toolchain is installed by scripts/prepare-deps.sh.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

SRC="$FC_RV_ROOT/src-deps"
PREFIX="$FC_RV_PREFIX"
JOBS="${JOBS:-32}"
QEMU_VER="${QEMU_VER:-10.2.4}"

mkdir -p "$SRC" "$PREFIX"
build_dir=$(mktemp -d "$SRC/.build-tools.XXXXXXXX")
trap 'rm -rf "$build_dir"' EXIT
cd "$build_dir"

echo "=== [1/5] Checking meson/ninja venv ==="
if [[ ! -x "$FC_RV_PYVENV/bin/meson" || ! -x "$FC_RV_PYVENV/bin/ninja" ]]; then
  uv venv --allow-existing --python 3.12 "$FC_RV_PYVENV"
  uv pip install --python "$FC_RV_PYVENV/bin/python" meson==1.13.1 ninja==1.13.2 packaging==26.4 tomli==2.5.0
fi

echo "=== [2/5] Checking bison 3.8.2 ==="
if [ ! -x "$PREFIX/bin/bison" ]; then
  "$FC_RV_ROOT/scripts/fetch-source.sh" "bison-3.8.2.tar.xz"
  tar -xf "$SRC/bison-3.8.2.tar.xz"
  (cd bison-3.8.2 && ./configure --prefix="$PREFIX" --disable-nls && make -j"$JOBS" && make install)
fi

echo "=== [3/5] Checking dtc 1.7.2 ==="
if [ ! -x "$PREFIX/bin/dtc" ]; then
  "$FC_RV_ROOT/scripts/fetch-source.sh" "dtc-1.7.2.tar.xz"
  tar -xf "$SRC/dtc-1.7.2.tar.xz"
  (cd dtc-1.7.2 && meson setup build --prefix="$PREFIX" --libdir=lib -Dpython=disabled -Dyaml=disabled -Dvalgrind=disabled -Dtests=false && ninja -C build -j"$JOBS" && ninja -C build install)
fi

echo "=== [4/5] Checking libslirp v4.9.9 ==="
if ! pkg-config --exists slirp; then
  "$FC_RV_ROOT/scripts/fetch-source.sh" "libslirp-v4.9.9.tar.gz"
  tar -xf "$SRC/libslirp-v4.9.9.tar.gz"
  (cd libslirp-v4.9.9 && meson setup build --prefix="$PREFIX" --libdir=lib && ninja -C build -j"$JOBS" && ninja -C build install)
fi

echo "=== [5/5] Building QEMU $QEMU_VER (riscv64-softmmu + riscv64-linux-user) ==="
if [ ! -x "$PREFIX/bin/qemu-system-riscv64" ]; then
  "$FC_RV_ROOT/scripts/fetch-source.sh" "qemu-${QEMU_VER}.tar.xz"
  tar -xf "$SRC/qemu-${QEMU_VER}.tar.xz"
  cd "qemu-${QEMU_VER}"
  mkdir -p build && cd build
  ../configure \
    --prefix="$PREFIX" \
    --target-list=riscv64-softmmu,riscv64-linux-user \
    --python="$FC_RV_PYVENV/bin/python" \
    --enable-slirp \
    --enable-fdt=system \
    --disable-docs \
    --disable-gtk \
    --disable-sdl \
    --disable-vnc \
    --disable-curses \
    --disable-spice \
    --disable-opengl \
    --disable-virglrenderer \
    --disable-libusb \
    --disable-xen \
    --disable-werror \
    --extra-cflags="-I$PREFIX/include" \
    --extra-ldflags="-L$PREFIX/lib -Wl,-rpath,$PREFIX/lib"
  ninja -j"$JOBS"
  ninja install
fi

"$PREFIX/bin/qemu-system-riscv64" --version
"$PREFIX/bin/qemu-riscv64" --version
echo "=== All tools built successfully! ==="
