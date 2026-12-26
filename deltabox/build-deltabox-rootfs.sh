#!/usr/bin/env bash
# Build Debian Sid riscv64 rootfs (deltabox-rootfs.ext4, 4 GiB) and XFS reflink=1
# data volume (deltabox-data.xfs, 4 GiB) completely without sudo.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

DB_DIR="$FC_RV_ROOT/deltabox"
BUILD="$DB_DIR/build"
STAGE="$BUILD/stage-rootfs"
OUT="$DB_DIR/images"
BASE_TAR="$BUILD/debian-sid-riscv64-base.tar"
REF_TAR="$BUILD/delta-box-ae-ref.tar.gz"
ROOTFS="$OUT/deltabox-rootfs.ext4"
XFS_IMG="$OUT/deltabox-data.xfs"
KERNEL="$OUT/guest-deltabox-Image"
QEMU="$FC_RV_PREFIX/bin/qemu-system-riscv64"

mkdir -p "$BUILD" "$OUT"

if [ ! -f "$KERNEL" ]; then
  echo "ERROR: Missing $KERNEL. Run ./deltabox/build-deltabox-kernel.sh first." >&2
  exit 1
fi

if [ ! -f "$BASE_TAR" ]; then
  echo "=== Exporting Debian Sid riscv64 base image via docker ==="
  docker pull --platform linux/riscv64 docker.1ms.run/library/debian:sid-slim
  CID=$(docker create --platform linux/riscv64 docker.1ms.run/library/debian:sid-slim /bin/true)
  docker export "$CID" -o "$BASE_TAR"
  docker rm "$CID" >/dev/null
  docker rmi docker.1ms.run/library/debian:sid-slim >/dev/null 2>&1 || true
fi

echo "=== Building 4 GiB XFS reflink=1 data volume ==="
rm -f "$XFS_IMG"
truncate -s 4G "$XFS_IMG"
/usr/sbin/mkfs.xfs -q -f -m reflink=1 -L deltabox_xfs "$XFS_IMG"
XFS_VER=$(/usr/sbin/xfs_db -r -c version "$XFS_IMG" 2>&1 || true)
echo "[xfs_db] $XFS_VER"
if ! echo "$XFS_VER" | grep -q "REFLINK"; then
  echo "ERROR: XFS image does not report REFLINK!" >&2
  exit 1
fi

echo "=== Staging Debian Sid riscv64 rootfs with fakeroot ==="
rm -rf "$STAGE"
mkdir -p "$STAGE"

# Create helper scripts outside fakeroot first
cat << "EINIT" > "$BUILD/deltabox-init"
#!/bin/sh
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
ln -sfn /proc/self/fd /dev/fd
ln -sfn /proc/self/fd/0 /dev/stdin
ln -sfn /proc/self/fd/1 /dev/stdout
ln -sfn /proc/self/fd/2 /dev/stderr
mkdir -p /dev/pts /dev/shm /run /tmp /mnt/xfs /mnt/base /mnt/work
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs -o mode=1777 tmpfs /dev/shm 2>/dev/null || true
mount -t tmpfs tmpfs /run 2>/dev/null || true
ln -sf /proc/self/mounts /etc/mtab 2>/dev/null || true

# Mount optional /dev/vdb (XFS reflink=1 data volume) at /mnt/xfs and bind /tmp onto it
if [ -b /dev/vdb ] && mount -t xfs /dev/vdb /mnt/xfs 2>/dev/null; then
  mkdir -p /mnt/xfs/tmp
  chmod 1777 /mnt/xfs/tmp
  mount --bind /mnt/xfs/tmp /tmp
  echo "[deltabox-init] Mounted /dev/vdb (XFS) at /mnt/xfs and bound /tmp"
else
  mount -t tmpfs -o mode=1777 tmpfs /tmp 2>/dev/null || true
fi

# Expose read-only base root at /mnt/base for RootOverlaySandbox
if mount --bind / /mnt/base 2>/dev/null; then
  mount -o remount,ro,bind /mnt/base 2>/dev/null || true
fi

hostname -F /etc/hostname 2>/dev/null || true
for tok in $(cat /proc/cmdline); do
  case "$tok" in
    deltabox_epoch=*)
      /usr/local/bin/busybox date -u -s "@${tok#deltabox_epoch=}" >/dev/null 2>&1 || true
      ;;
  esac
done

