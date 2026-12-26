#!/bin/sh
set -eu

echo "=== Phase 3 Acceptance Test: Native riscv64 Firecracker on RISC-V KVM Host ==="
echo "Host arch: $(uname -m), kernel: $(uname -r), CPUs: $(nproc)"
ls -la /dev/kvm

echo "=== [1/4] Checking ./firecracker --version ==="
/work/firecracker --version

echo "=== [2/4] Starting ./firecracker --api-sock /tmp/firecracker.socket ==="
rm -f /tmp/firecracker.socket /tmp/fc.log /tmp/phase3.in
mkfifo /tmp/phase3.in
/work/firecracker --api-sock /tmp/firecracker.socket </tmp/phase3.in >/tmp/fc.log 2>&1 &
FC_PID=$!
exec 3>/tmp/phase3.in
trap 'cat /tmp/fc.log; kill "$FC_PID" 2>/dev/null || true' EXIT

# Wait for Unix API socket to appear
i=0
while [ ! -S /tmp/firecracker.socket ] && [ "$i" -lt 20 ]; do
  if ! kill -0 "$FC_PID" 2>/dev/null; then
    echo "FAIL: firecracker exited prematurely! Log:"
    exit 1
  fi
  sleep 1
  i=$((i + 1))
done

if [ ! -S /tmp/firecracker.socket ]; then
  echo "FAIL: /tmp/firecracker.socket not created within 20s"
  exit 1
fi
echo "API socket ready: $(ls -la /tmp/firecracker.socket)"

echo "=== [3/4] Querying & configuring Firecracker REST API via curl --unix-socket ==="
echo "--- GET / ---"
ROOT_RESP=$(curl -sS --unix-socket /tmp/firecracker.socket http://localhost/)
echo "$ROOT_RESP"
echo "$ROOT_RESP" | grep -q '"state":"Not started"'

echo "--- GET /version ---"
VER_RESP=$(curl -sS --unix-socket /tmp/firecracker.socket http://localhost/version)
echo "$VER_RESP"
echo "$VER_RESP" | grep -q '"firecracker_version"'

echo "--- PUT /machine-config (1 vCPU, 128 MiB) ---"
HTTP_MC=$(curl -sS -o /tmp/mc_err.txt -w "%{http_code}" \
  --unix-socket /tmp/firecracker.socket \
  -X PUT "http://localhost/machine-config" \
  -H "Accept: application/json" \
  -H "Content-Type: application/json" \
  -d '{"vcpu_count":1,"mem_size_mib":128}')
echo "HTTP $HTTP_MC $(cat /tmp/mc_err.txt)"
[ "$HTTP_MC" = "204" ]

echo "--- PUT /boot-source (guest-Image) ---"
HTTP_BS=$(curl -sS -o /tmp/bs_err.txt -w "%{http_code}" \
  --unix-socket /tmp/firecracker.socket \
  -X PUT "http://localhost/boot-source" \
  -H "Accept: application/json" \
  -H "Content-Type: application/json" \
  -d '{"kernel_image_path":"/work/guest-Image","boot_args":"console=ttyS0 reboot=k panic=1"}')
echo "HTTP $HTTP_BS $(cat /tmp/bs_err.txt)"
[ "$HTTP_BS" = "204" ]

echo "--- GET /vm/config ---"
CFG_RESP=$(curl -sS --unix-socket /tmp/firecracker.socket http://localhost/vm/config)
echo "$CFG_RESP"
echo "$CFG_RESP" | grep -q '"vcpu_count":1'
echo "$CFG_RESP" | grep -q '"mem_size_mib":128'
echo "$CFG_RESP" | grep -q '"/work/guest-Image"'

echo "=== [4/4] Checking seccomp on all Firecracker threads ==="
# num_queues explicitly requests a dedicated block worker. The VMM only
# installs its filter after InstanceStart, before serving guest events.
curl -fsS --unix-socket /tmp/firecracker.socket -X PUT http://localhost/drives/rootfs \
  -H 'Content-Type: application/json' \
  -d '{"drive_id":"rootfs","path_on_host":"/work/guest-rootfs.ext4","is_root_device":true,"is_read_only":true,"num_queues":1}'
curl -fsS --unix-socket /tmp/firecracker.socket -X PUT http://localhost/actions \
  -H 'Content-Type: application/json' -d '{"action_type":"InstanceStart"}'

i=0
while ! grep -q "RISC-V MicroVM Guest booted" /tmp/fc.log; do
  if ! kill -0 "$FC_PID" 2>/dev/null || [ "$i" -ge 60 ]; then
    echo "FAIL: Guest did not boot with seccomp enabled"
    exit 1
  fi
  sleep 1
  i=$((i + 1))
done

: > /tmp/phase3-threads
for task in /proc/"$FC_PID"/task/*; do
  name=$(cat "$task/comm")
  echo "Checking seccomp on $name"
  grep -Eq '^Seccomp:[[:space:]]+2$' "$task/status"
  grep -Eq '^NoNewPrivs:[[:space:]]+1$' "$task/status"
  echo "$name" >> /tmp/phase3-threads
done
for name in firecracker fc_api 'fc_vcpu 0' fc_q0_rootfs; do
  grep -Fxq "$name" /tmp/phase3-threads
done
printf 'poweroff -f\n' >&3
wait "$FC_PID"
exec 3>&-
trap - EXIT
echo "=== PHASE 3 PASS: Firecracker REST API and thread seccomp mode verified! ==="
