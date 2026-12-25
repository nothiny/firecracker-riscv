#!/usr/bin/env bash
# Build a single ultra-lean RISC-V Guest Linux 6.12 kernel via allnoconfig whitelist,
# reusable across Phase 2 through Phase 8 (~5-7 MiB Image).
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

KVER="${KVER:-6.12.123}"
SRC="$FC_RV_ROOT/src-deps/linux-${KVER}"
BUILD="$FC_RV_ROOT/src-deps/build-guest-kernel"
OUT="$FC_RV_ROOT/guest/images"
JOBS="${JOBS:-16}"
CROSS_COMPILE="${CROSS_COMPILE:-riscv64-buildroot-linux-musl-}"

mkdir -p "$OUT"
rm -rf "$BUILD" && mkdir -p "$BUILD"
if [ ! -d "$SRC" ]; then
  tar -xf "$FC_RV_ROOT/src-deps/linux-${KVER}.tar.xz" -C "$FC_RV_ROOT/src-deps"
fi

echo "=== Configuring Minimal Whitelist RISC-V Guest Kernel (allnoconfig, Linux $KVER) ==="
make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" allnoconfig

CFG="$SRC/scripts/config --file $BUILD/.config"

# 1. RISC-V Core, ISA & SMP (Phase 2 / 4 / 6)
$CFG --enable 64BIT
$CFG --enable ARCH_RV64I
$CFG --enable MMU
$CFG --enable SOC_VIRT
$CFG --enable SMP
$CFG --set-val NR_CPUS 8
$CFG --enable FPU
$CFG --enable RISCV_ISA_C
$CFG --enable RISCV_SBI
$CFG --enable RISCV_SBI_V01
$CFG --enable RISCV_TIMER
$CFG --enable NO_HZ_IDLE
$CFG --enable HIGH_RES_TIMERS
$CFG --enable POWER_RESET
$CFG --enable POSIX_TIMERS

# 2. Interrupt Controller: AIA (APLIC + IMSIC) & Device Tree (Phase 4-7)
$CFG --enable OF
$CFG --enable GENERIC_MSI_IRQ
$CFG --enable IRQ_MSI_DOMAIN
$CFG --enable IRQ_RISCV_INTC
$CFG --enable RISCV_APLIC
$CFG --enable RISCV_APLIC_MSI
$CFG --enable RISCV_IMSIC

# 3. Serial Console & Earlycon (Phase 2-8)
$CFG --enable TTY
$CFG --enable UNIX98_PTYS
$CFG --enable SERIAL_8250
$CFG --enable SERIAL_8250_CONSOLE
$CFG --set-val SERIAL_8250_NR_UARTS 4
$CFG --set-val SERIAL_8250_RUNTIME_UARTS 4
$CFG --enable SERIAL_OF_PLATFORM
$CFG --enable SERIAL_EARLYCON
$CFG --enable HVC_DRIVER
$CFG --enable NONPORTABLE
$CFG --enable SERIAL_EARLYCON_RISCV_SBI
$CFG --enable HVC_RISCV_SBI

# 4. Userspace Runtime & Core Filesystems (Phase 2-8)
$CFG --enable PRINTK
$CFG --enable PRINTK_TIME
$CFG --enable BUG
$CFG --enable MULTIUSER
$CFG --enable BINFMT_ELF
$CFG --enable BINFMT_SCRIPT
$CFG --enable FUTEX
$CFG --enable EPOLL
$CFG --enable EVENTFD
$CFG --enable SIGNALFD
$CFG --enable TIMERFD
$CFG --enable ADVISE_SYSCALLS
$CFG --enable MEMBARRIER
$CFG --enable PROC_FS
$CFG --enable PROC_SYSCTL
$CFG --enable SYSFS
$CFG --enable SHMEM
$CFG --enable TMPFS
$CFG --enable DEVTMPFS
$CFG --enable DEVTMPFS_MOUNT
$CFG --enable BLK_DEV_INITRD
$CFG --enable RD_GZIP