# Network setup
/usr/local/bin/busybox ip link set lo up 2>/dev/null || true
if grep -q "deltabox_provision=1" /proc/cmdline; then
  if /usr/local/bin/busybox ip link show eth0 >/dev/null 2>&1; then
    /usr/local/bin/busybox ip link set eth0 up
    /usr/local/bin/busybox ip addr add 10.0.2.15/24 dev eth0 2>/dev/null || true
    /usr/local/bin/busybox ip route add default via 10.0.2.2 2>/dev/null || true
  fi
  echo "[deltabox-init] Running /root/provision.sh ..."
  /bin/bash /root/provision.sh
  RC=$?
  echo "=== DELTABOX_PROVISION_RC=$RC ==="
  sync
  umount /mnt/base 2>/dev/null || true
  umount /tmp 2>/dev/null || true
  umount /mnt/xfs 2>/dev/null || true
  sync
  /usr/local/bin/busybox poweroff -f
fi

if grep -q "deltabox_autorun=1" /proc/cmdline; then
  RC=1
  if [ -b /dev/vdc ] && mount /dev/vdc /mnt/work; then
    if [ -x /mnt/work/run.sh ]; then
      echo "[deltabox-init] Running /mnt/work/run.sh ..."
      /bin/bash /mnt/work/run.sh
      RC=$?
    else
      echo "[deltabox-init] ERROR: /mnt/work/run.sh missing or not executable"
      RC=2
    fi
    echo "=== DELTABOX_GUEST_RC=$RC ==="
    sync
    umount /mnt/work 2>/dev/null || true
  else
    echo "[deltabox-init] ERROR: failed to mount /dev/vdc on /mnt/work"
    echo "=== DELTABOX_GUEST_RC=3 ==="
  fi
  sync
  umount /mnt/base 2>/dev/null || true
  umount /tmp 2>/dev/null || true
  umount /mnt/xfs 2>/dev/null || true
  sync
  /usr/local/bin/busybox poweroff -f
fi

echo "DeltaBox RISC-V Guest Ready ($(uname -r), $(uname -m), CPUs=$(nproc))"
exec /bin/bash
EINIT
chmod +x "$BUILD/deltabox-init"

cat << "EPROV" > "$BUILD/provision.sh"
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

echo "[provision] Configuring Tsinghua Debian Sid riscv64 mirror..."
rm -f /etc/apt/sources.list.d/debian.sources
cat << "ESRC" > /etc/apt/sources.list
deb http://mirrors.tuna.tsinghua.edu.cn/debian sid main
ESRC
printf "nameserver 10.0.2.3\n" > /etc/resolv.conf

echo "[provision] Running apt-get update..."
apt-get -o Acquire::Check-Valid-Until=false update

echo "[provision] Installing DeltaBox packages (python3, gcc, xfsprogs, criu, etc.)..."
apt-get -o Acquire::Check-Valid-Until=false install -y --no-install-recommends \
  python3 python3-pytest python3-pycriu \
  gcc libc6-dev make \
  xfsprogs util-linux e2fsprogs dmsetup \
  rsync git bash coreutils procps iproute2 psmisc lsof strace \
  criu ca-certificates

echo "[provision] Setting up /app helpers and compiling agentfs C tools..."
mkdir -p /app
if [ -d /repo ]; then
  ln -sfn /repo/ae/vendor/d-overlayfs/agentfs /app/agentfs
  ln -sfn /repo/ae/vendor/d-overlayfs/guest/rl /app/rl
  ln -sfn /repo/backends/deltabox/gsd/template_fork.py /app/template_fork.py
  ln -sfn /repo/ae/vendor/d-overlayfs/benchresults/2026-05-11_swesearch_war/swesearch_replay_engine.py /app/swesearch_replay_engine.py
  ln -sfn /repo/ae/runners/guest/war_inputs.py /app/war_inputs.py
  gcc -O2 -Wall -o /app/ovl_ioctl /repo/ae/vendor/d-overlayfs/agentfs/ovl_ioctl.c
  gcc -O2 -Wall -o /app/ovl_ioctl_bench /repo/ae/vendor/d-overlayfs/agentfs/ovl_ioctl_bench.c
  gcc -O2 -Wall -o /app/bystander_test /repo/ae/vendor/d-overlayfs/agentfs/bystander_test.c
  cp /app/ovl_ioctl /usr/local/bin/ovl_ioctl
  ln -sf /usr/local/bin/busybox /usr/sbin/pivot_root
fi

