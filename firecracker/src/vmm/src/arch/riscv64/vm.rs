// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! RISC-V 64-bit KVM VM wrapper managing AIA irqchip and VM state.

use std::sync::{Mutex, OnceLock};

use serde::{Deserialize, Serialize};

use crate::VmmError;
use crate::arch::riscv64::aia::regs::AiaState;
use crate::arch::riscv64::aia::{AiaDevice, AiaError, create_aia};
use crate::arch::riscv64::regs::Riscv64RegisterVec;
use crate::arch::riscv64::vcpu::VcpuState;
use crate::snapshot::Persist;
use crate::vstate::kvm::Kvm;
use crate::vstate::memory::{GuestMemoryExtension, GuestMemoryState};
use crate::vstate::resources::{ResourceAllocator, ResourceAllocatorState};
use crate::vstate::vm::{VmCommon, VmError};

/// Structure representing the current configuration and state of a riscv64 KVM VM.
#[derive(Debug)]
pub struct KvmVm {
    /// Architecture-independent KVM VM fields.
    pub common: VmCommon,
    /// In-kernel RISC-V AIA interrupt controller handle.
    irqchip_handle: OnceLock<AiaDevice>,
    /// Deferred guest clock counters for snapshot restore.
    deferred_counters: Mutex<Option<Riscv64RegisterVec>>,
}

/// Error type for [`KvmVm`] methods on riscv64.
#[derive(Debug, thiserror::Error, displaydoc::Display)]
pub enum KvmVmError {
    /// Failed to create RISC-V AIA irqchip: {0}
    VmCreateAia(AiaError),
    /// Failed to save RISC-V AIA state: {0}
    SaveAia(AiaError),
    /// Failed to restore RISC-V AIA state: {0}
    RestoreAia(AiaError),
    /// Failed to restore resource allocator: {0}
    ResourceAllocator(#[from] vm_allocator::Error),
}

impl KvmVm {
    /// Create a new `KvmVm` struct for riscv64.
    pub fn new(kvm: Kvm) -> Result<KvmVm, VmError> {
        let common = Self::create_common(kvm)?;
        Ok(KvmVm {
            common,
            irqchip_handle: OnceLock::new(),
            deferred_counters: Mutex::new(None),
        })
    }

    /// Pre-vCPU creation setup.
    pub fn arch_pre_create_vcpus(&self, _: u8) -> Result<(), KvmVmError> {
        Ok(())
    }

    /// Post-vCPU creation setup: initialize in-kernel RISC-V AIA after all vCPUs exist.
    pub fn arch_post_create_vcpus(&self, nr_vcpus: u8) -> Result<(), KvmVmError> {
        self.setup_irqchip(nr_vcpus)
    }

    /// Creates and initializes the RISC-V AIA irqchip (APLIC + IMSIC).
    pub fn setup_irqchip(&self, vcpu_count: u8) -> Result<(), KvmVmError> {
        let aia = create_aia(self.fd(), u64::from(vcpu_count)).map_err(KvmVmError::VmCreateAia)?;
        self.irqchip_handle
            .set(aia)
            .expect("AIA irqchip already set");
        Ok(())
    }

    /// Gets a reference to the AIA irqchip of the VM.
    pub fn get_irqchip(&self) -> &AiaDevice {
        self.irqchip_handle.get().expect("AIA irqchip not set")
    }

    /// Saves and returns the KVM VM state.
    pub fn save_state(&self) -> Result<VmState, KvmVmError> {
        Ok(VmState {
            memory: self.common.guest_memory.describe(),
            aia: self
                .get_irqchip()
                .save_device()
                .map_err(KvmVmError::SaveAia)?,
            resource_allocator: self.resource_allocator().save(),
        })
    }

    /// Restores the KVM VM state.
    pub fn restore_state(&self, state: &VmState) -> Result<(), KvmVmError> {
        self.get_irqchip()
            .restore_device(&state.aia)
            .map_err(KvmVmError::RestoreAia)?;
        *self.resource_allocator() = ResourceAllocator::restore((), &state.resource_allocator)?;
        Ok(())
    }

    pub(crate) fn defer_clock_restore(&self, _: &VmState, vcpu_states: &[VcpuState]) {
        if let Some(vcpu0) = vcpu_states.first() {
            *self.deferred_counters.lock().expect("Poisoned lock") = Some(vcpu0.counters());
        }
    }

    pub(crate) fn write_deferred_clocks_to_kvm(&self) -> Result<(), VmmError> {
        let mut deferred = self.deferred_counters.lock().expect("Poisoned lock");
        let Some(counters) = deferred.as_ref() else {
            return Ok(());
        };
        self.vcpus_handles()
            .first_mut()
            .ok_or(VmmError::VcpuMessage)?
            .restore_clock(counters.clone())?;
        *deferred = None;
        Ok(())
    }

