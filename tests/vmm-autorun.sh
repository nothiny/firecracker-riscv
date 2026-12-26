#!/bin/sh
set -eu

# A Rust test filter matching zero cases also returns success. Check each filter first.
run_tests() {
  binary="$1"
  shift
  "$binary" --list > /tmp/vmm-test-list
  for filter in "$@"; do
    grep -Fq "$filter" /tmp/vmm-test-list || {
      echo "No test matching $filter in $binary" >&2
      exit 1
    }
  done
  "$binary" --test-threads=1 "$@"
}

run_tests /work/vmm \
  arch::riscv64:: \
  devices::virtio::queue::tests:: \
  devices::virtio::persist::tests:: \
  devices::virtio::block::virtio::persist::tests:: \
  devices::virtio::block::virtio::device::tests::test_prepare_save \
  initrd::tests:: \
  vstate::vcpu::tests:: \
  vmm_config::machine_config::tests:: \
  resources::tests::test_cpu_config_inline \
  resources::tests::test_update_machine_config \
  test_validate_supported_features \
  test_restore_checks_ring_indices \
  test_microvm_state_snapshot

run_tests /work/integration_tests \
  test_disallow_snapshots_without_pausing \
  test_disallow_dump_cpu_config_without_pausing \
  test_paused_load_hides_pause_from_guest \
  test_snapshot_preserves_ram_below_kernel \
  test_snapshot_keeps_restored_vcpu_register_set
