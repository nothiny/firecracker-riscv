#!/usr/bin/env bash
# Run repeated, isolated boot, shutdown and restore cycles. Stop on the first fault.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
rounds=${SOAK_ROUNDS:-0}
seconds=${SOAK_SECONDS:-3600}
[[ "$rounds" =~ ^(0|[1-9][0-9]*)$ && "$seconds" =~ ^[1-9][0-9]*$ ]] ||
  { echo "Set SOAK_ROUNDS to a positive count or SOAK_SECONDS to a duration." >&2; exit 2; }
if [[ "${FC_USE_PREBUILT:-0}" != 1 ]]; then test_binary firecracker; fi
export FC_USE_PREBUILT=1
dir="$(mktemp -d "$FC_LOG_DIR/soak-XXXXXXXX")"
export FC_FAILURE_DIR="$dir/failed"
echo "Soak results: $dir"
file="$dir/results.tsv"
printf 'round\tphase\tseconds\tstatus\n' > "$file"
sha256sum "$root/firecracker/target/riscv64gc-unknown-linux-musl/release/firecracker" \
  "$root/guest/images/"{guest-Image,guest-initramfs.cpio.gz,guest-rootfs.ext4} > "$dir/inputs.sha256"
start=$SECONDS
i=0
while (( rounds ? i < rounds : SECONDS - start < seconds )); do
  i=$((i+1))
  export FC_LOG_DIR="$dir/round-$i"
  mkdir -p "$FC_LOG_DIR"
  for phase in 4 7; do
    t=$SECONDS
    rc=0
    "$root/tests/test-phase$phase.sh" > "$FC_LOG_DIR/wrapper-$phase.log" 2>&1 || rc=$?
    if (( rc == 0 )) && ! grep -q "^=== PHASE $phase PASS" "$FC_LOG_DIR/phase$phase.log"; then rc=1; fi
    printf '%s\t%s\t%s\t%s\n' "$i" "$phase" "$((SECONDS-t))" "$rc" | tee -a "$file"
    if (( rc != 0 )); then
      tail -n 50 "$FC_LOG_DIR/wrapper-$phase.log"
      exit "$rc"
    fi
  done
  sha256sum -c --quiet "$dir/inputs.sha256"
done
echo "PASS: $i complete cycles in $((SECONDS-start))s"
