#!/bin/sh
set -eu

OUT_DIR=/work/host_out
mkdir -p "$OUT_DIR" /tmp/fc-fan
OUT_TXT="$OUT_DIR/fc-fanout-raw.txt"
: > "$OUT_TXT"
ulimit -n 4096 2>/dev/null || true

echo "=== FC-CoW Multi-VM Fan-Out Benchmark (1 vCPU, 256 MiB, 64 MiB resident Python heap) ===" | tee -a "$OUT_TXT"

now_ms() {
  awk '{printf "%d", $1 * 1000}' /proc/uptime
}

api_sock() {
  sock="$1"; method="$2"; path="$3"; body="$4"
  curl -fsS --max-time 60 --unix-socket "$sock" -X "$method" "http://localhost/$path" \
    -H 'Content-Type: application/json' -d "$body"
}

wait_sock() {
  sock="$1"; pid="$2"; i=0
  while [ ! -S "$sock" ]; do
    kill -0 "$pid" 2>/dev/null && [ "$i" -lt 400 ] || return 1
    usleep 50000
    i=$((i + 1))
  done
}

wait_pattern() {
  file="$1"; pat="$2"; pid="$3"; limit_ms="$4"
  until_ms=$(($(now_ms) + limit_ms))
  while ! grep -Eq "$pat" "$file" 2>/dev/null; do
    if ! kill -0 "$pid" 2>/dev/null || [ "$(now_ms)" -ge "$until_ms" ]; then
      return 1
    fi
    usleep 20000
  done
}

read_rss_kb() { awk '/^VmRSS:/ {print $2}' "/proc/$1/status" 2>/dev/null || echo 0; }
read_pss_kb() { awk '/^Pss:/ {print $2}' "/proc/$1/smaps_rollup" 2>/dev/null || read_rss_kb "$1"; }

# 1. Boot source 1-vCPU 256 MiB VM with 64 MiB touched Python heap & take snapshot
SOCK=/tmp/fc-fan/src.sock
LOG=/tmp/fc-fan/src.log
GOUT=/tmp/fc-fan/src.out
FIFO=/tmp/fc-fan/src.in
SNAP=/tmp/fc-fan/vm_256.snap
MF=/tmp/fc-fan/vm_256.mem
rm -f "$SOCK" "$LOG" "$GOUT" "$FIFO" "$SNAP" "$MF"
mkfifo "$FIFO"

/work/firecracker --api-sock "$SOCK" --log-path "$LOG" --level Warn < "$FIFO" > "$GOUT" 2>&1 &
PID=$!
exec 3>"$FIFO"
wait_sock "$SOCK" "$PID"

api_sock "$SOCK" PUT machine-config '{"vcpu_count":1,"mem_size_mib":256}'
api_sock "$SOCK" PUT boot-source '{"kernel_image_path":"/work/guest-deltabox-Image","boot_args":"console=ttyS0 root=/dev/vda ro init=/bin/sh"}'
api_sock "$SOCK" PUT drives/rootfs '{"drive_id":"rootfs","path_on_host":"/dev/vdc","is_root_device":true,"is_read_only":true}'
t_b0=$(now_ms)
api_sock "$SOCK" PUT actions '{"action_type":"InstanceStart"}'
wait_pattern "$GOUT" "can't access tty|^# " "$PID" 60000 || true
printf 'mount -t proc proc /proc; echo "BOOT_""OK"\n' >&3
wait_pattern "$GOUT" '(^|# )BOOT_OK' "$PID" 60000
t_b1=$(now_ms)

# Launch 64 MiB resident Python worker & capture its PID
printf 'python3 -c "import time; b=bytearray(64*1024*1024); [b.__setitem__(i,1) for i in range(0,len(b),4096)]; print(\"HEAP_\"+\"LIVE\", flush=True); time.sleep(3600)" &\n' >&3
printf 'HPID=$!\n' >&3
wait_pattern "$GOUT" '(^|# )HEAP_LIVE' "$PID" 60000
SRC_RSS=$(read_rss_kb "$PID")
echo "FC_FAN_SRC vcpus=1 mem_mib=256 boot_ms=$((t_b1 - t_b0)) src_rss_kb=$SRC_RSS" | tee -a "$OUT_TXT"

t0=$(now_ms)
api_sock "$SOCK" PATCH vm '{"state":"Paused"}'
api_sock "$SOCK" PUT snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$SNAP\",\"mem_file_path\":\"$MF\",\"sync_snapshot_files\":false}"
t1=$(now_ms)
echo "FC_FAN_SNAP vcpus=1 mem_mib=256 snap_ms=$((t1 - t0)) mem_kb=$(du -k "$MF" | awk '{print $1}')" | tee -a "$OUT_TXT"

kill -9 "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
exec 3>&-

