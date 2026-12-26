#!/usr/bin/env python3
"""Measure CoW page sharing (RSS vs PSS) across N=1,4,16,64 forked children from a 64 MiB template."""
from __future__ import annotations
import ctypes, json, mmap, os, select, signal, sys, tempfile, time
from pathlib import Path

sys.path.insert(0, "/repo/backends/deltabox/gsd")
sys.path.insert(0, "/repo/ae/vendor/d-overlayfs/guest/rl")
import batched_fork


def read_smaps_kb(pid: int) -> dict[str, int]:
    out = {}
    for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            parts = v.strip().split()
            if parts and parts[0].isdigit():
                out[k.strip()] = int(parts[0])
    return out


def main() -> int:
    out_path = Path(sys.argv[1])
    mem_mib = 64
    size = mem_mib * 1024 * 1024
    buf = mmap.mmap(-1, size, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS, mmap.PROT_READ | mmap.PROT_WRITE)
    arr = (ctypes.c_ubyte * size).from_buffer(buf)
    for off in range(0, size, 4096):
        arr[off] = (off // 4096) & 0xFF

    parent_stats = read_smaps_kb(os.getpid())
    rows = []
    for n in (1, 4, 16, 64):
        pids = []
        t0 = time.monotonic_ns()
        for _ in range(n):
            p = os.fork()
            if p == 0:
                os.kill(os.getpid(), signal.SIGSTOP)
                os._exit(0)
            pids.append(p)
        t_fork_ms = (time.monotonic_ns() - t0) / 1e6
        # Wait for all children to stop
        for p in pids:
            os.waitpid(p, os.WUNTRACED)
        total_rss_kb = 0
        total_pss_kb = 0
        total_priv_kb = 0
        total_shared_kb = 0
        for p in pids:
            st = read_smaps_kb(p)
            total_rss_kb += st.get("Rss", 0)
            total_pss_kb += st.get("Pss", 0)
            total_priv_kb += st.get("Private_Dirty", 0) + st.get("Private_Clean", 0)
            total_shared_kb += st.get("Shared_Dirty", 0) + st.get("Shared_Clean", 0)
        for p in pids:
            os.kill(p, signal.SIGKILL)
            os.waitpid(p, 0)
        sharing_ratio = total_shared_kb / max(total_rss_kb, 1)
        rows.append({
            "n": n,
            "mem_mib": mem_mib,
            "pure_fork_wall_ms": round(t_fork_ms, 2),
            "per_child_fork_ms": round(t_fork_ms / n, 2),
            "parent_rss_mib": round(parent_stats.get("Rss", 0) / 1024.0, 2),
            "sum_children_rss_mib": round(total_rss_kb / 1024.0, 2),
            "sum_children_pss_mib": round(total_pss_kb / 1024.0, 2),
            "sum_children_private_mib": round(total_priv_kb / 1024.0, 2),
            "sum_children_shared_mib": round(total_shared_kb / 1024.0, 2),
            "cow_sharing_ratio": round(sharing_ratio, 4),
        })
        print(json.dumps(rows[-1]), flush=True)
    out_path.write_text(json.dumps({"ok": True, "rows": rows}, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
