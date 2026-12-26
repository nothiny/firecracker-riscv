#!/usr/bin/env python3
"""Phase D3 verification:
  1. CRIU riscv64 feature probe (criu check, uffd-noncoop, mem_dirty_track)
  2. Standalone CRIU dump + eager restore + --lazy-pages (userfaultfd) on 16 MiB Python worker
  3. Dual-path SandboxController verification (fast template-fork hit + slow CRIU --lazy-pages
     fallback after template pool eviction) with DeltaFS overlay on XFS reflink=1
"""
import fcntl
import hashlib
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


def run_cmd(cmd, timeout=60, **kw):
    return subprocess.run(
        cmd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        timeout=timeout, **kw,
    )


def probe_criu():
    ver = run_cmd(["criu", "--version"]).stdout.strip()
    chk = run_cmd(["criu", "check"])
    uffd = run_cmd(["criu", "check", "--feature", "uffd-noncoop"])
    dirty = run_cmd(["criu", "check", "--feature", "mem_dirty_track"])
    info = {
        "version": ver,
        "criu_check_rc": chk.returncode,
        "criu_check_out": chk.stdout.strip(),
        "uffd_noncoop_rc": uffd.returncode,
        "uffd_noncoop_out": uffd.stdout.strip(),
        "mem_dirty_track_rc": dirty.returncode,
        "mem_dirty_track_out": dirty.stdout.strip(),
    }
    print("[D3-1] CRIU probe:", json.dumps(info, indent=2), flush=True)
    return info


STANDALONE_WORKER = r"""
import hashlib, json, os, sys, time

state_file = sys.argv[1]
mem_mb = int(sys.argv[2])
buf = bytearray(mem_mb * 1024 * 1024)
for off in range(0, len(buf), 4096):
    b = (off // 4096) & 0xff
    buf[off] = b
    buf[off + 2048] = (b ^ 0x5a) & 0xff
expected_hash = hashlib.sha256(buf[::4096]).hexdigest()

pid = os.getpid()
n = 0
while True:
    n += 1
    actual_hash = hashlib.sha256(buf[::4096]).hexdigest()
    tmp = state_file + ".tmp"
    with open(tmp, "w") as f:
        json.dump({
            "pid": pid,
            "counter": n,
            "mem_mb": mem_mb,
            "hash_ok": (actual_hash == expected_hash),
            "hash": actual_hash[:16],
        }, f)
    os.replace(tmp, state_file)
    time.sleep(0.1)
"""


def wait_state(state_file: Path, pred, timeout=15.0):
    t0 = time.monotonic()
    last = None
    while time.monotonic() - t0 < timeout:
        if state_file.exists():
            try:
                last = json.loads(state_file.read_text())
                if pred(last):
                    return last
            except Exception:
                pass
        time.sleep(0.05)
    raise RuntimeError(f"Timeout waiting for state predicate; last={last}")


def kill_and_reap(pid: int, timeout=5.0):
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout:
        try:
            wpid, _ = os.waitpid(pid, os.WNOHANG)
            if wpid == pid:
                return
        except ChildProcessError:
            pass
        if not Path(f"/proc/{pid}").exists():
            return
        time.sleep(0.02)


