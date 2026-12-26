#!/bin/sh
set -eu

echo "=== Phase 6 Acceptance Test: Multi-core SMP Virtualization (4-vCPU + 3-vCPU + SBI HSM + IPI + Parallel Workload + Virtio) ==="

# Setup TAP tap0 on Host for 4-vCPU SMP + Virtio-net test
tunctl -t tap0
ip addr add 172.16.0.1/24 dev tap0
ip link set tap0 up

cp /work/guest-rootfs.ext4 /work/vm-smp4-rootfs.ext4
cp /work/guest-rootfs.ext4 /work/vm-smp3-rootfs.ext4

start_smp_vm() {
  VM_NAME="$1"
  VCPUS="$2"
  MEM_MIB="$3"
  ROOTFS="$4"
  WITH_NET="$5"

  SOCK="/tmp/fc_${VM_NAME}.socket"
  LOG="/tmp/fc_${VM_NAME}.log"
  OUT="/tmp/guest_${VM_NAME}.out"
  FIFO="/tmp/in_${VM_NAME}.fifo"

  rm -f "$SOCK" "$LOG" "$OUT" "$FIFO"
  mkfifo "$FIFO"
  : > "$LOG"

  echo "=== [${VM_NAME}] Launching Firecracker (vcpus=${VCPUS}, mem=${MEM_MIB}MiB) ==="
  /work/firecracker \
    --api-sock "$SOCK" \
    --log-path "$LOG" \
    --level Info \
    < "$FIFO" > "$OUT" 2>&1 &
  FC_PID=$!
  exec 3>"$FIFO"

  i=0
  while [ ! -S "$SOCK" ] && [ "$i" -lt 20 ]; do
    if ! kill -0 "$FC_PID" 2>/dev/null; then
      echo "FAIL [${VM_NAME}]: Firecracker exited before creating socket!"
      cat "$OUT"; echo "--- vmm log ---"; cat "$LOG"
      exit 1
    fi
    sleep 1
    i=$((i + 1))
  done

  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/machine-config" \
    -H "Content-Type: application/json" \
    -d "{\"vcpu_count\":${VCPUS},\"mem_size_mib\":${MEM_MIB}}")
  echo "PUT /machine-config -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/boot-source" \
    -H "Content-Type: application/json" \
    -d '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}')
  echo "PUT /boot-source -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/drives/rootfs" \
    -H "Content-Type: application/json" \
    -d "{\"drive_id\":\"rootfs\",\"path_on_host\":\"${ROOTFS}\",\"is_root_device\":true,\"is_read_only\":false}")
  echo "PUT /drives/rootfs -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  if [ "$WITH_NET" = "1" ]; then
    HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
      -X PUT "http://localhost/network-interfaces/eth0" \
      -H "Content-Type: application/json" \
      -d '{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:ac:10:00:02"}')
    echo "PUT /network-interfaces/eth0 -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
    [ "$HTTP" = "204" ]
  fi

  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/actions" \
    -H "Content-Type: application/json" \
    -d '{"action_type":"InstanceStart"}')
  echo "PUT /actions InstanceStart -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  if [ "$HTTP" != "204" ]; then
    echo "--- stdout/stderr ---"; cat "$OUT"
    echo "--- vmm log ---"; cat "$LOG"
    exec 3>&-
    kill -9 "$FC_PID" 2>/dev/null || true; wait "$FC_PID" 2>/dev/null || true
    exit 1
  fi

  BOOTED=0
  i=0
  while [ "$i" -lt 60 ]; do
    if grep -q "RISC-V MicroVM Guest booted" "$OUT" 2>/dev/null; then
      BOOTED=1
      break
    fi
    if ! kill -0 "$FC_PID" 2>/dev/null; then
      echo "FAIL [${VM_NAME}]: Firecracker exited before Guest booted!"
      break
    fi
    sleep 1
    i=$((i + 1))
  done

  if [ "$BOOTED" -ne 1 ]; then
    echo "FAIL [${VM_NAME}]: Guest did not boot within 60s"
    echo "--- guest serial output ---"; cat "$OUT"
    echo "--- vmm log ---"; cat "$LOG"
    exec 3>&-
    kill -9 "$FC_PID" 2>/dev/null || true; wait "$FC_PID" 2>/dev/null || true
    exit 1
  fi
  sleep 1
}

