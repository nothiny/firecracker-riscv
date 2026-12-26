#!/bin/sh
set -eu

echo "=== Phase 7 Acceptance Test: VM Snapshot & MAP_PRIVATE CoW Restore (1-vCPU + Deferred Resume + 4-vCPU SMP) ==="

# Setup TAP tap0 on Host
tunctl -t tap0
ip addr add 172.16.0.1/24 dev tap0
ip link set tap0 up

mkdir -p /work/snaps
# Keep diagnostics with the disk images for FC_FAILURE_DIR on the development host.
on_exit() {
  status=$?
  trap - EXIT
  if [ "$status" -ne 0 ]; then
    for file in /tmp/fc_*.log /tmp/guest_*.out; do
      [ -f "$file" ] || continue
      cp "$file" /work/snaps/ || true
      tail -n 25 "$file"
    done
  fi
  exit "$status"
}
trap on_exit EXIT

check_io() {
  if grep -iE 'I/O error|not a head!|EXT4-fs (error|warning)|Failed to parse available descriptor chain|Failed to flush block data|Kernel panic|rcu: .*stall|Oops \[#|Unable to handle kernel|BUG:|WARNING: CPU:' "$@"; then
    echo "FAIL: Guest or VMM reported an I/O or kernel error"
    exit 1
  fi
}

cp /work/guest-rootfs.ext4 /work/snap-rootfs.ext4
cp /work/guest-rootfs.ext4 /work/snap-smp4-rootfs.ext4

wait_sock() {
  SOCK="$1"
  PID="$2"
  OUT="$3"
  LOG="$4"
  i=0
  while [ ! -S "$SOCK" ] && [ "$i" -lt 20 ]; do
    if ! kill -0 "$PID" 2>/dev/null; then
      echo "FAIL: Firecracker exited before creating socket $SOCK"
      cat "$OUT"; echo "--- vmm log ---"; cat "$LOG"
      exit 1
    fi
    sleep 1
    i=$((i + 1))
  done
  if [ ! -S "$SOCK" ]; then
    echo "FAIL: Timed out waiting for $SOCK"
    exit 1
  fi
}

wait_marker() {
  OUT="$1"
  MARKER="$2"
  PID="$3"
  MAX="${4:-45}"
  i=0
  while [ "$i" -lt "$MAX" ]; do
    if grep -q "$MARKER" "$OUT" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$PID" 2>/dev/null; then
      return 1
    fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

wait_exit_ok() {
  NAME="$1"
  PID="$2"
  OUT="$3"
  LOG="$4"
  i=0
  while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 30 ]; do
    check_io "$OUT" "$LOG"
    sleep 1
    i=$((i + 1))
  done
  exec 3>&-
  if kill -0 "$PID" 2>/dev/null; then
    echo "FAIL [$NAME]: did not exit after poweroff"
    cat "$OUT"; echo "--- vmm log ---"; cat "$LOG"
    kill -9 "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
    exit 1
  fi
  RC=0
  wait "$PID" || RC=$?
  check_io "$OUT" "$LOG"
  grep "Restoring block queue" "$LOG" || true
  echo "=== [$NAME] Firecracker exited with code $RC ==="
  [ "$RC" -eq 0 ]
}

# =====================================================================
# SCENARIO A: 1-vCPU VM with RAM-only state, ext4 rootfs, TAP eth0
# =====================================================================
SOCK_SRC=/tmp/fc_src.socket
LOG_SRC=/tmp/fc_src.log
OUT_SRC=/tmp/guest_src.out
FIFO_SRC=/tmp/in_src.fifo
rm -f "$SOCK_SRC" "$LOG_SRC" "$OUT_SRC" "$FIFO_SRC"
mkfifo "$FIFO_SRC"
: > "$LOG_SRC"

