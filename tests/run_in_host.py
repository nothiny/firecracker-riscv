#!/usr/bin/env python3
"""
Run a payload directory + autorun.sh inside the QEMU RISC-V KVM Host VM
without sudo. The host root disk uses a temporary overlay. The work disk is private
to this run and can be retained for inspection after failure.
"""
import argparse
import os
import re
import secrets
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(os.environ.get("FC_RV_ROOT", Path(__file__).resolve().parents[1]))


def main() -> int:
    parser = argparse.ArgumentParser(description="Run script/files inside QEMU RISC-V KVM Host")
    parser.add_argument("--script", required=True, help="Path to autorun.sh to execute inside RISC-V Host")
    parser.add_argument("--copy", action="append", default=[], help="Copy SRC[:DST_NAME] into /work inside Host")
    parser.add_argument("--work-size", default="256M", help="Size of /work ext4 disk (default: 256M)")
    parser.add_argument("--smp", default="4", help="Host vCPUs (default: 4)")
    parser.add_argument("--mem", default="4G", help="Host RAM (default: 4G)")
    parser.add_argument("--aia-guests", default="4", help="QEMU AIA guest interrupt files (default: 4)")
    parser.add_argument("--timeout", type=int, default=180, help="Timeout in seconds (default: 180)")
    parser.add_argument("--log", help="Optional path to save full serial console output")
    parser.add_argument("--keep-failed", default=os.environ.get("FC_FAILURE_DIR"),
                        type=Path, help="Retain failed work disks in this directory")
    args = parser.parse_args()

    qemu = ROOT / "tools" / "prefix" / "bin" / "qemu-system-riscv64"
    kernel = ROOT / "env" / "images" / "host-Image"
    rootfs = ROOT / "env" / "images" / "host-rootfs.ext4"

    for p in (qemu, kernel, rootfs):
        if not p.exists():
            print(f"ERROR: Missing required file: {p}", file=sys.stderr)
            return 2

    with tempfile.TemporaryDirectory(prefix="fc-rv-work-") as tmpdir:
        stage = Path(tmpdir) / "stage"
        stage.mkdir()
        work_img = Path(tmpdir) / "work.ext4"

        dst_script = stage / "autorun.sh"
        shutil.copy2(args.script, dst_script)
        os.chmod(dst_script, 0o755)

        for spec in args.copy:
            if ":" in spec:
                src_s, dst_name = spec.split(":", 1)
            else:
                src_s = spec
                dst_name = Path(src_s).name
            src = Path(src_s)
            if Path(dst_name).name != dst_name or dst_name in ("", ".", "..", "autorun.sh"):
                parser.error(f"Invalid /work filename: {dst_name!r}")
            dst = stage / dst_name
            dst.parent.mkdir(parents=True, exist_ok=True)
            if src.is_dir():
                shutil.copytree(src, dst)
            else:
                shutil.copy2(src, dst)

        mke2fs = shutil.which("mke2fs") or ("/usr/sbin/mke2fs" if Path("/usr/sbin/mke2fs").exists() else "/sbin/mke2fs")
        subprocess.run(
            [mke2fs, "-t", "ext4", "-d", str(stage), "-L", "work", "-m", "0", "-F", str(work_img), args.work_size],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )

        cmd = [
            str(qemu),
            "-machine", f"virt,aia=aplic-imsic,aia-guests={args.aia_guests}",
            "-cpu", "rv64,h=true,sscofpmf=true",
            "-smp", str(args.smp),
            "-m", str(args.mem),
            "-nographic",
            "-no-reboot",
            "-kernel", str(kernel),
            "-append", "root=/dev/vda rw console=ttyS0 earlycon=sbi nokaslr fc_autorun=1",
            "-drive", f"file={rootfs},format=raw,if=none,id=hd0,snapshot=on",
            "-device", "virtio-blk-device,drive=hd0",
            "-drive", f"file={work_img},format=raw,if=none,id=hd1",
            "-device", "virtio-blk-device,drive=hd1",
            "-netdev", "user,id=net0",
            "-device", "virtio-net-device,netdev=net0",
        ]

        env = os.environ.copy()
        lib_dir = str(ROOT / "tools" / "prefix" / "lib")
        old_ld = env.get("LD_LIBRARY_PATH", "")
        env["LD_LIBRARY_PATH"] = f"{lib_dir}:{old_ld}" if old_ld else lib_dir

        t0 = time.monotonic()
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            bufsize=0,
            env=env,
        )

        chunks = []
        buf = b""
        rc_match = None
        timed_out = False
        try:
            deadline = t0 + args.timeout
            assert proc.stdout is not None
            fd = proc.stdout.fileno()
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    proc.kill()
                    print(f"\n[run_in_host] TIMEOUT after {args.timeout}s", file=sys.stderr)
                    timed_out = True
                    break
                rlist, _, _ = select.select([fd], [], [], min(1.0, remaining))
                if rlist:
                    data = os.read(fd, 4096)
                    if not data:
                        break
                    text = data.decode("utf-8", errors="replace")
                    sys.stdout.write(text)
                    sys.stdout.flush()
                    chunks.append(text)
                    buf += data
                    while b"\n" in buf:
                        raw_line, buf = buf.split(b"\n", 1)
                        line = raw_line.decode("utf-8", errors="replace")
                        m = re.search(r"\[host-init\] /work/autorun\.sh exited with code (\d+)\s*$", line)
                        if m:
                            rc_match = int(m.group(1))
                elif proc.poll() is not None:
                    break
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                timed_out = True
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            if args.keep_failed and (timed_out or proc.returncode or rc_match != 0):
                args.keep_failed.mkdir(mode=0o700, parents=True, exist_ok=True)
                dest = args.keep_failed / f"{Path(args.script).stem}-{secrets.token_hex(6)}.ext4"
                work_img.chmod(0o600)
                shutil.move(str(work_img), dest)
                print(f"[run_in_host] Saved failed work disk: {dest}", file=sys.stderr)
            if args.log:
                Path(args.log).write_text("".join(chunks), encoding="utf-8")

        elapsed = time.monotonic() - t0
        if timed_out:
            return 124
        if proc.returncode:
            print(f"[run_in_host] QEMU failed with code {proc.returncode}", file=sys.stderr)
            return 1
        if rc_match is not None:
            print(f"[run_in_host] Finished in {elapsed:.1f}s with guest script exit code {rc_match}")
            return rc_match
        print(f"[run_in_host] QEMU exited (code={proc.returncode}) without autorun completion marker after {elapsed:.1f}s", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