wait_for_marker() {
  OUT="$1"
  MARKER="$2"
  MAX_WAIT="${3:-45}"
  i=0
  while [ "$i" -lt "$MAX_WAIT" ]; do
    if grep -q "$MARKER" "$OUT" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$FC_PID" 2>/dev/null; then
      return 1
    fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

wait_vm_exit() {
  VM_NAME="$1"
  OUT="/tmp/guest_${VM_NAME}.out"
  LOG="/tmp/fc_${VM_NAME}.log"
  i=0
  while kill -0 "$FC_PID" 2>/dev/null && [ "$i" -lt 30 ]; do
    sleep 1
    i=$((i + 1))
  done
  exec 3>&-

  if kill -0 "$FC_PID" 2>/dev/null; then
    echo "FAIL [${VM_NAME}]: Firecracker did not exit after poweroff within 30s"
    echo "--- guest serial output ---"; cat "$OUT"
    echo "--- vmm log ---"; cat "$LOG"
    kill -9 "$FC_PID" 2>/dev/null || true
    exit 1
  fi

  wait "$FC_PID"
  FC_RC=$?
  echo "=== [${VM_NAME}] Firecracker exited with code $FC_RC ==="
  echo "--- [${VM_NAME}] Guest Serial Output ---"
  cat "$OUT"
  echo "--- [${VM_NAME}] End Guest Output ---"
  [ "$FC_RC" -eq 0 ]
}

# ============================================================
# VM #1: 4-vCPU SMP Guest + Parallel Workload + Virtio-blk + Virtio-net
# ============================================================
start_smp_vm "smp4" 4 256 "/work/vm-smp4-rootfs.ext4" 1
OUT4="/tmp/guest_smp4.out"

echo "=== [smp4] Running 4-vCPU verification, topology, parallel workload & net/blk ==="
printf 'echo "===SMP4_INFO==="\n' >&3
printf 'echo "ARCH=$(uname -m)"\n' >&3
printf 'echo "NPROC=$(nproc)"\n' >&3
printf 'echo "ONLINE=$(cat /sys/devices/system/cpu/online)"\n' >&3
printf 'echo CORE_IDS=$(cat /sys/devices/system/cpu/cpu0/topology/core_id /sys/devices/system/cpu/cpu1/topology/core_id /sys/devices/system/cpu/cpu2/topology/core_id /sys/devices/system/cpu/cpu3/topology/core_id)\n' >&3
printf 'grep "^processor" /proc/cpuinfo\n' >&3
printf 'lsblk\n' >&3
printf 'echo "===SMP4_PARALLEL==="\n' >&3
# Fail if pinning fails or a worker hashes a short read.
printf 'for c in 0 1 2 3; do taskset -c $c sh -c "dd if=/dev/zero bs=4096 count=128 2>/dev/null | sha256sum > /tmp/w${c}.sha && echo WORKER_${c}_OK" & done; wait\n' >&3
printf 'cat /tmp/w0.sha /tmp/w1.sha /tmp/w2.sha /tmp/w3.sha\n' >&3
printf 'grep "^cpu[0-3] " /proc/stat\n' >&3
printf 'echo "===SMP4_NET==="\n' >&3
printf 'ip link set eth0 up && ip addr add 172.16.0.2/24 dev eth0\n' >&3
printf 'ping -c 3 172.16.0.1\n' >&3
printf 'echo "===SMP4_""NET_READY==="\n' >&3

if ! wait_for_marker "$OUT4" "===SMP4_NET_READY===" 60; then
  echo "FAIL [smp4]: Timed out waiting for ===SMP4_NET_READY==="
  cat "$OUT4"
  echo "--- vmm log ---"; cat /tmp/fc_smp4.log
  exec 3>&-
  kill -9 "$FC_PID" 2>/dev/null || true; wait "$FC_PID" 2>/dev/null || true
  exit 1
fi

echo "=== [Host -> smp4 Guest] ICMP ping 172.16.0.2 ==="
if ! ping -c 3 -W 5 172.16.0.2 > /tmp/host-ping.log; then
  cat /tmp/host-ping.log
  echo "--- guest out on ping fail ---"
  cat "$OUT4"
  kill -9 "$FC_PID" 2>/dev/null || true
  wait "$FC_PID" 2>/dev/null || true
  exit 1
fi
cat /tmp/host-ping.log
grep -q "^3 packets transmitted, 3 packets received, 0% packet loss" /tmp/host-ping.log

printf 'echo "===SMP4_INTERRUPTS==="\n' >&3
printf 'cat /proc/interrupts\n' >&3
printf '/hello\n' >&3
printf 'sync && poweroff\n' >&3

wait_vm_exit "smp4"

# Strict assertions for 4-vCPU SMP
grep -q "smp: Brought up 1 node, 4 CPUs" "$OUT4"
grep -q "hart-index-bits: 2" "$OUT4"
grep -q "^ARCH=riscv64" "$OUT4"
grep -q "^NPROC=4" "$OUT4"
grep -q "^ONLINE=0-3" "$OUT4"
grep -q "^CORE_IDS=0 1 2 3" "$OUT4"
for c in 0 1 2 3; do
  grep -q "^WORKER_${c}_OK" "$OUT4"
done
[ "$(grep -c '^07854d2fef297a06ba81685e660c332de36d5d18d546927d30daad6d7fda1541  -' "$OUT4")" -eq 4 ]
grep -q "^3 packets transmitted, 3 packets received, 0% packet loss" "$OUT4"
grep -q "Hello from RISC-V MicroVM!" "$OUT4"

# Verify ALL 4 CPUs received riscv-timer interrupts AND IPI counts > 0
TIMER_LINE=$(grep "riscv-timer" "$OUT4" | tail -n 1)
echo "SMP4 timer line: $TIMER_LINE"
echo "$TIMER_LINE" | awk '{
  if ($2+0 <= 0 || $3+0 <= 0 || $4+0 <= 0 || $5+0 <= 0) {
    print "FAIL: Not all 4 CPUs received timer interrupts!"
    exit 1
  }
}'

