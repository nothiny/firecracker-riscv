#!/usr/bin/env bash
# Prepare host-side dependencies for scripts/build-all.sh. Never requires sudo.
# Supports Linux x86_64 (full QEMU RISC-V KVM cross-dev) and native Linux riscv64.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/env.sh"
case "$*" in
  ""|--check) ;;
  *) echo "Usage: $0 [--check]" >&2; exit 2 ;;
esac
mode="${1:-}"
src="$FC_RV_ROOT/src-deps"
prefix="$FC_RV_PREFIX"
JOBS="${JOBS:-16}"
missing=0
need() {
  echo "Missing: $*" >&2
  missing=1
}

os_arch="$(uname -sm)"
if [[ "$os_arch" != "Linux x86_64" && "$os_arch" != "Linux riscv64" ]]; then
  echo "Unsupported host: $os_arch. Supported: Linux x86_64 (QEMU lab), Linux riscv64 (native KVM), or docker/Dockerfile." >&2
  exit 1
fi

base_cmds=(bash git curl gcc g++ make m4 pkg-config flex bc perl file python3 tar xz bzip2 gzip cpio sha256sum cargo rustc)
if [[ "$os_arch" == "Linux riscv64" ]]; then
  base_cmds+=(cmake)
fi
for cmd in "${base_cmds[@]}"; do
  command -v "$cmd" >/dev/null || need "$cmd"
done
fc_rv_mke2fs >/dev/null 2>&1 || need "mke2fs (e2fsprogs)"

if [[ "$os_arch" == "Linux x86_64" ]]; then
  pkg-config --exists glib-2.0 zlib openssl || need "development headers for GLib, zlib and OpenSSL"
  if [[ ! -x "$FC_RV_PYVENV/bin/meson" || ! -x "$FC_RV_PYVENV/bin/ninja" ]] && ! command -v uv >/dev/null; then
    need "uv (for the Python build environment)"
  fi
fi

target="$FC_RUST_TARGET"
if ! libdir=$(rustc --print target-libdir --target "$target" 2>/dev/null) || ! compgen -G "$libdir/libstd-*.rlib" >/dev/null; then
  need "Rust standard library for $target. Run: rustup target add $target"
fi
if [[ -z "${LIBCLANG_PATH:-}" ]] && ! compgen -G "/usr/lib/*/libclang-[0-9]*.so*" >/dev/null &&
   ! compgen -G "/usr/lib*/libclang.so*" >/dev/null && ! compgen -G "/usr/lib/*/libclang.so*" >/dev/null &&
   ! compgen -G "/usr/lib/llvm-*/lib/libclang*.so*" >/dev/null; then
  need "libclang for bindgen (or set LIBCLANG_PATH)"
fi

if [[ "$mode" == --check ]]; then
  if [[ "$os_arch" == "Linux x86_64" ]]; then
    for path in "$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc" "$prefix/bin/cmake"; do
      [[ -x "$path" ]] || need "$path"
    done
  fi
  [[ -s "$prefix/lib/libseccomp.so.2.6.0" && -s "$prefix/lib/libseccomp.so" ]] || need "libseccomp 2.6.0 in $prefix/lib"
elif ((missing)); then
  echo "Run ./scripts/bootstrap-host.sh (or see docs/build.md) for prerequisite install commands." >&2
  exit 1
fi

# Already extracted kernel sources and built userspace binaries can be reused.
archives=()
host="$FC_RV_ROOT/env/images"
guest="$FC_RV_ROOT/guest/images"
if [[ "$os_arch" == "Linux x86_64" ]]; then
  if [[ "${FORCE:-0}" == 1 || ! -s "$host/host-Image" || ! -s "$guest/guest-Image" ]]; then
    [[ -d "$src/linux-${KVER:-6.12.123}" ]] || archives+=("linux-${KVER:-6.12.123}.tar.xz")
  fi
  if [[ "${FORCE:-0}" == 1 || ! -s "$host/host-rootfs.ext4" ]]; then
    [[ -x "$FC_RV_ROOT/tools/curl-riscv64/bin/curl" || -d "$src/curl-${CURL_VER:-8.11.1}" ]] ||
      archives+=("curl-${CURL_VER:-8.11.1}.tar.xz")
  fi
  if [[ "${FORCE:-0}" == 1 || ! -s "$host/host-rootfs.ext4" ||
        ! -s "$guest/guest-rootfs.ext4" || ! -s "$guest/guest-initramfs.cpio.gz" ]]; then
    [[ -x "$FC_RV_ROOT/tools/busybox-riscv64/bin/busybox" || -d "$src/busybox-${BB_VER:-1.36.1}" ]] ||
      archives+=("busybox-${BB_VER:-1.36.1}.tar.bz2")
  fi
  if [[ ! -x "$prefix/bin/qemu-system-riscv64" ]]; then
    [[ -x "$prefix/bin/bison" ]] || archives+=(bison-3.8.2.tar.xz)
    [[ -x "$prefix/bin/dtc" ]] || archives+=(dtc-1.7.2.tar.xz)
    pkg-config --exists slirp || archives+=(libslirp-v4.9.9.tar.gz)
    archives+=("qemu-${QEMU_VER:-10.2.4}.tar.xz")
  fi