# 5. Virtio-MMIO & Block Storage (Phase 5-8)
$CFG --enable BLOCK
$CFG --enable BLK_DEV
$CFG --enable EXT4_FS
$CFG --enable VIRTIO_MENU
$CFG --enable VIRTIO_MMIO
$CFG --enable VIRTIO_MMIO_CMDLINE_DEVICES
$CFG --enable VIRTIO_BLK
$CFG --enable VIRTIO_CONSOLE
$CFG --enable HW_RANDOM
$CFG --enable HW_RANDOM_VIRTIO

# 6. Minimal IPv4 Networking (Phase 5 / 8)
$CFG --enable NET
$CFG --enable INET
$CFG --enable UNIX
$CFG --enable PACKET
$CFG --enable NETDEVICES
$CFG --enable NET_CORE
$CFG --enable VIRTIO_NET

# Ensure zero debug bloat & no PCI/modules/IPv6/Netfilter
$CFG --disable MODULES
$CFG --disable PCI
$CFG --disable IPV6
$CFG --disable NETFILTER
$CFG --disable DEBUG_INFO
$CFG --enable DEBUG_INFO_NONE

make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" olddefconfig

echo "=== Verifying Critical Whitelist Symbols ==="
REQUIRED=(
  CONFIG_64BIT CONFIG_MMU CONFIG_SMP CONFIG_FPU CONFIG_RISCV_ISA_C
  CONFIG_NO_HZ_IDLE CONFIG_HIGH_RES_TIMERS CONFIG_POWER_RESET CONFIG_POSIX_TIMERS
  CONFIG_OF CONFIG_RISCV_APLIC CONFIG_RISCV_APLIC_MSI CONFIG_RISCV_IMSIC
  CONFIG_TTY CONFIG_UNIX98_PTYS CONFIG_SERIAL_8250 CONFIG_SERIAL_8250_CONSOLE
  CONFIG_SERIAL_OF_PLATFORM CONFIG_SERIAL_EARLYCON CONFIG_HVC_RISCV_SBI
  CONFIG_PRINTK CONFIG_MULTIUSER CONFIG_BINFMT_ELF CONFIG_BINFMT_SCRIPT
  CONFIG_FUTEX CONFIG_EPOLL CONFIG_EVENTFD CONFIG_SIGNALFD CONFIG_TIMERFD
  CONFIG_PROC_FS CONFIG_SYSFS CONFIG_SHMEM CONFIG_TMPFS CONFIG_DEVTMPFS CONFIG_DEVTMPFS_MOUNT
  CONFIG_BLK_DEV_INITRD CONFIG_RD_GZIP
  CONFIG_BLOCK CONFIG_BLK_DEV CONFIG_EXT4_FS
  CONFIG_VIRTIO_MMIO CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES CONFIG_VIRTIO_BLK
  CONFIG_VIRTIO_CONSOLE CONFIG_HW_RANDOM_VIRTIO
  CONFIG_NET CONFIG_INET CONFIG_UNIX CONFIG_PACKET CONFIG_NETDEVICES CONFIG_VIRTIO_NET
)
MISSING=0
for sym in "${REQUIRED[@]}"; do
  if ! grep -q "^${sym}=y$" "$BUILD/.config"; then
    echo "MISSING OR DISABLED: $sym" >&2
    grep "$sym" "$BUILD/.config" || true
    MISSING=1
  fi
done
if [ "$MISSING" -ne 0 ]; then
  echo "ERROR: Required kernel config symbols missing!" >&2
  exit 1
fi
echo "All ${#REQUIRED[@]} required whitelist symbols verified =y!"

echo "=== Compiling Minimal Guest Kernel (-j$JOBS) ==="
make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" Image

cp "$BUILD/arch/riscv/boot/Image" "$OUT/guest-Image"
cp "$BUILD/vmlinux" "$OUT/guest-vmlinux"
cp "$BUILD/.config" "$OUT/guest-kernel.config"
ls -lh "$OUT/guest-Image" "$OUT/guest-vmlinux"
echo "=== Minimal Guest Kernel ready: $OUT/guest-Image ==="