echo "=== [A1] Booting source 1-vCPU MicroVM ==="
/work/firecracker --api-sock "$SOCK_SRC" --log-path "$LOG_SRC" --level Info < "$FIFO_SRC" > "$OUT_SRC" 2>&1 &
SRC_PID=$!
exec 3>"$FIFO_SRC"
wait_sock "$SOCK_SRC" "$SRC_PID" "$OUT_SRC" "$LOG_SRC"

[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_SRC" -X PUT http://localhost/machine-config -H 'Content-Type: application/json' -d '{"vcpu_count":1,"mem_size_mib":128}')" = "204" ]
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_SRC" -X PUT http://localhost/boot-source -H 'Content-Type: application/json' -d '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}')" = "204" ]
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_SRC" -X PUT http://localhost/drives/rootfs -H 'Content-Type: application/json' -d '{"drive_id":"rootfs","path_on_host":"/work/snap-rootfs.ext4","is_root_device":true,"is_read_only":false}')" = "204" ]
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_SRC" -X PUT http://localhost/network-interfaces/eth0 -H 'Content-Type: application/json' -d '{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:ac:10:00:02"}')" = "204" ]
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_SRC" -X PUT http://localhost/actions -H 'Content-Type: application/json' -d '{"action_type":"InstanceStart"}')" = "204" ]

if ! wait_marker "$OUT_SRC" "RISC-V MicroVM Guest booted" "$SRC_PID" 45; then
  echo "FAIL [A1]: source VM did not boot"; cat "$OUT_SRC"; cat "$LOG_SRC"
  kill -9 "$SRC_PID" 2>/dev/null || true; wait "$SRC_PID" 2>/dev/null || true; exit 1
fi
sleep 1

# Create RAM-only state (tmpfs file + live background counter) and bring up eth0
printf 'ip link set eth0 up && ip addr add 172.16.0.2/24 dev eth0\n' >&3
printf 'ping -c 2 172.16.0.1\n' >&3
printf 'echo "RISCV-SNAPSHOT-SECRET-2026" > /tmp/ram_secret.txt\n' >&3
printf '(i=100; while true; do i=$((i+1)); echo "$i" > /tmp/counter.txt; sleep 1; done) &\n' >&3
printf 'sync && sleep 2 && cat /tmp/counter.txt && echo "SRC_""READY"\n' >&3

if ! wait_marker "$OUT_SRC" "SRC_READY" "$SRC_PID" 45; then
  echo "FAIL [A1]: timed out waiting for SRC_READY"; cat "$OUT_SRC"; cat "$LOG_SRC"
  kill -9 "$SRC_PID" 2>/dev/null || true; wait "$SRC_PID" 2>/dev/null || true; exit 1
fi

echo "=== [A2] Pausing source VM & creating snapshot ==="
HTTP=$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_SRC" -X PATCH http://localhost/vm -H 'Content-Type: application/json' -d '{"state":"Paused"}')
echo "PATCH /vm Paused -> HTTP $HTTP $(cat /tmp/r)"
[ "$HTTP" = "204" ]

HTTP=$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_SRC" -X PUT http://localhost/snapshot/create -H 'Content-Type: application/json' -d '{"snapshot_type":"Full","snapshot_path":"/work/snaps/vm1.snap","mem_file_path":"/work/snaps/vm1.mem"}')
echo "PUT /snapshot/create -> HTTP $HTTP $(cat /tmp/r)"
if [ "$HTTP" != "204" ]; then
  echo "--- src vmm log ---"; cat "$LOG_SRC"
  exec 3>&-; kill -9 "$SRC_PID" 2>/dev/null || true; wait "$SRC_PID" 2>/dev/null || true; exit 1
fi

ls -lh /work/snaps/vm1.snap /work/snaps/vm1.mem
MEM_SHA_BEFORE=$(sha256sum /work/snaps/vm1.mem | awk '{print $1}')
echo "vm1.mem sha256 BEFORE restore: $MEM_SHA_BEFORE"

check_io "$OUT_SRC" "$LOG_SRC"
grep -E "Paused block queue|saved queues" "$LOG_SRC" || true

