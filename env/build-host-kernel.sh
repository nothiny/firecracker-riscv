#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

KVER="${KVER:-6.12.123}"
SRC="$FC_RV_ROOT/src-deps/linux-${KVER}"
BUILD="$FC_RV_ROOT/src-deps/build-host-kernel"
OUT="$FC_RV_ROOT/env/images"
JOBS="${JOBS:-32}"
CROSS_COMPILE="${CROSS_COMPILE:-riscv64-buildroot-linux-musl-}"

mkdir -p "$OUT" "$BUILD"
if [ ! -d "$SRC" ]; then
  tar -xf "$FC_RV_ROOT/src-deps/linux-${KVER}.tar.xz" -C "$FC_RV_ROOT/src-deps"
fi

echo "=== Configuring RISC-V Host Kernel (Linux $KVER, KVM + AIA) ==="
make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" defconfig

CFG="$SRC/scripts/config --file $BUILD/.config"
# Core RISC-V KVM & AIA support
$CFG --enable VIRTUALIZATION
$CFG --enable KVM
$CFG --enable RISCV_SBI
$CFG --enable RISCV_SBI_V01
$CFG --enable RISCV_APLIC
$CFG --enable RISCV_APLIC_MSI
$CFG --enable RISCV_IMSIC
$CFG --enable IRQ_RISCV_INTC
$CFG --enable SMP
$CFG --set-val NR_CPUS 16

# Virtio & Storage & Network (for outer QEMU Host + inner Firecracker TAP/bridge)
$CFG --enable VIRTIO
$CFG --enable VIRTIO_PCI
$CFG --enable VIRTIO_MMIO
$CFG --enable VIRTIO_MMIO_CMDLINE_DEVICES
$CFG --enable VIRTIO_BLK
$CFG --enable VIRTIO_NET
$CFG --enable VIRTIO_CONSOLE
$CFG --enable TUN
$CFG --enable VETH
$CFG --enable BRIDGE
$CFG --enable IP_ADVANCED_ROUTER
$CFG --enable NETFILTER
$CFG --enable PACKET
$CFG --enable UNIX
$CFG --enable INET

# Filesystems & Devtmpfs
$CFG --enable EXT4_FS
$CFG --enable TMPFS
$CFG --enable DEVTMPFS
$CFG --enable DEVTMPFS_MOUNT
$CFG --enable PROC_FS
$CFG --enable SYSFS
$CFG --enable BLK_DEV_INITRD

# Serial consoles
$CFG --enable SERIAL_8250
$CFG --enable SERIAL_8250_CONSOLE
$CFG --enable SERIAL_OF_PLATFORM
$CFG --enable HVC_RISCV_SBI

# Firecracker runtime requirements (eventfd, epoll, timerfd, seccomp, userfaultfd, cgroups)
$CFG --enable EVENTFD
$CFG --enable EPOLL
$CFG --enable TIMERFD
$CFG --enable SIGNALFD
$CFG --enable SECCOMP
$CFG --enable SECCOMP_FILTER
$CFG --enable USERFAULTFD
$CFG --enable CGROUPS
$CFG --enable NAMESPACES

# Trim heavy unnecessary modules for fast build
$CFG --disable DRM
$CFG --disable SOUND
$CFG --disable USB_SUPPORT
$CFG --disable WLAN
$CFG --disable WIRELESS
$CFG --disable BT
$CFG --disable MEDIA_SUPPORT
$CFG --disable INFINIBAND
$CFG --disable INPUT_TOUCHSCREEN
$CFG --disable DEBUG_INFO
$CFG --enable DEBUG_INFO_NONE

make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" olddefconfig

echo "=== Verifying KVM & AIA config ==="
for sym in KVM RISCV_APLIC RISCV_APLIC_MSI RISCV_IMSIC TUN SECCOMP SECCOMP_FILTER VIRTIO_BLK VIRTIO_NET EXT4_FS; do
  if ! grep -qx "CONFIG_${sym}=y" "$BUILD/.config"; then
    echo "ERROR: Required built-in kernel option CONFIG_${sym}=y is missing." >&2
    exit 1
  fi
done

echo "=== Compiling RISC-V Host Kernel (-j$JOBS) ==="
make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" Image

cp "$BUILD/arch/riscv/boot/Image" "$OUT/host-Image"
ls -lh "$OUT/host-Image"
echo "=== Host Kernel ready: $OUT/host-Image ==="
