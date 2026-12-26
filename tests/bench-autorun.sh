#!/bin/sh
set -eu

echo "=== RISC-V KVM benchmark: $(uname -r), $(uname -m), $(nproc) CPUs ==="
now_ms() {
  awk '{printf "%.0f\n", $1 * 1000}' /proc/uptime
}

cleanup() {
  rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ]; then
    for f in /tmp/bench.log /tmp/guest.out; do [ ! -f "$f" ] || tail -n 60 "$f"; done
  fi
  if [ -n "${PID:-}" ]; then kill -9 "$PID" 2>/dev/null || true; fi
  if [ -n "${HTTPD_PID:-}" ]; then kill "$HTTPD_PID" 2>/dev/null || true; fi
  exit "$rc"
}
trap cleanup EXIT

SOCK=/tmp/bench.sock
LOG=/tmp/bench.log
OUT=/tmp/guest.out
FIFO=/tmp/guest.in
mkdir -p /work/bench

start_vmm() {
  rm -f "$SOCK" "$LOG" "$OUT" "$FIFO"
  mkfifo "$FIFO"
  : > "$LOG"
  /work/firecracker --api-sock "$SOCK" --log-path "$LOG" --level Info < "$FIFO" > "$OUT" 2>&1 &
  PID=$!
  exec 3>"$FIFO"
  i=0
  while [ ! -S "$SOCK" ]; do
    kill -0 "$PID" && [ "$i" -lt 200 ] || return 1
    usleep 100000
    i=$((i + 1))
  done
}

api() {
  curl -fsS --max-time 60 --unix-socket "$SOCK" -X "$1" "http://localhost/$2" \
    -H 'Content-Type: application/json' -d "$3"
}

await_output() {
  until_ms=$(($(now_ms) + 60000))
  while ! grep -q "$1" "$OUT"; do
    if ! kill -0 "$PID" 2>/dev/null || grep -q '^IO_BENCH_FAILED' "$OUT" || [ "$(now_ms)" -ge "$until_ms" ]; then
      echo "FAIL: Guest failed or timed out waiting for $1"
      exit 1
    fi
    usleep 20000
  done
}

shell_ready() {
  # The split string prevents matching the serial command echo.
  printf 'echo "SHELL_""READY"\n' >&3
  await_output '^SHELL_READY'
  END_MS=$(now_ms)
  RSS_KB=$(awk '/^VmRSS:/ {print $2}' "/proc/$PID/status")
  [ "$RSS_KB" -gt 0 ]
}

stop_guest() {
  printf 'poweroff -f\n' >&3
  wait "$PID"
  PID=
  exec 3>&-
  if grep -iE 'I/O error|not a head!|Failed to parse available descriptor chain|Kernel panic' "$OUT" "$LOG"; then
    exit 1
  fi
}

# A fresh boot and its restore share CPU, RAM, read-only rootfs, cache
# preparation, polling interval and shell command. I/O runs in a separate VM.
boot_trial() {
  ncpu=$1
  ram=$2
  trial=$3
  cat /work/guest-Image /work/guest-rootfs.ext4 > /dev/null
  start_vmm
  api PUT machine-config "{\"vcpu_count\":$ncpu,\"mem_size_mib\":$ram}"
  api PUT boot-source '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}'
  api PUT drives/rootfs '{"drive_id":"rootfs","path_on_host":"/work/guest-rootfs.ext4","is_root_device":true,"is_read_only":true}'
  t0=$(now_ms)
  api PUT actions '{"action_type":"InstanceStart"}'
  await_output 'RISC-V MicroVM Guest booted'
  shell_ready
  echo "BENCH_BOOT run=$trial vcpus=$ncpu mem_mib=$ram wall_ms=$((END_MS - t0)) rss_kb=$RSS_KB"
  if [ "$ncpu" -ne 1 ]; then
    stop_guest
    return
  fi

  rm -f /work/bench/vm.snap /work/bench/vm.mem
  t0=$(now_ms)
  api PATCH vm '{"state":"Paused"}'
  t1=$(now_ms)
  api PUT snapshot/create '{"snapshot_type":"Full","snapshot_path":"/work/bench/vm.snap","mem_file_path":"/work/bench/vm.mem","sync_snapshot_files":true}'
  t2=$(now_ms)
  echo "BENCH_SNAPSHOT run=$trial pause_ms=$((t1 - t0)) create_ms=$((t2 - t1))"
  kill -9 "$PID"
  wait "$PID" 2>/dev/null || true
  PID=
  exec 3>&-

  cat /work/bench/vm.snap /work/bench/vm.mem /work/guest-rootfs.ext4 > /dev/null
  start_vmm
  t0=$(now_ms)
  api PUT snapshot/load '{"snapshot_path":"/work/bench/vm.snap","mem_backend":{"backend_path":"/work/bench/vm.mem","backend_type":"File"},"resume_vm":true}'
  t1=$(now_ms)
  shell_ready
  echo "BENCH_RESTORE run=$trial vcpus=$ncpu mem_mib=$ram api_load_ms=$((t1 - t0)) wall_ms=$((END_MS - t0)) rss_kb=$RSS_KB"
  stop_guest
}

