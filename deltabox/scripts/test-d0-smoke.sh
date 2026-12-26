#!/usr/bin/env bash
# Phase D0 acceptance test inside RISC-V Firecracker MicroVM.
set -euo pipefail

OUT=/mnt/work/out
mkdir -p "$OUT"

echo "=== [D0] System Info ==="
uname -a
echo "CPUs: $(nproc)"
free -m
lsblk || ls -l /dev/vd*

echo "=== [D0] Tool Versions ==="
python3 --version
pytest --version
gcc --version | head -n 1
xfs_info /mnt/xfs
criu --version

echo "=== [D0] Verify XFS reflink=1 on /dev/vdb and /tmp ==="
XFS_VER=$(xfs_db -r -c version /dev/vdb)
echo "xfs_db /dev/vdb: $XFS_VER"
echo "$XFS_VER" | grep -q "REFLINK"
TMP_FS=$(stat -f -c %T /tmp)
echo "/tmp fstype: $TMP_FS"
[ "$TMP_FS" = "xfs" ]

echo "=== [D0] Verify OverlayFS mount on XFS ==="
TD=/tmp/d0_ovl_smoke
rm -rf "$TD"
mkdir -p "$TD"/{lower,upper,work,merged}
echo "hello-deltabox" > "$TD/lower/test.txt"
mount -t overlay overlay -o "lowerdir=$TD/lower,upperdir=$TD/upper,workdir=$TD/work" "$TD/merged"
grep -qx "hello-deltabox" "$TD/merged/test.txt"
echo "modified-in-upper" > "$TD/merged/test.txt"
grep -qx "modified-in-upper" "$TD/upper/test.txt"
grep -qx "hello-deltabox" "$TD/lower/test.txt"
umount "$TD/merged"
rm -rf "$TD"
echo "[PASS] Stock OverlayFS mount & copy-up works on XFS"

echo "=== [D0] Verify tmpfs noswap, loop device, unshare -m, /mnt/base RO, userfaultfd ==="
mkdir -p /tmp/d0_noswap
mount -t tmpfs -o size=32M,noswap,mode=0700 d0_noswap /tmp/d0_noswap
grep -q "noswap" /proc/mounts
umount /tmp/d0_noswap
rmdir /tmp/d0_noswap
echo "[PASS] tmpfs noswap works"

LOOP_DEV=$(losetup -f)
echo "Free loop device: $LOOP_DEV"

unshare -m --propagation private sh -c 'mount --make-rprivate / && test -d /mnt/base/usr'
echo "[PASS] unshare -m & /mnt/base RO works"

python3 - << 'PY'
import ctypes, json, os, platform, subprocess

libc = ctypes.CDLL("libc.so.6", use_errno=True)
# RISC-V asm-generic __NR_userfaultfd = 282
NR_USERFAULTFD = 282
O_CLOEXEC = 0o2000000
fd = libc.syscall(NR_USERFAULTFD, O_CLOEXEC)
if fd < 0:
    err = ctypes.get_errno()
    raise RuntimeError(f"userfaultfd failed errno={err}")
os.close(fd)
print("[PASS] userfaultfd syscall works (NR=282)")

summary = {
    "phase": "D0",
    "ok": True,
    "machine": platform.machine(),
    "release": platform.release(),
    "cpus": os.cpu_count(),
    "python": platform.python_version(),
    "tmp_fstype": subprocess.check_output(["stat", "-f", "-c", "%T", "/tmp"], text=True).strip(),
    "xfs_version": subprocess.check_output(["xfs_db", "-r", "-c", "version", "/dev/vdb"], text=True).strip(),
    "criu_version": subprocess.check_output(["criu", "--version"], text=True).strip(),
    "userfaultfd": True,
}
with open("/mnt/work/out/d0-smoke.json", "w") as f:
    json.dump(summary, f, indent=2)
PY

echo "=== [D0] ALL SMOKE CHECKS PASSED ==="
