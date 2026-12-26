#!/usr/bin/env python3
"""Phase D4 Exp 1: Write Amplification (Fig. 9a/9b) & Overlay Layer Depth Scaling (Fig. 9c).

Measures:
  - Fig. 9a: Fixed 4 KiB overwrite across file sizes (4 KiB .. 16 MiB) on
    ext4, xfs (reflink=0), and xfs (reflink=1) using tmpfs-backed loop devices.
    Records both physical block I/O (/sys/block/loopX/stat sectors * 512) and
    FS_IOC_FIEMAP unique (non-FIEMAP_EXTENT_SHARED) bytes in upper/.
  - Fig. 9b: Realistic SWE-Search multi-file edit workload (12 rounds x 3 files
    across a 48 MiB multi-file repo) on ext4 vs xfs(reflink=0) vs xfs(reflink=1).
  - Fig. 9c: Layer depth scaling across L = 2, 4, 8, 16, 32, 64, 128 overlay layers:
    OVL_IOCTL_CHECKPOINT latency (mean/p50/p95 ms) + bottom-layer open+read latency
    (cold dcache via drop_caches=3 and warm dcache).
"""
import ctypes
import fcntl
import json
import os
from pathlib import Path
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import time


class OvlCheckpointArgs(ctypes.Structure):
    _fields_ = [("options", ctypes.c_uint64), ("options_len", ctypes.c_uint32)]


OVL_IOCTL_CHECKPOINT = (1 << 30) | (ctypes.sizeof(OvlCheckpointArgs) << 16) | (ord("O") << 8) | 1

# Linux FS_IOC_FIEMAP ABI
FS_IOC_FIEMAP = 0xC020660B
FIEMAP_FLAG_SYNC = 0x00000001
FIEMAP_EXTENT_LAST = 0x00000001
FIEMAP_EXTENT_SHARED = 0x00002000


def fiemap_bytes(path: Path) -> dict:
    """Return total, shared, and unique (non-shared) physical extent bytes via FS_IOC_FIEMAP."""
    max_ext = 256
    hdr_fmt = "=QQIIII"  # start, length, flags, mapped_extents, extent_count, reserved (32 bytes)
    ext_fmt = "=QQQQQIIII"  # logical, physical, length, res64[2], flags, res32[3] (56 bytes)
    hdr_size = struct.calcsize(hdr_fmt)
    ext_size = struct.calcsize(ext_fmt)
    buf = bytearray(hdr_size + max_ext * ext_size)
    total_b = 0
    shared_b = 0
    unique_b = 0
    start = 0
    fd = os.open(path, os.O_RDONLY)
    try:
        while True:
            struct.pack_into(hdr_fmt, buf, 0, start, (1 << 64) - 1, FIEMAP_FLAG_SYNC, 0, max_ext, 0)
            fcntl.ioctl(fd, FS_IOC_FIEMAP, buf, True)
            _, _, _, mapped, _, _ = struct.unpack_from(hdr_fmt, buf, 0)
            if mapped == 0:
                break
            last = False
            end_off = start
            for i in range(mapped):
                logical, physical, length, _, _, flags, _, _, _ = struct.unpack_from(
                    ext_fmt, buf, hdr_size + i * ext_size
                )
                total_b += length
                if flags & FIEMAP_EXTENT_SHARED:
                    shared_b += length
                else:
                    unique_b += length
                end_off = logical + length
                if flags & FIEMAP_EXTENT_LAST:
                    last = True
            if last or mapped < max_ext:
                break
            start = end_off
    finally:
        os.close(fd)
    return {"total_bytes": total_b, "shared_bytes": shared_b, "unique_bytes": unique_b}


def loop_sectors_written(loop_dev: str) -> int:
    name = Path(loop_dev).name
    fields = Path(f"/sys/block/{name}/stat").read_text().split()
    return int(fields[6])  # sectors written (512-byte sectors)


def do_ovl_ioctl(merged: Path, opts: str) -> float:
    b = opts.encode("utf-8")
    buf = ctypes.create_string_buffer(b)
    args = OvlCheckpointArgs(ctypes.addressof(buf), len(b))
    fd = os.open(merged, os.O_RDONLY | os.O_DIRECTORY)
    try:
        t0 = time.perf_counter()
        fcntl.ioctl(fd, OVL_IOCTL_CHECKPOINT, args)
        return (time.perf_counter() - t0) * 1000.0
    finally:
        os.close(fd)


