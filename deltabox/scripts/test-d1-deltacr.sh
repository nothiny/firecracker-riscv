#!/usr/bin/env bash
# Phase D1 acceptance & benchmark suite inside RISC-V Firecracker MicroVM:
#   1. DeltaCR unit tests (pytest)
#   2. RL Fan-out benchmark (fanout.py: 64 MiB, N=1,4,16,64, read & write modes)
#   3. Network Proxy Daemon (NPD) isolation & epoch rollback verification
set -euo pipefail

OUT=/mnt/work/out
mkdir -p "$OUT"
export PYTHONPATH="/mnt/work:/repo:/repo/backends/deltabox/gsd:/repo/ae/vendor/d-overlayfs/guest/rl"

python3 /mnt/work/apply_riscv_guest_compat.py

echo "=== [D1-1] Running DeltaCR unit tests (pytest) ==="
UNIT_TESTS=(
  /repo/tests/test_template_fork_safety.py
  /repo/tests/test_template_resume.py
  /repo/tests/test_process_wait.py
  /repo/tests/test_abort_protocol.py
  /repo/tests/test_checkpoint_quiescence.py
  /repo/tests/test_worker_client.py
  /repo/tests/test_prewarm_io.py
)
pytest -v "${UNIT_TESTS[@]}" 2>&1 | tee "$OUT/d1-pytest.log"

echo "=== [D1-2] Running RL fan-out benchmark (64 MiB, N=1,4,16,64, touch_mode=read) ==="
python3 /repo/ae/runners/guest/fanout.py \
  --forks 1 4 16 64 --mem-mib 64 --touch-mode read --timeout 240 \
  --out "$OUT/d1-fanout-read.json"

echo "=== [D1-3] Running RL fan-out benchmark (64 MiB, N=1,4,16,64, touch_mode=write) ==="
python3 /repo/ae/runners/guest/fanout.py \
  --forks 1 4 16 64 --mem-mib 64 --touch-mode write --timeout 700 \
  --out "$OUT/d1-fanout-write.json"

echo "=== [D1-4] Verifying NPD FIFO isolation across template fork rollbacks ==="
python3 /mnt/work/verify_npd_rollback.py "$OUT/d1-npd.json"

echo "=== [D1] ALL DELTACR FAST-PATH, FORK_N & NPD CHECKS PASSED ==="
