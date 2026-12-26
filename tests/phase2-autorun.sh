#!/bin/sh
set -eu

echo "=== Phase 2 Test: Booting RISC-V Linux Guest via Rust MiniVMM ==="
rm -f /tmp/in.fifo /tmp/guest.log /tmp/minivmm.dtb
mkfifo /tmp/in.fifo

# Track the VMM itself so that wait reports its status.
trap 'cat /tmp/guest.log' EXIT
/work/minivmm \
  --kernel /work/guest-Image \
  --initrd /work/guest-initramfs.cpio.gz \
  --mem 128 \
  --cmdline "console=ttyS0 earlycon=sbi rdinit=/init" \
  --dump-dtb /tmp/minivmm.dtb \
  < /tmp/in.fifo > /tmp/guest.log 2>&1 &
VMM_PID=$!

# Keep FIFO write-end open on fd 3 so stdin doesn't hit premature EOF
exec 3>/tmp/in.fifo

# Wait for Guest Linux to boot to initramfs shell banner
BOOTED=0
i=0
while [ "$i" -lt 60 ]; do
  if grep -q "RISC-V MicroVM Guest booted" /tmp/guest.log 2>/dev/null; then
    BOOTED=1
    break
  fi
  if ! kill -0 "$VMM_PID" 2>/dev/null; then
    echo "ERROR: minivmm exited prematurely before Guest booted!"
    break
  fi
  sleep 1
  i=$((i + 1))
done

if [ "$BOOTED" -ne 1 ]; then
  echo "FAIL: Guest did not reach boot banner within 60s"
  exec 3>&-
  kill "$VMM_PID" 2>/dev/null || true
  exit 1
fi

sleep 1
echo "[host-test] Sending interactive shell commands over 16550A UART RX..."
printf 'echo "---GUEST-SHELL-BEGIN---"\n' >&3
printf 'uname -a\n' >&3
printf 'echo "ARCH=$(uname -m)"\n' >&3
printf 'echo "CPUS=$(nproc)"\n' >&3
printf 'cat /proc/interrupts\n' >&3
printf '/hello\n' >&3
printf 'echo "---GUEST-SHELL-END---"\n' >&3
printf 'poweroff -f\n' >&3

# Wait for MiniVMM to exit cleanly on SBI SRST poweroff
i=0
while kill -0 "$VMM_PID" 2>/dev/null && [ "$i" -lt 30 ]; do
  sleep 1
  i=$((i + 1))
done
exec 3>&-

if kill -0 "$VMM_PID" 2>/dev/null; then
  echo "FAIL: Guest did not poweroff within 30s"
  kill -9 "$VMM_PID" 2>/dev/null || true
  exit 1
fi

wait "$VMM_PID" || {
  rc=$?
  echo "FAIL: MiniVMM exited with code $rc"
  exit "$rc"
}

echo "=== Verifying Guest Shell Output ==="
grep -q "ARCH=riscv64" /tmp/guest.log
grep -q "Hello from RISC-V MicroVM!" /tmp/guest.log
grep -q "Guest SystemEvent (type=1" /tmp/guest.log
echo "=== Host still alive check: $(uname -m), DTB size=$(wc -c < /tmp/minivmm.dtb) bytes ==="
echo "=== PHASE 2 PASS: Rust MiniVMM Booted RISC-V Linux Guest, Executed Shell Commands & Powered Off Cleanly! ==="
