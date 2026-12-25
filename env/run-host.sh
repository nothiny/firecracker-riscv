#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

IMG_DIR="$FC_RV_ROOT/env/images"
KERNEL="${HOST_KERNEL:-$IMG_DIR/host-Image}"
ROOTFS="${HOST_ROOTFS:-$IMG_DIR/host-rootfs.ext4}"
WORK_DISK="${WORK_DISK:-}"
SMP="${HOST_SMP:-4}"
MEM="${HOST_MEM:-4G}"
AIA_GUESTS="${AIA_GUESTS:-4}"
SSH_FWD_PORT="${SSH_FWD_PORT:-}"

if [ ! -f "$KERNEL" ]; then
  echo "ERROR: Host kernel not found at $KERNEL" >&2
  exit 1
fi
if [ ! -f "$ROOTFS" ]; then
  echo "ERROR: Host rootfs not found at $ROOTFS" >&2
  exit 1
fi

NET_OPT="user,id=net0"
if [ -n "$SSH_FWD_PORT" ]; then
  NET_OPT="${NET_OPT},hostfwd=tcp:127.0.0.1:${SSH_FWD_PORT}-:22"
fi

EXTRA_ARGS=()
if [ -n "$WORK_DISK" ] && [ -f "$WORK_DISK" ]; then
  EXTRA_ARGS+=(
    -drive "file=$WORK_DISK,format=raw,if=none,id=hd1"
    -device "virtio-blk-device,drive=hd1"
  )
fi

exec qemu-system-riscv64 \
  -machine "virt,aia=aplic-imsic,aia-guests=${AIA_GUESTS}" \
  -cpu "rv64,h=true,sscofpmf=true" \
  -smp "$SMP" \
  -m "$MEM" \
  -nographic \
  -kernel "$KERNEL" \
  -append "root=/dev/vda rw console=ttyS0 earlycon=sbi nokaslr" \
  -drive "file=$ROOTFS,format=raw,if=none,id=hd0" \
  -device "virtio-blk-device,drive=hd0" \
  -netdev "$NET_OPT" \
  -device "virtio-net-device,netdev=net0" \
  "${EXTRA_ARGS[@]}" \
  "$@"
