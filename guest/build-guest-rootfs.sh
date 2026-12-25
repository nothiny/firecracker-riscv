#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/env.sh"

"$FC_RV_ROOT/env/build-busybox.sh"

BB="$FC_RV_ROOT/tools/busybox-riscv64"
STAGE="$FC_RV_ROOT/src-deps/stage-guest-rootfs"
OUT="$FC_RV_ROOT/guest/images"
CROSS_CC="${CROSS_COMPILE:-riscv64-buildroot-linux-musl-}gcc"

rm -rf "$STAGE"
mkdir -p "$STAGE"/{bin,sbin,usr/bin,usr/sbin,etc/init.d,proc,sys,dev,tmp,run,root,mnt}
cp -a "$BB"/* "$STAGE/"

# Compile static demo binary /root/hello and /hello
cat <<'EOC' > "$FC_RV_ROOT/src-deps/hello.c"
#include <stdio.h>
int main(void) {
    printf("Hello from RISC-V MicroVM!\n");
    return 0;
}
EOC
"$CROSS_CC" -static -O2 -o "$STAGE/root/hello" "$FC_RV_ROOT/src-deps/hello.c"
cp "$STAGE/root/hello" "$STAGE/hello"

# Minimal lsblk helper using /sys/block so lsblk works cleanly in BusyBox Guest
cat <<'EOS' > "$STAGE/usr/bin/lsblk"
#!/bin/sh
printf "%-8s %-7s %4s %6s %5s %s\n" "NAME" "MAJ:MIN" "RM" "SIZE" "TYPE" "MOUNTPOINTS"
for d in /sys/block/*; do
  [ -d "$d" ] || continue
  name=$(basename "$d")
  case "$name" in loop*|ram*) continue ;; esac
  dev=$(cat "$d/dev" 2>/dev/null || echo "0:0")
  rm=$(cat "$d/removable" 2>/dev/null || echo "0")
  sectors=$(cat "$d/size" 2>/dev/null || echo "0")
  mb=$((sectors / 2048))
  if [ "$mb" -ge 1024 ]; then
    size="$((mb / 1024))G"
  else
    size="${mb}M"
  fi
  mp=$(awk -v dev="/dev/$name" '$1 == dev {print $2; exit}' /proc/mounts)
  [ -z "$mp" ] && grep -q "root=/dev/$name" /proc/cmdline && mp="/"
  printf "%-8s %-7s %4s %6s %5s %s\n" "$name" "$dev" "$rm" "$size" "disk" "$mp"
done
EOS
chmod +x "$STAGE/usr/bin/lsblk"

cat <<'EOS' > "$STAGE/etc/passwd"
root:x:0:0:root:/root:/bin/sh
EOS
cat <<'EOS' > "$STAGE/etc/group"
root:x:0:
EOS
cat <<'EOS' > "$STAGE/etc/hostname"
riscv-microvm
EOS

cat <<'EOS' > "$STAGE/etc/inittab"
::sysinit:/etc/init.d/rcS
ttyS0::respawn:-/bin/sh
::shutdown:/bin/umount -a -r
EOS

cat <<'EOS' > "$STAGE/etc/init.d/rcS"
#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /tmp /run
mount -t devpts devpts /dev/pts
mount -t tmpfs tmpfs /tmp
hostname -F /etc/hostname
ip link set lo up 2>/dev/null || true
echo "RISC-V MicroVM Guest booted ($(uname -r), $(uname -m), CPUs=$(nproc))"
EOS
chmod +x "$STAGE/etc/init.d/rcS"

# /init for initramfs mode
cat <<'EOS' > "$STAGE/init"
#!/bin/sh
/etc/init.d/rcS
cd /root
exec /bin/sh
EOS
chmod +x "$STAGE/init"

mkdir -p "$OUT"
# 1. Build initramfs cpio.gz
(cd "$STAGE" && find . -print0 | cpio --null -ov --format=newc 2>/dev/null | gzip -9 > "$OUT/guest-initramfs.cpio.gz")

# 2. Build ext4 rootfs image (64M is fast & compact; can resize up anytime)
rm -f "$OUT/guest-rootfs.ext4"
/usr/sbin/mke2fs -t ext4 -d "$STAGE" -L guestroot -m 0 -F "$OUT/guest-rootfs.ext4" 64M

ls -lh "$OUT/guest-initramfs.cpio.gz" "$OUT/guest-rootfs.ext4"
echo "=== Guest Rootfs ready ==="
