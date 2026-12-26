#!/usr/bin/env bash
# After build-all.sh, confirm the acceptance tests reject specific faults in QEMU.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
export FC_USE_PREBUILT=1
test_binary minivmm
cp "$BIN" "$tmp/real-minivmm"
test_binary firecracker
cp "$BIN" "$tmp/firecracker"
logs="$(mktemp -d "$FC_LOG_DIR/failures.XXXXXXXX")"
echo "Failure test logs: $logs"

# Finish the full boot and shutdown before changing the VMM exit status.
cat > "$tmp/minivmm" <<'SH'
#!/bin/sh
set -eu
/work/real-minivmm "$@"
echo "Injecting exit 13 after successful MiniVMM shutdown"
exit 13
SH
chmod +x "$tmp/minivmm"

# Modify only the temporary inputs. Keep the acceptance checks intact. A changed
# injection point should fail setup rather than silently exercise a normal run.
cp "$root/tests/phase2-autorun.sh" "$tmp/phase2.sh"
python3 - "$root/tests" "$tmp" <<'PY'
import sys
from pathlib import Path

src, dst = map(Path, sys.argv[1:])


def inject(case, edits, output=None):
    text = (src / f"{case}-autorun.sh").read_text()
    for needle, change in edits:
        if text.count(needle) != 1:
            sys.exit(f"{case}: expected one injection point for {needle!r}")
        text = text.replace(needle, change)
    (dst / f"{output or case}.sh").write_text(text)


# Use an unassigned IP on the isolated TAP subnet. Trace the final assertions
# to distinguish the failed loss check from an unrelated guest failure.
inject("phase6", [
    ("ping -c 3 172.16.0.1", "ping -c 3 -W 2 172.16.0.254"),
    ('wait_vm_exit "smp4"', 'wait_vm_exit "smp4"\nset -x'),
])
inject("phase7", [
    ('(i=100; while true; do i=$((i+1)); echo "$i" > /tmp/counter.txt; sleep 1; done) &',
     'echo 0 > /tmp/counter.txt'),
])
# The guest RAM starts at 0x80000000. Change only the used-ring index in
# this disposable RAM image after the source VMM has been destroyed.
inject("phase7", [
    ('SOCK_R1=/tmp/fc_r1.socket', r'''
used=$(sed -n 's/.*saved queues .*used_ring: \([0-9]*\),.*/\1/p' "$LOG_SRC")
offset=$((used - 0x80000000 + 2))
[ "$offset" -gt 0 ]
[ "$offset" -lt 134217727 ]
dd if=/dev/zero of=/work/snaps/vm1.mem bs=1 seek="$offset" count=2 conv=notrunc
SOCK_R1=/tmp/fc_r1.socket'''),
], output="ring")
# Only the independent I/O benchmark is needed for the missing-file case.
inject("bench", [
    ('for r in 1 2 3; do boot_trial 1 128 "$r"; done', ''),
    ('for r in 1 2 3; do boot_trial 4 256 "$r"; done', ''),
    ('wget -T 15 -q -O /tmp/download http://172.16.0.1:8080/4m.bin',
     'wget -T 15 -O /tmp/download http://172.16.0.1:8080/missing.bin'),
])
PY

images="$root/guest/images"
failures=0
expect_failure() {
  local name=$1 expected=$2 reason=$3 evidence=$4 unexpected=$5
  local log="$logs/$name.log" rc=0
  local copies=(--copy "$images/guest-Image")
  if [[ $name == phase2 ]]; then
    copies+=(--copy "$tmp/real-minivmm" --copy "$tmp/minivmm" --copy "$images/guest-initramfs.cpio.gz")
  else
    copies+=(--copy "$tmp/firecracker" --copy "$images/guest-rootfs.ext4")
  fi
  echo "Running $name, expecting exit $expected"
  python3 "$root/tests/run_in_host.py" --script "$tmp/$name.sh" "${copies[@]}" \
    --work-size 640M --timeout 240 --aia-guests "${AIA_GUESTS:-4}" > "$log" 2>&1 || rc=$?

  # The completion marker excludes timeouts, failed QEMU launches and crashes.
  if [[ $rc == "$expected" ]] &&
    grep -Eq "^\[run_in_host\] Finished .* with guest script exit code $expected$" "$log" &&
    grep -Eq "$reason" "$log" && grep -Eq "$evidence" "$log" &&
    ! grep -Eq "$unexpected" "$log"; then
    echo "PASS $name rejected the fault (exit $rc)"
    grep -Em1 "$reason" "$log"
  else
    echo "FAIL $name exited $rc. Check $log for the expected fault." >&2
    tail -n 12 "$log" >&2
    failures=$((failures + 1))
  fi
}

expect_failure phase2 13 '^FAIL: MiniVMM exited with code 13' \
  '^Injecting exit 13 after successful MiniVMM shutdown' 'PHASE 2 PASS'
expect_failure phase6 1 '^3 packets transmitted, 0 packets received, 100% packet loss' \
  '^\+ grep .*packet loss.*guest_smp4\.out' 'SMP4 timer line|PHASE 6 PASS'
expect_failure phase7 1 '^R1 counter progression: C1=0 -> C2=0' \
  '^R1_COUNTERS=0_0' 'vm1.mem sha256 AFTER R1|PHASE 7 PASS'
expect_failure ring 1 'Block ring inconsistent with snapshot, refusing restore' \
  '^PUT /snapshot/load \(R1\) -> HTTP 400' 'R1_COUNTERS=|PHASE 7 PASS'
expect_failure bench 1 '^wget: .*404' \
  '^IO_BENCH_FAILED' '^BENCH_NET_TCP_4M_MS=|^IO_BENCH_DONE|BENCHMARK SUITE COMPLETE'

echo "Failure checks completed, $failures unexpected result(s). Logs: $logs"
exit "$failures"
