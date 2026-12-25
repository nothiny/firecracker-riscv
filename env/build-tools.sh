#!/usr/bin/env bash
# Reproducible non-root build of host tools (meson, bison, dtc, libslirp, QEMU 10.2.4)
# and Bootlin riscv64 musl cross-toolchain.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

SRC="$FC_RV_ROOT/src-deps"
PREFIX="$FC_RV_PREFIX"
JOBS="${JOBS:-32}"
QEMU_VER="${QEMU_VER:-10.2.4}"

mkdir -p "$SRC" "$PREFIX"
cd "$SRC"

echo "=== [1/5] Checking meson/ninja venv ==="
if [ ! -x "$FC_RV_PYVENV/bin/meson" ]; then
  uv venv --python 3.12 "$FC_RV_PYVENV"
  uv pip install --python "$FC_RV_PYVENV/bin/python" meson ninja packaging tomli
fi

echo "=== [2/5] Checking bison 3.8.2 ==="
if [ ! -x "$PREFIX/bin/bison" ]; then
  [ -f bison-3.8.2.tar.xz ] || curl -fL --retry 3 -o bison-3.8.2.tar.xz https://ftp.gnu.org/gnu/bison/bison-3.8.2.tar.xz
  rm -rf bison-3.8.2 && tar -xf bison-3.8.2.tar.xz
  (cd bison-3.8.2 && ./configure --prefix="$PREFIX" --disable-nls && make -j"$JOBS" && make install)
  rm -rf bison-3.8.2
fi

echo "=== [3/5] Checking dtc 1.7.2 ==="
if [ ! -x "$PREFIX/bin/dtc" ]; then
  [ -f dtc-1.7.2.tar.xz ] || curl -fL --retry 3 -o dtc-1.7.2.tar.xz https://www.kernel.org/pub/software/utils/dtc/dtc-1.7.2.tar.xz
  rm -rf dtc-1.7.2 && tar -xf dtc-1.7.2.tar.xz
  (cd dtc-1.7.2 && meson setup build --prefix="$PREFIX" --libdir=lib -Dpython=disabled -Dyaml=disabled -Dvalgrind=disabled -Dtests=false && ninja -C build -j"$JOBS" && ninja -C build install)
  rm -rf dtc-1.7.2
fi

echo "=== [4/5] Checking libslirp v4.9.9 ==="
if ! pkg-config --exists slirp; then
  [ -f libslirp-v4.9.9.tar.gz ] || curl -fL --retry 3 -o libslirp-v4.9.9.tar.gz https://gitlab.freedesktop.org/slirp/libslirp/-/archive/v4.9.9/libslirp-v4.9.9.tar.gz
  rm -rf libslirp-v4.9.9 && tar -xf libslirp-v4.9.9.tar.gz
  (cd libslirp-v4.9.9 && meson setup build --prefix="$PREFIX" --libdir=lib && ninja -C build -j"$JOBS" && ninja -C build install)
  rm -rf libslirp-v4.9.9
fi

echo "=== [5/5] Building QEMU $QEMU_VER (riscv64-softmmu + riscv64-linux-user) ==="
if [ ! -x "$PREFIX/bin/qemu-system-riscv64" ]; then
  [ -f "qemu-${QEMU_VER}.tar.xz" ] || curl -fL --retry 3 -o "qemu-${QEMU_VER}.tar.xz" "https://download.qemu.org/qemu-${QEMU_VER}.tar.xz"
  rm -rf "qemu-${QEMU_VER}" && tar -xf "qemu-${QEMU_VER}.tar.xz"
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
  cd "$SRC" && rm -rf "qemu-${QEMU_VER}"
fi

"$PREFIX/bin/qemu-system-riscv64" --version
"$PREFIX/bin/qemu-riscv64" --version
echo "=== All tools built successfully! ==="
