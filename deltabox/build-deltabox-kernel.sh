#!/usr/bin/env bash
# Build the functional RISC-V Guest Linux 6.12.123 kernel for DeltaBox
# (OverlayFS + XFS reflink + Loop/DM + CRIU + Userfaultfd + Namespaces + Cgroups).
# Isolated completely under deltabox/; never modifies guest/images/ or src-deps/linux-6.12.123/.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

KVER="${KVER:-6.12.123}"
UPSTREAM_SRC="$FC_RV_ROOT/src-deps/linux-${KVER}"
SRC="$FC_RV_ROOT/deltabox/linux-${KVER}-deltafs"
BUILD="$FC_RV_ROOT/deltabox/build/kernel"
OUT="$FC_RV_ROOT/deltabox/images"
PATCH="$FC_RV_ROOT/deltabox/patches/0001-linux-${KVER}-deltafs.patch"
JOBS="${JOBS:-16}"
CROSS_COMPILE="${CROSS_COMPILE-riscv64-buildroot-linux-musl-}"
INCREMENTAL="${INCREMENTAL:-0}"

mkdir -p "$OUT" "$BUILD"

if [ ! -d "$SRC" ]; then
  echo "=== Creating isolated Linux $KVER source tree at $SRC ==="
  if [ ! -d "$UPSTREAM_SRC" ]; then
    tar -xf "$FC_RV_ROOT/src-deps/linux-${KVER}.tar.xz" -C "$FC_RV_ROOT/src-deps"
  fi
  cp -a "$UPSTREAM_SRC" "$SRC"
  if [ -f "$PATCH" ]; then
    echo "=== Applying DeltaFS patch: $PATCH ==="
    patch -d "$SRC" -p1 < "$PATCH"
  fi
fi

