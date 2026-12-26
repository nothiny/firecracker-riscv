#!/usr/bin/env python3
"""Verify Network Proxy Daemon (NPD) isolation across template fork/SIGSTOP/SIGCONT
rollbacks and epoch transitions on RISC-V.

Starts:
  1. A local mock OpenAI-compatible HTTP server on 127.0.0.1 (simulating LLM latency)
  2. The real /repo/npd/npd.py process in a separate process (outside agent address space)
  3. A worker process using /repo/npd/npd_client.py + template_fork FIFOs

Verifies:
  - Worker communicates with NPD strictly over <= PIPE_BUF FIFOs (no sockets in worker)
  - Template fork + SIGSTOP + restore across 3 rollbacks keeps NPD communication alive
  - Bumping NPD epoch drops stale in-flight responses from abandoned branches
  - Restored children send fresh requests and receive valid responses with zero deadlocks
"""
from __future__ import annotations

import http.server
import json
import os
import select
import shutil
import signal
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, "/repo")
sys.path.insert(0, "/repo/backends/deltabox/gsd")
sys.path.insert(0, "/repo/ae/vendor/d-overlayfs/guest/rl")
import batched_fork


class MockLLMHandler(http.server.BaseHTTPRequestHandler):
    counter = 0
    lock = threading.Lock()

    def log_message(self, format, *args):
        return

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode())
        prompt = body.get("messages", [{}])[-1].get("content", "")
        if "SLOW_STALE" in prompt:
            time.sleep(0.4)
        with MockLLMHandler.lock:
            MockLLMHandler.counter += 1
            seq = MockLLMHandler.counter
        resp = {
            "choices": [{
                "message": {"content": f"mock-reply seq={seq} echo={prompt}"},
                "finish_reason": "stop",
            }],
            "usage": {"total_tokens": 16},
        }
        payload = json.dumps(resp).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


WORKER_SRC = r"""
import json, os, select, sys, time
from pathlib import Path

sys.path.insert(0, "/repo")
sys.path.insert(0, "/repo/backends/deltabox/gsd")
sys.path.insert(0, "/repo/ae/vendor/d-overlayfs/guest/rl")
import batched_fork
from npd import npd_client

workdir = Path(sys.argv[1])
ready_file = workdir / "worker.ready"
read_fd, write_path = batched_fork.install_template_endpoint()

# Initial pre-checkpoint LLM call through NPD
resp0 = npd_client.call([{"role": "user", "content": "init-step"}], timeout_s=15.0)
assert resp0 and resp0.get("ok"), f"init NPD call failed: {resp0}"

# Verify worker owns ZERO TCP sockets (all HTTP lives in NPD)
sock_count = 0
for fd_name in os.listdir("/proc/self/fd"):
    try:
        target = os.readlink(f"/proc/self/fd/{fd_name}")
        if target.startswith("socket:"):
            sock_count += 1
    except OSError:
        pass

(workdir / "worker.ready.tmp").write_text(json.dumps({"pid": os.getpid(), "init_reply": resp0["content"], "worker_sockets": sock_count})); os.replace(workdir / "worker.ready.tmp", ready_file)

# Template loop: wait for fork commands; each forked child runs a branch call
while True:
    r, _, _ = select.select([read_fd], [], [], 1.0)
    if not r:
        continue
    role = batched_fork.handle_batched_message(read_fd, write_path)
    if role == "child":
        pid = os.getpid()
        tag_file = workdir / f"child_{pid}.cmd"
        deadline = time.time() + 15.0
        while time.time() < deadline and not tag_file.exists():
            time.sleep(0.005)
        spec = json.loads(tag_file.read_text())
        mode = spec["mode"]
        out = {"pid": pid, "mode": mode}
        if mode == "normal":
            t0 = time.monotonic_ns()
            r1 = npd_client.call([{"role": "user", "content": spec["prompt"]}], timeout_s=15.0)
            out["latency_ms"] = (time.monotonic_ns() - t0) / 1e6
            out["ok"] = bool(r1 and r1.get("ok") and spec["prompt"] in r1.get("content", ""))
            out["reply"] = r1
        elif mode == "stale_epoch":
            rid, ep = npd_client.submit([{"role": "user", "content": "SLOW_STALE"}])
            (workdir / f"child_{pid}.sub.tmp").write_text(json.dumps({"rid": rid, "ep": ep})); os.replace(workdir / f"child_{pid}.sub.tmp", workdir / f"child_{pid}.submitted")
            r1 = npd_client.wait(rid, ep, timeout_s=5.0)
            out["ok"] = (r1 is None)
            out["dropped_stale"] = (r1 is None)
        (workdir / f"child_{pid}.done.tmp").write_text(json.dumps(out)); os.replace(workdir / f"child_{pid}.done.tmp", workdir / f"child_{pid}.done")
        os._exit(0 if out["ok"] else 2)
"""


