#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
test_binary minivmm

python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  --script "$FC_RV_ROOT/tests/phase2-autorun.sh" \
  --copy "$BIN:minivmm" \
  --copy "$FC_RV_ROOT/guest/images/guest-Image:guest-Image" \
  --copy "$FC_RV_ROOT/guest/images/guest-initramfs.cpio.gz:guest-initramfs.cpio.gz" \
  --smp 4 \
  --mem 4G \
  --aia-guests "${AIA_GUESTS:-4}" \
  --timeout 150 \
  --log "$FC_LOG_DIR/phase2.log"