def spawn_lazy_pages(img_dir: Path) -> subprocess.Popen:
    sock = img_dir / "lazy-pages.socket"
    sock.unlink(missing_ok=True)
    log_path = img_dir / "lazy-pages.log"
    rfd, wfd = os.pipe()
    fcntl.fcntl(rfd, fcntl.F_SETFL, os.O_NONBLOCK)
    proc = subprocess.Popen(
        ["criu", "lazy-pages", "-D", str(img_dir), "-W", str(img_dir),
         "-v4", "-o", "lazy-pages.log", "--status-fd", str(wfd)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        pass_fds=(wfd,),
    )
    os.close(wfd)
    try:
        ready = b""
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                tail = log_path.read_text(errors="replace")[-2000:] if log_path.exists() else ""
                raise RuntimeError(f"criu lazy-pages died rc={proc.returncode}:\n{tail}")
            try:
                chunk = os.read(rfd, 16)
            except BlockingIOError:
                chunk = b""
            if chunk:
                ready += chunk
                if b"\0" in ready:
                    return proc
            time.sleep(0.005)
        tail = log_path.read_text(errors="replace")[-2000:] if log_path.exists() else ""
        raise TimeoutError(f"criu lazy-pages did not signal ready:\n{tail}")
    finally:
        os.close(rfd)


def test_standalone_criu_lazy():
    print("[D3-2] Running standalone CRIU dump + eager restore + --lazy-pages (16 MiB)...", flush=True)
    root = Path(tempfile.mkdtemp(prefix="d3-criu-", dir="/dev/shm"))
    worker_py = root / "worker.py"
    worker_py.write_text(STANDALONE_WORKER)
    state_file = root / "state.json"
    img_dir = root / "img"
    img_dir.mkdir()
    pid = None
    lazy_proc = None
    try:
        subprocess.Popen(
            ["setsid", "python3", str(worker_py), str(state_file), "16"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            close_fds=True,
        )
        s0 = wait_state(state_file, lambda d: d["counter"] >= 3 and d["hash_ok"])
        pid = s0["pid"]
        print(f"  worker ready pid={pid} counter={s0['counter']} hash={s0['hash']}", flush=True)

        # 1. CRIU dump (--leave-running)
        t0 = time.monotonic()
        r_dump = run_cmd([
            "criu", "dump", "-t", str(pid), "-D", str(img_dir), "-W", str(img_dir),
            "-v4", "-o", "dump.log", "--leave-running", "--manage-cgroups=ignore",
        ], timeout=45)
        dump_ms = (time.monotonic() - t0) * 1000.0
        if r_dump.returncode != 0:
            dlog = (img_dir / "dump.log").read_text(errors="replace")[-3000:]
            raise RuntimeError(f"criu dump failed rc={r_dump.returncode}:\n{r_dump.stdout}\n{dlog}")
        img_bytes = sum(f.stat().st_size for f in img_dir.iterdir() if f.is_file())
        print(f"  criu dump OK in {dump_ms:.1f}ms, image={img_bytes/1024/1024:.2f} MiB", flush=True)

        s_adv = wait_state(state_file, lambda d: d["counter"] >= s0["counter"] + 5)
        kill_and_reap(pid)
        state_file.unlink(missing_ok=True)

        # 2. Eager CRIU restore
        t0 = time.monotonic()
        r_eager = run_cmd([
            "criu", "restore", "-D", str(img_dir), "-W", str(img_dir),
            "-v4", "-o", "restore-eager.log", "--restore-detached", "--manage-cgroups=ignore",
        ], timeout=45)
        eager_ms = (time.monotonic() - t0) * 1000.0
        if r_eager.returncode != 0:
            rlog = (img_dir / "restore-eager.log").read_text(errors="replace")[-3000:]
            raise RuntimeError(f"criu eager restore failed rc={r_eager.returncode}:\n{r_eager.stdout}\n{rlog}")
        s_eager = wait_state(state_file, lambda d: d["hash_ok"] and d["counter"] >= s0["counter"])
        s_eager2 = wait_state(state_file, lambda d: d["counter"] >= s_eager["counter"] + 3 and d["hash_ok"])
        print(f"  criu eager restore OK in {eager_ms:.1f}ms (counter {s_adv['counter']} -> {s_eager['counter']} -> {s_eager2['counter']})", flush=True)
        kill_and_reap(pid)
        state_file.unlink(missing_ok=True)

        # 3. Lazy CRIU restore (--lazy-pages via userfaultfd)
        lazy_proc = spawn_lazy_pages(img_dir)
        print(f"  criu lazy-pages daemon ready pid={lazy_proc.pid}", flush=True)
        t0 = time.monotonic()
        try:
            r_lazy = run_cmd([
                "criu", "restore", "-D", str(img_dir), "-W", str(img_dir),
                "-v4", "-o", "restore-lazy.log", "--lazy-pages",
                "--restore-detached", "--manage-cgroups=ignore",
            ], timeout=45)
        except subprocess.TimeoutExpired:
            rlog = (img_dir / "restore-lazy.log").read_text(errors="replace")[-3000:] if (img_dir / "restore-lazy.log").exists() else ""
            llog = (img_dir / "lazy-pages.log").read_text(errors="replace")[-3000:] if (img_dir / "lazy-pages.log").exists() else ""
            raise RuntimeError(f"criu restore --lazy-pages TIMED OUT!\nRESTORE:\n{rlog}\nLAZY:\n{llog}")
        lazy_ms = (time.monotonic() - t0) * 1000.0
        if r_lazy.returncode != 0:
            rlog = (img_dir / "restore-lazy.log").read_text(errors="replace")[-3000:]
            llog = (img_dir / "lazy-pages.log").read_text(errors="replace")[-3000:]
            raise RuntimeError(f"criu lazy restore failed rc={r_lazy.returncode}:\n{r_lazy.stdout}\n{rlog}\nLAZY:\n{llog}")
        s_lazy = wait_state(state_file, lambda d: d["hash_ok"] and d["counter"] >= s0["counter"])
        s_lazy2 = wait_state(state_file, lambda d: d["counter"] >= s_lazy["counter"] + 3 and d["hash_ok"])
        kill_and_reap(pid)
        lazy_rc = lazy_proc.wait(timeout=15.0)
        assert lazy_rc == 0, f"lazy-pages exited rc={lazy_rc}"
        print(f"  criu --lazy-pages restore OK in {lazy_ms:.1f}ms (counter {s_lazy['counter']} -> {s_lazy2['counter']}, lazy_daemon_rc={lazy_rc})", flush=True)
        return {
            "ok": True,
            "mem_mb": 16,
            "dump_ms": round(dump_ms, 2),
            "image_mib": round(img_bytes / (1024 * 1024), 2),
            "eager_restore_ms": round(eager_ms, 2),
            "lazy_restore_ms": round(lazy_ms, 2),
            "lazy_daemon_rc": lazy_rc,
            "counter_checkpoint": s0["counter"],
            "counter_advanced": s_adv["counter"],
            "counter_eager": s_eager["counter"],
            "counter_lazy": s_lazy["counter"],
        }
    finally:
        if pid is not None:
            kill_and_reap(pid)
        if lazy_proc is not None and lazy_proc.poll() is None:
            lazy_proc.kill()
        shutil.rmtree(root, ignore_errors=True)


DUALPATH_WORKER = r"""
import hashlib, json, os, select, sys, time
sys.path.insert(0, "/repo")
sys.path.insert(0, "/repo/backends/deltabox/gsd")
import template_fork

fifo_in = os.environ["SHELL_CMD_IN"]
fifo_out = os.environ["SHELL_CMD_OUT"]
workdir = os.environ["SHELL_INITIAL_CWD"]
os.chdir(workdir)

in_fd = os.open(fifo_in, os.O_RDWR | os.O_NONBLOCK)
f_in = os.fdopen(in_fd, "r")
out_fd = os.open(fifo_out, os.O_RDWR)
f_out = os.fdopen(out_fd, "w")

template_fd, template_write_path = template_fork.install_template_endpoint()

heap = bytearray(8 * 1024 * 1024)
for off in range(0, len(heap), 4096):
    heap[off] = (off // 4096) & 0xff
expected_heap_hash = hashlib.sha256(heap[::4096]).hexdigest()
state = {"counter": 0, "tag": "init"}

def handle(req):
    op = req.get("op")
    if op == "set":
        state["counter"] = req["counter"]
        state["tag"] = req["tag"]
        if "file" in req:
            with open(os.path.join(workdir, req["file"]), "w") as f:
                f.write(req["content"])
        return {"ok": True, "pid": os.getpid(), "state": dict(state)}
    if op == "get":
        actual_hash = hashlib.sha256(heap[::4096]).hexdigest()
        fval = None
        if "file" in req:
            fp = os.path.join(workdir, req["file"])
            fval = open(fp).read() if os.path.exists(fp) else None
        extra_exists = os.path.exists(os.path.join(workdir, req["check_absent"])) if "check_absent" in req else None
        return {
            "ok": True,
            "pid": os.getpid(),
            "state": dict(state),
            "heap_ok": (actual_hash == expected_heap_hash),
            "file_val": fval,
            "extra_exists": extra_exists,
        }
    if op == "shutdown":
        return {"ok": True, "bye": True}
    return {"ok": False, "error": f"unknown op {op}"}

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
    resp = handle(req)
    f_out.write(json.dumps(resp) + "\n")
    f_out.flush()
    if req.get("op") == "shutdown":
        break
"""


def rpc(fifo_in: Path, fifo_out: Path, req: dict) -> dict:
    with open(fifo_in, "w") as fin:
        fin.write(json.dumps(req) + "\n")
        fin.flush()
    with open(fifo_out, "r") as fout:
        line = fout.readline()
    return json.loads(line)


def test_sandbox_controller_dualpath():
    print("[D3-4] Running SandboxController dual-path (Fast Template Fork + Slow CRIU --lazy-pages)...", flush=True)
    from backends.deltabox.gsd.sandbox_controller import SandboxController

    root = Path(tempfile.mkdtemp(prefix="d3-sc-", dir="/tmp"))
    base_lower = root / "base_lower"
    layers_root = root / "layers"
    upper0 = layers_root / "upper_init"
    work0 = layers_root / "work_init"
    merged = root / "merged"
    snap_store = root / "snaps"
    for d in (base_lower, layers_root, upper0, work0, merged, snap_store):
        d.mkdir(parents=True, exist_ok=True)
    (base_lower / "seed.txt").write_text("seed-v0\n")

    worker_py = root / "dualpath_worker.py"
    worker_py.write_text(DUALPATH_WORKER)

    chan = Path(tempfile.mkdtemp(prefix="d3-sc-chan-", dir="/dev/shm"))
    fifo_in = chan / "cmd.in"
    fifo_out = chan / "cmd.out"
    os.mkfifo(fifo_in, 0o600)
    os.mkfifo(fifo_out, 0o600)
    agent_pid_file = chan / "agent.pid"
    ns_init_pid_file = chan / "ns_init.pid"
    launcher_log = chan / "launcher.log"

    for stale in ("/tmp/template_ctrl.in", "/tmp/template_ctrl.out"):
        if os.path.exists(stale):
            os.unlink(stale)

    mounted = False
    launcher_proc = None
    ctrl = None
    saved_env = dict(os.environ)
    try:
        r_mnt = run_cmd([
            "mount", "-t", "overlay", "overlay", "-o",
            f"lowerdir={base_lower},upperdir={upper0},workdir={work0},index=off,metacopy=off,redirect_dir=off",
            str(merged),
        ])
        if r_mnt.returncode != 0:
            raise RuntimeError(f"overlay mount failed: {r_mnt.stdout}")
        mounted = True

        os.environ["DELTABOX_CRIU_LAZY_RESTORE"] = "1"
        os.environ["DELTABOX_CRIU_LAZY_RESTORE_PARALLEL"] = "1"
        os.environ["DELTABOX_DISABLE_PREWARM"] = "1"
        os.environ["DELTABOX_CHECKPOINT_STASH_TEMPLATE"] = "1"
        os.environ["DELTABOX_ALLOW_COLD_RESTORE_POOL_CLEAR"] = "1"
        os.environ["DELTABOX_FIXED_ACTIVE_PID"] = "100"

        env = {
            **os.environ,
            "SHELL_CMD_IN": str(fifo_in),
            "SHELL_CMD_OUT": str(fifo_out),
            "SHELL_INITIAL_CWD": str(merged),
            "AGENT_PID_FILE": str(agent_pid_file),
            "AGENT_NS_INIT_PID_FILE": str(ns_init_pid_file),
        }
        lf = open(launcher_log, "w")
        launcher_proc = subprocess.Popen(
            [sys.executable, "/repo/backends/deltabox/gsd/namespace_launcher.py",
             sys.executable, str(worker_py)],
            env=env, stdout=lf, stderr=lf,
        )

        t0 = time.monotonic()
        agent_pid = None
        ns_init_pid = None
        while time.monotonic() - t0 < 15.0:
            if agent_pid_file.exists() and Path("/tmp/template_ctrl.in").exists():
                txt = agent_pid_file.read_text().strip()
                if txt.isdigit():
                    agent_pid = int(txt)
                    if ns_init_pid_file.exists():
                        ntxt = ns_init_pid_file.read_text().strip()
                        if ntxt.isdigit():
                            ns_init_pid = int(ntxt)
                    break
            time.sleep(0.05)
        if not agent_pid:
            raise RuntimeError(f"Worker did not become ready. Log:\n{launcher_log.read_text()}")
        print(f"  worker launched: agent_pid={agent_pid}, ns_init_pid={ns_init_pid}", flush=True)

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

        # Root checkpoint cp1 (bootstraps ns_init as root template)
        r1 = rpc(fifo_in, fifo_out, {"op": "set", "counter": 101, "tag": "cp1", "file": "state.txt", "content": "v1-root\n"})
        assert r1["ok"] and r1["state"]["counter"] == 101
        ck1 = ctrl.checkpoint_action(None, "cp1")
        cp1_id = ck1["id"] if isinstance(ck1, dict) and "id" in ck1 else ck1
        fut1 = ctrl.registry[cp1_id].get("dump_future")
        if fut1 is not None:
            fut1.result(timeout=30.0)

        # Child checkpoint cp2 (non-init stashed template + durable CRIU image + DeltaFS layer)
        r2 = rpc(fifo_in, fifo_out, {"op": "set", "counter": 202, "tag": "cp2", "file": "state.txt", "content": "v2-saved\n"})
        assert r2["ok"] and r2["state"]["counter"] == 202
        t_ck0 = time.monotonic()
        ck2 = ctrl.checkpoint_action(cp1_id, "cp2")
        ckpt_ms = (time.monotonic() - t_ck0) * 1000.0
        cp2_id = ck2["id"] if isinstance(ck2, dict) and "id" in ck2 else ck2
        fut2 = ctrl.registry[cp2_id].get("dump_future")
        if fut2 is not None:
            fut2.result(timeout=30.0)
        tmpl2_pid = ctrl.template_pool.get(cp2_id)
        print(f"  checkpoint cp2={cp2_id} OK in {ckpt_ms:.1f}ms (template_pid={tmpl2_pid}, ns_init={ctrl.ns_init_pid})", flush=True)
        assert tmpl2_pid is not None and tmpl2_pid != ctrl.ns_init_pid, f"Expected non-init template for cp2, got {tmpl2_pid}"

        # Mutate to dirty1
        rd1 = rpc(fifo_in, fifo_out, {"op": "set", "counter": 303, "tag": "dirty1", "file": "state.txt", "content": "v3-dirty\n"})
        (merged / "child_only_1.txt").write_text("dirty1\n")
        assert rd1["state"]["counter"] == 303

        # === FAST-PATH RESTORE (warm template HIT) ===
        t_rf0 = time.monotonic()
        ctrl.restore_action(cp2_id)
        fast_restore_ms = (time.monotonic() - t_rf0) * 1000.0
        g_fast = rpc(fifo_in, fifo_out, {"op": "get", "file": "state.txt", "check_absent": "child_only_1.txt"})
        print(f"  FAST restore OK in {fast_restore_ms:.1f}ms: {g_fast}", flush=True)
        assert g_fast["ok"] and g_fast["heap_ok"]
        assert g_fast["state"] == {"counter": 202, "tag": "cp2"}
        assert g_fast["file_val"] == "v2-saved\n"
        assert g_fast["extra_exists"] is False

        # Mutate to dirty2
        rd2 = rpc(fifo_in, fifo_out, {"op": "set", "counter": 404, "tag": "dirty2", "file": "state.txt", "content": "v4-dirty\n"})
        (merged / "child_only_2.txt").write_text("dirty2\n")
        assert rd2["state"]["counter"] == 404

        # === EVICT TEMPLATE -> SLOW-PATH CRIU --lazy-pages FALLBACK ===
        ctrl.template_pool.discard(cp2_id)
        assert ctrl.template_pool.get(cp2_id) is None
        print(f"  evicted warm template pid={tmpl2_pid}; triggering CRIU --lazy-pages slow-path restore...", flush=True)

        t_rs0 = time.monotonic()
        ctrl.restore_action(cp2_id)
        slow_restore_ms = (time.monotonic() - t_rs0) * 1000.0
        g_slow = rpc(fifo_in, fifo_out, {"op": "get", "file": "state.txt", "check_absent": "child_only_2.txt"})
        print(f"  SLOW restore OK in {slow_restore_ms:.1f}ms: {g_slow}", flush=True)
        assert g_slow["ok"] and g_slow["heap_ok"]
        assert g_slow["state"] == {"counter": 202, "tag": "cp2"}
        assert g_slow["file_val"] == "v2-saved\n"
        assert g_slow["extra_exists"] is False

        return {
            "ok": True,
            "ckpt_id": cp2_id,
            "ckpt_ms": round(ckpt_ms, 2),
            "fast_restore_ms": round(fast_restore_ms, 2),
            "slow_restore_ms": round(slow_restore_ms, 2),
            "speedup_fast_vs_slow": round(slow_restore_ms / max(fast_restore_ms, 0.01), 2),
            "fast_state": g_fast,
            "slow_state": g_slow,
        }
    finally:
        os.environ.clear()
        os.environ.update(saved_env)
        if ctrl is not None:
            try:
                ctrl.shutdown()
            except Exception:
                pass
        if launcher_proc is not None and launcher_proc.poll() is None:
            launcher_proc.kill()
        if mounted:
            subprocess.run(["umount", "-l", str(merged)], check=False)
        shutil.rmtree(chan, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)


def main():
    out_path = Path(sys.argv[1])
    summary = {"ok": False}
    try:
        summary["criu_probe"] = probe_criu()
        assert summary["criu_probe"]["criu_check_rc"] == 0, "criu check failed"
        assert summary["criu_probe"]["uffd_noncoop_rc"] == 0, "criu uffd-noncoop failed"

        summary["standalone_criu"] = test_standalone_criu_lazy()
        summary["dualpath_controller"] = test_sandbox_controller_dualpath()
        summary["ok"] = (
            summary["standalone_criu"]["ok"]
            and summary["dualpath_controller"]["ok"]
        )
    except Exception as e:
        import traceback
        traceback.print_exc()
        summary["error"] = repr(e)
        summary["ok"] = False
    finally:
        out_path.write_text(json.dumps(summary, indent=2))
    raise SystemExit(0 if summary["ok"] else 1)


if __name__ == "__main__":
    main()
