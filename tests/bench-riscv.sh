#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
summary="$FC_LOG_DIR/bench-summary.json"
# Do not leave an earlier successful summary beside a new, failed log.
rm -f -- "$summary"
test_binary firecracker

inputs="$FC_LOG_DIR/bench-inputs.sha256"
(
  cd "$root"
  sha256sum tools/prefix/bin/qemu-system-riscv64 env/images/host-{Image,rootfs.ext4} \
    guest/images/guest-{Image,rootfs.ext4} "${BIN#"$root/"}" \
    tests/{bench-autorun.sh,bench_summary.py,run_in_host.py}
) > "$inputs"

python3 "$FC_RV_ROOT/tests/run_in_host.py" \
  --script "$FC_RV_ROOT/tests/bench-autorun.sh" \
  --copy "$BIN:firecracker" \
  --copy "$FC_RV_ROOT/guest/images/guest-Image:guest-Image" \
  --copy "$FC_RV_ROOT/guest/images/guest-rootfs.ext4:guest-rootfs.ext4" \
  --work-size 512M \
  --smp 4 \
  --mem 4G \
  --aia-guests "${AIA_GUESTS:-4}" \
  --timeout 420 \
  --log "$FC_LOG_DIR/bench.log"

(cd "$root" && sha256sum -c --quiet) < "$inputs"
python3 "$FC_RV_ROOT/tests/bench_summary.py" "$FC_LOG_DIR/bench.log" --output "$summary"