echo "BENCH_CONFIG endpoint=shell_ack cache=host_preread root=ro network=none poll_ms=20 runs=3"
for r in 1 2 3; do boot_trial 1 128 "$r"; done
for r in 1 2 3; do boot_trial 4 256 "$r"; done

echo "--- Independent block and network checks ---"
tunctl -t tap0
ip addr add 172.16.0.1/24 dev tap0
ip link set tap0 up
mkdir -p /tmp/www
dd if=/dev/urandom of=/tmp/www/4m.bin bs=1M count=4 2>/dev/null
EXPECTED=$(sha256sum /tmp/www/4m.bin | awk '{print $1}')
httpd -f -p 172.16.0.1:8080 -h /tmp/www &
HTTPD_PID=$!
cp /work/guest-rootfs.ext4 /work/bench/rootfs.ext4
dd if=/dev/zero of=/work/bench/raw16m.img bs=1M count=16 2>/dev/null
start_vmm
api PUT machine-config '{"vcpu_count":1,"mem_size_mib":128}'
api PUT boot-source '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}'
api PUT drives/rootfs '{"drive_id":"rootfs","path_on_host":"/work/bench/rootfs.ext4","is_root_device":true,"is_read_only":false}'
api PUT drives/data '{"drive_id":"data","path_on_host":"/work/bench/raw16m.img","is_root_device":false,"is_read_only":false}'
api PUT network-interfaces/eth0 '{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:ac:10:00:02"}'
api PUT actions '{"action_type":"InstanceStart"}'
await_output 'RISC-V MicroVM Guest booted'
shell_ready
cat <<'GBENCH' >&3
cat <<'EOS' > /tmp/io.sh
#!/bin/sh
set -eu
now_ms() { awk '{printf "%.0f", $1 * 1000}' /proc/uptime; }
dd if=/dev/urandom of=/tmp/ref bs=65536 count=128 2>/dev/null
T0=$(now_ms)
dd if=/tmp/ref of=/dev/vdb bs=65536 count=128 conv=fsync 2>/dev/null
T1=$(now_ms)
echo "BENCH_BLK_WRITE_8M_MS=$((T1 - T0))"
echo 3 > /proc/sys/vm/drop_caches
T0=$(now_ms)
dd if=/dev/vdb of=/tmp/readback bs=65536 count=128 2>/dev/null
T1=$(now_ms)
cmp /tmp/ref /tmp/readback
echo "BENCH_BLK_READ_8M_MS=$((T1 - T0))"
ip link set eth0 up
ip addr add 172.16.0.2/24 dev eth0
ping -c 5 172.16.0.1
T0=$(now_ms)
wget -T 15 -q -O /tmp/download http://172.16.0.1:8080/4m.bin
T1=$(now_ms)
echo "BENCH_NET_TCP_4M_MS=$((T1 - T0))"
echo "DOWNLOAD_SHA=$(sha256sum /tmp/download | cut -d ' ' -f1)"
echo "IO_BENCH_""DONE"
EOS
sh /tmp/io.sh || echo "IO_BENCH_""FAILED"
GBENCH
await_output '^IO_BENCH_DONE'
grep -q "^DOWNLOAD_SHA=$EXPECTED" "$OUT"
for metric in BLK_WRITE_8M BLK_READ_8M NET_TCP_4M; do
  grep -Eq "^BENCH_${metric}_MS=[1-9][0-9]*[[:space:]]*$" "$OUT"
done
grep -q '^5 packets transmitted, 5 packets received, 0% packet loss' "$OUT"
ping -c 5 172.16.0.2 > /tmp/host-ping.log
grep -q '^5 packets transmitted, 5 packets received, 0% packet loss' /tmp/host-ping.log
cat /tmp/host-ping.log
grep -E "^BENCH_|^DOWNLOAD_SHA|round-trip" "$OUT"
stop_guest
echo "=== BENCHMARK SUITE COMPLETE ==="
