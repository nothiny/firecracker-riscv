#!/usr/bin/env python3
"""Phase D4 Exp 2: Deep-Search Resident Memory Control (Paper Fig. 6a, 6b).

Replays a deterministic 25-iteration MCTS tree-search trajectory with real
frozen SIGSTOP templates (template_fork), real InstructionSemanticParser, and
real /proc/<pid>/smaps_rollup RSS & PSS accounting across all 4 policies:
  1. none             : keep every checkpoint's warm template pinned forever
  2. lightweight-skip : skip template creation for read-only exploration commands
  3. reachability-GC  : evict templates on pruned/closed MCTS branches upon backtrack
  4. async-warm       : reachability-GC + lightweight-skip + read-only prewarm
"""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, "/repo")
sys.path.insert(0, "/repo/backends/deltabox/gsd")

from semantic_parser import InstructionSemanticParser
from template_fork import TemplatePool
import prewarm


def read_smaps_kib(pid: int) -> tuple[int, int]:
    """Return (rss_kib, pss_kib) from /proc/<pid>/smaps_rollup."""
    rss = pss = 0
    try:
        for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
            if line.startswith("Rss:"):
                rss = int(line.split()[1])
            elif line.startswith("Pss:"):
                pss = int(line.split()[1])
    except OSError:
        pass
    return rss, pss


def wait_pid_gone(pid: int, timeout: float = 2.0) -> None:
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout:
        if not Path(f"/proc/{pid}").exists():
            return
        time.sleep(0.002)


MEM_WORKER = r"""
import json, os, select, sys
sys.path.insert(0, "/repo")
sys.path.insert(0, "/repo/backends/deltabox/gsd")
import template_fork

fifo_in = os.environ["SHELL_CMD_IN"]
fifo_out = os.environ["SHELL_CMD_OUT"]
in_fd = os.open(fifo_in, os.O_RDWR | os.O_NONBLOCK)
f_in = os.fdopen(in_fd, "r")
out_fd = os.open(fifo_out, os.O_RDWR)
f_out = os.fdopen(out_fd, "w")

template_fd, template_write_path = template_fork.install_template_endpoint()

# Base 16 MiB shared Python working set + per-step private dirty pages
base_heap = bytearray(16 * 1024 * 1024)
for off in range(0, len(base_heap), 4096):
    base_heap[off] = (off // 4096) & 0xff
dirty_chunks = []

while True:
    try:
        ready, _, _ = select.select([in_fd, template_fd], [], [], 1.0)
    except InterruptedError:
        continue
    if not ready:
        continue
    if template_fd in ready:
        role = template_fork.handle_template_message(template_fd, template_write_path)
        if role in ("child", "parent_resumed"):
            continue
    if in_fd not in ready:
        continue
    line = f_in.readline()
    if not line:
        continue
    req = json.loads(line)
    op = req.get("op")
    if op == "mutate":
        mb_new = req.get("new_mb", 2)
        chunk = bytearray(mb_new * 1024 * 1024)
        step = req.get("step", 0)
        for off in range(0, len(chunk), 4096):
            chunk[off] = (step + off // 4096) & 0xff
        dirty_chunks.append(chunk)
        base_off = ((step * 256) % 3840) * 4096
        for off in range(base_off, min(base_off + 1024 * 1024, len(base_heap)), 4096):
            base_heap[off] = (step ^ 0xaa) & 0xff
        resp = {"ok": True, "pid": os.getpid(), "chunks": len(dirty_chunks)}
    elif op == "readonly":
        s = sum(base_heap[i] for i in range(0, len(base_heap), 65536))
        resp = {"ok": True, "pid": os.getpid(), "checksum": s}
    elif op == "shutdown":
        f_out.write(json.dumps({"ok": True}) + "\n")
        f_out.flush()
        break
    else:
        resp = {"ok": False}
    f_out.write(json.dumps(resp) + "\n")
    f_out.flush()
"""


