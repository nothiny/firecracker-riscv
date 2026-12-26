#!/usr/bin/env bash
# Reproducible serial build orchestrator for Firecracker on RISC-V (non-root, -j16).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ ! "$ROOT" -ef "${FC_RV_ROOT:-$ROOT}" ]]; then
  echo "FC_RV_ROOT points to a different checkout. Run: unset FC_RV_ROOT" >&2
  exit 1
fi
export JOBS="${JOBS:-16}"
FORCE="${FORCE:-0}"

step() {
  echo ""
  echo "============================================================"
  echo "  $1"
  echo "============================================================"
}

step "Checking prerequisites and preparing dependencies"
"$ROOT/scripts/prepare-deps.sh"
"$ROOT/scripts/prepare-firecracker.sh"
# Load the linker and bindgen paths after installing the SDK.
source "$ROOT/env.sh"

# 1. Host tools & QEMU (if missing or FORCE=1)
if [ "$FORCE" = "1" ] || [ ! -x "$FC_RV_PREFIX/bin/qemu-system-riscv64" ]; then
  step "1/6 Building host userspace tools & QEMU RISC-V (serial, -j$JOBS)"
  JOBS="$JOBS" "$ROOT/env/build-tools.sh"
else
  echo "[skip] QEMU already built: $FC_RV_PREFIX/bin/qemu-system-riscv64"
fi

# 2. Host Linux KVM kernel
if [ "$FORCE" = "1" ] || [ ! -s "$ROOT/env/images/host-Image" ]; then
  step "2/6 Building RISC-V Host Linux 6.12 KVM kernel (serial, -j$JOBS)"
  JOBS="$JOBS" "$ROOT/env/build-host-kernel.sh"
else
  echo "[skip] Host kernel already built: $ROOT/env/images/host-Image"
fi

# 3. Host Rootfs (BusyBox + static curl)
if [ "$FORCE" = "1" ] || [ ! -s "$ROOT/env/images/host-rootfs.ext4" ]; then
  step "3/6 Building RISC-V Host Rootfs (BusyBox + static curl)"
  "$ROOT/env/build-host-rootfs.sh"
else
  echo "[skip] Host rootfs already built: $ROOT/env/images/host-rootfs.ext4"
fi

# 4. Guest Kernel (allnoconfig minimal whitelist) & Guest Rootfs
if [ "$FORCE" = "1" ] || [ ! -s "$ROOT/guest/images/guest-Image" ]; then
  step "4/6 Building minimal RISC-V Guest Linux kernel (allnoconfig whitelist)"
  JOBS="$JOBS" "$ROOT/guest/build-guest-kernel.sh"
else
  echo "[skip] Guest kernel already built: $ROOT/guest/images/guest-Image"
fi

if [ "$FORCE" = "1" ] || [ ! -s "$ROOT/guest/images/guest-rootfs.ext4" ] || [ ! -s "$ROOT/guest/images/guest-initramfs.cpio.gz" ]; then
  step "4b/6 Building RISC-V Guest Rootfs (initramfs + ext4)"
  "$ROOT/guest/build-guest-rootfs.sh"
else
  echo "[skip] Guest rootfs already built: $ROOT/guest/images/guest-rootfs.ext4"
fi

# 5. Standalone Rust MiniVMM & kvm-check
step "5/6 Building kvm-check and MiniVMM (static riscv64 musl, -j$JOBS)"
(cd "$ROOT/env/kvm-check" && cargo build --locked --release --target-dir target --target riscv64gc-unknown-linux-musl -j "$JOBS")
(cd "$ROOT/minivmm" && cargo build --locked --release --target-dir target --target riscv64gc-unknown-linux-musl -j "$JOBS")

# 6. Firecracker VMM for riscv64
step "6/6 Building Firecracker VMM for riscv64 (static musl, -j$JOBS)"
(cd "$ROOT/firecracker" && cargo build --locked --release --target-dir target --target riscv64gc-unknown-linux-musl -p firecracker -j "$JOBS")

echo ""
echo "=== Build Summary ==="
ls -lh \
  "$ROOT/env/images/host-Image" \
  "$ROOT/env/images/host-rootfs.ext4" \
  "$ROOT/guest/images/guest-Image" \
  "$ROOT/guest/images/guest-rootfs.ext4" \
  "$ROOT/guest/images/guest-initramfs.cpio.gz" \
  "$ROOT/env/kvm-check/target/riscv64gc-unknown-linux-musl/release/kvm-check" \
  "$ROOT/minivmm/target/riscv64gc-unknown-linux-musl/release/minivmm" \
  "$ROOT/firecracker/target/riscv64gc-unknown-linux-musl/release/firecracker"