echo "[provision] Cleaning apt caches..."
apt-get clean
rm -rf /var/lib/apt/lists/*

echo "[provision] Verification:"
python3 --version
pytest --version
gcc --version | head -n 1
mkfs.xfs -V
xfs_io -V
criu --version
ls -lh /app/ovl_ioctl /app/ovl_ioctl_bench /app/bystander_test 2>/dev/null || true
echo "[provision] SUCCESS!"
EPROV
chmod +x "$BUILD/provision.sh"

MKE2FS="$(fc_rv_mke2fs)"
BUSYBOX_BIN="$FC_RV_ROOT/tools/busybox-riscv64/bin/busybox"
rm -f "$ROOTFS"

fakeroot bash -euo pipefail -c "
  tar -xf \"$BASE_TAR\" -C \"$STAGE\"
  mkdir -p \"$STAGE/usr/local/bin\" \"$STAGE/mnt/xfs\" \"$STAGE/mnt/base\" \"$STAGE/mnt/work\" \"$STAGE/root\" \"$STAGE/repo\"
  cp \"$BUSYBOX_BIN\" \"$STAGE/usr/local/bin/busybox\"
  chmod 755 \"$STAGE/usr/local/bin/busybox\"
  cp \"$BUILD/deltabox-init\" \"$STAGE/sbin/deltabox-init\"
  chmod 755 \"$STAGE/sbin/deltabox-init\"
  cp \"$BUILD/provision.sh\" \"$STAGE/root/provision.sh\"
  chmod 755 \"$STAGE/root/provision.sh\"
  echo deltabox-rv > \"$STAGE/etc/hostname\"
  echo \"127.0.0.1 localhost deltabox-rv\" > \"$STAGE/etc/hosts\"
  echo \"nameserver 10.0.2.3\" > \"$STAGE/etc/resolv.conf\"
  ln -sf /proc/self/mounts \"$STAGE/etc/mtab\"
  if [ -f \"$REF_TAR\" ]; then
    tar -xzf \"$REF_TAR\" -C \"$STAGE/repo\"
  fi
  \"$MKE2FS\" -t ext4 -d \"$STAGE\" -L deltaboxroot -m 0 -F \"$ROOTFS\" 4G
"

rm -rf "$STAGE"
ls -lh "$ROOTFS" "$XFS_IMG"

echo "=== Booting QEMU RISC-V to provision Debian packages inside deltabox-rootfs.ext4 ==="
LD_LIBRARY_PATH="$FC_RV_PREFIX/lib:${LD_LIBRARY_PATH:-}" \
  "$QEMU" \
  -machine "virt,aia=aplic-imsic" \
  -cpu "rv64,h=true,sscofpmf=true" \
  -smp 8 \
  -m 4G \
  -nographic \
  -no-reboot \
  -kernel "$KERNEL" \
  -append "root=/dev/vda rw console=ttyS0 earlycon=sbi nokaslr init=/sbin/deltabox-init deltabox_provision=1 deltabox_epoch=$(date -u +%s)" \
  -drive "file=$ROOTFS,format=raw,if=none,id=hd0" \
  -device "virtio-blk-device,drive=hd0" \
  -netdev "user,id=net0" \
  -device "virtio-net-device,netdev=net0" \
  2>&1 | tee "$BUILD/provision.log"

if ! grep -q "=== DELTABOX_PROVISION_RC=0 ===" "$BUILD/provision.log"; then
  echo "ERROR: Provisioning failed! See $BUILD/provision.log" >&2
  exit 1
fi

echo "=== Applying CRIU 4.3.1 riscv64 64-bit PAGE_MASK fix & ext4 fsck ==="
if [ -f "$DB_DIR/scripts/patch_criu_riscv64_pagemask.py" ]; then
  /usr/sbin/debugfs -R "dump /usr/sbin/criu $BUILD/criu.orig" "$ROOTFS" >/dev/null
  python3 "$DB_DIR/scripts/patch_criu_riscv64_pagemask.py" "$BUILD/criu.orig" "$BUILD/criu.patched"
  /usr/sbin/debugfs -w -R "rm /usr/sbin/criu" -R "write $BUILD/criu.patched /usr/sbin/criu" -R "set_inode_field /usr/sbin/criu mode 0100755" "$ROOTFS" >/dev/null
  rm -f "$BUILD/criu.orig" "$BUILD/criu.patched"
  /usr/sbin/e2fsck -fy "$ROOTFS" >/dev/null 2>&1 || true
  /usr/sbin/e2fsck -fn "$ROOTFS"
fi

echo "=== DeltaBox Debian Sid riscv64 Rootfs & XFS Volume Ready! ==="
ls -lh "$ROOTFS" "$XFS_IMG"