echo "=== [A3] Destroying source Firecracker process completely ==="
exec 3>&-
kill -9 "$SRC_PID" 2>/dev/null || true
wait "$SRC_PID" 2>/dev/null || true
rm -f "$SOCK_SRC" "$FIFO_SRC"

# Prepare independent rootfs copies for restore #1 and restore #2
cp /work/snap-rootfs.ext4 /work/snap-rootfs-r1.ext4
cp /work/snap-rootfs.ext4 /work/snap-rootfs-r2.ext4

# =====================================================================
# Restore #1: Fresh Firecracker, MAP_PRIVATE CoW load with resume_vm=true
# =====================================================================
SOCK_R1=/tmp/fc_r1.socket
LOG_R1=/tmp/fc_r1.log
OUT_R1=/tmp/guest_r1.out
FIFO_R1=/tmp/in_r1.fifo
rm -f "$SOCK_R1" "$LOG_R1" "$OUT_R1" "$FIFO_R1"
mkfifo "$FIFO_R1"
: > "$LOG_R1"

echo "=== [A4] Restoring VM #1 from snapshot (MAP_PRIVATE CoW, resume_vm=true) ==="
/work/firecracker --api-sock "$SOCK_R1" --log-path "$LOG_R1" --level Info < "$FIFO_R1" > "$OUT_R1" 2>&1 &
R1_PID=$!
exec 3>"$FIFO_R1"
wait_sock "$SOCK_R1" "$R1_PID" "$OUT_R1" "$LOG_R1"

HTTP=$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_R1" -X PUT http://localhost/snapshot/load -H 'Content-Type: application/json' -d '{"snapshot_path":"/work/snaps/vm1.snap","mem_backend":{"backend_path":"/work/snaps/vm1.mem","backend_type":"File"},"resume_vm":true,"drive_overrides":[{"drive_id":"rootfs","path_on_host":"/work/snap-rootfs-r1.ext4"}]}')
echo "PUT /snapshot/load (R1) -> HTTP $HTTP $(cat /tmp/r)"
if [ "$HTTP" != "204" ]; then
  echo "--- R1 out ---"; cat "$OUT_R1"
  echo "--- R1 log ---"; cat "$LOG_R1"
  exec 3>&-; kill -9 "$R1_PID" 2>/dev/null || true; wait "$R1_PID" 2>/dev/null || true; exit 1
fi
sleep 1

# Interact directly with the resumed live shell (NO reboot!)
printf '\n' >&3
printf 'echo "R1_SECRET=$(cat /tmp/ram_secret.txt)"\n' >&3
printf 'C1=$(cat /tmp/counter.txt); sleep 2; C2=$(cat /tmp/counter.txt); echo "R1_COUNTERS=${C1}_${C2}"\n' >&3
# Trigger MAP_PRIVATE CoW page faults in RAM
printf 'dd if=/dev/urandom of=/tmp/cow_dirty.bin bs=1024 count=1024 2>/dev/null && echo "R1_COW_WRITTEN=$(wc -c < /tmp/cow_dirty.bin)"\n' >&3
# Verify virtio-blk + virtio-net still work after restore
printf 'echo "POST_RESTORE_DISK_OK" > /root/post_restore.txt && sync && echo "R1_DISK=$(cat /root/post_restore.txt)"\n' >&3
printf 'ping -c 2 172.16.0.1\n' >&3
printf 'echo "R1_""NET_READY"\n' >&3

if ! wait_marker "$OUT_R1" "R1_NET_READY" "$R1_PID" 45; then
  echo "FAIL [A4]: timed out waiting for R1_NET_READY"
  echo "--- R1 guest out ---"; cat "$OUT_R1"
  echo "--- R1 vmm log ---"; cat "$LOG_R1"
  exec 3>&-; kill -9 "$R1_PID" 2>/dev/null || true; wait "$R1_PID" 2>/dev/null || true; exit 1