    pub(crate) fn copy_deferred_clocks_to_snapshot(
        &self,
        _: &mut VmState,
        vcpu_states: &mut [VcpuState],
    ) {
        let deferred = self.deferred_counters.lock().expect("Poisoned lock");
        let Some(saved_counters) = deferred.as_ref() else {
            return;
        };
        for vcpu_state in vcpu_states.iter_mut() {
            for saved in &saved_counters.0 {
                if let Some(existing) = vcpu_state.regs.0.iter_mut().find(|r| r.id == saved.id) {
                    existing.value.clone_from(&saved.value);
                }
            }
        }
    }
}

/// Structure holding riscv64 VM state for snapshot/restore.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct VmState {
    /// Guest memory state.
    pub memory: GuestMemoryState,
    /// RISC-V AIA state.
    pub aia: AiaState,
    /// Resource allocator state.
    pub resource_allocator: ResourceAllocatorState,
}

/// Synchronized handle for pulsing a RISC-V APLIC wired interrupt line (`level=1` then `level=0`).
///
/// Serializes concurrent callers targeting the same GSI (e.g. multi-queue Virtio block workers or
/// concurrent vring + config interrupts) so a second thread cannot assert `level=1` before the
/// first thread drops the line back to `level=0`, which would otherwise cause Linux 6.12's
/// `kvm_riscv_aia_aplic_inject()` to silently drop the rising edge.
#[derive(Debug)]
pub struct RiscvIrqLine {
    vm_fd: std::os::fd::OwnedFd,
    gsi: u32,
    lock: Mutex<()>,
}

impl RiscvIrqLine {
    /// Clone the KVM VM fd and bind it to the given APLIC GSI for synchronized edge pulsing.
    pub fn new(vm_fd: &kvm_ioctls::VmFd, gsi: u32) -> std::io::Result<Self> {
        use std::os::fd::{AsRawFd, BorrowedFd};
        // SAFETY: `vm_fd` is a valid live KVM VM file descriptor.
        let cloned = unsafe { BorrowedFd::borrow_raw(vm_fd.as_raw_fd()) }.try_clone_to_owned()?;
        Ok(Self {
            vm_fd: cloned,
            gsi,
            lock: Mutex::new(()),
        })
    }

    /// Return the APLIC GSI bound to this IRQ line.
    pub fn gsi(&self) -> u32 {
        self.gsi
    }

    /// Atomically pulse `level=1` followed by `level=0` on the bound APLIC GSI.
    pub fn pulse(&self) -> std::io::Result<()> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        pulse_irq_line(&self.vm_fd, self.gsi)
    }
}

/// Pulses a RISC-V APLIC wired interrupt source (`level=1` then `level=0`) via `KVM_IRQ_LINE`.
///
/// On Linux 6.12 RISC-V KVM, `kvm_arch_set_irq_inatomic()` handles `KVM_IRQ_ROUTING_IRQCHIP`
/// with `level=1` only and never schedules `irqfd_inject()` to drop the line back to `0`.
/// Because `kvm_riscv_aia_aplic_inject()` requires `APLIC_IRQ_STATE_INPUT == 0` to detect
/// rising edges, subsequent `KVM_IRQFD` edge triggers are silently dropped. Pulsing via
/// `KVM_IRQ_LINE` explicitly transitions `0 -> 1 -> 0` and works on unmodified Linux 6.12+ hosts.
pub fn pulse_irq_line(vm_fd: &std::os::fd::OwnedFd, gsi: u32) -> std::io::Result<()> {
    use kvm_bindings::{KVMIO, kvm_irq_level};
    use std::os::fd::AsRawFd;
    use vmm_sys_util::ioctl::ioctl_with_ref;
    use vmm_sys_util::ioctl_iow_nr;

    ioctl_iow_nr!(KVM_IRQ_LINE, KVMIO, 0x61, kvm_irq_level);

    let mut level = kvm_irq_level::default();
    level.__bindgen_anon_1.irq = gsi;
    level.level = 1;
    // SAFETY: `vm_fd` is a valid KVM VM fd and `level` matches `struct kvm_irq_level`.
    let rc = unsafe { ioctl_with_ref(&vm_fd.as_raw_fd(), KVM_IRQ_LINE(), &level) };
    if rc < 0 {
        return Err(std::io::Error::last_os_error());
    }
    level.level = 0;
    // SAFETY: Same valid KVM VM fd and struct.
    let rc = unsafe { ioctl_with_ref(&vm_fd.as_raw_fd(), KVM_IRQ_LINE(), &level) };
    if rc < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::arch::riscv64::layout::GSI_LEGACY_START;
    use crate::vstate::vcpu::tests::setup_vcpu;

    #[test]
    fn test_riscv_irq_line_concurrent_pulses() {
        let (vm, _vcpu) = setup_vcpu(0x4000);
        let irq = Arc::new(RiscvIrqLine::new(vm.fd(), GSI_LEGACY_START).unwrap());
        assert_eq!(irq.gsi(), GSI_LEGACY_START);

        let mut threads = Vec::new();
        for _ in 0..4 {
            let irq = Arc::clone(&irq);
            threads.push(std::thread::spawn(move || {
                for _ in 0..32 {
                    irq.pulse().unwrap();
                }
            }));
        }
        for handle in threads {
            handle.join().unwrap();
        }
    }
}
