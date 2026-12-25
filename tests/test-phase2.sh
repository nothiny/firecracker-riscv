#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

BIN="$FC_RV_ROOT/minivmm/target/riscv64gc-unknown-linux-musl/release/minivmm"
if [ ! -x "$BIN" ]; then
  (cd "$FC_RV_ROOT/minivmm" && cargo build --release --target riscv64gc-unknown-linux-musl -j 16)
fi

python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  --script "$FC_RV_ROOT/tests/phase2-autorun.sh" \
  --copy "$BIN:minivmm" \
  --copy "$FC_RV_ROOT/guest/images/guest-Image:guest-Image" \
  --copy "$FC_RV_ROOT/guest/images/guest-initramfs.cpio.gz:guest-initramfs.cpio.gz" \
  --smp 4 \
  --mem 4G \
  --aia-guests 4 \
  --timeout 150 \
  --log "$FC_RV_ROOT/tests/phase2.log"
