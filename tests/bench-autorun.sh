#!/bin/sh
set -eu

echo "=== Phase 8 Performance Benchmark Suite (RISC-V KVM Host: $(uname -r), $(uname -m), $(nproc) CPUs) ==="

now_ms() {
  awk '{printf "%d\n", $1 * 1000}' /proc/uptime
}

tunctl -t tap0
ip addr add 172.16.0.1/24 dev tap0
ip link set tap0 up

mkdir -p /work/bench /tmp/www
dd if=/dev/urandom of=/tmp/www/4m.bin bs=1M count=4 2>/dev/null
httpd -f -p 172.16.0.1:8080 -h /tmp/www &
HTTPD_PID=$!
trap 'kill "$HTTPD_PID" 2>/dev/null || true' EXIT

cp /work/guest-rootfs.ext4 /work/bench/rootfs.ext4
dd if=/dev/zero of=/work/bench/raw16m.img bs=1M count=16 2>/dev/null

# ---------------------------------------------------------------------
# 1. Cold Boot Latency & RSS Footprint (1-vCPU x3, 4-vCPU x3)
# ---------------------------------------------------------------------
bench_boot() {
  LABEL="$1"
  VCPUS="$2"
  MEM_MIB="$3"
  RUN="$4"

  SOCK="/tmp/fc_b_${LABEL}_${RUN}.sock"
  LOG="/tmp/fc_b_${LABEL}_${RUN}.log"
  OUT="/tmp/guest_b_${LABEL}_${RUN}.out"
  FIFO="/tmp/in_b_${LABEL}_${RUN}.fifo"
  rm -f "$SOCK" "$LOG" "$OUT" "$FIFO"
  mkfifo "$FIFO"
  : > "$LOG"

  /work/firecracker --api-sock "$SOCK" --log-path "$LOG" --level Info < "$FIFO" > "$OUT" 2>&1 &
  PID=$!
  exec 3>"$FIFO"

  i=0; while [ ! -S "$SOCK" ] && [ "$i" -lt 20 ]; do sleep 1; i=$((i + 1)); done

  curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/machine-config -H 'Content-Type: application/json' \
    -d "{\"vcpu_count\":${VCPUS},\"mem_size_mib\":${MEM_MIB}}"
  curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/boot-source -H 'Content-Type: application/json' \
    -d '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}'
  curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/drives/rootfs -H 'Content-Type: application/json' \
    -d '{"drive_id":"rootfs","path_on_host":"/work/bench/rootfs.ext4","is_root_device":true,"is_read_only":true}'

  T0=$(now_ms)
  curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/actions -H 'Content-Type: application/json' \
    -d '{"action_type":"InstanceStart"}'

  while ! grep -q "RISC-V MicroVM Guest booted" "$OUT" 2>/dev/null; do
    usleep 20000 2>/dev/null || sleep 1
  done
  T1=$(now_ms)
  WALL_MS=$((T1 - T0))

  KERNEL_INIT_S=$(grep "Run /sbin/init as init process" "$OUT" | sed -n 's/.*\[[ ]*\([0-9.]*\)\].*/\1/p' | head -n 1)
  RSS_KB=$(awk '/^VmRSS:/ {print $2}' "/proc/${PID}/status")
  HWM_KB=$(awk '/^VmHWM:/ {print $2}' "/proc/${PID}/status")

  printf 'poweroff -f\n' >&3
  wait "$PID"
  exec 3>&-

  echo "BENCH_BOOT label=${LABEL} run=${RUN} vcpus=${VCPUS} mem_mib=${MEM_MIB} wall_ms=${WALL_MS} kernel_init_s=${KERNEL_INIT_S} rss_kb=${RSS_KB} hwm_kb=${HWM_KB}"
}

echo "--- Benchmark 1: Cold Boot Latency & VMM Memory RSS ---"
for r in 1 2 3; do bench_boot "1vcpu" 1 128 "$r"; done
for r in 1 2 3; do bench_boot "4vcpu" 4 256 "$r"; done

# ---------------------------------------------------------------------
# 2. Virtio-Block Throughput & Virtio-Net Latency/Throughput
# ---------------------------------------------------------------------
echo "--- Benchmark 2: Virtio-Block Throughput & Virtio-Net Latency/Throughput ---"
SOCK=/tmp/fc_io.sock
LOG=/tmp/fc_io.log
OUT=/tmp/guest_io.out
FIFO=/tmp/in_io.fifo
rm -f "$SOCK" "$LOG" "$OUT" "$FIFO"
mkfifo "$FIFO"
: > "$LOG"

/work/firecracker --api-sock "$SOCK" --log-path "$LOG" --level Info < "$FIFO" > "$OUT" 2>&1 &
PID=$!
exec 3>"$FIFO"
i=0; while [ ! -S "$SOCK" ] && [ "$i" -lt 20 ]; do sleep 1; i=$((i + 1)); done

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/machine-config -H 'Content-Type: application/json' -d '{"vcpu_count":1,"mem_size_mib":128}'
curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/boot-source -H 'Content-Type: application/json' -d '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}'
curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/drives/rootfs -H 'Content-Type: application/json' -d '{"drive_id":"rootfs","path_on_host":"/work/bench/rootfs.ext4","is_root_device":true,"is_read_only":false}'
curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/drives/data -H 'Content-Type: application/json' -d '{"drive_id":"data","path_on_host":"/work/bench/raw16m.img","is_root_device":false,"is_read_only":false}'
curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/network-interfaces/eth0 -H 'Content-Type: application/json' -d '{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:ac:10:00:02"}'
curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/actions -H 'Content-Type: application/json' -d '{"action_type":"InstanceStart"}'

