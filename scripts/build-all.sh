#!/usr/bin/env bash
# Reproducible serial build orchestrator for Firecracker on RISC-V (non-root, -j16).
# Usage: ./scripts/build-all.sh [--vmm-only]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ ! "$ROOT" -ef "${FC_RV_ROOT:-$ROOT}" ]]; then
  echo "FC_RV_ROOT points to a different checkout. Run: unset FC_RV_ROOT" >&2
  exit 1
fi

VMM_ONLY=0
case "${1:-}" in
  "") ;;
  --vmm-only) VMM_ONLY=1 ;;
  -h|--help)
    cat <<'USAGE'
Usage: scripts/build-all.sh [--vmm-only]

  (default)    Prepare deps, build host QEMU/images (on x86_64), guest images,
               kvm-check, minivmm, and firecracker serially.
  --vmm-only   Rebuild only Rust binaries (kvm-check, minivmm, firecracker).

Environment variables:
  JOBS=16          Max parallel jobs per serial build step
  FORCE=1          Rebuild kernel/rootfs images even if already present
  FC_VENDOR_DIR=…  Optional local Cargo vendor directory for offline builds
USAGE
    exit 0
    ;;
  *) echo "Usage: $0 [--vmm-only]" >&2; exit 2 ;;
esac

export JOBS="${JOBS:-16}"
FORCE="${FORCE:-0}"
HOST_ARCH="$(uname -m)"

step() {
  echo ""
  echo "============================================================"
  echo "  $1"
  echo "============================================================"
}

step "Checking prerequisites and preparing dependencies"
if [[ "$VMM_ONLY" != 1 ]]; then
  "$ROOT/scripts/prepare-deps.sh"
fi
"$ROOT/scripts/prepare-firecracker.sh"
# Load linker, bindgen, and target paths after preparing dependencies.
source "$ROOT/env.sh"
TARGET="$FC_RUST_TARGET"

if [[ "$VMM_ONLY" != 1 ]]; then
  if [[ "$HOST_ARCH" == "x86_64" ]]; then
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
  else
    echo "[native $HOST_ARCH] Skipping QEMU, Host kernel, and Host rootfs steps."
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
fi

# 5. Standalone Rust MiniVMM & kvm-check
step "5/6 Building kvm-check and MiniVMM ($TARGET, -j$JOBS)"
(cd "$ROOT/env/kvm-check" && cargo build --locked --release --target-dir target --target "$TARGET" -j "$JOBS")
(cd "$ROOT/minivmm" && cargo build --locked --release --target-dir target --target "$TARGET" -j "$JOBS")

# 6. Firecracker VMM for riscv64
step "6/6 Building Firecracker VMM ($TARGET, -j$JOBS)"
(cd "$ROOT/firecracker" && cargo build --locked --release --target-dir target --target "$TARGET" -p firecracker -j "$JOBS")

echo ""
echo "=== Build Summary ($HOST_ARCH -> $TARGET) ==="
summary=(
  "$ROOT/env/kvm-check/target/$TARGET/release/kvm-check"
  "$ROOT/minivmm/target/$TARGET/release/minivmm"
  "$ROOT/firecracker/target/$TARGET/release/firecracker"
)
for img in \
  "$ROOT/env/images/host-Image" \
  "$ROOT/env/images/host-rootfs.ext4" \
  "$ROOT/guest/images/guest-Image" \
  "$ROOT/guest/images/guest-rootfs.ext4" \
  "$ROOT/guest/images/guest-initramfs.cpio.gz"; do
  [[ -e "$img" ]] && summary+=("$img")
done
ls -lh "${summary[@]}"
