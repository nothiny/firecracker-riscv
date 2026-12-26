#!/bin/sh
# Standalone Firecracker RISC-V MicroVM launcher (run inside RISC-V KVM Host).
# Usage: ./launch-microvm.sh [vcpus] [mem_mib] [kernel] [rootfs] [tap_dev]
set -eu

VCPUS="${1:-4}"
MEM_MIB="${2:-256}"
KERNEL="${3:-/work/guest-Image}"
ROOTFS="${4:-/work/guest-rootfs.ext4}"
TAP_DEV="${5:-}"
FC_BIN="${FC_BIN:-/work/firecracker}"
SOCK="${SOCK:-/tmp/firecracker.socket}"

if [ -e "$SOCK" ]; then
  echo "Socket path already in use: $SOCK" >&2
  exit 1
fi
# BusyBox sh otherwise gives the background VMM /dev/null as stdin.
exec 3<&0
"$FC_BIN" --api-sock "$SOCK" <&3 3<&- &
FC_PID=$!
exec 3<&-
cleanup() {
  if kill -0 "$FC_PID" 2>/dev/null; then
    kill "$FC_PID" 2>/dev/null || true
    wait "$FC_PID" 2>/dev/null || true
  fi
  rm -f "$SOCK"
}
trap cleanup EXIT

i=0
while [ ! -S "$SOCK" ] && [ "$i" -lt 20 ]; do
  kill -0 "$FC_PID" 2>/dev/null || { echo "Firecracker exited before startup" >&2; exit 1; }
  sleep 1
  i=$((i + 1))
done

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/machine-config \
  -H 'Content-Type: application/json' \
  -d "{\"vcpu_count\":${VCPUS},\"mem_size_mib\":${MEM_MIB}}"

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/boot-source \
  -H 'Content-Type: application/json' \
  -d "{\"kernel_image_path\":\"${KERNEL}\",\"boot_args\":\"console=ttyS0\"}"

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/drives/rootfs \
  -H 'Content-Type: application/json' \
  -d "{\"drive_id\":\"rootfs\",\"path_on_host\":\"${ROOTFS}\",\"is_root_device\":true,\"is_read_only\":false}"

if [ -n "$TAP_DEV" ]; then
  curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/network-interfaces/eth0 \
    -H 'Content-Type: application/json' \
    -d "{\"iface_id\":\"eth0\",\"host_dev_name\":\"${TAP_DEV}\",\"guest_mac\":\"06:00:ac:10:00:02\"}"
fi

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/actions \
  -H 'Content-Type: application/json' \
  -d '{"action_type":"InstanceStart"}'

wait "$FC_PID"
