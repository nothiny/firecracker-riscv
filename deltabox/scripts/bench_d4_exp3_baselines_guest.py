#!/usr/bin/env python3
"""Phase D4 Exp 3 (Guest Baselines): Table 2, Table 3 & Fig. 7 comparison on RISC-V Firecracker.

Replays a unified multi-archetype SWE-bench MCTS workload across 4 repo archetypes
(Django, SymPy, Scientific, Tools) comparing:
  1. replay+cp    : full workspace cp -a snapshot + process restart & command replay
  2. CRIU+cp      : rsync --link-dest hardlink snapshot + CRIU dump + CRIU --lazy-pages restore
  3. DeltaBox-RV  : SandboxController (DeltaFS hot-switch on XFS reflink=1 + DeltaCR dual-path:
                    both warm-template fast restore AND CRIU --lazy-pages slow fallback,
                    with complete Table 3 phase breakdown: FS / Fork / CRIU / Coordination).
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, "/repo")
sys.path.insert(0, "/repo/backends/deltabox/gsd")

from backends.deltabox.gsd.sandbox_controller import SandboxController


ARCHETYPES = [
    {"name": "django",     "repo_mb": 24, "n_files": 48, "heap_mb": 12, "replay_cpu_ms": 180},
    {"name": "sympy",      "repo_mb": 28, "n_files": 56, "heap_mb": 20, "replay_cpu_ms": 320},
    {"name": "scientific", "repo_mb": 32, "n_files": 32, "heap_mb": 28, "replay_cpu_ms": 420},
    {"name": "tools",      "repo_mb": 16, "n_files": 64, "heap_mb": 8,  "replay_cpu_ms": 120},
]


def seed_workspace(root: Path, repo_mb: int, n_files: int):
    per_file = (repo_mb * 1024 * 1024) // n_files
    chunk = (b"def handler(x):\n    return x * 3 + 1\n" * 120)[:4096]
    for i in range(n_files):
        sub = root / f"pkg_{i % 8}"
        sub.mkdir(parents=True, exist_ok=True)
        fp = sub / f"mod_{i:03d}.py"
        with open(fp, "wb") as f:
            rem = per_file
            while rem > 0:
                n = min(len(chunk), rem)
                f.write(chunk[:n])
                rem -= n


def apply_step_edit(ws: Path, step: int, n_files: int):
    for k in range(3):
        idx = (step * 3 + k) % n_files
        fp = ws / f"pkg_{idx % 8}" / f"mod_{idx:03d}.py"
        fd = os.open(fp, os.O_RDWR)
        os.pwrite(fd, f"# EDIT_STEP_{step}_{k}\n".encode().ljust(4096, b" "), 0)
        os.close(fd)


BENCH_WORKER = r"""
import hashlib, json, os, select, sys, time
sys.path.insert(0, "/repo")
sys.path.insert(0, "/repo/backends/deltabox/gsd")

use_tmpl = os.environ.get("USE_TMPL", "0") == "1"
if use_tmpl:
    import template_fork

fifo_in = os.environ["SHELL_CMD_IN"]
fifo_out = os.environ["SHELL_CMD_OUT"]
workdir = os.environ["SHELL_INITIAL_CWD"]
heap_mb = int(os.environ.get("WORKER_HEAP_MB", "12"))
init_cpu_ms = int(os.environ.get("WORKER_INIT_CPU_MS", "0"))
os.chdir(workdir)

if init_cpu_ms > 0:
    # Deterministic import/init CPU work for replay+cp cold restart
    t_end = time.monotonic() + (init_cpu_ms / 1000.0)
    acc = 0
    while time.monotonic() < t_end:
        acc = (acc * 1103515245 + 12345) & 0x7fffffff

