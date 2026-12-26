#!/usr/bin/env python3
"""Run an automated workload inside a RISC-V Firecracker MicroVM hosted on the
QEMU RISC-V KVM Host, completely without sudo.

Disk topology inside RISC-V KVM Host:
  /dev/vda -> env/images/host-rootfs.ext4 (QEMU snapshot=on)
  /dev/vdb -> temporary host work.ext4 mounted at /work (contains autorun.sh,
              firecracker, guest-deltabox-Image, guest_job.ext4)
  /dev/vdc -> deltabox/images/deltabox-rootfs.ext4 (QEMU snapshot=on)
  /dev/vdd -> deltabox/images/deltabox-data.xfs    (QEMU snapshot=on)

Disk topology inside RISC-V Firecracker MicroVM:
  /dev/vda -> rootfs  (/dev/vdc from Host, 4 GiB Debian Sid riscv64)
  /dev/vdb -> xfsdata (/dev/vdd from Host, 4 GiB XFS reflink=1 -> /mnt/xfs & /tmp)
  /dev/vdc -> jobdisk (/work/guest_job.ext4 -> /mnt/work, scripts in & results out)
"""
from __future__ import annotations

import argparse
import os
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(os.environ.get("FC_RV_ROOT", Path(__file__).resolve().parents[2]))

DEFAULT_HOST_AUTORUN = """#!/bin/sh
set -eu
SOCK=/tmp/fc-deltabox.sock
rm -f "$SOCK"
mkdir -p /work/host_out

echo "[deltabox-host] Launching Firecracker RISC-V MicroVM ({guest_vcpus} vCPU, {guest_mem} MiB)..."
/work/firecracker --api-sock "$SOCK" </dev/null >/work/host_out/fc-console.log 2>&1 &
FC_PID=$!

i=0
while [ ! -S "$SOCK" ] && [ "$i" -lt 40 ]; do
  kill -0 "$FC_PID" 2>/dev/null || {{ echo "[deltabox-host] Firecracker died early"; cat /work/host_out/fc-console.log; exit 1; }}
  sleep 0.25
  i=$((i + 1))
done

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/machine-config \
  -H "Content-Type: application/json" \
  -d '{{"vcpu_count":{guest_vcpus},"mem_size_mib":{guest_mem}}}'

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/boot-source \
  -H "Content-Type: application/json" \
  -d '{{"kernel_image_path":"/work/guest-deltabox-Image","boot_args":"console=ttyS0 root=/dev/vda rw init=/sbin/deltabox-init deltabox_autorun=1 deltabox_epoch={epoch} {extra_boot_args}"}}'

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/drives/rootfs \
  -H "Content-Type: application/json" \
  -d '{{"drive_id":"rootfs","path_on_host":"/dev/vdc","is_root_device":true,"is_read_only":false}}'

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/drives/xfsdata \
  -H "Content-Type: application/json" \
  -d '{{"drive_id":"xfsdata","path_on_host":"/dev/vdd","is_root_device":false,"is_read_only":false}}'

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/drives/jobdisk \
  -H "Content-Type: application/json" \
  -d '{{"drive_id":"jobdisk","path_on_host":"/work/guest_job.ext4","is_root_device":false,"is_read_only":false}}'

curl -fsS --unix-socket "$SOCK" -X PUT http://localhost/actions \
  -H "Content-Type: application/json" \
  -d '{{"action_type":"InstanceStart"}}'

tail -n +1 -f /work/host_out/fc-console.log &
TAIL_PID=$!

set +e
wait "$FC_PID"
FC_RC=$?
set -e
sleep 0.5
kill "$TAIL_PID" 2>/dev/null || true
wait "$TAIL_PID" 2>/dev/null || true
sync

echo "[deltabox-host] Firecracker exited rc=$FC_RC"
GUEST_RC=$(grep -o "=== DELTABOX_GUEST_RC=[0-9][0-9]* ===" /work/host_out/fc-console.log | tail -n 1 | sed "s/[^0-9]//g" || true)
if [ -z "$GUEST_RC" ]; then
  echo "[deltabox-host] ERROR: Missing DELTABOX_GUEST_RC marker"
  exit 1
fi
echo "[deltabox-host] Parsed guest rc=$GUEST_RC"
exit "$GUEST_RC"
"""


def find_e2fs_tool(name: str) -> str:
    p = shutil.which(name)
    if p:
        return p
    for cand in (f"/usr/sbin/{name}", f"/sbin/{name}"):
        if Path(cand).exists():
            return cand
    raise FileNotFoundError(f"Required tool not found: {name}")