if [ "$INCREMENTAL" != "1" ] || [ ! -f "$BUILD/.config" ]; then
  echo "=== Configuring DeltaBox RISC-V Guest Kernel (allnoconfig + whitelist, Linux $KVER) ==="
  make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" allnoconfig

  CFG="$SRC/scripts/config --file $BUILD/.config"

  # 1. RISC-V Core, ISA, SMP & Timers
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
  $CFG --enable PREEMPT_VOLUNTARY
  $CFG --enable SWAP
  $CFG --enable EXPERT
  $CFG --enable KALLSYMS
  $CFG --enable KALLSYMS_ALL
  $CFG --enable IKCONFIG
  $CFG --enable IKCONFIG_PROC
  $CFG --enable MODULES
  $CFG --enable MODULE_UNLOAD
  $CFG --disable DEBUG_INFO
  $CFG --enable DEBUG_INFO_NONE

  # 2. Interrupt Controller: AIA (APLIC + IMSIC) & Device Tree
  $CFG --enable OF
  $CFG --enable GENERIC_MSI_IRQ
  $CFG --enable IRQ_MSI_DOMAIN
  $CFG --enable IRQ_RISCV_INTC
  $CFG --enable RISCV_APLIC
  $CFG --enable RISCV_APLIC_MSI
  $CFG --enable RISCV_IMSIC

  # 3. Serial Console & Earlycon
  $CFG --enable TTY
  $CFG --enable UNIX98_PTYS
  $CFG --enable LDISC_AUTOLOAD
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

  # 4. Process Runtime, CRIU, Userfaultfd, Namespaces & Cgroups
  $CFG --enable PRINTK
  $CFG --enable PRINTK_TIME
  $CFG --enable BUG
  $CFG --enable COREDUMP
  $CFG --enable ELF_CORE
  $CFG --enable MULTIUSER
  $CFG --enable BINFMT_ELF
  $CFG --enable BINFMT_SCRIPT
  $CFG --enable FUTEX
  $CFG --enable FUTEX_PI
  $CFG --enable RSEQ
  $CFG --enable EPOLL
  $CFG --enable EVENTFD
  $CFG --enable SIGNALFD
  $CFG --enable TIMERFD
  $CFG --enable AIO
  $CFG --enable IO_URING
  $CFG --enable ADVISE_SYSCALLS
  $CFG --enable MEMBARRIER
  $CFG --enable SHMEM
  $CFG --enable SYSVIPC
  $CFG --enable POSIX_MQUEUE
  $CFG --enable CROSS_MEMORY_ATTACH
  $CFG --enable MEMFD_CREATE
  $CFG --enable FILE_LOCKING
  $CFG --enable FS_POSIX_ACL
  $CFG --enable INOTIFY_USER
  $CFG --enable FANOTIFY
  $CFG --enable FHANDLE
  $CFG --enable EXPORTFS
  $CFG --enable CHECKPOINT_RESTORE
  $CFG --enable KCMP
  $CFG --enable USERFAULTFD
  $CFG --enable PROC_FS
  $CFG --enable PROC_SYSCTL
  $CFG --enable PROC_PAGE_MONITOR
  $CFG --enable PROC_CHILDREN
  $CFG --enable SYSFS
  $CFG --enable TMPFS
  $CFG --enable TMPFS_POSIX_ACL
  $CFG --enable TMPFS_XATTR
  $CFG --enable DEVTMPFS
  $CFG --enable DEVTMPFS_MOUNT
  $CFG --enable BLK_DEV_INITRD
  $CFG --enable RD_GZIP
  $CFG --enable NAMESPACES
  $CFG --enable UTS_NS
  $CFG --enable TIME_NS
  $CFG --enable IPC_NS
  $CFG --enable USER_NS
  $CFG --enable PID_NS
  $CFG --enable NET_NS
  $CFG --enable CGROUPS
  $CFG --enable MEMCG
  $CFG --enable CGROUP_FREEZER
  $CFG --enable CGROUP_PIDS
  $CFG --enable CGROUP_CPUACCT
  $CFG --enable CGROUP_SCHED
  $CFG --enable CGROUP_DEVICE
  $CFG --enable CPUSETS
  $CFG --enable BLK_CGROUP
  $CFG --enable SECCOMP
  $CFG --enable SECCOMP_FILTER
  $CFG --enable BPF
  $CFG --enable BPF_SYSCALL
  $CFG --enable TASKSTATS
  $CFG --enable TASK_DELAY_ACCT
  $CFG --enable TASK_XACCT
  $CFG --enable TASK_IO_ACCOUNTING

  # 5. Virtio-MMIO, Storage, OverlayFS, XFS (reflink), Loop & Device Mapper
  $CFG --enable BLOCK
  $CFG --enable BLK_DEV
  $CFG --enable BLK_DEV_LOOP
  $CFG --set-val BLK_DEV_LOOP_MIN_COUNT 16
  $CFG --enable MD
  $CFG --enable BLK_DEV_DM
  $CFG --enable DM_SNAPSHOT
  $CFG --enable EXT4_FS
  $CFG --enable EXT4_FS_POSIX_ACL
  $CFG --enable EXT4_FS_SECURITY
  $CFG --enable XFS_FS
  $CFG --enable XFS_POSIX_ACL
  $CFG --enable OVERLAY_FS
  $CFG --enable OVERLAY_FS_REDIRECT_DIR
  $CFG --enable OVERLAY_FS_INDEX
  $CFG --enable OVERLAY_FS_METACOPY
  $CFG --enable CRYPTO
  $CFG --enable CRYPTO_CRC32C
  $CFG --enable LIBCRC32C
  $CFG --enable VIRTIO_MENU
  $CFG --enable VIRTIO_MMIO
  $CFG --enable VIRTIO_MMIO_CMDLINE_DEVICES
  $CFG --enable VIRTIO_BLK
  $CFG --enable VIRTIO_CONSOLE
  $CFG --enable HW_RANDOM
  $CFG --enable HW_RANDOM_VIRTIO

  # 6. Networking, Socket Diagnostics (CRIU) & Netfilter
  $CFG --enable NET
  $CFG --enable INET
  $CFG --enable IPV6
  $CFG --enable UNIX
  $CFG --enable UNIX_DIAG
  $CFG --enable PACKET
  $CFG --enable PACKET_DIAG
  $CFG --enable NETLINK_DIAG
  $CFG --enable INET_DIAG
  $CFG --enable INET_TCP_DIAG
  $CFG --enable INET_UDP_DIAG
  $CFG --enable INET_RAW_DIAG
  $CFG --enable INET_DIAG_DESTROY
  $CFG --enable SOCK_DIAG
  $CFG --enable NETDEVICES
  $CFG --enable NET_CORE
  $CFG --enable VIRTIO_NET
  $CFG --enable VETH
  $CFG --enable TUN
  $CFG --enable BRIDGE
  $CFG --enable IP_ADVANCED_ROUTER
  $CFG --enable IP_MULTIPLE_TABLES
  $CFG --enable NETFILTER
  $CFG --enable NETFILTER_ADVANCED
  $CFG --enable NF_TABLES
  $CFG --enable NF_TABLES_INET
  $CFG --enable NF_TABLES_IPV4
  $CFG --enable NF_CONNTRACK
  $CFG --enable NFT_CT
  $CFG --enable IP_NF_IPTABLES
  $CFG --enable IP_NF_FILTER

  make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" olddefconfig

  echo "=== Verifying Critical DeltaBox Kernel Symbols ==="
  REQUIRED=(
    CONFIG_64BIT CONFIG_MMU CONFIG_SMP CONFIG_FPU CONFIG_RISCV_ISA_C CONFIG_SWAP
    CONFIG_OF CONFIG_RISCV_APLIC CONFIG_RISCV_APLIC_MSI CONFIG_RISCV_IMSIC
    CONFIG_SERIAL_8250 CONFIG_SERIAL_8250_CONSOLE CONFIG_SERIAL_OF_PLATFORM
    CONFIG_OVERLAY_FS CONFIG_XFS_FS CONFIG_XFS_POSIX_ACL CONFIG_EXT4_FS
    CONFIG_TMPFS CONFIG_TMPFS_XATTR CONFIG_BLK_DEV_LOOP CONFIG_BLK_DEV_DM CONFIG_DM_SNAPSHOT
    CONFIG_CHECKPOINT_RESTORE CONFIG_USERFAULTFD CONFIG_KCMP CONFIG_CROSS_MEMORY_ATTACH
    CONFIG_PROC_PAGE_MONITOR CONFIG_PROC_CHILDREN CONFIG_FHANDLE CONFIG_EXPORTFS
    CONFIG_NAMESPACES CONFIG_PID_NS CONFIG_IPC_NS CONFIG_UTS_NS CONFIG_USER_NS CONFIG_NET_NS
    CONFIG_CGROUPS CONFIG_MEMCG CONFIG_CGROUP_FREEZER
    CONFIG_UNIX_DIAG CONFIG_INET_DIAG CONFIG_INET_TCP_DIAG CONFIG_PACKET_DIAG CONFIG_NETLINK_DIAG
    CONFIG_VIRTIO_MMIO CONFIG_VIRTIO_BLK CONFIG_VIRTIO_NET CONFIG_VIRTIO_CONSOLE
    CONFIG_SECCOMP_FILTER CONFIG_POSIX_MQUEUE CONFIG_SYSVIPC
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
    echo "ERROR: Required DeltaBox kernel config symbols missing!" >&2
    exit 1
  fi
  echo "All ${#REQUIRED[@]} required DeltaBox symbols verified =y!"
fi

echo "=== Compiling DeltaBox Guest Kernel (-j$JOBS) ==="
make -C "$SRC" O="$BUILD" ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" Image

cp "$BUILD/arch/riscv/boot/Image" "$OUT/guest-deltabox-Image"
cp "$BUILD/vmlinux" "$OUT/guest-deltabox-vmlinux"
cp "$BUILD/.config" "$OUT/guest-deltabox-kernel.config"
ls -lh "$OUT/guest-deltabox-Image" "$OUT/guest-deltabox-vmlinux"
echo "=== DeltaBox Guest Kernel ready: $OUT/guest-deltabox-Image ==="
