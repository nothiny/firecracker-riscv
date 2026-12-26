#!/usr/bin/env python3
"""Apply minimal RISC-V & Debian Sid compatibility fixes to /repo inside the guest.

Documented fixes:
  1. backends/deltabox/gsd/process_wait.py: add 'riscv64' alongside x86_64/aarch64
     for asm-generic __NR_pidfd_open = 434.
  2. backends/deltabox/gsd/async_checkpoint.py: add 'riscv64' alongside x86_64/aarch64
     for asm-generic __NR_pidfd_send_signal = 424.
  3. backends/deltabox/gsd/async_resources.py: include '/etc/ld.so.cache' in
     IMMUTABLE_MAPPING_ROOTS (kept mapped r--p by glibc 2.44 on Debian Sid).
  4. ae/runners/guest/fanout.py: raise child trigger deadline (30s -> 600s) and
     relax trigger poll interval (0.2ms -> 50ms) so waiting children do not starve
     the donor's fork_n loop on 4 emulated TCG vCPUs.
"""
from pathlib import Path

PATCHES = [
    (
        "/repo/backends/deltabox/gsd/process_wait.py",
        '("x86_64", "aarch64")',
        '("x86_64", "aarch64", "riscv64")',
    ),
    (
        "/repo/backends/deltabox/gsd/async_checkpoint.py",
        '("x86_64", "aarch64")',
        '("x86_64", "aarch64", "riscv64")',
    ),
    (
        "/repo/backends/deltabox/gsd/async_resources.py",
        '"/mnt/data/opt")',
        '"/mnt/data/opt", "/etc/ld.so.cache")',
    ),
    (
        "/repo/ae/runners/guest/fanout.py",
        "deadline = time.time() + 30.0",
        "deadline = time.time() + 600.0",
    ),
    (
        "/repo/ae/runners/guest/fanout.py",
        "time.sleep(0.0002)",
        "time.sleep(0.05)",
    ),
    (
        "/repo/ae/runners/guest/fanout.py",
        "wait_until_stopped(donor_pid, timeout_s=5.0)",
        "wait_until_stopped(donor_pid, timeout_s=60.0)",
    ),
]

for path_s, old, new in PATCHES:
    p = Path(path_s)
    if not p.exists():
        continue
    text = p.read_text()
    if new in text:
        continue
    if old in text:
        p.write_text(text.replace(old, new, 1))
        print(f"[compat] Patched {path_s}")