while ! grep -q "RISC-V MicroVM Guest booted" "$OUT" 2>/dev/null; do sleep 1; done
sleep 1

cat <<'GBENCH' >&3
cat <<'EOS' > /tmp/io.sh
#!/bin/sh
now_ms() { awk '{printf "%d", $1 * 1000}' /proc/uptime; }
T0=$(now_ms); dd if=/dev/zero of=/dev/vdb bs=65536 count=128 conv=fsync 2>/dev/null; T1=$(now_ms)
echo "BENCH_BLK_WRITE_8M_MS=$((T1 - T0))"
echo 3 > /proc/sys/vm/drop_caches
T0=$(now_ms); dd if=/dev/vdb of=/dev/null bs=65536 count=128 2>/dev/null; T1=$(now_ms)
echo "BENCH_BLK_READ_8M_MS=$((T1 - T0))"
ip link set eth0 up && ip addr add 172.16.0.2/24 dev eth0
ping -c 5 172.16.0.1
T0=$(now_ms); wget -q -O /dev/null http://172.16.0.1:8080/4m.bin; T1=$(now_ms)
echo "BENCH_NET_TCP_4M_MS=$((T1 - T0))"
echo "IO_BENCH_""DONE"
EOS
sh /tmp/io.sh
GBENCH

i=0; while ! grep -q "^IO_BENCH_DONE" "$OUT" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done

echo "--- Host -> Guest 5-packet ICMP RTT ---"
ping -c 5 172.16.0.2

# ---------------------------------------------------------------------
# 3. Snapshot Create & MAP_PRIVATE CoW Restore Latency
# ---------------------------------------------------------------------
echo "--- Benchmark 3: Snapshot Create & MAP_PRIVATE CoW Restore Latency ---"
T_P0=$(now_ms)
curl -fsS --unix-socket "$SOCK" -X PATCH http://localhost/vm -H 'Content-Type: application/json' -d '{"state":"Paused"}'
T_P1=$(now_ms)

T_S0=$(now_ms)
curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/snapshot/create -H 'Content-Type: application/json' \
  -d '{"snapshot_type":"Full","snapshot_path":"/work/bench/vm.snap","mem_file_path":"/work/bench/vm.mem"}'
T_S1=$(now_ms)

echo "BENCH_SNAP_PAUSE_MS=$((T_P1 - T_P0)) BENCH_SNAP_CREATE_MS=$((T_S1 - T_S0))"
grep -E "pause vm|create snapshot" "$LOG" || true
grep -E "^BENCH_|round-trip" "$OUT" || true

exec 3>&-
kill -9 "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true

for r in 1 2 3; do
  SOCK_R="/tmp/fc_r_${r}.sock"
  LOG_R="/tmp/fc_r_${r}.log"
  OUT_R="/tmp/guest_r_${r}.out"
  FIFO_R="/tmp/in_r_${r}.fifo"
  rm -f "$SOCK_R" "$LOG_R" "$OUT_R" "$FIFO_R"
  mkfifo "$FIFO_R"
  : > "$LOG_R"

  /work/firecracker --api-sock "$SOCK_R" --log-path "$LOG_R" --level Info < "$FIFO_R" > "$OUT_R" 2>&1 &
  RPID=$!
  exec 3>"$FIFO_R"
  i=0; while [ ! -S "$SOCK_R" ] && [ "$i" -lt 20 ]; do sleep 1; i=$((i + 1)); done

  T_L0=$(now_ms)
  curl -fsS --unix-socket "$SOCK_R" -X PUT http://localhost/snapshot/load -H 'Content-Type: application/json' \
    -d '{"snapshot_path":"/work/bench/vm.snap","mem_backend":{"backend_path":"/work/bench/vm.mem","backend_type":"File"},"resume_vm":true}'
  T_L1=$(now_ms)

  printf 'echo "RESUMED_""ACK"\n' >&3
  while ! grep -q "^RESUMED_ACK" "$OUT_R" 2>/dev/null; do
    usleep 10000 2>/dev/null || sleep 1
  done
  T_L2=$(now_ms)
  R_RSS_KB=$(awk '/^VmRSS:/ {print $2}' "/proc/${RPID}/status")

  echo "BENCH_RESTORE run=${r} api_load_ms=$((T_L1 - T_L0)) load_to_shell_ms=$((T_L2 - T_L0)) rss_kb=${R_RSS_KB}"
  grep "load snapshot" "$LOG_R" || true

  exec 3>&-
  kill -9 "$RPID" 2>/dev/null || true
  wait "$RPID" 2>/dev/null || true
done

echo "=== BENCHMARK SUITE COMPLETE ==="