# 2. Fan-out N = 1, 2, 4, 8, 16 concurrent 256 MiB CoW MicroVMs
for N in 1 2 4 8 16; do
  PIDS=""
  rm -f /tmp/fc-fan/fan_${N}_*
  t_start=$(now_ms)
  i=1
  while [ "$i" -le "$N" ]; do
    FSOCK="/tmp/fc-fan/fan_${N}_${i}.sock"
    FLOG="/tmp/fc-fan/fan_${N}_${i}.log"
    FOUT="/tmp/fc-fan/fan_${N}_${i}.out"
    FFIFO="/tmp/fc-fan/fan_${N}_${i}.in"
    FDONE="/tmp/fc-fan/fan_${N}_${i}.done"
    FPIDF="/tmp/fc-fan/fan_${N}_${i}.pid"
    mkfifo "$FFIFO"
    (
      set +e
      /work/firecracker --api-sock "$FSOCK" --log-path "$FLOG" --level Warn < "$FFIFO" > "$FOUT" 2>&1 &
      FPID=$!
      echo "$FPID" > "$FPIDF"
      exec 5>"$FFIFO"
      if ! wait_sock "$FSOCK" "$FPID"; then
        echo "FAIL:wait_sock" > "$FDONE"
        exit 1
      fi
      if ! api_sock "$FSOCK" PUT snapshot/load "{\"snapshot_path\":\"$SNAP\",\"mem_backend\":{\"backend_path\":\"$MF\",\"backend_type\":\"File\"},\"resume_vm\":true}" 2>>"$FLOG"; then
        echo "FAIL:snapshot_load" > "$FDONE"
        exit 1
      fi
      ok=0
      for try in 1 2 3 4 5 6; do
        printf 'kill -0 "$HPID" 2>/dev/null && echo "FAN_""READY"\n' >&5
        if wait_pattern "$FOUT" '(^|# )FAN_READY' "$FPID" 10000; then
          ok=1
          break
        fi
      done
      if [ "$ok" -eq 1 ]; then
        echo "OK" > "$FDONE"
        sleep 45
      else
        echo "FAIL:wait_ready" > "$FDONE"
      fi
      exec 5>&-
    ) &
    PIDS="$PIDS $!"
    i=$((i + 1))
  done

  FAILED=0
  i=1
  while [ "$i" -le "$N" ]; do
    FDONE="/tmp/fc-fan/fan_${N}_${i}.done"
    until_ms=$(($(now_ms) + 120000))
    while [ ! -f "$FDONE" ]; do
      if [ "$(now_ms)" -ge "$until_ms" ]; then
        echo "FAIL:parent_timeout" > "$FDONE"
        break
      fi
      usleep 20000
    done
    st=$(cat "$FDONE")
    if [ "$st" != "OK" ]; then
      echo "ERROR: fan-out N=$N vm=$i status=$st" | tee -a "$OUT_TXT"
      echo "--- vm=$i log ---" >&2
      cat "/tmp/fc-fan/fan_${N}_${i}.log" >&2 || true
      echo "--- vm=$i out ---" >&2
      tail -n 20 "/tmp/fc-fan/fan_${N}_${i}.out" >&2 || true
      FAILED=1
    fi
    i=$((i + 1))
  done
  t_all=$(now_ms)

  SUM_RSS=0
  SUM_PSS=0
  i=1
  while [ "$i" -le "$N" ]; do
    VPID=$(cat "/tmp/fc-fan/fan_${N}_${i}.pid" 2>/dev/null || echo "")
    if [ -n "$VPID" ] && kill -0 "$VPID" 2>/dev/null; then
      R=$(read_rss_kb "$VPID")
      P=$(read_pss_kb "$VPID")
      SUM_RSS=$((SUM_RSS + R))
      SUM_PSS=$((SUM_PSS + P))
    fi
    i=$((i + 1))
  done

  if [ "$FAILED" -eq 0 ]; then
    echo "FC_FANOUT n=$N vcpus=1 mem_mib=256 wall_ms=$((t_all - t_start)) sum_rss_kb=$SUM_RSS sum_pss_kb=$SUM_PSS" | tee -a "$OUT_TXT"
  fi

  i=1
  while [ "$i" -le "$N" ]; do
    VPID=$(cat "/tmp/fc-fan/fan_${N}_${i}.pid" 2>/dev/null || true)
    [ -n "$VPID" ] && kill -9 "$VPID" 2>/dev/null || true
    i=$((i + 1))
  done
  for p in $PIDS; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -f /tmp/fc-fan/fan_${N}_*
  if [ "$FAILED" -ne 0 ]; then
    echo "Stopping fan-out sweep after N=$N failure." | tee -a "$OUT_TXT"
    break
  fi
done

rm -f "$SNAP" "$MF"
echo "=== FC-CoW FAN-OUT BENCHMARK COMPLETE ===" | tee -a "$OUT_TXT"
