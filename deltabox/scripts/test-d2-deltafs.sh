#!/usr/bin/env bash
# Phase D2 comprehensive DeltaFS kernel acceptance suite inside RISC-V Firecracker MicroVM
set -uo pipefail

OUT=/mnt/work/out
mkdir -p "$OUT"

echo "=== [D2-0] Verify XFS reflink=1 backing /tmp (/dev/vdb) ==="
xfs_db -r -c version /dev/vdb | tee "$OUT/filesystem-features.txt"
grep -q "REFLINK" "$OUT/filesystem-features.txt" || { echo "ERROR: /dev/vdb lacks REFLINK"; exit 1; }
stat -f -c "tmp_fstype=%T" /tmp

dmesg -C 2>/dev/null || true

echo "=== [D2-1] Strict 4-case stale_fd_probe.py ==="
python3 /repo/replay/diagnostics/overlayfs/stale_fd_probe.py 2>&1 | tee "$OUT/stale_fd_probe.jsonl"
RC_STALE=${PIPESTATUS[0]}
echo "stale_fd_probe rc=$RC_STALE"

echo "=== [D2-2] Extra DeltaFS invariants (submount, restore, multigen, atomic fail, exec) ==="
python3 /mnt/work/verify_deltafs_extra.py "$OUT/d2-extra.json"
RC_EXTRA=$?
echo "verify_deltafs_extra rc=$RC_EXTRA"

echo "=== [D2-3] Full official agentfs test suite (11 scripts on XFS reflink=1) ==="
SUITES=(
  test_full.sh
  test_cross_checkpoint_fd_cow.sh
  test_deleted_open_resurrect.sh
  test_mmap_crash.sh
  test_bystander_fd.sh
  test_concurrent_rw.sh
  test_dentry_stale.sh
  test_dir_cache.sh
  test_lazy_switch_write.sh
  test_xfs_reflink_copyup.sh
  test_xfs_partial_write.sh
)

python3 - "$OUT" "${SUITES[@]}" << "PYEOF"
import json, os, re, subprocess, sys
from pathlib import Path

out = Path(sys.argv[1])
suites = sys.argv[2:]
rows = []
for name in suites:
    print(f"--- Running {name} ---", flush=True)
    env = dict(os.environ, WORK_BASE="/tmp/d2-" + name.removesuffix(".sh"))
    try:
        res = subprocess.run(
            ["bash", "/app/agentfs/" + name],
            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            timeout=120,
        )
        out_txt, rc = res.stdout, res.returncode
    except subprocess.TimeoutExpired as e:
        out_txt = (e.stdout or "") + "\n[FAIL] SUITE TIMED OUT after 120s\n"
        rc = 124
    class _R: pass
    res = _R(); res.stdout = out_txt; res.returncode = rc
    (out / (name + ".log")).write_text(res.stdout)
    plain = re.sub(r"\x1b\[[0-9;]*m", "", res.stdout)
    assertions = [
        {"status": s.lower(), "label": lbl.strip()}
        for s, lbl in re.findall(r"\[(PASS|FAIL|WARN)\]\s*([^\n]*)", plain)
    ]
    n_pass = sum(1 for a in assertions if a["status"] == "pass")
    n_fail = sum(1 for a in assertions if a["status"] == "fail")
    n_warn = sum(1 for a in assertions if a["status"] == "warn")
    ok = (res.returncode == 0) and (n_fail == 0) and (n_pass > 0)
    print(f"  => {name}: rc={res.returncode} pass={n_pass} fail={n_fail} warn={n_warn} ok={ok}", flush=True)
    if not ok:
        for line in plain.splitlines()[-30:]:
            print("    | " + line, flush=True)
    rows.append({
        "suite": name,
        "returncode": res.returncode,
        "pass": n_pass,
        "fail": n_fail,
        "warn": n_warn,
        "ok": ok,
        "assertions": assertions,
    })

core_names = {"test_full.sh", "test_cross_checkpoint_fd_cow.sh", "test_deleted_open_resurrect.sh"}
core_rows = [r for r in rows if r["suite"] in core_names]
(out / "correctness.json").write_text(json.dumps({
    "rows": core_rows,
    "ok": all(r["ok"] for r in core_rows),
    "scope": "DeltaFS Linux 6.12.123 RISC-V clean-room correctness suite on XFS reflink=1 (/dev/vdb)",
}, indent=2))
(out / "d2-agentfs-all.json").write_text(json.dumps({
    "rows": rows,
    "ok": all(r["ok"] for r in rows),
    "total_pass": sum(r["pass"] for r in rows),
    "total_fail": sum(r["fail"] for r in rows),
    "total_warn": sum(r["warn"] for r in rows),
}, indent=2))
raise SystemExit(0 if all(r["ok"] for r in rows) else 1)
PYEOF
RC_SUITES=$?

echo "=== [D2-4] Kernel dmesg health check ==="
dmesg > "$OUT/dmesg.log" 2>&1 || true
if grep -qiE "kernel BUG|BUG:|Oops:|WARNING:|Kernel panic|panic:|use-after-free|KASAN|scheduling while atomic|possible circular locking|general protection" "$OUT/dmesg.log"; then
  echo "[FAIL] Kernel error/warning detected in dmesg!"
  grep -niE "kernel BUG|BUG:|Oops:|WARNING:|Kernel panic|panic:|use-after-free|KASAN|scheduling while atomic|possible circular locking|general protection" "$OUT/dmesg.log" | head -n 40
  RC_DMESG=1
else
  echo "[PASS] dmesg is 100% clean (zero BUG/Oops/WARNING/UAF/lockdep)"
  RC_DMESG=0
fi

echo "=== [D2] SUMMARY: stale=$RC_STALE extra=$RC_EXTRA suites=$RC_SUITES dmesg=$RC_DMESG ==="
if [ "$RC_STALE" -eq 0 ] && [ "$RC_EXTRA" -eq 0 ] && [ "$RC_SUITES" -eq 0 ] && [ "$RC_DMESG" -eq 0 ]; then
  echo "=== [D2] ALL DELTAFS KERNEL TESTS PASSED ==="
  exit 0
else
  exit 1
fi