def wait_stopped(pid: int, timeout_s: float = 10.0) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            txt = Path(f"/proc/{pid}/status").read_text()
            for line in txt.splitlines():
                if line.startswith("State:") and line.split()[1] == "T":
                    return True
        except OSError:
            return False
        time.sleep(0.005)
    return False


def main() -> int:
    out_path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/mnt/work/out/d1-npd.json")
    workdir = Path(tempfile.mkdtemp(prefix="npd_verify_"))
    server = None
    npd_proc = None
    worker_proc = None
    try:
        # Start mock HTTP LLM server on ephemeral localhost port
        socketserver.TCPServer.allow_reuse_address = True
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockLLMHandler)
        port = server.server_address[1]
        srv_thread = threading.Thread(target=server.serve_forever, daemon=True)
        srv_thread.start()

        env = os.environ.copy()
        env.update({
            "NPD_REQ_FIFO": str(workdir / "npd_req.fifo"),
            "NPD_NOTIFY_FIFO": str(workdir / "npd_notify.fifo"),
            "NPD_REQ_DIR": str(workdir / "npd_req"),
            "NPD_RESP_DIR": str(workdir / "npd_resp"),
            "NPD_EPOCH_FILE": str(workdir / "npd_epoch"),
            "NPD_LOG": str(workdir / "npd.log"),
            "API_KEY": "test-local-key",
            "API_BASE": f"http://127.0.0.1:{port}/v1",
            "MODEL_NAME": "mock-riscv-llm",
            "TEMPLATE_CTRL_IN": str(workdir / "tmpl_in.fifo"),
            "TEMPLATE_CTRL_OUT": str(workdir / "tmpl_out.fifo"),
        })
        (workdir / "npd_epoch").write_text("0\n")

        npd_proc = subprocess.Popen(
            [sys.executable, "-u", "/repo/npd/npd.py"],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline and not (workdir / "npd_req.fifo").exists():
            time.sleep(0.02)
        assert (workdir / "npd_req.fifo").exists(), "NPD failed to create FIFOs"

        worker_py = workdir / "worker.py"
        worker_py.write_text(WORKER_SRC)
        worker_proc = subprocess.Popen(
            [sys.executable, "-u", str(worker_py), str(workdir)],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )
        deadline = time.time() + 15.0
        while time.time() < deadline and not (workdir / "worker.ready").exists():
            if worker_proc.poll() is not None:
                raise RuntimeError(f"worker died: {worker_proc.stderr.read().decode()}")
            time.sleep(0.02)
        ready = json.loads((workdir / "worker.ready").read_text())
        assert ready["worker_sockets"] == 0, f"Worker leaked sockets: {ready}"

        pool = batched_fork.BatchedTemplatePool(
            ctrl_in=env["TEMPLATE_CTRL_IN"],
            ctrl_out=env["TEMPLATE_CTRL_OUT"],
        )

        # 3 rollback rounds: 2 normal branch calls + 1 stale-epoch cancellation + 1 post-bump normal call
        rounds = []
        for idx, spec in enumerate([
            {"mode": "normal", "prompt": "branch-1-action"},
            {"mode": "normal", "prompt": "branch-2-action"},
            {"mode": "stale_epoch", "prompt": "SLOW_STALE"},
            {"mode": "normal", "prompt": "branch-3-post-epoch-bump"},
        ], start=1):
            assert pool.dispatch_fork(worker_proc.pid), f"dispatch_fork failed round {idx}"
            _, child_pid = pool.await_fork(worker_proc.pid, timeout=10.0)
            assert child_pid is not None, f"await_fork failed round {idx}"
            assert wait_stopped(worker_proc.pid), f"template did not SIGSTOP round {idx}"

            (workdir / f"child_{child_pid}.cmd.tmp").write_text(json.dumps(spec)); os.replace(workdir / f"child_{child_pid}.cmd.tmp", workdir / f"child_{child_pid}.cmd")
            if spec["mode"] == "stale_epoch":
                sub_file = workdir / f"child_{child_pid}.submitted"
                dl = time.time() + 10.0
                while time.time() < dl and not sub_file.exists():
                    time.sleep(0.005)
                assert sub_file.exists(), "stale child never submitted"
                # Simulate GSD rollback bumping epoch while LLM call is in flight
                (workdir / "npd_epoch").write_text("1\n")

            done_file = workdir / f"child_{child_pid}.done"
            dl = time.time() + 15.0
            while time.time() < dl and not done_file.exists():
                time.sleep(0.01)
            assert done_file.exists(), f"child {child_pid} timed out in round {idx}"
            res = json.loads(done_file.read_text())
            assert res["ok"], f"round {idx} failed: {res}"
            rounds.append(res)

        summary = {
            "ok": True,
            "worker_sockets": ready["worker_sockets"],
            "init_reply": ready["init_reply"],
            "rounds": rounds,
        }
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(summary, indent=2) + "\n")
        print(json.dumps(summary, indent=2))
        return 0
    finally:
        for p in (worker_proc, npd_proc):
            if p is not None and p.poll() is None:
                p.kill()
                p.wait()
        if server is not None:
            server.shutdown()
            server.server_close()
        shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
