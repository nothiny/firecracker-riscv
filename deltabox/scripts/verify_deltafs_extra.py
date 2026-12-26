#!/usr/bin/env python3
"""Extra clean-room DeltaFS kernel invariant checks:
  1. Submount preservation across ckpt + restore hot-switches (/dbchan + tmpfs /sub)
  2. Explicit ovl_kind=restore rollback semantics (no auto-inject of discarded upper)
  3. Multi-generation stale-FD replace isolation (gen1 fd -> gen2 replace -> gen3 write)
  4. Atomic failure rollback on invalid ioctl inputs (ENOENT, EBUSY, EINVAL, ELOOP)
  5. Cross-checkpoint execve() binary execution (ovl_mmap exec safety)
"""
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


class OvlCheckpointArgs(ctypes.Structure):
    _fields_ = [("options", ctypes.c_uint64), ("options_len", ctypes.c_uint32)]


OVL_IOCTL_CHECKPOINT = (1 << 30) | (ctypes.sizeof(OvlCheckpointArgs) << 16) | (ord("O") << 8) | 1


def do_ioctl(dir_path: Path, opts: str) -> None:
    b = opts.encode("utf-8")
    buf = ctypes.create_string_buffer(b)
    args = OvlCheckpointArgs(ctypes.addressof(buf), len(b))
    fd = os.open(dir_path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.ioctl(fd, OVL_IOCTL_CHECKPOINT, args)
    finally:
        os.close(fd)


def run(cmd, **kw):
    return subprocess.run(cmd, check=True, text=True, **kw)


def test_submount_preservation():
    root = Path(tempfile.mkdtemp(prefix="df-submnt-"))
    merged = root / "merged"
    dbchan_src = root / "dbchan_backing"
    mounted = False
    sub_mounted = False
    chan_mounted = False
    try:
        for d in ("lower", "u1", "w1", "u2", "w2", "u3", "w3", "u4", "w4", "merged", "dbchan_backing"):
            (root / d).mkdir()
        (root / "lower" / "base.txt").write_text("base\n")
        (dbchan_src / "chan.txt").write_text("channel-alive\n")

        run(["mount", "-t", "overlay", "overlay", "-o",
             f"lowerdir={root}/lower,upperdir={root}/u1,workdir={root}/w1", str(merged)])
        mounted = True

        (merged / "dbchan").mkdir()
        (merged / "sub").mkdir()
        run(["mount", "--bind", str(dbchan_src), str(merged / "dbchan")])
        chan_mounted = True
        run(["mount", "-t", "tmpfs", "tmpfs", str(merged / "sub")])
        sub_mounted = True
        (merged / "sub" / "ephemeral.txt").write_text("sub-alive\n")

        (merged / "state.txt").write_text("gen1\n")

        do_ioctl(merged, f"lowerdir={root}/u1:{root}/lower,upperdir={root}/u2,workdir={root}/w2,ovl_kind=ckpt")
        assert (merged / "dbchan" / "chan.txt").read_text() == "channel-alive\n"
        assert (merged / "sub" / "ephemeral.txt").read_text() == "sub-alive\n"
        (merged / "dbchan" / "ping1").write_text("ok1\n")
        (merged / "state.txt").write_text("gen2\n")

        do_ioctl(merged, f"lowerdir={root}/u2:{root}/u1:{root}/lower,upperdir={root}/u3,workdir={root}/w3,ovl_kind=ckpt")
        assert (merged / "state.txt").read_text() == "gen2\n"
        assert (merged / "dbchan" / "ping1").read_text() == "ok1\n"
        assert (merged / "sub" / "ephemeral.txt").read_text() == "sub-alive\n"

        do_ioctl(merged, f"lowerdir={root}/u1:{root}/lower,upperdir={root}/u4,workdir={root}/w4,ovl_kind=restore")
        assert (merged / "state.txt").read_text() == "gen1\n"
        assert (merged / "dbchan" / "chan.txt").read_text() == "channel-alive\n"
        assert (merged / "dbchan" / "ping1").read_text() == "ok1\n"
        assert (merged / "sub" / "ephemeral.txt").read_text() == "sub-alive\n"
        (merged / "dbchan" / "ping2").write_text("ok2\n")
        assert (dbchan_src / "ping2").read_text() == "ok2\n"
        return {"name": "submount_preservation", "ok": True}
    finally:
        if sub_mounted:
            subprocess.run(["umount", "-l", str(merged / "sub")], check=False)
        if chan_mounted:
            subprocess.run(["umount", "-l", str(merged / "dbchan")], check=False)
        if mounted:
            subprocess.run(["umount", "-l", str(merged)], check=False)
        shutil.rmtree(root, ignore_errors=True)


def test_restore_explicit_rollback():
    root = Path(tempfile.mkdtemp(prefix="df-restore-"))
    merged = root / "merged"
    mounted = False
    try:
        for d in ("lower", "u1", "w1", "u2", "w2", "u3", "w3", "merged"):
            (root / d).mkdir()
        (root / "lower" / "f.txt").write_text("v0\n")
        run(["mount", "-t", "overlay", "overlay", "-o",
             f"lowerdir={root}/lower,upperdir={root}/u1,workdir={root}/w1", str(merged)])
        mounted = True

        (merged / "f.txt").write_text("v1\n")
        (merged / "parent_file.txt").write_text("keep\n")
        do_ioctl(merged, f"lowerdir={root}/u1:{root}/lower,upperdir={root}/u2,workdir={root}/w2,ovl_kind=ckpt")

        (merged / "f.txt").write_text("v2-dirty\n")
        (merged / "child_only.txt").write_text("discard-me\n")
        assert (merged / "f.txt").read_text() == "v2-dirty\n"
        assert (merged / "child_only.txt").exists()

        do_ioctl(merged, f"lowerdir={root}/u1:{root}/lower,upperdir={root}/u3,workdir={root}/w3,ovl_kind=restore")
        assert (merged / "f.txt").read_text() == "v1\n", f"got {(merged / 'f.txt').read_text()!r}"
        assert (merged / "parent_file.txt").read_text() == "keep\n"
        assert not (merged / "child_only.txt").exists(), "u2 leaked into restore!"

        (merged / "f.txt").write_text("v3-branch\n")
        assert (root / "u1" / "f.txt").read_text() == "v1\n"
        assert (root / "u2" / "f.txt").read_text() == "v2-dirty\n"
        assert (root / "u3" / "f.txt").read_text() == "v3-branch\n"
        return {"name": "restore_explicit_rollback", "ok": True}
    finally:
        if mounted:
            subprocess.run(["umount", "-l", str(merged)], check=False)
        shutil.rmtree(root, ignore_errors=True)


def test_multigen_replace_stale_fd():
    root = Path(tempfile.mkdtemp(prefix="df-multigen-"))
    merged = root / "merged"
    mounted = False
    fd = None
    try:
        for d in ("lower", "u1", "w1", "u2", "w2", "u3", "w3", "merged"):
            (root / d).mkdir()
        (root / "lower" / "doc.txt").write_text("gen0-base\n")
        run(["mount", "-t", "overlay", "overlay", "-o",
             f"lowerdir={root}/lower,upperdir={root}/u1,workdir={root}/w1", str(merged)])
        mounted = True

        fd = os.open(merged / "doc.txt", os.O_RDWR)
        os.pwrite(fd, b"gen1-open\n", 0)
        assert (root / "u1" / "doc.txt").read_bytes() == b"gen1-open\n"

        do_ioctl(merged, f"lowerdir={root}/u1:{root}/lower,upperdir={root}/u2,workdir={root}/w2,ovl_kind=ckpt")

        os.unlink(merged / "doc.txt")
        (merged / "doc.txt").write_bytes(b"gen2-replacement\n")

        do_ioctl(merged, f"lowerdir={root}/u2:{root}/u1:{root}/lower,upperdir={root}/u3,workdir={root}/w3,ovl_kind=ckpt")

        os.pwrite(fd, b"gen1-private-write\n", 0)
        assert os.pread(fd, 19, 0) == b"gen1-private-write\n"
        assert (merged / "doc.txt").read_bytes() == b"gen2-replacement\n"
        assert (root / "u1" / "doc.txt").read_bytes() == b"gen1-open\n"
        assert (root / "u2" / "doc.txt").read_bytes() == b"gen2-replacement\n"
        assert not (root / "u3" / "doc.txt").exists()
        return {"name": "multigen_replace_stale_fd", "ok": True}
    finally:
        if fd is not None:
            os.close(fd)
        if mounted:
            subprocess.run(["umount", "-l", str(merged)], check=False)
        shutil.rmtree(root, ignore_errors=True)


def test_atomic_failure_rollback():
    root = Path(tempfile.mkdtemp(prefix="df-fail-"))
    merged = root / "merged"
    mounted = False
    try:
        for d in ("lower", "u1", "w1", "u2", "w2", "merged"):
            (root / d).mkdir()
        (root / "lower" / "ok.txt").write_text("intact\n")
        (root / "lower" / "subdir").mkdir()
        run(["mount", "-t", "overlay", "overlay", "-o",
             f"lowerdir={root}/lower,upperdir={root}/u1,workdir={root}/w1", str(merged)])
        mounted = True

        bad_cases = [
            ("nonexistent_upper", merged, f"lowerdir={root}/lower,upperdir={root}/nope,workdir={root}/w2", errno.ENOENT),
            ("same_upper_ebusy", merged, f"lowerdir={root}/lower,upperdir={root}/u1,workdir={root}/w2", errno.EBUSY),
            ("overlap_upper_work", merged, f"lowerdir={root}/lower,upperdir={root}/u2,workdir={root}/u2", errno.EINVAL),
            ("missing_workdir", merged, f"lowerdir={root}/lower,upperdir={root}/u2", errno.EINVAL),
            ("overlap_upper_lower", merged, f"lowerdir={root}/u2,upperdir={root}/u2,workdir={root}/w2", errno.ELOOP),
            ("non_root_fd", merged / "subdir", f"lowerdir={root}/lower,upperdir={root}/u2,workdir={root}/w2", errno.EINVAL),
        ]
        seen = {}
        for label, target, opts, exp_errno in bad_cases:
            try:
                do_ioctl(target, opts)
                raise AssertionError(f"{label} unexpectedly succeeded!")
            except OSError as e:
                assert e.errno == exp_errno, f"{label}: expected errno {exp_errno}, got {e.errno}"
                seen[label] = e.errno

        assert (merged / "ok.txt").read_text() == "intact\n"
        (merged / "after_err.txt").write_text("still-working\n")
        assert (root / "u1" / "after_err.txt").read_text() == "still-working\n"
        return {"name": "atomic_failure_rollback", "ok": True, "errnos": seen}
    finally:
        if mounted:
            subprocess.run(["umount", "-l", str(merged)], check=False)
        shutil.rmtree(root, ignore_errors=True)


def test_cross_checkpoint_exec():
    root = Path(tempfile.mkdtemp(prefix="df-exec-"))
    merged = root / "merged"
    mounted = False
    try:
        for d in ("lower", "u1", "w1", "u2", "w2", "u3", "w3", "merged"):
            (root / d).mkdir()
        run(["mount", "-t", "overlay", "overlay", "-o",
             f"lowerdir={root}/lower,upperdir={root}/u1,workdir={root}/w1", str(merged)])
        mounted = True

        src = merged / "hello.c"
        src.write_text('#include <stdio.h>\nint main(void){ puts("EXEC_OK_RISCV"); return 0; }\n')
        run(["gcc", "-O2", "-o", str(merged / "hello"), str(src)])
        out1 = subprocess.check_output([str(merged / "hello")], text=True).strip()
        assert out1 == "EXEC_OK_RISCV"

        do_ioctl(merged, f"lowerdir={root}/u1:{root}/lower,upperdir={root}/u2,workdir={root}/w2,ovl_kind=ckpt")
        out2 = subprocess.check_output([str(merged / "hello")], text=True).strip()
        assert out2 == "EXEC_OK_RISCV"

        do_ioctl(merged, f"lowerdir={root}/u2:{root}/u1:{root}/lower,upperdir={root}/u3,workdir={root}/w3,ovl_kind=ckpt")
        out3 = subprocess.check_output([str(merged / "hello")], text=True).strip()
        assert out3 == "EXEC_OK_RISCV"
        return {"name": "cross_checkpoint_exec", "ok": True}
    finally:
        if mounted:
            subprocess.run(["umount", "-l", str(merged)], check=False)
        shutil.rmtree(root, ignore_errors=True)


def main():
    out_path = Path(sys.argv[1]) if len(sys.argv) > 1 else None
    tests = [
        test_submount_preservation,
        test_restore_explicit_rollback,
        test_multigen_replace_stale_fd,
        test_atomic_failure_rollback,
        test_cross_checkpoint_exec,
    ]
    results = []
    for fn in tests:
        try:
            r = fn()
            print(f"[PASS] {r['name']}", flush=True)
        except Exception as e:
            r = {"name": fn.__name__, "ok": False, "error": repr(e)}
            print(f"[FAIL] {fn.__name__}: {e!r}", flush=True)
        results.append(r)

    summary = {"ok": all(r["ok"] for r in results), "results": results}
    if out_path:
        out_path.write_text(json.dumps(summary, indent=2))
    raise SystemExit(0 if summary["ok"] else 1)


if __name__ == "__main__":
    main()