fi

echo "=== [Host -> R1 Restored Guest] ICMP ping 172.16.0.2 ==="
if ! ping -c 2 -W 5 172.16.0.2 > /tmp/host-ping.log; then
  cat /tmp/host-ping.log
  exit 1
fi
cat /tmp/host-ping.log
grep -q "^2 packets transmitted, 2 packets received, 0% packet loss" /tmp/host-ping.log

printf 'cat /proc/interrupts\n' >&3
printf '/hello\n' >&3
printf 'sync && poweroff\n' >&3

wait_exit_ok "restore1" "$R1_PID" "$OUT_R1" "$LOG_R1"
echo "--- [restore1] Guest Serial Output ---"
cat "$OUT_R1"
echo "--- [restore1] End ---"

grep -q "^R1_SECRET=RISCV-SNAPSHOT-SECRET-2026" "$OUT_R1"
grep -q "^R1_COW_WRITTEN=1048576" "$OUT_R1"
grep -q "^R1_DISK=POST_RESTORE_DISK_OK" "$OUT_R1"
grep -q "^2 packets transmitted, 2 packets received, 0% packet loss" "$OUT_R1"
grep -q "Hello from RISC-V MicroVM!" "$OUT_R1"
R1_PAIR=$(grep "^R1_COUNTERS=" "$OUT_R1" | tail -n 1 | cut -d= -f2 | tr -d "\r")
C1=$(echo "$R1_PAIR" | cut -d_ -f1)
C2=$(echo "$R1_PAIR" | cut -d_ -f2)
echo "R1 counter progression: C1=$C1 -> C2=$C2"
[ "$C1" -ge 101 ]
[ "$C2" -gt "$C1" ]

MEM_SHA_AFTER1=$(sha256sum /work/snaps/vm1.mem | awk '{print $1}')
echo "vm1.mem sha256 AFTER R1 CoW write: $MEM_SHA_AFTER1"
[ "$MEM_SHA_AFTER1" = "$MEM_SHA_BEFORE" ]
echo "=== [A4] Restore #1 + MAP_PRIVATE CoW + Blk + Net VERIFIED OK! ==="

# =====================================================================
# Restore #2: Deferred resume (resume_vm=false -> sleep 2s -> PATCH Resumed)
#             + CoW isolation check (/tmp/cow_dirty.bin must NOT exist!)
# =====================================================================
SOCK_R2=/tmp/fc_r2.socket
LOG_R2=/tmp/fc_r2.log
OUT_R2=/tmp/guest_r2.out
FIFO_R2=/tmp/in_r2.fifo
rm -f "$SOCK_R2" "$LOG_R2" "$OUT_R2" "$FIFO_R2"
mkfifo "$FIFO_R2"
: > "$LOG_R2"

echo "=== [A5] Restoring VM #2 from same snapshot (resume_vm=false -> deferred PATCH Resumed) ==="
/work/firecracker --api-sock "$SOCK_R2" --log-path "$LOG_R2" --level Info < "$FIFO_R2" > "$OUT_R2" 2>&1 &
R2_PID=$!
exec 3>"$FIFO_R2"
wait_sock "$SOCK_R2" "$R2_PID" "$OUT_R2" "$LOG_R2"

HTTP=$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_R2" -X PUT http://localhost/snapshot/load -H 'Content-Type: application/json' -d '{"snapshot_path":"/work/snaps/vm1.snap","mem_backend":{"backend_path":"/work/snaps/vm1.mem","backend_type":"File"},"resume_vm":false,"drive_overrides":[{"drive_id":"rootfs","path_on_host":"/work/snap-rootfs-r2.ext4"}]}')
echo "PUT /snapshot/load (R2 paused) -> HTTP $HTTP $(cat /tmp/r)"
[ "$HTTP" = "204" ]

