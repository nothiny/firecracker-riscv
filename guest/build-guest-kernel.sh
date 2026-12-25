#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

KVER="${KVER:-6.12.123}"
SRC="$FC_RV_ROOT/src-deps/linux-${KVER}"
BUILD="$FC_RV_ROOT/src-deps/build-guest-kernel"
OUT="$FC_RV_ROOT/guest/images"
JOBS="${JOBS:-32}"
CROSS_COMPILE="${CROSS_COMPILE:-riscv64-buildroot-linux-musl-}"

mkdir -p "$OUT" "$BUILD"
if [ ! -d "$SRC" ]; then
  tar -xf "$FC_RV_ROOT/src-deps/linux-${KVER}.tar.xz" -C "$FC_RV_ROOT/src-deps"
fi

echo "=== Configuring Lean RISC-V Guest Kernel (Linux $KVER) ==="
make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" defconfig

CFG="$SRC/scripts/config --file $BUILD/.config"
# Minimal fast-boot Guest configuration
$CFG --disable MODULES
$CFG --disable VIRTUALIZATION
$CFG --disable KVM
$CFG --enable SMP
$CFG --set-val NR_CPUS 8
$CFG --enable RISCV_SBI
$CFG --enable RISCV_SBI_V01
$CFG --enable RISCV_APLIC
$CFG --enable RISCV_APLIC_MSI
$CFG --enable RISCV_IMSIC
$CFG --enable IRQ_RISCV_INTC

# Serial & Earlycon
$CFG --enable SERIAL_EARLYCON
$CFG --enable SERIAL_8250
$CFG --enable SERIAL_8250_CONSOLE
$CFG --enable SERIAL_OF_PLATFORM
$CFG --enable HVC_RISCV_SBI

# Virtio-MMIO (Firecracker device model)
$CFG --enable VIRTIO
$CFG --enable VIRTIO_MMIO
$CFG --enable VIRTIO_MMIO_CMDLINE_DEVICES
$CFG --enable VIRTIO_BLK
$CFG --enable VIRTIO_NET
$CFG --enable VIRTIO_CONSOLE
$CFG --enable VIRTIO_BALLOON
$CFG --enable HW_RANDOM_VIRTIO
$CFG --enable BLK_DEV
$CFG --enable EXT4_FS
$CFG --enable TMPFS
$CFG --enable DEVTMPFS
$CFG --enable DEVTMPFS_MOUNT
$CFG --enable BLK_DEV_INITRD
$CFG --enable INET
$CFG --enable IP_PNP
$CFG --enable PACKET
$CFG --enable UNIX

# Strip unused desktop/PCI/driver bloat for ultra-fast MicroVM boot
$CFG --disable PCI
$CFG --disable DRM
$CFG --disable SOUND
$CFG --disable USB_SUPPORT
$CFG --disable WLAN
$CFG --disable WIRELESS
$CFG --disable BT
$CFG --disable MEDIA_SUPPORT
$CFG --disable INFINIBAND
$CFG --disable NET_VENDOR_INTEL
$CFG --disable NET_VENDOR_BROADCOM
$CFG --disable NET_VENDOR_REALTEK
$CFG --disable NFS_FS
$CFG --disable CIFS
$CFG --disable DEBUG_INFO
$CFG --enable DEBUG_INFO_NONE

make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" olddefconfig

echo "=== Verifying Guest Kernel config ==="
grep -E "^CONFIG_(SMP|RISCV_APLIC|RISCV_IMSIC|VIRTIO_MMIO|VIRTIO_BLK|VIRTIO_NET|SERIAL_8250_CONSOLE|EXT4_FS)=" "$BUILD/.config"

echo "=== Compiling Lean RISC-V Guest Kernel (-j$JOBS) ==="
make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" Image

cp "$BUILD/arch/riscv/boot/Image" "$OUT/guest-Image"
cp "$BUILD/vmlinux" "$OUT/guest-vmlinux"
ls -lh "$OUT/guest-Image" "$OUT/guest-vmlinux"
echo "=== Guest Kernel ready: $OUT/guest-Image ==="