# Deterministic 25-step MCTS search trajectory:
# Each entry: (step, action_type, command_str, parent_step, prune_steps_on_backtrack)
TRAJECTORY = [
    (1,  "mutate",   "sed -i 's/foo/bar/' app.py",         0, []),
    (2,  "readonly", "git status",                         1, []),
    (3,  "mutate",   "pytest tests/test_core.py",          2, []),
    (4,  "readonly", "git diff --stat",                    3, []),
    (5,  "mutate",   "python3 -c 'import app; app.fix1()'",4, []),
    (6,  "readonly", "grep -rn 'def parse' src/",          5, []),
    (7,  "restore",  "backtrack",                          3, [4, 5, 6]),          # prune dead-end branch A
    (8,  "mutate",   "sed -i 's/x/y/' parser.py",          3, []),
    (9,  "readonly", "cat parser.py | head -n 50",         8, []),
    (10, "mutate",   "pytest tests/test_parser.py",        9, []),
    (11, "mutate",   "python3 -c 'import parser'",        10, []),
    (12, "restore",  "backtrack",                          3, [8, 9, 10, 11]),     # prune dead-end branch B
    (13, "mutate",   "sed -i 's/a/b/' solver.py",          3, []),
    (14, "readonly", "ls -la src/solver/",                13, []),
    (15, "mutate",   "pytest tests/test_solver.py",       14, []),
    (16, "readonly", "git log -n 5 --oneline",            15, []),
    (17, "mutate",   "sed -i 's/err/ok/' solver.py",      16, []),
    (18, "restore",  "backtrack",                         13, [15, 16, 17]),       # prune dead-end sub-branch C
    (19, "mutate",   "sed -i 's/v1/v2/' engine.py",       13, []),
    (20, "readonly", "grep -rn 'class Engine' src/",      19, []),
    (21, "mutate",   "pytest tests/test_engine.py",       20, []),
    (22, "readonly", "git status -s",                     21, []),
    (23, "restore",  "backtrack",                         13, [19, 20, 21, 22]),   # prune dead-end sub-branch D
    (24, "mutate",   "sed -i 's/bug/fix/' final.py",      13, []),
    (25, "readonly", "pytest --collect-only -q",          24, []),
]


def rpc(fifo_in: Path, fifo_out: Path, req: dict) -> dict:
    with open(fifo_in, "w") as fin:
        fin.write(json.dumps(req) + "\n")
        fin.flush()
    with open(fifo_out, "r") as fout:
        return json.loads(fout.readline())