def run_cmd(cmd):
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def create_loop_fs(fs_kind: str, size_mb: int, tmp_root: Path):
    img = tmp_root / f"fs_{fs_kind}.img"
    mnt = tmp_root / f"mnt_{fs_kind}"
    mnt.mkdir(parents=True, exist_ok=True)
    with open(img, "wb") as f:
        f.truncate(size_mb * 1024 * 1024)
    loop_dev = subprocess.check_output(["losetup", "--find", "--show", str(img)], text=True).strip()
    try:
        if fs_kind == "ext4":
            run_cmd(["mkfs.ext4", "-q", "-F", "-b", "4096", loop_dev])
            run_cmd(["mount", "-t", "ext4", loop_dev, str(mnt)])
        elif fs_kind == "xfs_reflink0":
            run_cmd(["mkfs.xfs", "-q", "-f", "-m", "reflink=0", "-b", "size=4096", loop_dev])
            run_cmd(["mount", "-t", "xfs", loop_dev, str(mnt)])
        elif fs_kind == "xfs_reflink1":
            run_cmd(["mkfs.xfs", "-q", "-f", "-m", "reflink=1", "-b", "size=4096", loop_dev])
            run_cmd(["mount", "-t", "xfs", loop_dev, str(mnt)])
        else:
            raise ValueError(fs_kind)
    except Exception:
        subprocess.run(["losetup", "-d", loop_dev], check=False)
        raise
    return img, loop_dev, mnt


def destroy_loop_fs(img: Path, loop_dev: str, mnt: Path):
    subprocess.run(["umount", "-l", str(mnt)], check=False)
    subprocess.run(["losetup", "-d", loop_dev], check=False)
    img.unlink(missing_ok=True)


