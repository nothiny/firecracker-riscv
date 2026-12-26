#!/usr/bin/env bash
# Check the standalone tools locally, then run VMM tests on the RISC-V KVM host.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
for crate in env/kvm-check minivmm; do
  (
    cd "$root/$crate"
    cargo fmt --check
    cargo test --locked --target-dir target
    cargo clippy --locked --target-dir target --all-targets -- -D warnings
    cargo clippy --locked --target-dir target --all-targets \
      --target riscv64gc-unknown-linux-musl -- -D warnings
  )
done
"$root/tests/test-vmm.sh"
