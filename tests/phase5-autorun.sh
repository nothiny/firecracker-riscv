#!/bin/sh
set -eu

echo "=== Phase 5 Acceptance Test: Virtio-Block (ext4 rootfs + data disk + persistence) & Virtio-Net (TAP + ICMP + TCP) ==="

# 1. Verify /dev/net/tun and create persistent TAP tap0 on RISC-V Host
ls -l /dev/net/tun
tunctl -t tap0
ip addr add 172.16.0.1/24 dev tap0
ip link set tap0 up
ip addr show tap0

# 2. Prepare writable ext4 rootfs copy and raw secondary data disk in /work
cp /work/guest-rootfs.ext4 /work/vm-rootfs.ext4
dd if=/dev/zero of=/work/vm-data.raw bs=1M count=8 2>/dev/null
ls -lh /work/vm-rootfs.ext4 /work/vm-data.raw

# 3. Prepare 256 KiB HTTP download payload and start Host httpd + TCP upload receiver
mkdir -p /tmp/www
dd if=/dev/urandom of=/tmp/www/payload.bin bs=1024 count=256 2>/dev/null
HOST_DL_SHA=$(sha256sum /tmp/www/payload.bin | awk "{print \$1}")
echo "Host HTTP payload sha256: $HOST_DL_SHA"

httpd -f -p 172.16.0.1:8080 -h /tmp/www &
HTTPD_PID=$!

rm -f /tmp/from_guest.bin
nc -l -p 8081 > /tmp/from_guest.bin &
NC_PID=$!

cleanup_services() {
  kill "$HTTPD_PID" 2>/dev/null || true
  kill "$NC_PID" 2>/dev/null || true
}
trap cleanup_services EXIT

# Helper: start Firecracker, configure API, wait for Guest boot
start_vm() {
  VM_NAME="$1"
  WITH_NET="$2"
  SOCK="/tmp/fc_${VM_NAME}.socket"
  LOG="/tmp/fc_${VM_NAME}.log"
  OUT="/tmp/guest_${VM_NAME}.out"
  FIFO="/tmp/in_${VM_NAME}.fifo"

  rm -f "$SOCK" "$LOG" "$OUT" "$FIFO"
  mkfifo "$FIFO"
  : > "$LOG"

  echo "=== [${VM_NAME}] Launching Firecracker --api-sock $SOCK ==="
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
    -d '{"vcpu_count":1,"mem_size_mib":128}')
  echo "PUT /machine-config -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  # Note: NO initrd_path! Boot directly from /dev/vda (ext4 rootfs) via Virtio-Block.
  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/boot-source" \
    -H "Content-Type: application/json" \
    -d '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0"}')
  echo "PUT /boot-source -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/drives/rootfs" \
    -H "Content-Type: application/json" \
    -d '{"drive_id":"rootfs","path_on_host":"/work/vm-rootfs.ext4","is_root_device":true,"is_read_only":false}')
  echo "PUT /drives/rootfs -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/drives/data" \
    -H "Content-Type: application/json" \
    -d '{"drive_id":"data","path_on_host":"/work/vm-data.raw","is_root_device":false,"is_read_only":false}')
  echo "PUT /drives/data -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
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
    kill "$FC_PID" 2>/dev/null || true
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
    kill "$FC_PID" 2>/dev/null || true
    exit 1
  fi
  sleep 1
}

wait_for_marker() {
  OUT="$1"
  MARKER="$2"
  MAX_WAIT="${3:-30}"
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
# VM #1: Test Virtio-Block (vda ext4 + vdb raw) & Virtio-Net (eth0)
# ============================================================
start_vm "vm1" "1"
OUT1="/tmp/guest_vm1.out"

echo "=== [vm1] Running block & network tests inside Guest ==="
printf 'echo "===BLOCK_TEST==="\n' >&3
printf 'lsblk\n' >&3
printf 'mount | grep " on / "\n' >&3
printf 'dd if=/dev/urandom of=/root/persist.bin bs=1024 count=512 2>/dev/null\n' >&3
printf 'echo "PERSIST_SHA=$(sha256sum /root/persist.bin | awk '\''{print $1}'\'')"\n' >&3
printf 'dd if=/root/persist.bin of=/dev/vdb bs=1024 count=512 2>/dev/null\n' >&3
printf 'sync\n' >&3
printf 'echo "VDB_SHA=$(dd if=/dev/vdb bs=1024 count=512 2>/dev/null | sha256sum | awk '\''{print $1}'\'')"\n' >&3
printf 'echo "===NET_TEST==="\n' >&3
printf 'ip link show eth0\n' >&3
printf 'ip link set eth0 up\n' >&3
printf 'ip addr add 172.16.0.2/24 dev eth0\n' >&3
printf 'ip addr show eth0\n' >&3
printf 'ping -c 3 172.16.0.1\n' >&3
printf 'wget -q -T 15 -O /tmp/dl.bin http://172.16.0.1:8080/payload.bin\n' >&3
printf 'echo "GUEST_DL_SHA=$(sha256sum /tmp/dl.bin | awk '\''{print $1}'\'')"\n' >&3
printf 'nc -w 2 172.16.0.1 8081 < /root/persist.bin\n' >&3
printf 'echo "===GUEST_NET_READY==="\n' >&3

