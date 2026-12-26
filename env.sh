#!/usr/bin/env bash
# Source this file from the repository root: source env.sh
export FC_RV_ROOT="${FC_RV_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
export FC_RV_PREFIX="$FC_RV_ROOT/tools/prefix"
export FC_RV_PYVENV="$FC_RV_ROOT/tools/pyvenv"
export FC_RV_MUSL_TC="$FC_RV_ROOT/tools/riscv64-musl"
export FC_RV_GLIBC_TC="$FC_RV_ROOT/tools/riscv64-glibc"
export FC_HOST_ARCH="${FC_HOST_ARCH:-$(uname -m)}"

export PATH="$FC_RV_PREFIX/bin:$FC_RV_PYVENV/bin:$FC_RV_MUSL_TC/bin:$FC_RV_GLIBC_TC/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
export PKG_CONFIG_PATH="$FC_RV_PREFIX/lib/pkgconfig:$FC_RV_PREFIX/lib/${FC_HOST_ARCH}-linux-gnu/pkgconfig:${PKG_CONFIG_PATH:-}"
export LD_LIBRARY_PATH="$FC_RV_PREFIX/lib:$FC_RV_PREFIX/lib/${FC_HOST_ARCH}-linux-gnu:${LD_LIBRARY_PATH:-}"

# Portable mke2fs lookup (covers Debian/Ubuntu /usr/sbin, Arch /usr/bin, etc.)
fc_rv_mke2fs() {
  if command -v mke2fs >/dev/null 2>&1; then
    command -v mke2fs
  elif [ -x /usr/sbin/mke2fs ]; then
    echo /usr/sbin/mke2fs
  elif [ -x /sbin/mke2fs ]; then
    echo /sbin/mke2fs
  else
    return 1
  fi
}

# Cargo host rustflags so host build scripts / seccompiler always find private libseccomp
_fc_host_flags="-L native=$FC_RV_PREFIX/lib -C link-arg=-Wl,-rpath,$FC_RV_PREFIX/lib"
case "$FC_HOST_ARCH" in
  x86_64)
    export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS="$_fc_host_flags"
    ;;
  aarch64)
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS="$_fc_host_flags"
    ;;
  riscv64)
    export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_GNU_RUSTFLAGS="$_fc_host_flags"
    ;;
esac
unset _fc_host_flags

# Cargo & C toolchain defaults for riscv64 targets
if [ -x "$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc" ]; then
  export FC_RUST_TARGET="${FC_RUST_TARGET:-riscv64gc-unknown-linux-musl}"
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER="$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc"
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C target-feature=+crt-static"
  export CC_riscv64gc_unknown_linux_musl="$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc"
  export AR_riscv64gc_unknown_linux_musl="$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-ar"
  if [ -d "$FC_RV_MUSL_TC/riscv64-buildroot-linux-musl/sysroot/usr/include" ]; then
    export BINDGEN_EXTRA_CLANG_ARGS_riscv64gc_unknown_linux_musl="--sysroot=$FC_RV_MUSL_TC/riscv64-buildroot-linux-musl/sysroot -isystem $FC_RV_MUSL_TC/riscv64-buildroot-linux-musl/sysroot/usr/include"
  fi
elif [ "$FC_HOST_ARCH" = "riscv64" ]; then
  # Native RISC-V 64 host: prefer musl-gcc if installed, else native GNU toolchain
  if command -v musl-gcc >/dev/null 2>&1; then
    export FC_RUST_TARGET="${FC_RUST_TARGET:-riscv64gc-unknown-linux-musl}"
    export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER="$(command -v musl-gcc)"
    export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C target-feature=+crt-static"
    export CC_riscv64gc_unknown_linux_musl="$(command -v musl-gcc)"
  else
    export FC_RUST_TARGET="${FC_RUST_TARGET:-riscv64gc-unknown-linux-gnu}"
  fi
  export CROSS_COMPILE="${CROSS_COMPILE-}"
else
  export FC_RUST_TARGET="${FC_RUST_TARGET:-riscv64gc-unknown-linux-musl}"
fi

if [ -x "$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-gcc" ]; then
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_GNU_LINKER="$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-gcc"
  export CC_riscv64gc_unknown_linux_gnu="$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-gcc"
  export AR_riscv64gc_unknown_linux_gnu="$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-ar"
fi

# Auto-detect LIBCLANG_PATH only when standard /usr/lib/*/libclang*.so* is absent
if [ -z "${LIBCLANG_PATH:-}" ] &&
   ! compgen -G "/usr/lib/*/libclang-[0-9]*.so*" >/dev/null 2>&1 &&
   ! compgen -G "/usr/lib/*/libclang.so*" >/dev/null 2>&1 &&
   ! compgen -G "/usr/lib*/libclang.so*" >/dev/null 2>&1; then
  for _llvm_lib in /usr/lib/llvm-*/lib; do
    if [ -d "$_llvm_lib" ] && compgen -G "$_llvm_lib/libclang*.so*" >/dev/null 2>&1; then
      export LIBCLANG_PATH="$_llvm_lib"
    fi
  done
  unset _llvm_lib
fi

# Optional proxy helper for downloads: fc_rv_enable_proxy [http://host:port]
fc_rv_enable_proxy() {
  local url="${1:-${FC_PROXY:?Usage: fc_rv_enable_proxy http://host:port}}"
  export http_proxy="$url"
  export https_proxy="$url"
}
