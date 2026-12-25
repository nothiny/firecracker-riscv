#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

BIN="$FC_RV_ROOT/env/kvm-check/target/riscv64gc-unknown-linux-musl/release/kvm-check"
if [ ! -x "$BIN" ]; then
  (cd "$FC_RV_ROOT/env/kvm-check" && cargo build --release --target riscv64gc-unknown-linux-musl -j 32)
fi

python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  --script "$FC_RV_ROOT/tests/phase1-autorun.sh" \
  --copy "$BIN:kvm-check" \
  --smp 4 \
  --mem 4G \
  --aia-guests 4 \
  --timeout 120 \
  --log "$FC_RV_ROOT/tests/phase1.log"
