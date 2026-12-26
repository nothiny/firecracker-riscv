#!/usr/bin/env bash
# Cross-compile Firecracker's Rust tests and run selected cases on the RISC-V KVM host.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
(
  cd "$root/firecracker"
  flags=(--locked -p vmm --target riscv64gc-unknown-linux-musl -j "${JOBS:-16}")
  cargo check "${flags[@]}" --tests
  cargo test "${flags[@]}" --no-run --lib --test integration_tests \
    --message-format=json-render-diagnostics > "$stage/artifacts.jsonl"
)

# Cargo may leave older test binaries in deps/. Use only this build's artifacts.
python3 - "$stage" <<'PY'
import json
import sys
from pathlib import Path

stage = Path(sys.argv[1])
with (stage / "artifacts.jsonl").open() as messages:
    for artifact in map(json.loads, messages):
        if artifact.get("executable") and artifact["profile"]["test"]:
            (stage / artifact["target"]["name"]).symlink_to(artifact["executable"])
PY

python3 "$root/tests/run_in_host.py" \
  --script "$root/tests/vmm-autorun.sh" \
  --copy "$stage/vmm:vmm" \
  --copy "$stage/integration_tests:integration_tests" \
  --work-size 512M \
  --aia-guests "${AIA_GUESTS:-4}" \
  --timeout 240 \
  --log "$FC_LOG_DIR/vmm.log"
