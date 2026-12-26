#!/usr/bin/env python3
"""Apply minimal RISC-V & Debian Sid compatibility fixes to /repo inside the guest.

Documented fixes:
  1. backends/deltabox/gsd/process_wait.py: add 'riscv64' alongside x86_64/aarch64
     for asm-generic __NR_pidfd_open = 434.
  2. backends/deltabox/gsd/async_checkpoint.py: add 'riscv64' alongside x86_64/aarch64
     for asm-generic __NR_pidfd_send_signal = 424.
  3. backends/deltabox/gsd/template_fork.py: use asm-generic __NR_clone = 220 on
     non-x86_64 (riscv64/aarch64) instead of hardcoded x86_64 SYS_CLONE=56 (which is
     openat on riscv64!).
  4. backends/deltabox/gsd/async_resources.py: include '/etc/ld.so.cache' in
     IMMUTABLE_MAPPING_ROOTS (kept mapped r--p by glibc 2.44 on Debian Sid).
  5. backends/deltabox/gsd/root_sandbox.py: atomic write + os.replace for /state.txt
     to avoid empty read race in heartbeat().
  6. backends/deltabox/gsd/sandbox_controller.py: pass setsid_template=True when
     stashing async_template_warm_pid under DELTABOX_FIXED_ACTIVE_PID so frozen
     templates do not pin PGID/SID == fixed_active_pid and cause clone3(set_tid) -EEXIST.
  7. ae/runners/guest/fanout.py: raise child trigger deadline (30s -> 600s) and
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
        "/repo/backends/deltabox/gsd/template_fork.py",
        "SYS_CLONE_X86_64 = 56",
        'SYS_CLONE_X86_64 = 56 if os.uname().machine == "x86_64" else 220',
    ),
    (
        "/repo/backends/deltabox/gsd/async_resources.py",
        '"/mnt/data/opt")',
        '"/mnt/data/opt", "/etc/ld.so.cache")',
    ),
    (
        "/repo/backends/deltabox/gsd/root_sandbox.py",
        'open("/state.txt","w").write(str(n))',
        'open("/state.txt.tmp","w").write(str(n)); os.replace("/state.txt.tmp","/state.txt")',
    ),
    (
        "/repo/backends/deltabox/gsd/sandbox_controller.py",
        """            async_template_warm_pid = self.template_pool.request_stash_template(
                self.agent_pid, new_id, timeout=2.0, fresh_pidns=False,
                clear_soft_dirty_template=self.fixed_active_pid is not None)""",
        """            async_template_warm_pid = self.template_pool.request_stash_template(
                self.agent_pid, new_id, timeout=2.0, fresh_pidns=False,
                setsid_template=(self.fixed_active_pid is not None),
                clear_soft_dirty_template=self.fixed_active_pid is not None)""",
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