sleep 2
HTTP=$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_R2" -X PATCH http://localhost/vm -H 'Content-Type: application/json' -d '{"state":"Resumed"}')
echo "PATCH /vm Resumed (R2 deferred clock) -> HTTP $HTTP $(cat /tmp/r)"
[ "$HTTP" = "204" ]
sleep 1

printf '\n' >&3
printf 'echo "R2_SECRET=$(cat /tmp/ram_secret.txt)"\n' >&3
printf 'if [ ! -e /tmp/cow_dirty.bin ]; then echo "R2_COW_ISOLATED=YES"; else echo "R2_COW_ISOLATED=NO"; fi\n' >&3
printf 'C1=$(cat /tmp/counter.txt); sleep 2; C2=$(cat /tmp/counter.txt); echo "R2_COUNTERS=${C1}_${C2}"\n' >&3
printf 'sync && poweroff\n' >&3

wait_exit_ok "restore2" "$R2_PID" "$OUT_R2" "$LOG_R2"
echo "--- [restore2] Guest Serial Output ---"
cat "$OUT_R2"
echo "--- [restore2] End ---"

grep -q "^R2_SECRET=RISCV-SNAPSHOT-SECRET-2026" "$OUT_R2"
grep -q "^R2_COW_ISOLATED=YES" "$OUT_R2"
R2_PAIR=$(grep "^R2_COUNTERS=" "$OUT_R2" | tail -n 1 | cut -d= -f2 | tr -d "\r")
R2_C1=$(echo "$R2_PAIR" | cut -d_ -f1)
R2_C2=$(echo "$R2_PAIR" | cut -d_ -f2)
echo "R2 deferred-resume counter: C1=$R2_C1 -> C2=$R2_C2"
[ "$R2_C1" -ge 101 ]
[ "$R2_C2" -gt "$R2_C1" ]

MEM_SHA_AFTER2=$(sha256sum /work/snaps/vm1.mem | awk '{print $1}')
[ "$MEM_SHA_AFTER2" = "$MEM_SHA_BEFORE" ]
echo "=== [A5] Restore #2 (Deferred Clock + CoW Isolation) VERIFIED OK! ==="

# Reclaim space before 4-vCPU SMP snapshot
rm -f /work/snaps/vm1.snap /work/snaps/vm1.mem /work/snap-rootfs-r1.ext4 /work/snap-rootfs-r2.ext4

# =====================================================================
# SCENARIO B: 4-vCPU SMP Snapshot -> Destroy -> Restore
# =====================================================================
SOCK_S4=/tmp/fc_s4.socket
LOG_S4=/tmp/fc_s4.log
OUT_S4=/tmp/guest_s4.out
FIFO_S4=/tmp/in_s4.fifo
rm -f "$SOCK_S4" "$LOG_S4" "$OUT_S4" "$FIFO_S4"
mkfifo "$FIFO_S4"
: > "$LOG_S4"

echo "=== [B1] Booting source 4-vCPU SMP MicroVM ==="
/work/firecracker --api-sock "$SOCK_S4" --log-path "$LOG_S4" --level Info < "$FIFO_S4" > "$OUT_S4" 2>&1 &
S4_PID=$!
exec 3>"$FIFO_S4"
wait_sock "$SOCK_S4" "$S4_PID" "$OUT_S4" "$LOG_S4"

[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_S4" -X PUT http://localhost/machine-config -H 'Content-Type: application/json' -d '{"vcpu_count":4,"mem_size_mib":128}')" = "204" ]
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_S4" -X PUT http://localhost/boot-source -H 'Content-Type: application/json' -d '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}')" = "204" ]
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_S4" -X PUT http://localhost/drives/rootfs -H 'Content-Type: application/json' -d '{"drive_id":"rootfs","path_on_host":"/work/snap-smp4-rootfs.ext4","is_root_device":true,"is_read_only":false}')" = "204" ]
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_S4" -X PUT http://localhost/actions -H 'Content-Type: application/json' -d '{"action_type":"InstanceStart"}')" = "204" ]