if ! wait_for_marker "$OUT1" "^===GUEST_NET_READY===" 45; then
  echo "FAIL [vm1]: Timed out waiting for ===GUEST_NET_READY==="
  cat "$OUT1"
  echo "--- vmm log ---"; cat /tmp/fc_vm1.log
  exec 3>&-
  kill "$FC_PID" 2>/dev/null || true
  exit 1
fi

echo "=== [Host -> Guest] Testing ICMP ping 172.16.0.2 ==="
if ! ping -c 3 -W 5 172.16.0.2 > /tmp/host-ping.log; then
  cat /tmp/host-ping.log
  exit 1
fi
cat /tmp/host-ping.log
grep -q "^3 packets transmitted, 3 packets received, 0% packet loss" /tmp/host-ping.log

# Wait for TCP upload receiver to finish writing /tmp/from_guest.bin
wait "$NC_PID" 2>/dev/null || true
HOST_UL_SHA=$(sha256sum /tmp/from_guest.bin | awk "{print \$1}")
HOST_UL_SIZE=$(wc -c < /tmp/from_guest.bin)
echo "Host received TCP upload from Guest: size=${HOST_UL_SIZE} sha256=${HOST_UL_SHA}"

printf 'echo "===INTERRUPTS==="\n' >&3
printf 'cat /proc/interrupts\n' >&3
printf '/hello\n' >&3
printf 'sync\n' >&3
printf 'poweroff\n' >&3

wait_vm_exit "vm1"

# Extract hashes from vm1 output
PERSIST_SHA=$(grep "^PERSIST_SHA=" "$OUT1" | tail -n 1 | cut -d= -f2 | tr -d "\r")
VDB_SHA=$(grep "^VDB_SHA=" "$OUT1" | tail -n 1 | cut -d= -f2 | tr -d "\r")
GUEST_DL_SHA=$(grep "^GUEST_DL_SHA=" "$OUT1" | tail -n 1 | cut -d= -f2 | tr -d "\r")
echo "Hashes [vm1]: PERSIST=$PERSIST_SHA VDB=$VDB_SHA DL=$GUEST_DL_SHA (expect $HOST_DL_SHA) UL=$HOST_UL_SHA"

[ -n "$PERSIST_SHA" ]
[ "$PERSIST_SHA" = "$VDB_SHA" ]
[ "$GUEST_DL_SHA" = "$HOST_DL_SHA" ]
[ "$HOST_UL_SHA" = "$PERSIST_SHA" ]
[ "$HOST_UL_SIZE" -eq 524288 ]
grep -q "^3 packets transmitted, 3 packets received, 0% packet loss" "$OUT1"
grep -q "06:00:ac:10:00:02" "$OUT1"
grep -q "vda" "$OUT1"
grep -q "vdb" "$OUT1"
grep -q "virtio0" "$OUT1"
grep -q "virtio1" "$OUT1"
grep -q "virtio2" "$OUT1"
grep -q "Hello from RISC-V MicroVM!" "$OUT1"
echo "=== [vm1] Block + Net + Interrupts VERIFIED OK! ==="

# ============================================================
# VM #2: Reboot against same ext4 rootfs & data.raw -> verify persistence!
# ============================================================
start_vm "vm2" "0"
OUT2="/tmp/guest_vm2.out"

echo "=== [vm2] Verifying persistent ext4 rootfs and raw vdb data after reboot ==="
printf 'lsblk\n' >&3
printf 'echo "REBOOT_PERSIST_SHA=$(sha256sum /root/persist.bin | awk '\''{print $1}'\'')"\n' >&3
printf 'echo "REBOOT_VDB_SHA=$(dd if=/dev/vdb bs=1024 count=512 2>/dev/null | sha256sum | awk '\''{print $1}'\'')"\n' >&3
printf 'poweroff\n' >&3

wait_vm_exit "vm2"

REBOOT_PERSIST_SHA=$(grep "^REBOOT_PERSIST_SHA=" "$OUT2" | tail -n 1 | cut -d= -f2 | tr -d "\r")
REBOOT_VDB_SHA=$(grep "^REBOOT_VDB_SHA=" "$OUT2" | tail -n 1 | cut -d= -f2 | tr -d "\r")
echo "Hashes [vm2]: REBOOT_PERSIST=$REBOOT_PERSIST_SHA REBOOT_VDB=$REBOOT_VDB_SHA"

[ "$REBOOT_PERSIST_SHA" = "$PERSIST_SHA" ]
[ "$REBOOT_VDB_SHA" = "$PERSIST_SHA" ]

echo "=== PHASE 5 PASS: Virtio-Block (ext4 rootfs, vdb raw disk, reboot persistence) & Virtio-Net (TAP, bidirectional ICMP & TCP integrity) Verified! ==="
