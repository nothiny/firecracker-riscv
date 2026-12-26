#!/usr/bin/env bash
# Unified end-to-end regression test suite covering Phases 1-7.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/common.sh"
if [[ "${FC_USE_PREBUILT:-0}" != 1 ]]; then
  for crate in env/kvm-check minivmm firecracker; do test_binary "$crate"; done
  export FC_USE_PREBUILT=1
fi

PHASES=(
  "Phase 1:RISC-V KVM & AIA vCPU check:$ROOT/tests/test-phase1.sh"
  "Phase 2:Rust MiniVMM boots RISC-V Linux:$ROOT/tests/test-phase2.sh"
  "Phase 3:Firecracker riscv64 REST API and seccomp:$ROOT/tests/test-phase3.sh"
  "Phase 4:Firecracker Guest boot & dual-VM:$ROOT/tests/test-phase4.sh"
  "Phase 5:Virtio-blk & Virtio-net (ICMP/TCP):$ROOT/tests/test-phase5.sh"
  "Phase 6:Multi-core SMP (4-vCPU & 3-vCPU):$ROOT/tests/test-phase6.sh"
  "Phase 7:Snapshot & MAP_PRIVATE CoW Restore:$ROOT/tests/test-phase7.sh"
)

RESULTS=()
OVERALL=0
TOTAL_T0=$(date +%s)

for entry in "${PHASES[@]}"; do
  IFS=':' read -r tag desc script <<< "$entry"
  echo ""
  echo "========================================================================"
  echo "  Running $tag — $desc"
  echo "========================================================================"
  T0=$(date +%s)
  if "$script"; then
    T1=$(date +%s)
    RESULTS+=("PASS | $tag | $desc | $((T1 - T0))s")
  else
    T1=$(date +%s)
    RESULTS+=("FAIL | $tag | $desc | $((T1 - T0))s")
    OVERALL=1
    break
  fi
done

TOTAL_T1=$(date +%s)
echo ""
echo "========================================================================"
echo "  Firecracker on RISC-V — Full Regression Summary ($((TOTAL_T1 - TOTAL_T0))s)"
echo "========================================================================"
for r in "${RESULTS[@]}"; do
  echo "  $r"
done
echo "========================================================================"
exit "$OVERALL"
