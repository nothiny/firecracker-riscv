#!/usr/bin/env bash
# Stage a disposable /work disk for an interactive Firecracker session.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ ! "$ROOT" -ef "${FC_RV_ROOT:-$ROOT}" ]]; then
  echo "FC_RV_ROOT points to another checkout. Run: unset FC_RV_ROOT" >&2
  exit 2
fi
export FC_RV_ROOT="$ROOT"
source "$ROOT/env.sh"
MKE2FS="$(fc_rv_mke2fs)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp/work"
cp "$ROOT/scripts/launch-microvm.sh" \
  "$FC_RV_ROOT/firecracker/target/$FC_RUST_TARGET/release/firecracker" \
  "$FC_RV_ROOT/guest/images/guest-Image" \
  "$FC_RV_ROOT/guest/images/guest-rootfs.ext4" "$tmp/work/"
"$MKE2FS" -q -t ext4 -d "$tmp/work" -L work -m 0 -F "$tmp/work.ext4" 160M
echo "Run /work/launch-microvm.sh 4 256 in the RISC-V host shell."
WORK_DISK="$tmp/work.ext4" "$ROOT/env/run-host.sh" -snapshot
