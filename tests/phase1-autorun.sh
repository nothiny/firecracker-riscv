#!/bin/sh
set -eu
echo "=== [Host Check] uname / nproc / cpuinfo ==="
uname -a
echo "CPUs: $(nproc)"
grep -E "^(isa|mmu)" /proc/cpuinfo | head -n 4
echo "=== [Host Check] KVM & AIA dmesg ==="
dmesg | grep -iE "kvm|aia|imsic|aplic|hypervisor" | head -n 25
ls -la /dev/kvm
echo "=== [Host Check] Running /work/kvm-check ==="
/work/kvm-check
