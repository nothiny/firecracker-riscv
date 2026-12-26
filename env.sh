#!/usr/bin/env bash
# Source this file from the checkout: source env.sh
export FC_RV_ROOT="${FC_RV_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
export FC_RV_PREFIX="$FC_RV_ROOT/tools/prefix"
export FC_RV_PYVENV="$FC_RV_ROOT/tools/pyvenv"
export FC_RV_MUSL_TC="$FC_RV_ROOT/tools/riscv64-musl"
export FC_RV_GLIBC_TC="$FC_RV_ROOT/tools/riscv64-glibc"

export PATH="$FC_RV_PREFIX/bin:$FC_RV_PYVENV/bin:$FC_RV_MUSL_TC/bin:$FC_RV_GLIBC_TC/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
export PKG_CONFIG_PATH="$FC_RV_PREFIX/lib/pkgconfig:$FC_RV_PREFIX/lib/x86_64-linux-gnu/pkgconfig:${PKG_CONFIG_PATH:-}"
export LD_LIBRARY_PATH="$FC_RV_PREFIX/lib:$FC_RV_PREFIX/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"

# Cargo cross-compilation defaults for riscv64
if [ -x "$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc" ]; then
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER="$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc"
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C target-feature=+crt-static"
  export CC_riscv64gc_unknown_linux_musl="$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-gcc"
  export AR_riscv64gc_unknown_linux_musl="$FC_RV_MUSL_TC/bin/riscv64-buildroot-linux-musl-ar"
fi
if [ -x "$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-gcc" ]; then
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_GNU_LINKER="$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-gcc"
  export CC_riscv64gc_unknown_linux_gnu="$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-gcc"
  export AR_riscv64gc_unknown_linux_gnu="$FC_RV_GLIBC_TC/bin/riscv64-buildroot-linux-gnu-ar"
fi

# Optional proxy helper for downloads
fc_rv_enable_proxy() {
  export http_proxy="http://127.0.0.1:7897"
  export https_proxy="http://127.0.0.1:7897"
}
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS="-L native=$FC_RV_PREFIX/lib -C link-arg=-Wl,-rpath,$FC_RV_PREFIX/lib"
if [ -d "$FC_RV_MUSL_TC/riscv64-buildroot-linux-musl/sysroot/usr/include" ]; then
  export BINDGEN_EXTRA_CLANG_ARGS_riscv64gc_unknown_linux_musl="--sysroot=$FC_RV_MUSL_TC/riscv64-buildroot-linux-musl/sysroot -isystem $FC_RV_MUSL_TC/riscv64-buildroot-linux-musl/sysroot/usr/include"
fi
