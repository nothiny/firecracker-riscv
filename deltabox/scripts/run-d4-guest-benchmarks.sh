#!/usr/bin/env bash
set -euo pipefail

OUT=/mnt/work/out
mkdir -p "$OUT"
export PYTHONPATH="/mnt/work:/repo:/repo/backends/deltabox/gsd"

python3 /mnt/work/apply_riscv_guest_compat.py

if ! grep -q SKIP_EXP1=1 /proc/cmdline && [ "${SKIP_EXP1:-0}" != "1" ]; then
  echo "=== [D4-A1] Exp 1: Write Amplification & Layer Depth Scaling (Fig. 9a/b/c) ==="
  python3 /mnt/work/bench_d4_exp1_war_layers.py "$OUT/exp1-war-layers.json"
fi

if [ "${SKIP_EXP2:-0}" != "1" ]; then
  echo "=== [D4-A2] Exp 2: Deep-Search Resident Memory Control (Fig. 6a/b) ==="
  python3 /mnt/work/bench_d4_exp2_memory_control.py "$OUT/exp2-memory-control.json"
fi

if [ "${SKIP_EXP3:-0}" != "1" ]; then
  echo "=== [D4-A3] Exp 3 (Guest): 3-Baseline Multi-Archetype C/R Comparison (Table 2/3, Fig. 7) ==="
  python3 /mnt/work/bench_d4_exp3_baselines_guest.py "$OUT/exp3-baselines-guest.json"
fi

echo "=== [D4-A] Kernel dmesg check ==="
dmesg > "$OUT/d4-guest-dmesg.log" 2>&1 || true
if grep -qiE "kernel BUG|BUG:|Oops:|WARNING:|Kernel panic|panic:|use-after-free|KASAN" "$OUT/d4-guest-dmesg.log"; then
  echo "[FAIL] Kernel warning/error detected during D4-A!"
  grep -niE "kernel BUG|BUG:|Oops:|WARNING:|Kernel panic|panic:|use-after-free|KASAN" "$OUT/d4-guest-dmesg.log" | head -n 20
  exit 1
fi
echo "=== [D4-A] ALL GUEST BENCHMARKS COMPLETED CLEANLY ==="
