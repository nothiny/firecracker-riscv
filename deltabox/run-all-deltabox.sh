#!/usr/bin/env bash
# Reproducible end-to-end verification and benchmark orchestrator for DeltaBox on RISC-V Firecracker.
# Usage:
#   ./deltabox/run-all-deltabox.sh                 # Verify D0 -> D1 -> D2 -> D3 (correctness & dual-path)
#   ./deltabox/run-all-deltabox.sh --with-bench    # Also run Phase D4 guest & host benchmarks + aggregation
#   ./deltabox/run-all-deltabox.sh --rebuild       # Rebuild DeltaFS kernel before verifying
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

WITH_BENCH=0
REBUILD=0
for arg in "$@"; do
  case "$arg" in
    --with-bench) WITH_BENCH=1 ;;
    --rebuild)    REBUILD=1 ;;
    -h|--help)
      sed -n '2,6p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $arg" >&2; exit 2 ;;
  esac
done

if [ "$REBUILD" -eq 1 ] || [ ! -f deltabox/images/guest-deltabox-Image ]; then
  echo "=== [Build] Building Linux 6.12.123 DeltaFS guest kernel ==="
  ./deltabox/build-deltabox-kernel.sh
fi

if [ ! -f deltabox/images/deltabox-rootfs.ext4 ] || [ ! -f deltabox/images/deltabox-data.xfs ]; then
  echo "ERROR: Missing deltabox rootfs or XFS image. Run ./deltabox/build-deltabox-rootfs.sh first." >&2
  exit 1
fi

echo "=== [D0] Smoke test ==="
python3 deltabox/scripts/run_deltabox_vm.py   --guest-script deltabox/scripts/test-d0-smoke.sh   --guest-vcpus 4 --guest-mem 2048 --host-mem 6G --host-smp 4   --out-dir deltabox/results/d0 --log deltabox/results/d0/d0-smoke.log

echo "=== [D1] DeltaCR unit tests, NPD rollback & CoW fan-out ==="
python3 deltabox/scripts/run_deltabox_vm.py   --guest-script deltabox/scripts/test-d1-deltacr.sh   --copy deltabox/scripts/apply_riscv_guest_compat.py   --copy deltabox/scripts/verify_npd_rollback.py   --copy deltabox/scripts/measure_cow_rss.py   --guest-vcpus 4 --guest-mem 3072 --host-mem 6G --host-smp 4   --out-dir deltabox/results/d1 --log deltabox/results/d1/d1-run.log

echo "=== [D2] Clean-room DeltaFS correctness suite (stale_fd_probe + 5 invariants + 11 agentfs suites) ==="
python3 deltabox/scripts/run_deltabox_vm.py   --guest-script deltabox/scripts/test-d2-deltafs.sh   --copy deltabox/scripts/verify_deltafs_extra.py   --guest-vcpus 4 --guest-mem 2048 --host-mem 6G --host-smp 4   --out-dir deltabox/results/d2 --log deltabox/results/d2/d2-deltafs.log

echo "=== [D3] CRIU 4.3.1 lazy-pages, RootOverlaySandbox coupled rollback & SandboxController dual-path ==="
python3 deltabox/scripts/run_deltabox_vm.py   --guest-script deltabox/scripts/test-d3-criu-coupled.sh   --copy deltabox/scripts/apply_riscv_guest_compat.py   --copy deltabox/scripts/verify_d3_criu_dualpath.py   --guest-vcpus 4 --guest-mem 2048 --host-mem 6G --host-smp 4   --out-dir deltabox/results/d3 --log deltabox/results/d3/d3-criu-coupled.log

if [ "$WITH_BENCH" -eq 1 ]; then
  echo "=== [D4-A] Guest benchmarks (Exp 1 Fig. 9, Exp 2 Fig. 6, Exp 3 guest baselines) ==="
  python3 deltabox/scripts/run_deltabox_vm.py     --guest-script deltabox/scripts/run-d4-guest-benchmarks.sh     --copy deltabox/scripts/apply_riscv_guest_compat.py     --copy deltabox/scripts/bench_d4_exp1_war_layers.py     --copy deltabox/scripts/bench_d4_exp2_memory_control.py     --copy deltabox/scripts/bench_d4_exp3_baselines_guest.py     --guest-vcpus 4 --guest-mem 3072 --host-mem 6G --host-smp 4 --timeout 900     --out-dir deltabox/results/d4 --log deltabox/results/d4/d4-guest-run.log

  echo "=== [D4-B1] Host FC-CoW single-VM 256/512/1024 MiB snapshot/restore ==="
  python3 deltabox/scripts/run_deltabox_vm.py     --host-script deltabox/scripts/bench-d4-fc-cow-host.sh     --host-mem 8G --host-smp 4 --timeout 600     --out-dir deltabox/results/d4/fc_host --log deltabox/results/d4/d4-fc-cow-run.log
  cp deltabox/results/d4/fc_host/host_out/fc-cow-raw.txt deltabox/results/d4/fc-cow-single.txt

  echo "=== [D4-B2] Host FC-CoW multi-VM fan-out scaling N=1..16 ==="
  python3 deltabox/scripts/run_deltabox_vm.py     --host-script deltabox/scripts/bench-d4-fc-fanout-host.sh     --host-mem 8G --host-smp 4 --timeout 600     --out-dir deltabox/results/d4/fc_fanout --log deltabox/results/d4/d4-fc-fanout-run.log

  echo "=== [D4-C] Aggregating unified Phase D4 summaries ==="
  python3 deltabox/scripts/combine_d4_results.py
  rm -rf deltabox/results/d4/fc_host deltabox/results/d4/fc_fanout deltabox/results/d4/host_out
fi

echo "=== ALL REQUESTED DELTABOX STAGES PASSED ==="