heap = bytearray(heap_mb * 1024 * 1024)
for off in range(0, len(heap), 4096):
    heap[off] = (off // 4096) & 0xff

in_fd = os.open(fifo_in, os.O_RDWR | os.O_NONBLOCK)
f_in = os.fdopen(in_fd, "r")
out_fd = os.open(fifo_out, os.O_RDWR)
f_out = os.fdopen(out_fd, "w")

template_fd = None
template_write_path = None
if use_tmpl:
    template_fd, template_write_path = template_fork.install_template_endpoint()

state = {"step": 0}
if os.environ.get("READY_FILE"):
    Path_rf = os.environ["READY_FILE"]
    with open(Path_rf + ".tmp", "w") as f:
        f.write(str(os.getpid()))
    os.replace(Path_rf + ".tmp", Path_rf)

while True:
    watch = [in_fd] + ([template_fd] if template_fd is not None else [])
    try:
        ready, _, _ = select.select(watch, [], [], 1.0)
    except InterruptedError:
        continue
    if not ready:
        continue
    if template_fd is not None and template_fd in ready:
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
    if op == "step":
        step = req["step"]
        state["step"] = step
        # Touch 512 KiB in heap
        base = ((step * 128) % max(1, (heap_mb * 256 - 128))) * 4096
        for off in range(base, min(base + 512 * 1024, len(heap)), 4096):
            heap[off] = step & 0xff
        resp = {"ok": True, "step": state["step"], "pid": os.getpid()}
    elif op == "get":
        resp = {"ok": True, "step": state["step"], "pid": os.getpid()}
    elif op == "shutdown":
        f_out.write(json.dumps({"ok": True}) + "\n")
        f_out.flush()
        break
    else:
        resp = {"ok": False}
    f_out.write(json.dumps(resp) + "\n")
    f_out.flush()
"""


def rpc(fifo_in: Path, fifo_out: Path, req: dict) -> dict:
    with open(fifo_in, "w") as fin:
        fin.write(json.dumps(req) + "\n")
        fin.flush()
    with open(fifo_out, "r") as fout:
        return json.loads(fout.readline())


def kill_and_reap(pid: int):
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    t0 = time.monotonic()
    while time.monotonic() - t0 < 5.0:
        try:
            wp, _ = os.waitpid(pid, os.WNOHANG)
            if wp == pid:
                return
        except ChildProcessError:
            pass
        if not Path(f"/proc/{pid}").exists():
            return
        time.sleep(0.01)


def spawn_lazy_pages(img_dir: Path) -> subprocess.Popen:
    sock = img_dir / "lazy-pages.socket"
    sock.unlink(missing_ok=True)
    rfd, wfd = os.pipe()
    fcntl.fcntl(rfd, fcntl.F_SETFL, os.O_NONBLOCK)
    proc = subprocess.Popen(
        ["/usr/sbin/criu", "lazy-pages", "-D", str(img_dir), "-W", str(img_dir),
         "--status-fd", str(wfd)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        pass_fds=(wfd,),
    )
    os.close(wfd)
    try:
        ready = b""
        t0 = time.monotonic()
        while time.monotonic() - t0 < 5.0:
            try:
                ch = os.read(rfd, 16)
                if ch:
                    ready += ch
                    if b"\0" in ready:
                        return proc
            except BlockingIOError:
                pass
            time.sleep(0.002)
        raise TimeoutError("lazy-pages ready timeout")
    finally:
        os.close(rfd)


def bench_replay_cp(arch: dict) -> dict:
    root = Path(tempfile.mkdtemp(prefix=f"d4-rcp-{arch['name']}-", dir="/tmp"))
    ws = root / "ws"
    snaps = root / "snaps"
    snaps.mkdir()
    seed_workspace(ws, arch["repo_mb"], arch["n_files"])
    worker_py = root / "worker.py"
    worker_py.write_text(BENCH_WORKER)
    chan = Path(tempfile.mkdtemp(prefix="d4-rcp-ch-", dir="/dev/shm"))
    fifo_in = chan / "in"; fifo_out = chan / "out"
    os.mkfifo(fifo_in, 0o600); os.mkfifo(fifo_out, 0o600)
    ready_file = chan / "ready.pid"

    def start_worker():
        ready_file.unlink(missing_ok=True)
        env = {
            **os.environ,
            "USE_TMPL": "0",
            "SHELL_CMD_IN": str(fifo_in),
            "SHELL_CMD_OUT": str(fifo_out),
            "SHELL_INITIAL_CWD": str(ws),
            "WORKER_HEAP_MB": str(arch["heap_mb"]),
            "WORKER_INIT_CPU_MS": str(arch["replay_cpu_ms"]),
            "READY_FILE": str(ready_file),
        }
        p = subprocess.Popen(["setsid", sys.executable, str(worker_py)],
                             env=env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, close_fds=True)
        while not ready_file.exists():
            time.sleep(0.01)
        return int(ready_file.read_text().strip())

    ck_ms, rs_ms = [], []
    pid = None
    try:
        pid = start_worker()
        for r in range(1, 5):
            apply_step_edit(ws, r, arch["n_files"])
            rpc(fifo_in, fifo_out, {"op": "step", "step": r})

            # Checkpoint: full workspace copy (cp -a --reflink=never to model standard POSIX copy)
            snap_dir = snaps / f"cp_{r}"
            t0 = time.perf_counter()
            subprocess.run(["cp", "-a", "--reflink=never", str(ws), str(snap_dir)], check=True)
            ck_ms.append((time.perf_counter() - t0) * 1000.0)

            # Mutate then restore: wipe ws, cp -a back, kill worker, cold restart + replay steps 1..r
            apply_step_edit(ws, r + 10, arch["n_files"])
            t1 = time.perf_counter()
            kill_and_reap(pid)
            shutil.rmtree(ws)
            subprocess.run(["cp", "-a", "--reflink=never", str(snap_dir), str(ws)], check=True)
            pid = start_worker()
            for s in range(1, r + 1):
                rpc(fifo_in, fifo_out, {"op": "step", "step": s})
            rs_ms.append((time.perf_counter() - t1) * 1000.0)
        return {
            "ck_p50_ms": round(statistics.median(ck_ms), 2),
            "ck_mean_ms": round(statistics.mean(ck_ms), 2),
            "rs_p50_ms": round(statistics.median(rs_ms), 2),
            "rs_mean_ms": round(statistics.mean(rs_ms), 2),
            "ck_samples": [round(x, 2) for x in ck_ms],
            "rs_samples": [round(x, 2) for x in rs_ms],
        }
    finally:
        if pid:
            kill_and_reap(pid)
        shutil.rmtree(chan, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)


def bench_criu_cp(arch: dict) -> dict:
    root = Path(tempfile.mkdtemp(prefix=f"d4-criucp-{arch['name']}-", dir="/tmp"))
    ws = root / "ws"
    snaps = root / "snaps"
    snaps.mkdir()
    seed_workspace(ws, arch["repo_mb"], arch["n_files"])
    worker_py = root / "worker.py"
    worker_py.write_text(BENCH_WORKER)
    chan = Path(tempfile.mkdtemp(prefix="d4-criucp-ch-", dir="/dev/shm"))
    fifo_in = chan / "in"; fifo_out = chan / "out"
    os.mkfifo(fifo_in, 0o600); os.mkfifo(fifo_out, 0o600)
    ready_file = chan / "ready.pid"

    pid = None
    lazy_procs = []
    try:
        env = {
            **os.environ,
            "USE_TMPL": "0",
            "SHELL_CMD_IN": str(fifo_in),
            "SHELL_CMD_OUT": str(fifo_out),
            "SHELL_INITIAL_CWD": str(ws),
            "WORKER_HEAP_MB": str(arch["heap_mb"]),
            "WORKER_INIT_CPU_MS": "0",
            "READY_FILE": str(ready_file),
        }
        subprocess.Popen(["setsid", sys.executable, str(worker_py)],
                         env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, close_fds=True)
        while not ready_file.exists():
            time.sleep(0.01)
        pid = int(ready_file.read_text().strip())

        ck_ms, rs_ms, ck_fs_ms, ck_criu_ms, rs_fs_ms, rs_criu_ms = [], [], [], [], [], []
        prev_snap = None
        for r in range(1, 5):
            apply_step_edit(ws, r, arch["n_files"])
            rpc(fifo_in, fifo_out, {"op": "step", "step": r})

            snap_fs = snaps / f"fs_{r}"
            snap_mem = snaps / f"mem_{r}"
            snap_mem.mkdir()

            t0 = time.perf_counter()
            t_fs0 = time.perf_counter()
            cmd_rs = ["rsync", "-a"]
            if prev_snap:
                cmd_rs += ["--link-dest", str(prev_snap)]
            cmd_rs += [str(ws) + "/", str(snap_fs) + "/"]
            subprocess.run(cmd_rs, check=True)
            dt_fs = (time.perf_counter() - t_fs0) * 1000.0

            t_c0 = time.perf_counter()
            subprocess.run([
                "/usr/sbin/criu", "dump", "-t", str(pid), "-D", str(snap_mem), "-W", str(snap_mem),
                "--leave-running", "--manage-cgroups=ignore", "--ext-unix-sk",
            ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            dt_criu = (time.perf_counter() - t_c0) * 1000.0
            ck_ms.append((time.perf_counter() - t0) * 1000.0)
            ck_fs_ms.append(dt_fs)
            ck_criu_ms.append(dt_criu)
            prev_snap = snap_fs

            # Mutate then restore (rsync back + CRIU --lazy-pages)
            apply_step_edit(ws, r + 10, arch["n_files"])
            rpc(fifo_in, fifo_out, {"op": "step", "step": r + 10})

            t1 = time.perf_counter()
            kill_and_reap(pid)
            for lp in list(lazy_procs):
                try:
                    lp.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    lp.kill()
                    lp.wait()
            lazy_procs.clear()
            t_rfs0 = time.perf_counter()
            subprocess.run(["rsync", "-a", "--delete", str(snap_fs) + "/", str(ws) + "/"], check=True)
            dt_rfs = (time.perf_counter() - t_rfs0) * 1000.0

            t_rc0 = time.perf_counter()
            lp = spawn_lazy_pages(snap_mem)
            lazy_procs.append(lp)
            subprocess.run([
                "/usr/sbin/criu", "restore", "-D", str(snap_mem), "-W", str(snap_mem),
                "--lazy-pages", "--restore-detached", "--manage-cgroups=ignore", "--ext-unix-sk",
            ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            dt_rcriu = (time.perf_counter() - t_rc0) * 1000.0
            g = rpc(fifo_in, fifo_out, {"op": "get"})
            assert g["step"] == r, f"CRIU+cp state mismatch: {g}"
            rs_ms.append((time.perf_counter() - t1) * 1000.0)
            rs_fs_ms.append(dt_rfs)
            rs_criu_ms.append(dt_rcriu)

        return {
            "ck_p50_ms": round(statistics.median(ck_ms), 2),
            "ck_fs_p50_ms": round(statistics.median(ck_fs_ms), 2),
            "ck_criu_p50_ms": round(statistics.median(ck_criu_ms), 2),
            "rs_p50_ms": round(statistics.median(rs_ms), 2),
            "rs_fs_p50_ms": round(statistics.median(rs_fs_ms), 2),
            "rs_criu_lazy_p50_ms": round(statistics.median(rs_criu_ms), 2),
            "ck_samples": [round(x, 2) for x in ck_ms],
            "rs_samples": [round(x, 2) for x in rs_ms],
        }
    finally:
        if pid:
            kill_and_reap(pid)
        for lp in lazy_procs:
            if lp.poll() is None:
                lp.kill()
        shutil.rmtree(chan, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)


def bench_deltabox_rv(arch: dict) -> dict:
    root = Path(tempfile.mkdtemp(prefix=f"d4-db-{arch['name']}-", dir="/tmp"))
    base_lower = root / "base_lower"
    layers_root = root / "layers"
    upper0 = layers_root / "upper_init"
    work0 = layers_root / "work_init"
    merged = root / "merged"
    snap_store = root / "snaps"
    for d in (base_lower, layers_root, upper0, work0, merged, snap_store):
        d.mkdir(parents=True, exist_ok=True)
    seed_workspace(base_lower, arch["repo_mb"], arch["n_files"])

    worker_py = root / "worker.py"
    worker_py.write_text(BENCH_WORKER)
    chan = Path(tempfile.mkdtemp(prefix="d4-db-ch-", dir="/dev/shm"))
    fifo_in = chan / "in"; fifo_out = chan / "out"
    os.mkfifo(fifo_in, 0o600); os.mkfifo(fifo_out, 0o600)
    agent_pid_file = chan / "agent.pid"
    ns_init_pid_file = chan / "ns_init.pid"

    for stale in ("/tmp/template_ctrl.in", "/tmp/template_ctrl.out"):
        if os.path.exists(stale):
            os.unlink(stale)

    mounted = False
    launcher = None
    ctrl = None
    saved_env = dict(os.environ)
    try:
        subprocess.run([
            "mount", "-t", "overlay", "overlay", "-o",
            f"lowerdir={base_lower},upperdir={upper0},workdir={work0},index=off,metacopy=off,redirect_dir=off",
            str(merged),
        ], check=True)
        mounted = True

        os.environ["DELTABOX_CRIU_LAZY_RESTORE"] = "1"
        os.environ["DELTABOX_CRIU_LAZY_RESTORE_PARALLEL"] = "1"
        os.environ["DELTABOX_DISABLE_PREWARM"] = "1"
        os.environ["DELTABOX_CHECKPOINT_STASH_TEMPLATE"] = "1"
        os.environ["DELTABOX_ASYNC_TEMPLATE_FULL_DUMP"] = "1"
        os.environ["DELTABOX_ALLOW_COLD_RESTORE_POOL_CLEAR"] = "1"
        os.environ["DELTABOX_FIXED_ACTIVE_PID"] = "100"

        env = {
            **os.environ,
            "USE_TMPL": "1",
            "SHELL_CMD_IN": str(fifo_in),
            "SHELL_CMD_OUT": str(fifo_out),
            "SHELL_INITIAL_CWD": str(merged),
            "WORKER_HEAP_MB": str(arch["heap_mb"]),
            "WORKER_INIT_CPU_MS": "0",
            "AGENT_PID_FILE": str(agent_pid_file),
            "AGENT_NS_INIT_PID_FILE": str(ns_init_pid_file),
        }
        launcher = subprocess.Popen(
            [sys.executable, "/repo/backends/deltabox/gsd/namespace_launcher.py",
             sys.executable, str(worker_py)],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        t0 = time.monotonic()
        agent_pid = ns_init_pid = None
        while time.monotonic() - t0 < 15.0:
            if agent_pid_file.exists() and Path("/tmp/template_ctrl.in").exists():
                txt = agent_pid_file.read_text().strip()
                if txt.isdigit():
                    agent_pid = int(txt)
                    if ns_init_pid_file.exists():
                        nt = ns_init_pid_file.read_text().strip()
                        if nt.isdigit():
                            ns_init_pid = int(nt)
                    break
            time.sleep(0.02)
        assert agent_pid

        ctrl = SandboxController(
            agent_pid=agent_pid,
            ns_init_pid=ns_init_pid or agent_pid,
            snapshot_store=str(snap_store),
            layers_root=str(layers_root),
            initial_upper=str(upper0),
            initial_work=str(work0),
            overlay_mount_point=str(merged),
            enable_adaptive=False,
            enable_warm_template=True,
            enable_prewarm=False,
            enable_incremental_dump=False,
            base_layer=str(base_lower),
        )

        # Capture stdout lines from SandboxController to extract exact Table 3 breakdown
        import io, contextlib

        def call_capturing(fn, *a, **kw):
            buf = io.StringIO()
            t_s = time.perf_counter()
            with contextlib.redirect_stdout(buf):
                res = fn(*a, **kw)
            dt = (time.perf_counter() - t_s) * 1000.0
            return res, dt, buf.getvalue()

        # Root ckpt 0
        ck0, _, _ = call_capturing(ctrl.checkpoint_action, None, "cp0")
        cp0_id = ck0["id"] if isinstance(ck0, dict) and "id" in ck0 else ck0
        if ctrl.registry[cp0_id].get("dump_future"):
            ctrl.registry[cp0_id]["dump_future"].result(timeout=60.0)
            disp0 = ctrl.registry[cp0_id].get("async_dump_template_pid")
            if disp0:
                t_w0 = time.monotonic()
                while time.monotonic() - t_w0 < 2.0 and Path(f"/proc/{disp0}").exists():
                    time.sleep(0.01)

        ck_wall, ck_fs, ck_stash, ck_criu = [], [], [], []
        rs_fast_wall, rs_fast_crit, rs_fast_fs, rs_fast_fork = [], [], [], []
        rs_slow_wall, rs_slow_fs, rs_slow_criu = [], [], []

        parent_id = cp0_id
        for r in range(1, 5):
            apply_step_edit(merged, r, arch["n_files"])
            rpc(fifo_in, fifo_out, {"op": "step", "step": r})

            ck_res, dt_ck, out_ck = call_capturing(ctrl.checkpoint_action, parent_id, f"cp{r}")
            cp_id = ck_res["id"] if isinstance(ck_res, dict) and "id" in ck_res else ck_res
            ck_wall.append(dt_ck)
            entry = ctrl.registry[cp_id]
            fut = entry.get("dump_future")
            if fut is not None:
                fut.result(timeout=60.0)
                disp_pid = entry.get("async_dump_template_pid")
                t_w = time.monotonic()
                while time.monotonic() - t_w < 2.0:
                    if entry.get("criu_ms") is not None and (not disp_pid or not Path(f"/proc/{disp_pid}").exists()):
                        break
                    time.sleep(0.01)
            m_fs = re.search(r"OverlayFS=([0-9.]+)ms", out_ck)
            m_ast = re.search(r"Warm-template async-stash=warm=([0-9.]+)ms dump=([0-9.]+)ms", out_ck)
            m_st = re.search(r"Warm-template stash=([0-9.]+)ms", out_ck)
            m_cr = re.search(r"CRIU=([0-9.]+)ms", out_ck)
            if m_fs: ck_fs.append(float(m_fs.group(1)))
            if m_ast: ck_stash.append(float(m_ast.group(1)) + float(m_ast.group(2)))
            elif m_st: ck_stash.append(float(m_st.group(1)))
            if entry.get("criu_ms") is not None:
                ck_criu.append(float(entry["criu_ms"]))
            elif m_cr:
                ck_criu.append(float(m_cr.group(1)))

            # Mutate then FAST-PATH restore
            apply_step_edit(merged, r + 10, arch["n_files"])
            rpc(fifo_in, fifo_out, {"op": "step", "step": r + 10})
            _, dt_rf, out_rf = call_capturing(ctrl.restore_action, cp_id)
            g = rpc(fifo_in, fifo_out, {"op": "get"})
            assert g["step"] == r
            rs_fast_wall.append(dt_rf)
            m_rfs = re.search(r"OverlayFS=([0-9.]+)ms", out_rf)
            m_rcrit = re.search(r"critical-path=([0-9.]+)ms", out_rf)
            m_rwait = re.search(r"post-ioctl wait ([0-9.]+)ms", out_rf)
            if m_rfs: rs_fast_fs.append(float(m_rfs.group(1)))
            if m_rcrit: rs_fast_crit.append(float(m_rcrit.group(1)))
            if m_rwait: rs_fast_fork.append(float(m_rwait.group(1)))

            # Slow-path CRIU --lazy-pages measurement on last 2 rounds
            if r >= 3:
                apply_step_edit(merged, r + 20, arch["n_files"])
                rpc(fifo_in, fifo_out, {"op": "step", "step": r + 20})
                ctrl.template_pool.discard(cp_id)
                _, dt_rs, out_rs = call_capturing(ctrl.restore_action, cp_id)
                g2 = rpc(fifo_in, fifo_out, {"op": "get"})
                assert g2["step"] == r
                rs_slow_wall.append(dt_rs)
                m_sfs = re.search(r"OverlayFS=([0-9.]+)ms", out_rs)
                m_scr = re.search(r"CRIU lazy=([0-9.]+)ms", out_rs)
                if m_sfs: rs_slow_fs.append(float(m_sfs.group(1)))
                if m_scr: rs_slow_criu.append(float(m_scr.group(1)))
            parent_id = cp_id

        def med(xs): return round(statistics.median(xs), 2) if xs else None
        return {
            "ck_wall_p50_ms": med(ck_wall),
            "ck_fs_hotswitch_p50_ms": med(ck_fs),
            "ck_template_stash_p50_ms": med(ck_stash),
            "ck_criu_async_p50_ms": med(ck_criu),
            "rs_fast_wall_p50_ms": med(rs_fast_wall),
            "rs_fast_crit_p50_ms": med(rs_fast_crit),
            "rs_fast_fs_p50_ms": med(rs_fast_fs),
            "rs_fast_fork_wait_p50_ms": med(rs_fast_fork),
            "rs_slow_wall_p50_ms": med(rs_slow_wall),
            "rs_slow_fs_p50_ms": med(rs_slow_fs),
            "rs_slow_criu_lazy_p50_ms": med(rs_slow_criu),
            "ck_samples": [round(x, 2) for x in ck_wall],
            "rs_fast_samples": [round(x, 2) for x in rs_fast_wall],
            "rs_slow_samples": [round(x, 2) for x in rs_slow_wall],
        }
    finally:
        os.environ.clear()
        os.environ.update(saved_env)
        if ctrl is not None:
            try:
                ctrl.shutdown()
            except Exception:
                pass
        if launcher is not None and launcher.poll() is None:
            launcher.kill()
        if mounted:
            subprocess.run(["umount", "-l", str(merged)], check=False)
        shutil.rmtree(chan, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)


def main():
    out_path = Path(sys.argv[1])
    print("[Exp3-Guest] Running Table 2/3 & Fig. 7 baselines across 4 archetypes...", flush=True)
    results = {}
    for arch in ARCHETYPES:
        name = arch["name"]
        print(f"  === Archetype: {name} (repo={arch['repo_mb']}MiB, heap={arch['heap_mb']}MiB) ===", flush=True)
        r_rcp = bench_replay_cp(arch)
        print(f"    replay+cp   : ck={r_rcp['ck_p50_ms']:.1f}ms  rs={r_rcp['rs_p50_ms']:.1f}ms", flush=True)
        r_criu = bench_criu_cp(arch)
        print(f"    CRIU+cp     : ck={r_criu['ck_p50_ms']:.1f}ms  rs={r_criu['rs_p50_ms']:.1f}ms (fs={r_criu['rs_fs_p50_ms']:.1f}ms + lazy={r_criu['rs_criu_lazy_p50_ms']:.1f}ms)", flush=True)
        r_db = bench_deltabox_rv(arch)
        print(f"    DeltaBox-RV : ck={r_db['ck_wall_p50_ms']:.1f}ms (fs={r_db['ck_fs_hotswitch_p50_ms']}ms, stash={r_db['ck_template_stash_p50_ms']}ms) "
              f"rs_fast={r_db['rs_fast_wall_p50_ms']:.1f}ms (crit={r_db['rs_fast_crit_p50_ms']}ms, fs={r_db['rs_fast_fs_p50_ms']}ms) "
              f"rs_slow={r_db['rs_slow_wall_p50_ms']:.1f}ms (fs={r_db['rs_slow_fs_p50_ms']}ms, lazy={r_db['rs_slow_criu_lazy_p50_ms']}ms)", flush=True)
        results[name] = {
            "config": arch,
            "replay_cp": r_rcp,
            "criu_cp": r_criu,
            "deltabox_rv": r_db,
        }

    # Aggregate median across all 4 archetypes
    def agg(key, field):
        vals = [results[a["name"]][key][field] for a in ARCHETYPES if results[a["name"]][key].get(field) is not None]
        return round(statistics.median(vals), 2) if vals else None

    summary = {
        "ok": True,
        "archetypes": results,
        "aggregate_median": {
            "replay_cp": {"ck_ms": agg("replay_cp", "ck_p50_ms"), "rs_ms": agg("replay_cp", "rs_p50_ms")},
            "criu_cp": {
                "ck_ms": agg("criu_cp", "ck_p50_ms"),
                "rs_ms": agg("criu_cp", "rs_p50_ms"),
                "rs_fs_ms": agg("criu_cp", "rs_fs_p50_ms"),
                "rs_criu_lazy_ms": agg("criu_cp", "rs_criu_lazy_p50_ms"),
            },
            "deltabox_rv": {
                "ck_ms": agg("deltabox_rv", "ck_wall_p50_ms"),
                "ck_fs_ms": agg("deltabox_rv", "ck_fs_hotswitch_p50_ms"),
                "ck_stash_ms": agg("deltabox_rv", "ck_template_stash_p50_ms"),
                "ck_criu_async_ms": agg("deltabox_rv", "ck_criu_async_p50_ms"),
                "rs_fast_wall_ms": agg("deltabox_rv", "rs_fast_wall_p50_ms"),
                "rs_fast_crit_ms": agg("deltabox_rv", "rs_fast_crit_p50_ms"),
                "rs_fast_fs_ms": agg("deltabox_rv", "rs_fast_fs_p50_ms"),
                "rs_slow_wall_ms": agg("deltabox_rv", "rs_slow_wall_p50_ms"),
                "rs_slow_fs_ms": agg("deltabox_rv", "rs_slow_fs_p50_ms"),
                "rs_slow_criu_lazy_ms": agg("deltabox_rv", "rs_slow_criu_lazy_p50_ms"),
            },
        },
    }
    out_path.write_text(json.dumps(summary, indent=2))
    print(f"[Exp3-Guest] Saved {out_path}", flush=True)


if __name__ == "__main__":
    main()
