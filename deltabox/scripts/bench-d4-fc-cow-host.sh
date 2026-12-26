#!/bin/sh
# Host-side Firecracker RISC-V FC-CoW benchmark (Exp 3 baseline + Exp 4 multi-VM fan-out)
# Runs directly on the RISC-V KVM Host (8 GiB RAM, 4 CPUs) via run_deltabox_vm.py --host-script.
set -eu

mkdir -p /work/host_out /tmp/fc-bench
OUT_TXT=/work/host_out/fc-cow-raw.txt
: > "$OUT_TXT"

echo "=== FC-CoW RISC-V KVM Host Benchmark ($(uname -r), $(uname -m), $(nproc) CPUs) ===" | tee -a "$OUT_TXT"

now_ms() {
  awk '{printf "%.0f\n", $1 * 1000}' /proc/uptime
}

api_sock() {
  sock="$1"; method="$2"; path="$3"; body="$4"
  curl -fsS --max-time 60 --unix-socket "$sock" -X "$method" "http://localhost/$path" \
    -H 'Content-Type: application/json' -d "$body"
}

wait_sock() {
  sock="$1"; pid="$2"; i=0
  while [ ! -S "$sock" ]; do
    kill -0 "$pid" 2>/dev/null && [ "$i" -lt 200 ] || return 1
    usleep 50000
    i=$((i + 1))
  done
}

wait_pattern() {
  file="$1"; pat="$2"; pid="$3"; limit_ms="$4"
  until_ms=$(($(now_ms) + limit_ms))
  while ! grep -Eq "$pat" "$file" 2>/dev/null; do
    if ! kill -0 "$pid" 2>/dev/null || [ "$(now_ms)" -ge "$until_ms" ]; then
      echo "ERROR: timeout/exit waiting for $pat in $file" >&2
      tail -n 30 "$file" >&2 || true
      return 1
    fi
    usleep 10000
  done
}

read_rss_kb() {
  awk '/^VmRSS:/ {print $2}' "/proc/$1/status" 2>/dev/null || echo 0
}

read_pss_kb() {
  awk '/^Pss:/ {print $2}' "/proc/$1/smaps_rollup" 2>/dev/null || read_rss_kb "$1"
}