if ! wait_marker "$OUT_S4" "RISC-V MicroVM Guest booted" "$S4_PID" 45; then
  echo "FAIL [B1]: 4-vCPU source VM did not boot"; cat "$OUT_S4"; cat "$LOG_S4"
  exec 3>&-; kill -9 "$S4_PID" 2>/dev/null || true; wait "$S4_PID" 2>/dev/null || true; exit 1
fi
sleep 1

# Commit a disk payload and hold a RAM reference before freezing the VM.
cat <<'GUEST' >&3
dd if=/dev/urandom of=/tmp/reference bs=4096 count=16 2>/dev/null && dd if=/tmp/reference of=/root/persist4 bs=4096 conv=fsync 2>/dev/null && sync && echo "SMP4-RAM-STATE-OK" > /tmp/smp_ram.txt && echo "SMP4_""READY"
GUEST
if ! wait_marker "$OUT_S4" "SMP4_READY" "$S4_PID" 30; then
  echo "FAIL [B1]: timed out waiting for SMP4_READY"; cat "$OUT_S4"; cat "$LOG_S4"
  exec 3>&-; kill -9 "$S4_PID" 2>/dev/null || true; wait "$S4_PID" 2>/dev/null || true; exit 1
fi
if [ -f /work/snapshot-io.sh ]; then
  cat /work/snapshot-io.sh >&3
  wait_marker "$OUT_S4" "WRITER_ACTIVE" "$S4_PID" 30
  echo "SMP4 writer started before pause"
fi