def extract_ext4_dir(img: Path, internal_dir: str, out_dir: Path) -> None:
    debugfs = find_e2fs_tool("debugfs")
    out_dir.mkdir(parents=True, exist_ok=True)
    res = subprocess.run(
        [debugfs, "-R", f"ls -p {internal_dir}", str(img)],
        capture_output=True, text=True, check=False,
    )
    if res.returncode != 0:
        return
    for line in res.stdout.splitlines():
        if not line.startswith("/"):
            continue
        parts = line.split("/")
        if len(parts) < 7:
            continue
        mode_oct = parts[2]
        name = parts[5]
        if name in (".", "..", ""):
            continue
        src = f"{internal_dir.rstrip('/')}/{name}"
        dst = out_dir / name
        try:
            is_dir = (int(mode_oct, 8) & 0o170000) == 0o040000
        except ValueError:
            is_dir = False
        if is_dir:
            extract_ext4_dir(img, src, dst)
        else:
            subprocess.run(
                [debugfs, "-R", f"dump {src} {dst}", str(img)],
                capture_output=True, check=False,
            )


def main() -> int:
    ap = argparse.ArgumentParser(description="Run script inside RISC-V Firecracker MicroVM for DeltaBox")
    ap.add_argument("--guest-script", help="Bash script executed inside Firecracker MicroVM as /mnt/work/run.sh")
    ap.add_argument("--host-script", help="Custom RISC-V KVM Host autorun.sh (overrides default Firecracker launcher)")
    ap.add_argument("--copy", action="append", default=[], help="Copy SRC[:DST_NAME] into /mnt/work inside MicroVM")
    ap.add_argument("--host-copy", action="append", default=[], help="Copy SRC[:DST_NAME] into /work inside KVM Host")
    ap.add_argument("--guest-vcpus", type=int, default=4)
    ap.add_argument("--guest-mem", type=int, default=2048, help="MicroVM RAM in MiB (default 2048)")
    ap.add_argument("--host-smp", type=int, default=4)
    ap.add_argument("--host-mem", default="8G")
    ap.add_argument("--aia-guests", type=int, default=4)
    ap.add_argument("--job-size", default="256M")
    ap.add_argument("--host-work-size", default="512M")
    ap.add_argument("--extra-boot-args", default="")
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--kernel", default=str(ROOT / "deltabox/images/guest-deltabox-Image"))
    ap.add_argument("--rootfs", default=str(ROOT / "deltabox/images/deltabox-rootfs.ext4"))
    ap.add_argument("--xfs-data", default=str(ROOT / "deltabox/images/deltabox-data.xfs"))
    ap.add_argument("--out-dir", help="Extract /mnt/work/out and /work/host_out to this host directory")
    ap.add_argument("--log", help="Save full serial console log")
    args = ap.parse_args()

    if not args.guest_script and not args.host_script:
        ap.error("Provide at least --guest-script or --host-script")

    qemu = ROOT / "tools/prefix/bin/qemu-system-riscv64"
    host_kernel = ROOT / "env/images/host-Image"
    host_rootfs = ROOT / "env/images/host-rootfs.ext4"
    fc_bin = ROOT / "firecracker/target/riscv64gc-unknown-linux-musl/release/firecracker"
    guest_kernel = Path(args.kernel)
    guest_rootfs = Path(args.rootfs)
    guest_xfs = Path(args.xfs_data)

    for p in (qemu, host_kernel, host_rootfs, fc_bin, guest_kernel, guest_rootfs, guest_xfs):
        if not p.exists():
            print(f"ERROR: Missing required file: {p}", file=sys.stderr)
            return 2

    mke2fs = find_e2fs_tool("mke2fs")

    with tempfile.TemporaryDirectory(prefix="deltabox-run-") as tmpdir:
        tmp = Path(tmpdir)
        host_stage = tmp / "host_stage"
        host_stage.mkdir()
        (host_stage / "host_out").mkdir()

        shutil.copy2(fc_bin, host_stage / "firecracker")
        shutil.copy2(guest_kernel, host_stage / "guest-deltabox-Image")

        job_img = host_stage / "guest_job.ext4"
        job_stage = tmp / "job_stage"
        job_stage.mkdir()
        (job_stage / "out").mkdir()
        if args.guest_script:
            dst_run = job_stage / "run.sh"
            shutil.copy2(args.guest_script, dst_run)
            os.chmod(dst_run, 0o755)
        for spec in args.copy:
            src_s, dst_name = spec.split(":", 1) if ":" in spec else (spec, Path(spec).name)
            src = Path(src_s)
            dst = job_stage / dst_name
            dst.parent.mkdir(parents=True, exist_ok=True)
            if src.is_dir():
                shutil.copytree(src, dst)
            else:
                shutil.copy2(src, dst)
        subprocess.run(
            [mke2fs, "-t", "ext4", "-d", str(job_stage), "-L", "dbjob", "-m", "0", "-F", str(job_img), args.job_size],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )

        host_autorun = host_stage / "autorun.sh"
        if args.host_script:
            shutil.copy2(args.host_script, host_autorun)
        else:
            host_autorun.write_text(DEFAULT_HOST_AUTORUN.format(
                guest_vcpus=args.guest_vcpus,
                guest_mem=args.guest_mem,
                epoch=int(time.time()),
                extra_boot_args=args.extra_boot_args,
            ))
        os.chmod(host_autorun, 0o755)

        for spec in args.host_copy:
            src_s, dst_name = spec.split(":", 1) if ":" in spec else (spec, Path(spec).name)
            src = Path(src_s)
            dst = host_stage / dst_name
            dst.parent.mkdir(parents=True, exist_ok=True)
            if src.is_dir():
                shutil.copytree(src, dst)
            else:
                shutil.copy2(src, dst)

        host_work_img = tmp / "host_work.ext4"
        subprocess.run(
            [mke2fs, "-t", "ext4", "-d", str(host_stage), "-L", "work", "-m", "0", "-F",
             str(host_work_img), args.host_work_size],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )

        cmd = [
            str(qemu),
            "-machine", f"virt,aia=aplic-imsic,aia-guests={args.aia_guests}",
            "-cpu", "rv64,h=true,sscofpmf=true",
            "-smp", str(args.host_smp),
            "-m", str(args.host_mem),
            "-nographic",
            "-no-reboot",
            "-kernel", str(host_kernel),
            "-append", "root=/dev/vda rw console=ttyS0 earlycon=sbi nokaslr fc_autorun=1",
            "-drive", f"file={host_rootfs},format=raw,if=none,id=hd0,snapshot=on",
            "-device", "virtio-blk-device,drive=hd0",
            "-drive", f"file={host_work_img},format=raw,if=none,id=hd1",
            "-device", "virtio-blk-device,drive=hd1",
            "-drive", f"file={guest_rootfs},format=raw,if=none,id=hd2,snapshot=on",
            "-device", "virtio-blk-device,drive=hd2",
            "-drive", f"file={guest_xfs},format=raw,if=none,id=hd3,snapshot=on",
            "-device", "virtio-blk-device,drive=hd3",
            "-netdev", "user,id=net0",
            "-device", "virtio-net-device,netdev=net0",
        ]

        env = os.environ.copy()
        lib_dir = str(ROOT / "tools/prefix/lib")
        old_ld = env.get("LD_LIBRARY_PATH", "")
        env["LD_LIBRARY_PATH"] = f"{lib_dir}:{old_ld}" if old_ld else lib_dir

        t0 = time.monotonic()
        proc = subprocess.Popen(
            cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, bufsize=0, env=env,
        )
        chunks: list[bytes] = []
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
                    timed_out = True
                    proc.kill()
                    break
                rlist, _, _ = select.select([fd], [], [], min(1.0, remaining))
                if rlist:
                    data = os.read(fd, 8192)
                    if not data:
                        break
                    chunks.append(data)
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                    buf = (buf + data)[-4096:]
                    m = re.search(rb"\[host-init\] /work/autorun\.sh exited with code (\d+)", buf)
                    if m:
                        rc_match = int(m.group(1))
                elif proc.poll() is not None:
                    break
        finally:
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

        full_out = b"".join(chunks)
        if args.log:
            Path(args.log).parent.mkdir(parents=True, exist_ok=True)
            Path(args.log).write_bytes(full_out)

        if args.out_dir:
            out_path = Path(args.out_dir)
            out_path.mkdir(parents=True, exist_ok=True)
            extract_ext4_dir(host_work_img, "/host_out", out_path / "host_out")
            extracted_job = tmp / "extracted_job.ext4"
            debugfs = find_e2fs_tool("debugfs")
            subprocess.run(
                [debugfs, "-R", f"dump /guest_job.ext4 {extracted_job}", str(host_work_img)],
                capture_output=True, check=False,
            )
            if extracted_job.exists() and extracted_job.stat().st_size > 0:
                extract_ext4_dir(extracted_job, "/out", out_path)

        elapsed = time.monotonic() - t0
        if timed_out:
            print(f"\nERROR: Timed out after {args.timeout}s", file=sys.stderr)
            return 124
        if rc_match is None:
            print(f"\nERROR: Did not observe autorun completion marker (elapsed {elapsed:.1f}s)", file=sys.stderr)
            return 1
        print(f"\n[run_deltabox_vm] Completed in {elapsed:.1f}s with rc={rc_match}")
        return rc_match


if __name__ == "__main__":
    raise SystemExit(main())