# 1. Measure FC-CoW checkpoint & restore for mem_mib = 256, 512, 1024 (4 vCPU)
for MEM in 256 512 1024; do
  echo "--- FC-CoW Single-VM Benchmark: vcpus=4 mem_mib=$MEM ---" | tee -a "$OUT_TXT"
  SOCK=/tmp/fc-bench/src_${MEM}.sock
  LOG=/tmp/fc-bench/src_${MEM}.log
  GOUT=/tmp/fc-bench/src_${MEM}.out
  FIFO=/tmp/fc-bench/src_${MEM}.in
  SNAP=/tmp/fc-bench/vm_${MEM}.snap
  MF=/tmp/fc-bench/vm_${MEM}.mem
  rm -f "$SOCK" "$LOG" "$GOUT" "$FIFO" "$SNAP" "$MF"
  mkfifo "$FIFO"

  /work/firecracker --api-sock "$SOCK" --log-path "$LOG" --level Warn < "$FIFO" > "$GOUT" 2>&1 &
  PID=$!
  exec 3>"$FIFO"
  wait_sock "$SOCK" "$PID"

  api_sock "$SOCK" PUT machine-config "{\"vcpu_count\":4,\"mem_size_mib\":$MEM}"
  api_sock "$SOCK" PUT boot-source '{"kernel_image_path":"/work/guest-deltabox-Image","boot_args":"console=ttyS0 root=/dev/vda ro init=/bin/sh"}'
  api_sock "$SOCK" PUT drives/rootfs '{"drive_id":"rootfs","path_on_host":"/dev/vdc","is_root_device":true,"is_read_only":true}'
  t_b0=$(now_ms)
  api_sock "$SOCK" PUT actions '{"action_type":"InstanceStart"}'
  wait_pattern "$GOUT" "can't access tty|^# " "$PID" 60000 || true
  printf 'mount -t proc proc /proc; echo "BOOT_""OK"\n' >&3
  wait_pattern "$GOUT" '^BOOT_OK' "$PID" 60000
  t_b1=$(now_ms)

  # Keep a 64 MiB resident Python process alive inside the guest!
  printf 'python3 -c "import time; b=bytearray(64*1024*1024); [b.__setitem__(i,1) for i in range(0,len(b),4096)]; print(\"HEAP_\"+\"LIVE\", flush=True); time.sleep(3600)" &\n' >&3
  wait_pattern "$GOUT" '(^|# )HEAP_LIVE' "$PID" 60000
  SRC_RSS=$(read_rss_kb "$PID")
  echo "FC_BOOT mem_mib=$MEM boot_ms=$((t_b1 - t_b0)) src_rss_kb=$SRC_RSS" | tee -a "$OUT_TXT"

  # 3 rounds of Full VM snapshot (sync_snapshot_files=false & true)
  for R in 1 2 3; do
    rm -f "$SNAP" "$MF"
    t0=$(now_ms)
    api_sock "$SOCK" PATCH vm '{"state":"Paused"}'
    t1=$(now_ms)
    api_sock "$SOCK" PUT snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$SNAP\",\"mem_file_path\":\"$MF\",\"sync_snapshot_files\":false}"
    t2=$(now_ms)
    api_sock "$SOCK" PATCH vm '{"state":"Resumed"}'
    t3=$(now_ms)
    SNAP_KB=$(du -k "$SNAP" | awk '{print $1}')
    MEM_KB=$(du -k "$MF" | awk '{print $1}')
    echo "FC_CKPT mem_mib=$MEM run=$R sync=0 pause_ms=$((t1 - t0)) create_ms=$((t2 - t1)) resume_ms=$((t3 - t2)) total_ms=$((t3 - t0)) snap_kb=$SNAP_KB mem_kb=$MEM_KB" | tee -a "$OUT_TXT"
  done

  # 1 durable sync=1 snapshot to measure sync overhead too
  rm -f "$SNAP" "$MF"
  t0=$(now_ms)
  api_sock "$SOCK" PATCH vm '{"state":"Paused"}'
  t1=$(now_ms)
  api_sock "$SOCK" PUT snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$SNAP\",\"mem_file_path\":\"$MF\",\"sync_snapshot_files\":true}"
  t2=$(now_ms)
  api_sock "$SOCK" PATCH vm '{"state":"Resumed"}'
  t3=$(now_ms)
  echo "FC_CKPT mem_mib=$MEM run=4 sync=1 pause_ms=$((t1 - t0)) create_ms=$((t2 - t1)) resume_ms=$((t3 - t2)) total_ms=$((t3 - t0)) snap_kb=$SNAP_KB mem_kb=$MEM_KB" | tee -a "$OUT_TXT"

  # Stop source VM before restore trials
  kill -9 "$PID" 2>/dev/null || true
  wait "$PID" 2>/dev/null || true
  exec 3>&-

  # 3 rounds of single-VM CoW restore
  for R in 1 2 3; do
    RSOCK=/tmp/fc-bench/r_${MEM}_${R}.sock
    RLOG=/tmp/fc-bench/r_${MEM}_${R}.log
    ROUT=/tmp/fc-bench/r_${MEM}_${R}.out
    RFIFO=/tmp/fc-bench/r_${MEM}_${R}.in
    rm -f "$RSOCK" "$RLOG" "$ROUT" "$RFIFO"
    mkfifo "$RFIFO"

    t0=$(now_ms)
    /work/firecracker --api-sock "$RSOCK" --log-path "$RLOG" --level Warn < "$RFIFO" > "$ROUT" 2>&1 &
    RPID=$!
    exec 4>"$RFIFO"
    wait_sock "$RSOCK" "$RPID"
    t1=$(now_ms)
    api_sock "$RSOCK" PUT snapshot/load "{\"snapshot_path\":\"$SNAP\",\"mem_backend\":{\"backend_path\":\"$MF\",\"backend_type\":\"File\"},\"resume_vm\":true}"
    t2=$(now_ms)
    printf 'echo "RESTORE_""OK"\n' >&4
    wait_pattern "$ROUT" '(^|# )RESTORE_OK' "$RPID" 60000
    t3=$(now_ms)
    RRSS=$(read_rss_kb "$RPID")
    RPSS=$(read_pss_kb "$RPID")
    echo "FC_RESTORE mem_mib=$MEM run=$R spawn_ms=$((t1 - t0)) load_ms=$((t2 - t1)) ack_ms=$((t3 - t2)) total_ms=$((t3 - t0)) rss_kb=$RRSS pss_kb=$RPSS" | tee -a "$OUT_TXT"

    kill -9 "$RPID" 2>/dev/null || true
    wait "$RPID" 2>/dev/null || true
    exec 4>&-
    rm -f "$RSOCK" "$RLOG" "$ROUT" "$RFIFO"
  done

  # Keep 256 MiB snapshot for Exp 4 fan-out scaling; delete larger ones to save tmpfs RAM
  if [ "$MEM" -ne 256 ]; then
    rm -f "$SNAP" "$MF"
  fi
done

rm -f /tmp/fc-bench/vm_256.snap /tmp/fc-bench/vm_256.mem
echo "=== FC-CoW SINGLE-VM BENCHMARK COMPLETE ===" | tee -a "$OUT_TXT"
