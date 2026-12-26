#!/usr/bin/env python3
"""Surgical fix for upstream CRIU 4.3.1 riscv64 32-bit PAGE_MASK truncation bug.

In Debian Sid criu 4.3.1-1 (riscv64), include/common/arch/riscv64/asm/page.h
defined PAGE_MASK as (~(page_size() - 1)) where page_size() returns 32-bit
unsigned int. GCC emits:
    negw rd, rs       (already sign-extended to 64-bit 0xfffffffffffff000)
    c.slli rd, 32     (BUG: zero-extends 32-bit unsigned int -> 0x00000000fffff000)
    c.srli rd, 32     (BUG)
    and ..., rd, ...

Replacing the 3 redundant (c.slli rd, 32; c.srli rd, 32) pairs with
(c.nop; c.nop) restores the exact 64-bit mask 0xfffffffffffff000 produced by
`#define PAGE_MASK (~((unsigned long)PAGE_SIZE - 1))`.
"""
import hashlib
from pathlib import Path
import sys

# (file_offset, expected_context_before_and_at, patch_offset_within_context, orig_4bytes, patched_4bytes, desc)
SITES = [
    (
        0x75800,
        bytes.fromhex("3b07a040 0217 0193 758f"),  # negw a4,a0; c.slli a4,32; c.srli a4,32; c.and a4,a3
        4,
        bytes.fromhex("0217 0193"),
        bytes.fromhex("0100 0100"),                # c.nop; c.nop
        "PAGE_MASK align @ 0x75804 (dump_ipc_ns+0x308)",
    ),
    (
        0x991aa,
        bytes.fromhex("bb07f040 8217 8193 b3fdb701"),  # negw a5,a5; c.slli a5,32; c.srli a5,32; and s11,a5,s11
        4,
        bytes.fromhex("8217 8193"),
        bytes.fromhex("0100 0100"),
        "PAGE_MASK align @ 0x991ae (pmc/mem+0x15ae)",
    ),
    (
        0xc13a6,
        bytes.fromhex("3b07a040 1440 032684ea 0217 0193 7d8f"),  # negw a4,a0; lw; lw; c.slli a4,32; c.srli a4,32; c.and a4,a5
        10,
        bytes.fromhex("0217 0193"),
        bytes.fromhex("0100 0100"),
        "PAGE_MASK uffd handle_page_fault @ 0xc13b0",
    ),
]


def main():
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <path-to-criu-binary>", file=sys.stderr)
        sys.exit(2)
    path = Path(sys.argv[1])
    buf = bytearray(path.read_bytes())
    sha_before = hashlib.sha256(buf).hexdigest()
    patched = 0
    already = 0
    for base, expected, rel, orig, repl, desc in SITES:
        cur = bytes(buf[base:base + len(expected)])
        patched_expected = expected[:rel] + repl + expected[rel + len(repl):]
        if cur == expected:
            buf[base + rel:base + rel + len(repl)] = repl
            print(f"[PATCHED] {desc}")
            patched += 1
        elif cur == patched_expected:
            print(f"[ALREADY] {desc}")
            already += 1
        else:
            raise RuntimeError(
                f"Unexpected bytes at {hex(base)} ({desc}): got {cur.hex()}, expected {expected.hex()}"
            )
    if patched > 0:
        path.write_bytes(buf)
    sha_after = hashlib.sha256(buf).hexdigest()
    print(f"CRIU PAGE_MASK fix: patched={patched} already={already} sha256 {sha_before[:12]} -> {sha_after[:12]}")


if __name__ == "__main__":
    main()
