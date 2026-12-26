#!/bin/sh
set -eu
ulimit -c 0
for role in vmm api vcpu blk_worker; do
  /work/probe "/work/$role.bpf"
done