echo "=== [B2] Pausing 4-vCPU VM & creating SMP snapshot ==="
[ "$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_S4" -X PATCH http://localhost/vm -H 'Content-Type: application/json' -d '{"state":"Paused"}')" = "204" ]
HTTP=$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_S4" -X PUT http://localhost/snapshot/create -H 'Content-Type: application/json' -d '{"snapshot_type":"Full","snapshot_path":"/work/snaps/smp4.snap","mem_file_path":"/work/snaps/smp4.mem"}')
echo "PUT /snapshot/create (SMP4) -> HTTP $HTTP $(cat /tmp/r)"
[ "$HTTP" = "204" ]
ls -lh /work/snaps/smp4.snap /work/snaps/smp4.mem
check_io "$OUT_S4" "$LOG_S4"
grep -E "Paused block queue|saved queues" "$LOG_S4" || true
SMP_MEM_SHA=$(sha256sum /work/snaps/smp4.mem | awk '{print $1}')

exec 3>&-
kill -9 "$S4_PID" 2>/dev/null || true
wait "$S4_PID" 2>/dev/null || true
rm -f "$SOCK_S4" "$FIFO_S4"

# Keep the checkpoint disk immutable while the new VM writes to its copy.
SMP_DISK_SHA=$(sha256sum /work/snap-smp4-rootfs.ext4 | awk '{print $1}')
cp /work/snap-smp4-rootfs.ext4 /work/smp4-restore.ext4
SOCK_S4R=/tmp/fc_s4r.socket
LOG_S4R=/tmp/fc_s4r.log
OUT_S4R=/tmp/guest_s4r.out
FIFO_S4R=/tmp/in_s4r.fifo
rm -f "$SOCK_S4R" "$LOG_S4R" "$OUT_S4R" "$FIFO_S4R"
mkfifo "$FIFO_S4R"
: > "$LOG_S4R"

echo "=== [B3] Restoring 4-vCPU SMP VM from snapshot ==="
/work/firecracker --api-sock "$SOCK_S4R" --log-path "$LOG_S4R" --level Info < "$FIFO_S4R" > "$OUT_S4R" 2>&1 &
S4R_PID=$!
exec 3>"$FIFO_S4R"
wait_sock "$SOCK_S4R" "$S4R_PID" "$OUT_S4R" "$LOG_S4R"

HTTP=$(curl -sS -o /tmp/r -w '%{http_code}' --unix-socket "$SOCK_S4R" -X PUT http://localhost/snapshot/load -H 'Content-Type: application/json' -d '{"snapshot_path":"/work/snaps/smp4.snap","mem_backend":{"backend_path":"/work/snaps/smp4.mem","backend_type":"File"},"resume_vm":true,"drive_overrides":[{"drive_id":"rootfs","path_on_host":"/work/smp4-restore.ext4"}]}')
echo "PUT /snapshot/load (SMP4) -> HTTP $HTTP $(cat /tmp/r)"
if [ "$HTTP" != "204" ]; then
  echo "--- S4R out ---"; cat "$OUT_S4R"
  echo "--- S4R log ---"; cat "$LOG_S4R"
  exec 3>&-; kill -9 "$S4R_PID" 2>/dev/null || true; wait "$S4R_PID" 2>/dev/null || true; exit 1
fi
sleep 1

printf '\n' >&3
printf 'echo "SMP4_RESTORED_RAM=$(cat /tmp/smp_ram.txt)"\n' >&3
printf 'echo "SMP4_RESTORED_NPROC=$(nproc)"\n' >&3
if [ -f /work/snapshot-io.sh ]; then
  cat <<'GUEST' >&3
touch /tmp/stop-writer && wait "$writer" && echo 3 > /proc/sys/vm/drop_caches && cmp /tmp/reference /root/writer.bin && echo "WRITER_""VERIFIED"
GUEST
fi
printf 'for c in 0 1 2 3; do (taskset -c $c echo "CPU_${c}_ALIVE") & done; wait\n' >&3
cat <<'GUEST' >&3
cat /proc/interrupts
sync && echo 3 > /proc/sys/vm/drop_caches && cmp /tmp/reference /root/persist4 && echo "DISK_BEFORE_""OK"
dd if=/dev/urandom of=/tmp/newdata bs=4096 count=64 2>/dev/null && dd if=/tmp/newdata of=/root/persist4 bs=4096 conv=fsync 2>/dev/null && sync && echo 3 > /proc/sys/vm/drop_caches && cmp /tmp/newdata /root/persist4 && echo "DISK_AFTER_""OK"
sync && echo "SMP4_SYNC_""DONE" && poweroff
GUEST

wait_exit_ok "smp4_restore" "$S4R_PID" "$OUT_S4R" "$LOG_S4R"
echo "--- [smp4_restore] Guest Serial Output ---"
cat "$OUT_S4R"
echo "--- [smp4_restore] End ---"

grep -q "^SMP4_RESTORED_RAM=SMP4-RAM-STATE-OK" "$OUT_S4R"
grep -q "^DISK_BEFORE_OK" "$OUT_S4R"
grep -q "^DISK_AFTER_OK" "$OUT_S4R"
grep -q "^SMP4_SYNC_DONE" "$OUT_S4R"
if [ -f /work/snapshot-io.sh ]; then
  grep -q "^WRITER_VERIFIED" "$OUT_S4R"
fi
grep -q "^SMP4_RESTORED_NPROC=4" "$OUT_S4R"
grep -q "^CPU_0_ALIVE" "$OUT_S4R"
grep -q "^CPU_1_ALIVE" "$OUT_S4R"
grep -q "^CPU_2_ALIVE" "$OUT_S4R"
grep -q "^CPU_3_ALIVE" "$OUT_S4R"
[ "$(sha256sum /work/snaps/smp4.mem | awk '{print $1}')" = "$SMP_MEM_SHA" ]
[ "$(sha256sum /work/snap-smp4-rootfs.ext4 | awk '{print $1}')" = "$SMP_DISK_SHA" ]
echo "SMP4 snapshot RAM and original disk hashes unchanged"

echo "=== PHASE 7 PASS: Full RISC-V MicroVM Snapshot & MAP_PRIVATE CoW Restore (1-vCPU + Deferred Resume + 4-vCPU SMP) Verified! ==="
