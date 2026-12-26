#!/usr/bin/env bash
# Run after scripts/build-all.sh. Test the policy embedded in the release binary.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../common.sh"

target=riscv64gc-unknown-linux-musl
fc="$FC_RV_ROOT/firecracker"
artifacts="${CARGO_TARGET_DIR:-$fc/target}"
artifacts="$(realpath -m "$artifacts")"
binary="$artifacts/$target/release/firecracker"
if [[ ! -x "$binary" ]]; then
  echo "Missing $binary. Run ./scripts/build-all.sh first." >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

# Build the native compiler using the same workspace and libseccomp as build.rs.
(cd "$fc" && cargo build --locked --target-dir "$artifacts" --bin seccompiler-bin)
compiler=("$artifacts/debug/seccompiler-bin" --target-arch riscv64
  --input-file "$fc/resources/seccomp/$target.json" --output-file "$tmp/filter.bpf")
"${compiler[@]}"
python3 - "$binary" "$tmp/filter.bpf" <<'PY'
import sys
from pathlib import Path

binary, bundle = map(Path, sys.argv[1:])
policy = bundle.read_bytes()
if not policy or policy not in binary.read_bytes():
    sys.exit("Embedded policy differs from the current build. Rebuild Firecracker.")
PY

# Probe each thread's raw BPF using the RISC-V kernel, inside a disposable host.
"${compiler[@]}" --split-output
"${CROSS_COMPILE:-riscv64-buildroot-linux-musl-}gcc" -Wall -Wextra -Werror -static -O2 \
  "$FC_RV_ROOT/tests/seccomp/probe.c" -o "$tmp/probe"
python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  --script "$FC_RV_ROOT/tests/seccomp/autorun.sh" --copy "$tmp/probe" \
  --copy "$tmp/vmm.bpf" --copy "$tmp/api.bpf" \
  --copy "$tmp/vcpu.bpf" --copy "$tmp/blk_worker.bpf" \
  --timeout 60 --log "$FC_LOG_DIR/seccomp.log"
