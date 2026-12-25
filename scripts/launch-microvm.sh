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

rm -f "$SOCK"
"$FC_BIN" --api-sock "$SOCK" &
FC_PID=$!

i=0
while [ ! -S "$SOCK" ] && [ "$i" -lt 20 ]; do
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