def bench_fig9a_9b():
    print("[Exp1] Measuring Fig. 9a (4 KiB overwrite across file sizes) & Fig. 9b (SWE-Search trace)...", flush=True)
    tmp_root = Path(tempfile.mkdtemp(prefix="d4-war-", dir="/dev/shm"))
    file_sizes_kib = [4, 16, 64, 256, 1024, 4096, 16384]
    fs_kinds = ["ext4", "xfs_reflink0", "xfs_reflink1"]
    fig9a = {fs: [] for fs in fs_kinds}
    fig9b = {}

    try:
        for fs in fs_kinds:
            print(f"  --- Filesystem: {fs} ---", flush=True)
            img, loop_dev, mnt = create_loop_fs(fs, 320, tmp_root)
            try:
                # --- Fig. 9a: Single 4 KiB overwrite per file size ---
                for sz_kib in file_sizes_kib:
                    base = mnt / f"case_{sz_kib}"
                    for d in ("lower", "upper", "work", "merged"):
                        (base / d).mkdir(parents=True, exist_ok=True)
                    target = base / "lower" / "blob.bin"
                    # Deterministic non-zero data so sparse optimization doesn't skew WAR
                    chunk = bytes([(i * 31 + 7) & 0xFF for i in range(4096)])
                    with open(target, "wb") as f:
                        for _ in range(sz_kib // 4):
                            f.write(chunk)
                    run_cmd(["mount", "-t", "overlay", "overlay", "-o",
                             f"lowerdir={base}/lower,upperdir={base}/upper,workdir={base}/work,index=off,metacopy=off",
                             str(base / "merged")])
                    os.sync()
                    sec0 = loop_sectors_written(loop_dev)

                    patch_4k = b"D" * 4096
                    t0 = time.perf_counter()
                    fd = os.open(base / "merged" / "blob.bin", os.O_RDWR)
                    # Overwrite 4 KiB in the middle (or offset 0 for 4 KiB file)
                    off = ((sz_kib // 8) * 4096) if sz_kib >= 8 else 0
                    os.pwrite(fd, patch_4k, off)
                    os.fsync(fd)
                    os.close(fd)
                    os.sync()
                    dt_ms = (time.perf_counter() - t0) * 1000.0
                    sec1 = loop_sectors_written(loop_dev)
                    phys_bytes = (sec1 - sec0) * 512
                    fm = fiemap_bytes(base / "upper" / "blob.bin")

                    subprocess.run(["umount", str(base / "merged")], check=True)
                    shutil.rmtree(base)

                    rec = {
                        "file_size_kib": sz_kib,
                        "logical_write_bytes": 4096,
                        "physical_io_bytes": phys_bytes,
                        "war_physical": round(phys_bytes / 4096.0, 2),
                        "fiemap_unique_bytes": fm["unique_bytes"],
                        "fiemap_shared_bytes": fm["shared_bytes"],
                        "war_fiemap_unique": round(fm["unique_bytes"] / 4096.0, 2),
                        "latency_ms": round(dt_ms, 2),
                    }
                    fig9a[fs].append(rec)
                    print(f"    {fs} size={sz_kib:5d}KiB: phys={phys_bytes/1024:7.1f}KiB (WAR={rec['war_physical']:6.1f}x) "
                          f"unique={fm['unique_bytes']/1024:7.1f}KiB shared={fm['shared_bytes']/1024:7.1f}KiB {dt_ms:.1f}ms", flush=True)

                # --- Fig. 9b: Realistic SWE-Search multi-file edit trace (12 ckpts x 3 files) ---
                # Repo layout: 24 files ranging from 32 KiB to 4 MiB (~32 MiB total)
                base = mnt / "swesearch"
                lower0 = base / "lower0"
                lower0.mkdir(parents=True, exist_ok=True)
                sizes_kib = [32, 64, 128, 256, 512, 1024, 2048, 4096] * 3
                chunk = bytes([(i * 17 + 3) & 0xFF for i in range(4096)])
                for idx, sk in enumerate(sizes_kib):
                    with open(lower0 / f"mod_{idx:02d}.py", "wb") as f:
                        for _ in range(sk // 4):
                            f.write(chunk)

                u0 = base / "u0"; w0 = base / "w0"; merged = base / "merged"
                for d in (u0, w0, merged):
                    d.mkdir()
                run_cmd(["mount", "-t", "overlay", "overlay", "-o",
                         f"lowerdir={lower0},upperdir={u0},workdir={w0},index=off,metacopy=off",
                         str(merged)])
                os.sync()
                sec_start = loop_sectors_written(loop_dev)

                logical_total = 0
                unique_total = 0
                shared_total = 0
                lower_chain = [str(lower0)]
                cur_u = u0
                t_trace0 = time.perf_counter()
                for step in range(1, 13):
                    # Edit 3 files per MCTS step: 4 KiB patch each
                    for k in range(3):
                        fidx = (step * 3 + k) % len(sizes_kib)
                        fp = merged / f"mod_{fidx:02d}.py"
                        fd = os.open(fp, os.O_RDWR)
                        os.pwrite(fd, f"STEP_{step:02d}_{k}".encode().ljust(4096, b"x"), 0)
                        os.close(fd)
                        logical_total += 4096
                    # Measure FIEMAP unique bytes produced in cur_u
                    for uf in cur_u.iterdir():
                        if uf.is_file():
                            fm = fiemap_bytes(uf)
                            unique_total += fm["unique_bytes"]
                            shared_total += fm["shared_bytes"]
                    # DeltaFS hot-switch checkpoint
                    nu = base / f"u{step}"; nw = base / f"w{step}"
                    nu.mkdir(); nw.mkdir()
                    do_ovl_ioctl(merged, f"lowerdir={':'.join(lower_chain)},upperdir={nu},workdir={nw},ovl_kind=ckpt")
                    lower_chain = [str(cur_u)] + lower_chain
                    cur_u = nu

                os.sync()
                trace_ms = (time.perf_counter() - t_trace0) * 1000.0
                sec_end = loop_sectors_written(loop_dev)
                phys_trace = (sec_end - sec_start) * 512
                subprocess.run(["umount", str(merged)], check=True)
                shutil.rmtree(base)

                fig9b[fs] = {
                    "steps": 12,
                    "edits_per_step": 3,
                    "logical_write_bytes": logical_total,
                    "physical_io_bytes": phys_trace,
                    "war_physical": round(phys_trace / logical_total, 2),
                    "fiemap_unique_bytes": unique_total,
                    "fiemap_shared_bytes": shared_total,
                    "war_fiemap_unique": round(unique_total / logical_total, 2),
                    "trace_wall_ms": round(trace_ms, 2),
                }
                print(f"    [Fig 9b] {fs}: logical={logical_total/1024:.0f}KiB phys={phys_trace/1024:.1f}KiB "
                      f"(WAR={fig9b[fs]['war_physical']}x) unique={unique_total/1024:.1f}KiB (WAR_u={fig9b[fs]['war_fiemap_unique']}x)", flush=True)
            finally:
                destroy_loop_fs(img, loop_dev, mnt)
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)
    return fig9a, fig9b


def bench_fig9c_layers():
    print("[Exp1] Measuring Fig. 9c (Layer depth scaling 2..128 layers on XFS reflink=1)...", flush=True)
    root = Path(tempfile.mkdtemp(prefix="d4-layers-", dir="/tmp"))
    depths = [2, 4, 8, 16, 32, 64, 128]
    rows = []
    try:
        # Prepare 128 lower layers; bottom layer has 100 target files
        lowers = []
        for i in range(128):
            ld = root / f"l{i:03d}"
            ld.mkdir()
            if i == 0:
                for k in range(100):
                    (ld / f"bottom_{k:03d}.txt").write_text(f"bottom-payload-{k}\n")
            else:
                (ld / f"layer_{i:03d}.txt").write_text(f"layer-{i}\n")
            lowers.append(str(ld))

        merged = root / "merged"
        merged.mkdir()
        u0 = root / "u0"; w0 = root / "w0"
        u0.mkdir(); w0.mkdir()
        run_cmd(["mount", "-t", "overlay", "overlay", "-o",
                 f"lowerdir={lowers[0]},upperdir={u0},workdir={w0},index=off,metacopy=off",
                 str(merged)])
        switch_idx = 1
        try:
            for L in depths:
                # Top-to-bottom lower stack of depth L (with bottom layer lowers[0] at the very bottom!)
                stack = list(reversed(lowers[:L]))
                ioctl_ms = []
                for rep in range(7):
                    nu = root / f"u_{switch_idx}"; nw = root / f"w_{switch_idx}"
                    nu.mkdir(); nw.mkdir()
                    switch_idx += 1
                    dt = do_ovl_ioctl(
                        merged,
                        f"lowerdir={':'.join(stack)},upperdir={nu},workdir={nw},ovl_kind=restore",
                    )
                    ioctl_ms.append(dt)

                # Cold lookup latency (drop_caches=3 before scanning 50 bottom-layer files)
                os.sync()
                Path("/proc/sys/vm/drop_caches").write_text("3\n")
                cold_us = []
                for k in range(50):
                    fp = merged / f"bottom_{k:03d}.txt"
                    t0 = time.perf_counter()
                    data = fp.read_bytes()
                    cold_us.append((time.perf_counter() - t0) * 1e6)
                    assert b"bottom-payload" in data

                # Warm lookup latency (same 50 files now cached in dcache/page cache)
                warm_us = []
                for k in range(50):
                    fp = merged / f"bottom_{k:03d}.txt"
                    t0 = time.perf_counter()
                    data = fp.read_bytes()
                    warm_us.append((time.perf_counter() - t0) * 1e6)
                    assert b"bottom-payload" in data

                s_ioctl = sorted(ioctl_ms)
                s_cold = sorted(cold_us)
                s_warm = sorted(warm_us)
                row = {
                    "layers": L,
                    "ioctl_mean_ms": round(statistics.mean(ioctl_ms), 3),
                    "ioctl_p50_ms": round(statistics.median(ioctl_ms), 3),
                    "ioctl_p95_ms": round(s_ioctl[min(len(s_ioctl) - 1, int(0.95 * len(s_ioctl)))], 3),
                    "cold_lookup_p50_us": round(statistics.median(cold_us), 1),
                    "cold_lookup_p95_us": round(s_cold[int(0.95 * len(s_cold))], 1),
                    "warm_lookup_p50_us": round(statistics.median(warm_us), 1),
                }
                rows.append(row)
                print(f"    L={L:3d}: ioctl_p50={row['ioctl_p50_ms']:6.2f}ms "
                      f"cold_lookup_p50={row['cold_lookup_p50_us']:7.1f}us "
                      f"warm_lookup_p50={row['warm_lookup_p50_us']:6.1f}us", flush=True)
        finally:
            subprocess.run(["umount", "-l", str(merged)], check=False)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return rows


def main():
    out_path = Path(sys.argv[1])
    fig9a, fig9b = bench_fig9a_9b()
    fig9c = bench_fig9c_layers()
    result = {
        "ok": True,
        "fig9a_fixed_4kib_war": fig9a,
        "fig9b_swesearch_trace_war": fig9b,
        "fig9c_layer_depth_scaling": fig9c,
    }
    out_path.write_text(json.dumps(result, indent=2))
    print(f"[Exp1] Saved {out_path}", flush=True)


if __name__ == "__main__":
    main()
