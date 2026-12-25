#!/bin/sh
set -eu

run_microvm() {
  VM_NAME="$1"
  SOCK="/tmp/fc_${VM_NAME}.socket"
  LOG="/tmp/fc_${VM_NAME}.log"
  OUT="/tmp/guest_${VM_NAME}.out"
  FIFO="/tmp/in_${VM_NAME}.fifo"

  rm -f "$SOCK" "$LOG" "$OUT" "$FIFO"
  mkfifo "$FIFO"
  : > "$LOG"

  echo "=== [${VM_NAME}] Launching Firecracker --api-sock $SOCK ==="
  /work/firecracker \
    --api-sock "$SOCK" \
    --log-path "$LOG" \
    --level Info \
    < "$FIFO" > "$OUT" 2>&1 &
  FC_PID=$!

  # Keep FIFO write-end open on fd 3 so stdin does not hit EOF
  exec 3>"$FIFO"

  i=0
  while [ ! -S "$SOCK" ] && [ "$i" -lt 20 ]; do
    if ! kill -0 "$FC_PID" 2>/dev/null; then
      echo "FAIL [${VM_NAME}]: Firecracker exited before creating socket!"
      echo "--- stdout/stderr ---"; cat "$OUT"
      echo "--- vmm log ---"; cat "$LOG"
      exit 1
    fi
    sleep 1
    i=$((i + 1))
  done

  echo "=== [${VM_NAME}] Configuring VM via REST API ==="
  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/machine-config" \
    -H "Content-Type: application/json" \
    -d '{"vcpu_count":1,"mem_size_mib":128}')
  echo "PUT /machine-config -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/boot-source" \
    -H "Content-Type: application/json" \
    -d '{"kernel_image_path":"/work/guest-Image","initrd_path":"/work/guest-initramfs.cpio.gz","boot_args":"console=ttyS0 rdinit=/init"}')
  echo "PUT /boot-source -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  [ "$HTTP" = "204" ]

  echo "=== [${VM_NAME}] Sending InstanceStart ==="
  HTTP=$(curl -sS -o /tmp/api_resp.txt -w "%{http_code}" --unix-socket "$SOCK" \
    -X PUT "http://localhost/actions" \
    -H "Content-Type: application/json" \
    -d '{"action_type":"InstanceStart"}')
  echo "PUT /actions InstanceStart -> HTTP $HTTP $(cat /tmp/api_resp.txt)"
  if [ "$HTTP" != "204" ]; then
    echo "--- stdout/stderr ---"; cat "$OUT"
    echo "--- vmm log ---"; cat "$LOG"
    exec 3>&-
    kill "$FC_PID" 2>/dev/null || true
    exit 1
  fi

  # Wait for Guest Linux to boot to initramfs shell banner
  BOOTED=0
  i=0
  while [ "$i" -lt 45 ]; do
    if grep -q "RISC-V MicroVM Guest booted" "$OUT" 2>/dev/null; then
      BOOTED=1
      break
    fi
    if ! kill -0 "$FC_PID" 2>/dev/null; then
      echo "FAIL [${VM_NAME}]: Firecracker exited before Guest booted!"
      break
    fi
    sleep 1
    i=$((i + 1))
  done

  if [ "$BOOTED" -ne 1 ]; then
    echo "FAIL [${VM_NAME}]: Guest did not boot within 45s"
    echo "--- guest serial output ---"; cat "$OUT"
    echo "--- vmm log ---"; cat "$LOG"
    exec 3>&-
    kill "$FC_PID" 2>/dev/null || true
    exit 1
  fi

  sleep 1
  echo "=== [${VM_NAME}] Sending interactive Shell commands over Firecracker UART ==="
  printf 'echo "---FC-GUEST-BEGIN---"\n' >&3
  printf 'uname -a\n' >&3
  printf 'echo "ARCH=$(uname -m)"\n' >&3
  printf 'echo "CPUS=$(nproc)"\n' >&3
  printf 'cat /proc/interrupts\n' >&3
  printf '/hello\n' >&3
  printf 'echo "---FC-GUEST-END---"\n' >&3
  printf 'poweroff -f\n' >&3

  # Wait for clean exit on poweroff
  i=0
  while kill -0 "$FC_PID" 2>/dev/null && [ "$i" -lt 30 ]; do
    sleep 1
    i=$((i + 1))
  done
  exec 3>&-

  if kill -0 "$FC_PID" 2>/dev/null; then
    echo "FAIL [${VM_NAME}]: Firecracker did not exit after poweroff within 30s"
    echo "--- guest serial output ---"; cat "$OUT"
    echo "--- vmm log ---"; cat "$LOG"
    kill -9 "$FC_PID" 2>/dev/null || true
    exit 1
  fi

  wait "$FC_PID"
  FC_RC=$?
  echo "=== [${VM_NAME}] Firecracker exited with code $FC_RC ==="
  echo "--- [${VM_NAME}] Guest Serial Output ---"
  cat "$OUT"
  echo "--- [${VM_NAME}] End Guest Output ---"

  [ "$FC_RC" -eq 0 ]
  grep -q "ARCH=riscv64" "$OUT"
  grep -q "Hello from RISC-V MicroVM!" "$OUT"
  grep -q "APLIC-MSI" "$OUT"
  grep -q "reboot: Power down" "$OUT"
  echo "=== [${VM_NAME}] VERIFIED OK! ==="
}

echo "=== Phase 4 Acceptance Test: Booting Guest Linux via Firecracker API ==="
run_microvm "vm1"
echo "=== Host healthy after VM #1 ($(uname -m)); launching VM #2 to verify repeatability ==="
run_microvm "vm2"
echo "=== PHASE 4 PASS: Firecracker Booted Two Consecutive RISC-V Linux MicroVMs to Interactive Shell & Powered Off Cleanly! ==="
