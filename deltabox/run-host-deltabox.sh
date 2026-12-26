#!/usr/bin/env bash
# Launch the expanded RISC-V KVM Host for interactive DeltaBox experiments.
# Uses HOST_MEM=12G and attaches deltabox-rootfs.ext4 (/dev/vdc) and deltabox-data.xfs (/dev/vdd)
# with QEMU snapshot=on by default so the base images remain clean.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

DB_IMG="$FC_RV_ROOT/deltabox/images"
export HOST_MEM="${HOST_MEM:-12G}"
export HOST_SMP="${HOST_SMP:-4}"
export AIA_GUESTS="${AIA_GUESTS:-4}"

SNAPSHOT_OPT="${DELTABOX_SNAPSHOT:-on}"
EXTRA_ARGS=()
if [ -f "$DB_IMG/deltabox-rootfs.ext4" ]; then
  EXTRA_ARGS+=(
    -drive "file=$DB_IMG/deltabox-rootfs.ext4,format=raw,if=none,id=dbroot,snapshot=$SNAPSHOT_OPT"
    -device "virtio-blk-device,drive=dbroot"
  )
fi
if [ -f "$DB_IMG/deltabox-data.xfs" ]; then
  EXTRA_ARGS+=(
    -drive "file=$DB_IMG/deltabox-data.xfs,format=raw,if=none,id=dbxfs,snapshot=$SNAPSHOT_OPT"
    -device "virtio-blk-device,drive=dbxfs"
  )
fi

exec "$FC_RV_ROOT/env/run-host.sh" "${EXTRA_ARGS[@]}" "$@"
