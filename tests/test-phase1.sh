#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
test_binary env/kvm-check

python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  --script "$FC_RV_ROOT/tests/phase1-autorun.sh" \
  --copy "$BIN:kvm-check" \
  --smp 4 \
  --mem 4G \
  --aia-guests "${AIA_GUESTS:-4}" \
  --timeout 120 \
  --log "$FC_LOG_DIR/phase1.log"