IPI_SUM=$(grep "^IPI[01]:" "$OUT4" | awk '{s += $2 + $3 + $4 + $5} END {print s+0}')
echo "SMP4 IPI0+IPI1 total across 4 CPUs: $IPI_SUM"
[ "$IPI_SUM" -gt 0 ]
echo "=== [smp4] 4-vCPU SMP + SBI HSM + IPI + Parallel Workload + Virtio VERIFIED OK! ==="

# ============================================================
# VM #2: 3-vCPU SMP Guest (non-power-of-two vcpu_count compatibility)
# ============================================================
start_smp_vm "smp3" 3 128 "/work/vm-smp3-rootfs.ext4" 0
OUT3="/tmp/guest_smp3.out"

echo "=== [smp3] Verifying 3-vCPU (non-power-of-two) SMP Guest ==="
printf 'echo "NPROC3=$(nproc)"\n' >&3
printf 'echo "ONLINE3=$(cat /sys/devices/system/cpu/online)"\n' >&3
printf 'cat /proc/interrupts\n' >&3
printf 'poweroff\n' >&3

wait_vm_exit "smp3"

grep -q "smp: Brought up 1 node, 3 CPUs" "$OUT3"
grep -q "hart-index-bits: 2" "$OUT3"
grep -q "^NPROC3=3" "$OUT3"
grep -q "^ONLINE3=0-2" "$OUT3"
TIMER3=$(grep "riscv-timer" "$OUT3" | tail -n 1)
echo "SMP3 timer line: $TIMER3"
echo "$TIMER3" | awk '{
  if ($2+0 <= 0 || $3+0 <= 0 || $4+0 <= 0) {
    print "FAIL: Not all 3 CPUs received timer interrupts!"
    exit 1
  }
}'

echo "=== PHASE 6 PASS: 4-vCPU & 3-vCPU RISC-V SMP MicroVMs (SBI HSM, AIA IMSIC IPI, Topology, Parallel Workload, Virtio) Verified! ==="
