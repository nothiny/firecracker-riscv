#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

BIN="$FC_RV_ROOT/firecracker/target/riscv64gc-unknown-linux-musl/release/firecracker"
if [ ! -x "$BIN" ]; then
  (cd "$FC_RV_ROOT/firecracker" && cargo build --release --target riscv64gc-unknown-linux-musl -p firecracker -j 16)
fi

python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  --script "$FC_RV_ROOT/tests/phase6-autorun.sh" \
  --copy "$BIN:firecracker" \
  --copy "$FC_RV_ROOT/guest/images/guest-Image:guest-Image" \
  --copy "$FC_RV_ROOT/guest/images/guest-rootfs.ext4:guest-rootfs.ext4" \
  --work-size 256M \
  --smp 4 \
  --mem 4G \
  --aia-guests 4 \
  --timeout 240 \
  --log "$FC_RV_ROOT/tests/phase6.log"
