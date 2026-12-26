#!/usr/bin/env bash
set -uo pipefail

OUT=/mnt/work/out
mkdir -p "$OUT"
export PYTHONPATH="/mnt/work:/repo:/repo/backends/deltabox/gsd"

python3 /mnt/work/apply_riscv_guest_compat.py

dmesg -C 2>/dev/null || true

echo "=== [D3-0] Inspect /mnt/base and pivot_root diagnostic ==="
mount | grep -E "mnt/base|dev/shm| / " || true
ls -ld /mnt/base /mnt/base/usr/bin/python3 /sbin/pivot_root /usr/sbin/pivot_root 2>&1 || true

# Temporarily capture stderr from RootOverlaySandbox launcher on failure if needed
python3 - << "PYEOF"
from pathlib import Path
p = Path("/repo/backends/deltabox/gsd/root_sandbox.py")
t = p.read_text()
old = 'stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)'
new = 'stdout=open("/tmp/root_sandbox_launch.log","w"), stderr=subprocess.STDOUT)'
if old in t:
    p.write_text(t.replace(old, new, 1))
PYEOF

echo "=== [D3-A] Official RootOverlaySandbox coupled rollback (ae/appliance/direct/check.py) ==="
unshare -m --propagation private python3 /repo/ae/appliance/direct/check.py 2>&1 | tee "$OUT/root-sandbox-check.log"
RC_ROOT=${PIPESTATUS[0]}
if [ "$RC_ROOT" -ne 0 ] && [ -f /tmp/root_sandbox_launch.log ]; then
  echo "--- /tmp/root_sandbox_launch.log ---"
  cat /tmp/root_sandbox_launch.log | tee "$OUT/root-sandbox-launch.log"
fi
grep -q "PASS coupled rollback" "$OUT/root-sandbox-check.log" && RC_ROOT_PASS=0 || RC_ROOT_PASS=1
echo "root_sandbox_check rc=$RC_ROOT pass_marker=$RC_ROOT_PASS"

echo "=== [D3-B] CRIU probe + standalone lazy-pages + SandboxController dual-path ==="
python3 /mnt/work/verify_d3_criu_dualpath.py "$OUT/d3-criu-dualpath.json" 2>&1 | tee "$OUT/d3-criu-dualpath.log"
RC_DUAL=${PIPESTATUS[0]}
echo "verify_d3_criu_dualpath rc=$RC_DUAL"

echo "=== [D3-C] Kernel dmesg health check ==="
dmesg > "$OUT/dmesg.log" 2>&1 || true
if grep -qiE "kernel BUG|BUG:|Oops:|WARNING:|Kernel panic|panic:|use-after-free|KASAN|scheduling while atomic|general protection" "$OUT/dmesg.log"; then
  echo "[FAIL] Kernel error/warning in dmesg!"
  grep -niE "kernel BUG|BUG:|Oops:|WARNING:|Kernel panic|panic:|use-after-free|KASAN|scheduling while atomic|general protection" "$OUT/dmesg.log" | head -n 40
  RC_DMESG=1
else
  echo "[PASS] dmesg is 100% clean"
  RC_DMESG=0
fi

echo "=== [D3] SUMMARY: root=$RC_ROOT root_pass=$RC_ROOT_PASS dual=$RC_DUAL dmesg=$RC_DMESG ==="
if [ "$RC_ROOT" -eq 0 ] && [ "$RC_ROOT_PASS" -eq 0 ] && [ "$RC_DUAL" -eq 0 ] && [ "$RC_DMESG" -eq 0 ]; then
  echo "=== [D3] ALL CRIU & COUPLED ROLLBACK TESTS PASSED ==="
  exit 0
else
  exit 1
fi