def run_policy(policy: str) -> dict:
    print(f"  === Policy: {policy} ===", flush=True)
    use_gc = policy in ("reachability-GC", "async-warm")
    use_lw = policy in ("lightweight-skip", "async-warm")
    use_prewarm = policy == "async-warm"

    chan = Path(tempfile.mkdtemp(prefix=f"d4-mem-{policy}-", dir="/dev/shm"))
    fifo_in = chan / "cmd.in"
    fifo_out = chan / "cmd.out"
    os.mkfifo(fifo_in, 0o600)
    os.mkfifo(fifo_out, 0o600)
    worker_py = chan / "worker.py"
    worker_py.write_text(MEM_WORKER)
    agent_pid_file = chan / "agent.pid"
    ns_init_pid_file = chan / "ns_init.pid"

    for stale in ("/tmp/template_ctrl.in", "/tmp/template_ctrl.out"):
        if os.path.exists(stale):
            os.unlink(stale)

    env = {
        **os.environ,
        "SHELL_CMD_IN": str(fifo_in),
        "SHELL_CMD_OUT": str(fifo_out),
        "AGENT_PID_FILE": str(agent_pid_file),
        "AGENT_NS_INIT_PID_FILE": str(ns_init_pid_file),
        "DELTABOX_FIXED_ACTIVE_PID": "100",
    }
    proc = subprocess.Popen(
        [sys.executable, "/repo/backends/deltabox/gsd/namespace_launcher.py",
         sys.executable, str(worker_py)],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )

    pool = None
    active_pid = None
    ns_init_pid = None
    try:
        t0 = time.monotonic()
        while time.monotonic() - t0 < 15.0:
            if agent_pid_file.exists() and Path("/tmp/template_ctrl.in").exists():
                txt = agent_pid_file.read_text().strip()
                if txt.isdigit():
                    active_pid = int(txt)
                    if ns_init_pid_file.exists():
                        nt = ns_init_pid_file.read_text().strip()
                        if nt.isdigit():
                            ns_init_pid = int(nt)
                    break
            time.sleep(0.05)
        assert active_pid, "worker did not start"

        pool = TemplatePool(reaper_pid=ns_init_pid or active_pid)

        # Root checkpoint step 0
        tmpl0 = pool.request_stash_template(active_pid, "step_0", timeout=5.0, setsid_template=True)
        assert tmpl0 is not None, "root stash_template failed"
        step_to_ckpt = {0: "step_0"}
        step_replay_count = {0: 0}
        curve = []
        ckpt_latencies = []
        lw_event_latencies = []
        std_event_latencies = []
        restore_latencies = []
        prewarm_runs = 0
        lw_skips = 0
        gc_evicts = 0

        for step, action, cmd, parent_step, prunes in TRAJECTORY:
            ev_ms = 0.0
            strat_used = action
            if action == "restore":
                target_ckpt = step_to_ckpt[parent_step]
                t_r0 = time.perf_counter()
                tmpl_pid = pool.get(target_ckpt)
                assert tmpl_pid is not None, f"missing template {target_ckpt} under {policy}"
                try:
                    os.kill(active_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                wait_pid_gone(active_pid, timeout=2.0)
                _, new_active = pool.request_fork(
                    tmpl_pid, target_ckpt, timeout=5.0, fixed_active_pid=100
                )
                assert new_active is not None, f"request_fork failed on step {step} meta={pool.last_fork_meta} log={Path('/tmp/template_fork.log').read_text()[-400:] if Path('/tmp/template_fork.log').exists() else ''}"
                active_pid = new_active
                pw_thread = None
                if use_prewarm:
                    pw_thread = prewarm.spawn_prewarm(active_pid)
                for _ in range(step_replay_count.get(parent_step, 0)):
                    rpc(fifo_in, fifo_out, {"op": "readonly"})
                ev_ms = (time.perf_counter() - t_r0) * 1000.0
                if pw_thread is not None:
                    pw_thread.join(timeout=2.0)
                    prewarm_runs += 1
                restore_latencies.append(ev_ms)
                step_to_ckpt[step] = target_ckpt
                step_replay_count[step] = step_replay_count.get(parent_step, 0)

                if use_gc and prunes:
                    evicted_pids = []
                    for ps in prunes:
                        ck = step_to_ckpt.get(ps)
                        if ck and ck not in ("step_0", target_ckpt):
                            ev_pid = pool.get(ck)
                            if ev_pid is not None:
                                pool.discard(ck)
                                evicted_pids.append(ev_pid)
                                gc_evicts += 1
                    for ep in evicted_pids:
                        wait_pid_gone(ep, timeout=1.0)
            else:
                if action == "mutate":
                    rpc(fifo_in, fifo_out, {"op": "mutate", "step": step, "new_mb": 2})
                else:
                    rpc(fifo_in, fifo_out, {"op": "readonly"})

                strat = InstructionSemanticParser.parse_strategy(cmd) if use_lw else "standard"
                strat_used = strat
                t_c0 = time.perf_counter()
                if use_lw and strat == "lightweight":
                    step_to_ckpt[step] = step_to_ckpt[parent_step]
                    step_replay_count[step] = step_replay_count.get(parent_step, 0) + 1
                    lw_skips += 1
                    ev_ms = (time.perf_counter() - t_c0) * 1000.0
                    lw_event_latencies.append(ev_ms)
                else:
                    ck_id = f"step_{step}"
                    tmpl_pid = pool.request_stash_template(active_pid, ck_id, timeout=5.0, setsid_template=True)
                    assert tmpl_pid is not None, f"stash_template failed at step {step}"
                    ev_ms = (time.perf_counter() - t_c0) * 1000.0
                    step_to_ckpt[step] = ck_id
                    step_replay_count[step] = 0
                    std_event_latencies.append(ev_ms)
                ckpt_latencies.append(ev_ms)

            pids = {active_pid}
            for ck_id, tpid in list(pool.templates.items()):
                if os.path.isdir(f"/proc/{tpid}"):
                    pids.add(tpid)
            tot_rss = 0
            tot_pss = 0
            for p in pids:
                r, ps = read_smaps_kib(p)
                tot_rss += r
                tot_pss += ps
            curve.append({
                "step": step,
                "action": action,
                "strategy": strat_used,
                "live_templates": len([1 for tp in pool.templates.values() if os.path.isdir(f"/proc/{tp}")]),
                "sum_rss_mib": round(tot_rss / 1024.0, 2),
                "sum_pss_mib": round(tot_pss / 1024.0, 2),
                "event_ms": round(ev_ms, 2),
            })

        peak_pss = max(c["sum_pss_mib"] for c in curve)
        final_pss = curve[-1]["sum_pss_mib"]
        peak_rss = max(c["sum_rss_mib"] for c in curve)
        peak_tmpls = max(c["live_templates"] for c in curve)
        mean_ckpt = sum(ckpt_latencies) / max(1, len(ckpt_latencies))
        mean_rest = sum(restore_latencies) / max(1, len(restore_latencies))
        print(f"    => peak_PSS={peak_pss:.1f}MiB final_PSS={final_pss:.1f}MiB peak_RSS={peak_rss:.1f}MiB "
              f"peak_tmpls={peak_tmpls} lw_skips={lw_skips} gc_evicts={gc_evicts} "
              f"mean_ckpt={mean_ckpt:.2f}ms mean_restore={mean_rest:.2f}ms", flush=True)
        return {
            "policy": policy,
            "peak_pss_mib": peak_pss,
            "final_pss_mib": final_pss,
            "peak_rss_mib": peak_rss,
            "peak_templates": peak_tmpls,
            "lw_skips": lw_skips,
            "gc_evicts": gc_evicts,
            "prewarm_runs": prewarm_runs,
            "mean_ckpt_ms": round(mean_ckpt, 2),
            "mean_std_ckpt_ms": round(sum(std_event_latencies) / max(1, len(std_event_latencies)), 2),
            "mean_lw_ckpt_ms": round(sum(lw_event_latencies) / max(1, len(lw_event_latencies)), 4) if lw_event_latencies else None,
            "mean_restore_ms": round(mean_rest, 2),
            "curve": curve,
        }
    finally:
        if pool is not None:
            for ck_id in list(pool.templates.keys()):
                pool.discard(ck_id)
            pool.close()
        if active_pid is not None:
            try:
                os.kill(active_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        shutil.rmtree(chan, ignore_errors=True)


def main():
    out_path = Path(sys.argv[1])
    print("[Exp2] Running 25-step MCTS Deep-Search Memory Control across 4 policies...", flush=True)
    policies = ["none", "lightweight-skip", "reachability-GC", "async-warm"]
    results = {pol: run_policy(pol) for pol in policies}
    base_pss = results["none"]["peak_pss_mib"]
    summary = {
        "ok": True,
        "trajectory_steps": len(TRAJECTORY),
        "policies": results,
        "peak_pss_reduction_vs_none_pct": {
            pol: round((1.0 - results[pol]["peak_pss_mib"] / max(base_pss, 0.1)) * 100.0, 1)
            for pol in policies
        },
        "final_pss_reduction_vs_none_pct": {
            pol: round((1.0 - results[pol]["final_pss_mib"] / max(results["none"]["final_pss_mib"], 0.1)) * 100.0, 1)
            for pol in policies
        },
        "fig6b_mean_ckpt_speedup_lw_vs_none": round(
            results["none"]["mean_ckpt_ms"] / max(results["lightweight-skip"]["mean_ckpt_ms"], 0.01), 2
        ),
    }
    out_path.write_text(json.dumps(summary, indent=2))
    print(f"[Exp2] Saved {out_path}", flush=True)


if __name__ == "__main__":
    main()