else
  # Native riscv64 host: skip QEMU, Host kernel, and Host rootfs.
  if [[ "${FORCE:-0}" == 1 || ! -s "$guest/guest-Image" ]]; then
    [[ -d "$src/linux-${KVER:-6.12.123}" ]] || archives+=("linux-${KVER:-6.12.123}.tar.xz")
  fi
  if [[ "${FORCE:-0}" == 1 || ! -s "$guest/guest-rootfs.ext4" || ! -s "$guest/guest-initramfs.cpio.gz" ]]; then
    [[ -x "$FC_RV_ROOT/tools/busybox-riscv64/bin/busybox" || -d "$src/busybox-${BB_VER:-1.36.1}" ]] ||
      archives+=("busybox-${BB_VER:-1.36.1}.tar.bz2")
  fi
fi

for archive in "${archives[@]}"; do
  "$ROOT/scripts/fetch-source.sh" "$archive" "$mode" || missing=1
done
if ((missing)); then exit 1; fi
if [[ "$mode" == --check ]]; then
  echo "Host prerequisites and required build inputs are ready ($os_arch, target=$target)."
  exit 0
fi

mkdir -p "$prefix" "$src" "$FC_RV_ROOT/tools"
stage=$(mktemp -d "$FC_RV_ROOT/tools/.prepare.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT

if [[ "$os_arch" == "Linux x86_64" ]]; then
  if [[ ! -x "$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc" ]]; then
    if [[ -e "$FC_RV_MUSL_TC" ]]; then
      echo "Incomplete toolchain in $FC_RV_MUSL_TC. Inspect it before retrying." >&2
      exit 1
    fi
    sdk=riscv64-lp64d--musl--stable-2026.08-1
    "$ROOT/scripts/fetch-source.sh" "$sdk.tar.xz"
    tar -xf "$src/$sdk.tar.xz" -C "$stage"
    # Bootlin relocation list also names host utilities excluded from this archive.
    (
      cd "$stage/$sdk"
      relocations=share/buildroot/sdk-relocs
      while IFS= read -r path; do
        if [[ -f "$path" ]]; then printf "%s\n" "$path"; fi
      done < "$relocations" > "$relocations.present"
      mv "$relocations.present" "$relocations"
      ./relocate-sdk.sh "$FC_RV_MUSL_TC"
    )
    mv -T "$stage/$sdk" "$FC_RV_MUSL_TC"
  fi
  if [[ ! -x "$prefix/bin/cmake" ]]; then
    cmake=cmake-3.31.6-linux-x86_64.tar.gz
    "$ROOT/scripts/fetch-source.sh" "$cmake"
    tar -xf "$src/$cmake" -C "$prefix" --strip-components=1
  fi
fi

build_native() {
  local package=$1
  "$ROOT/scripts/fetch-source.sh" "$package.tar.gz"
  tar -xf "$src/$package.tar.gz" -C "$stage"
  (cd "$stage/$package" && ./configure --prefix="$prefix" && make -j"$JOBS" && make install)
}
if [[ ! -s "$prefix/lib/libseccomp.so.2.6.0" || ! -s "$prefix/lib/libseccomp.so" ]]; then
  if ! command -v gperf >/dev/null 2>&1 && [[ ! -x "$prefix/bin/gperf" ]]; then
    build_native gperf-3.1
  fi
  build_native libseccomp-2.6.0
fi
