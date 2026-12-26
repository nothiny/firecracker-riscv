#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

"$FC_RV_ROOT/env/build-busybox.sh"
"$FC_RV_ROOT/env/build-curl.sh"

BB="$FC_RV_ROOT/tools/busybox-riscv64"
STAGE="$FC_RV_ROOT/src-deps/stage-host-rootfs"
OUT="$FC_RV_ROOT/env/images"
IMG="$OUT/host-rootfs.ext4"

rm -rf "$STAGE"
mkdir -p "$STAGE"/{bin,sbin,usr/bin,usr/sbin,etc/init.d,proc,sys,dev,tmp,run,root,work,mnt}
cp -a "$BB"/* "$STAGE/"
cp -a "$FC_RV_ROOT/tools/curl-riscv64/bin/curl" "$STAGE/usr/bin/curl"

cat <<'EOS' > "$STAGE/etc/passwd"
root:x:0:0:root:/root:/bin/sh
EOS
cat <<'EOS' > "$STAGE/etc/group"
root:x:0:
kvm:x:100:root
EOS
cat <<'EOS' > "$STAGE/etc/hostname"
riscv-host
EOS
cat <<'EOS' > "$STAGE/etc/hosts"
127.0.0.1 localhost riscv-host
EOS

cat <<'EOS' > "$STAGE/etc/inittab"
::sysinit:/etc/init.d/rcS
ttyS0::respawn:-/bin/sh
::ctrlaltdel:/sbin/reboot
::shutdown:/bin/umount -a -r
EOS

cat <<'EOS' > "$STAGE/etc/init.d/rcS"
#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /tmp /run
mount -t devpts devpts /dev/pts
mount -t tmpfs tmpfs /tmp
mount -t tmpfs tmpfs /run
hostname -F /etc/hostname

# Configure loopback and QEMU SLIRP eth0
ip link set lo up
if ip link show eth0 >/dev/null 2>&1; then
  ip link set eth0 up
  ip addr add 10.0.2.15/24 dev eth0 2>/dev/null || true
  ip route add default via 10.0.2.2 2>/dev/null || true
fi

# Mount optional /dev/vdb work disk on /work
if [ -b /dev/vdb ]; then
  mount /dev/vdb /work 2>/dev/null && echo "[host-init] Mounted /dev/vdb on /work"
fi

echo "=========================================="
echo " RISC-V KVM Host Ready ($(uname -r), $(uname -m), $(nproc) CPUs)"
[ -e /dev/kvm ] && echo " /dev/kvm: AVAILABLE" || echo " /dev/kvm: MISSING"
echo "=========================================="

# Support automated batch test execution via /work/autorun.sh
if [ -x /work/autorun.sh ] && grep -q "fc_autorun=1" /proc/cmdline; then
  echo "[host-init] Running /work/autorun.sh ..."
  /work/autorun.sh
  RC=$?
  echo "[host-init] /work/autorun.sh exited with code $RC"
  sync
  umount /work 2>/dev/null || true
  poweroff -f
fi
EOS
chmod +x "$STAGE/etc/init.d/rcS"

mkdir -p "$OUT"
rm -f "$IMG"
"$(fc_rv_mke2fs)" -t ext4 -d "$STAGE" -L hostroot -m 0 -F "$IMG" 512M
ls -lh "$IMG"
echo "=== Host Rootfs ready: $IMG ==="
