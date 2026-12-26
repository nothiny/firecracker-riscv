#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
test_binary firecracker
extra=()
if [[ "${SNAPSHOT_IO:-0}" == 1 ]]; then
  extra+=(--copy "$root/tests/snapshot-io.sh")
fi

python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  "${extra[@]}" \
  --script "$FC_RV_ROOT/tests/phase7-autorun.sh" \
  --copy "$BIN:firecracker" \
  --copy "$FC_RV_ROOT/guest/images/guest-Image:guest-Image" \
  --copy "$FC_RV_ROOT/guest/images/guest-rootfs.ext4:guest-rootfs.ext4" \
  --work-size 640M \
  --smp 4 \
  --mem 4G \
  --aia-guests "${AIA_GUESTS:-4}" \
  --timeout 240 \
  --log "$FC_LOG_DIR/phase7.log"
