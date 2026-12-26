#!/usr/bin/env bash
set -euo pipefail
OUT=/mnt/work/out
mkdir -p "$OUT"
export PYTHONPATH="/mnt/work:/repo:/repo/backends/deltabox/gsd:/repo/ae/vendor/d-overlayfs/guest/rl"

python3 /mnt/work/apply_riscv_guest_compat.py

echo "=== [D1-4] Verifying NPD FIFO isolation across template fork rollbacks ==="
python3 /mnt/work/verify_npd_rollback.py "$OUT/d1-npd.json"

echo "=== [D1-5] Measuring CoW RSS/PSS sharing across N=1,4,16,64 (64 MiB) ==="
python3 /mnt/work/measure_cow_rss.py "$OUT/d1-cow-rss.json"

echo "=== [D1-3] Running RL fan-out benchmark (64 MiB, N=1,4,16,64, touch_mode=write) ==="
python3 /repo/ae/runners/guest/fanout.py \
  --forks 1 4 16 64 --mem-mib 64 --touch-mode write --timeout 700 \
  --out "$OUT/d1-fanout-write.json"

echo "=== [D1-PART2] ALL CHECKS PASSED ==="
