// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! RISC-V 64-bit KVM vCPU configuration, exit handling, and state serialization.

use std::fmt::Debug;
use std::sync::Arc;

use kvm_bindings::{KVM_MP_STATE_RUNNABLE, KVM_MP_STATE_STOPPED, kvm_mp_state};
use kvm_ioctls::{VcpuExit, VcpuFd};
use serde::{Deserialize, Serialize};

use super::get_fdt_addr;
use super::regs::{
    REG_CORE_A0, REG_CORE_A1, REG_CORE_PC, Riscv64CpuInfo, Riscv64RegisterVec,
    extract_timer_counters, probe_cpu_info, restore_registers, restore_timer_counters,
    save_snapshot_registers, set_one_reg_u64,
};
use crate::arch::EntryPoint;
use crate::arch::riscv64::kvm::OptionalCapabilities;
use crate::cpu_config::templates::CpuConfiguration;
use crate::logger::{IncMetric, METRICS, error, warn};
use crate::vcpu::{VcpuConfig, VcpuError};
use crate::vstate::bus::Bus;
use crate::vstate::memory::{Address, GuestMemoryMmap};
use crate::vstate::vcpu::VcpuEmulation;
use crate::vstate::vm::KvmVm;

/// Errors thrown while interacting with riscv64 vCPU registers or MP state.
#[derive(Debug, PartialEq, Eq, thiserror::Error, displaydoc::Display)]
pub enum VcpuArchError {
    /// Failed to get register {0:#x}: {1}
    GetOneReg(u64, kvm_ioctls::Error),
    /// Failed to set register {0:#x} to value {1}: {2}
    SetOneReg(u64, String, kvm_ioctls::Error),
    /// Failed to retrieve list of registers: {0}
    GetRegList(kvm_ioctls::Error),
    /// Failed to get multiprocessor state: {0}
    GetMp(kvm_ioctls::Error),
    /// Failed to set multiprocessor state: {0}
    SetMp(kvm_ioctls::Error),
}

/// Errors associated with the wrappers over KVM ioctls for riscv64 vCPUs.
#[derive(Debug, PartialEq, Eq, thiserror::Error, displaydoc::Display)]
pub enum KvmVcpuError {
    /// Error configuring the vcpu registers: {0}
    ConfigureRegisters(VcpuArchError),
    /// Error creating vcpu: {0}
    CreateVcpu(kvm_ioctls::Error),
    /// Failed to dump CPU configuration: {0}
    DumpCpuConfig(VcpuArchError),
    /// Error initializing the vcpu: {0}
    Init(kvm_ioctls::Error),
    /// Snapshot hart {0} does not match vCPU {1}
    HartMismatch(u64, u64),
    /// Failed to restore the state of the vcpu: {0}
    RestoreState(VcpuArchError),
    /// Failed to restore guest counters: {0}
    RestoreCounters(VcpuArchError),
    /// Failed to save the state of the vcpu: {0}
    SaveState(VcpuArchError),
}

/// Error type for [`KvmVcpu::configure`].
pub type KvmVcpuConfigureError = KvmVcpuError;

/// What a paused vCPU needs to restore its guest clock.
pub type ClockRestore = Riscv64RegisterVec;

/// What a vCPU reports once its guest clock is restored.
pub type ClockRestored = ();

/// Vcpu peripherals accessible during exit emulation.
#[derive(Default, Debug)]
pub struct Peripherals {
    /// MMIO bus.
    pub mmio_bus: Option<Arc<Bus>>,
}

impl Peripherals {
    /// Runs architecture-specific KVM exit emulation for riscv64.
    pub fn run_arch_emulation(&self, exit: VcpuExit) -> Result<VcpuEmulation, VcpuError> {
        METRICS.vcpu.failures.inc();
        error!("Unexpected exit reason on riscv64 vcpu run: {:?}", exit);
        Err(VcpuError::UnhandledKvmExit(format!("{:?}", exit)))
    }
}

/// Wrapper over KVM vCPU file descriptor for riscv64.
#[derive(Debug)]
pub struct KvmVcpu {
    /// Index of vCPU (also used as RISC-V hart ID).
    pub index: u8,
    /// KVM file descriptor for a vCPU.
    pub fd: VcpuFd,
    /// Vcpu peripherals (MMIO bus).
    pub peripherals: Peripherals,
    // Subsequent snapshots must keep the loaded register set and its original order.
    pinned_reg_ids: Option<Vec<u64>>,
}

/// Per-vCPU state wrapper.
pub type PerVcpuState = VcpuState;

impl KvmVcpu {
    /// Constructs a new KVM vCPU with the given `index` (hart ID).
    pub fn new(index: u8, vm: &KvmVm) -> Result<Self, KvmVcpuError> {
        let kvm_vcpu = vm
            .fd()
            .create_vcpu(index.into())
            .map_err(KvmVcpuError::CreateVcpu)?;

        Ok(Self {
            index,
            fd: kvm_vcpu,
            peripherals: Peripherals::default(),
            pinned_reg_ids: None,
        })
    }

    /// Probes KVM-exposed CPU ISA, MMU, and timer info for FDT generation.
    pub fn probe_cpu_info(&self) -> Result<Riscv64CpuInfo, VcpuArchError> {
        probe_cpu_info(&self.fd)
    }

    /// Configures boot registers for this riscv64 vCPU.
    pub fn configure(
        &mut self,
        guest_mem: &GuestMemoryMmap,
        kernel_load_addr: EntryPoint,
        _vcpu_config: &VcpuConfig,
        _optional_capabilities: &OptionalCapabilities,
    ) -> Result<(), KvmVcpuError> {
        if self.index == 0 {
            let fdt_addr = get_fdt_addr(guest_mem);
            set_one_reg_u64(
                &self.fd,
                REG_CORE_PC,
                kernel_load_addr.entry_addr.raw_value(),
            )
            .map_err(KvmVcpuError::ConfigureRegisters)?;
            set_one_reg_u64(&self.fd, REG_CORE_A0, u64::from(self.index))
                .map_err(KvmVcpuError::ConfigureRegisters)?;
            set_one_reg_u64(&self.fd, REG_CORE_A1, fdt_addr)
                .map_err(KvmVcpuError::ConfigureRegisters)?;
            self.set_mpstate(kvm_mp_state {
                mp_state: KVM_MP_STATE_RUNNABLE,
            })
            .map_err(KvmVcpuError::ConfigureRegisters)?;
        } else {
            self.set_mpstate(kvm_mp_state {
                mp_state: KVM_MP_STATE_STOPPED,
            })
            .map_err(KvmVcpuError::ConfigureRegisters)?;
        }
        Ok(())
    }

    /// Reads the multiprocessor state of this vCPU.
    pub fn get_mpstate(&self) -> Result<kvm_mp_state, VcpuArchError> {
        self.fd.get_mp_state().map_err(VcpuArchError::GetMp)
    }

    /// Sets the multiprocessor state of this vCPU.
    pub fn set_mpstate(&self, mp_state: kvm_mp_state) -> Result<(), VcpuArchError> {
        self.fd.set_mp_state(mp_state).map_err(VcpuArchError::SetMp)
    }

    /// Save the complete KVM internal state (`mp_state` + all `ONE_REG` registers).
    pub fn save_state(&self) -> Result<VcpuState, KvmVcpuError> {
        let mp_state = self.get_mpstate().map_err(KvmVcpuError::SaveState)?;
        let regs = save_snapshot_registers(&self.fd, self.pinned_reg_ids.as_deref())
            .map_err(KvmVcpuError::SaveState)?;
        Ok(VcpuState {
            hart_id: u64::from(self.index),
            mp_state,
            regs,
        })
    }

    /// Restore the complete KVM internal state (`ONE_REG` registers, then `mp_state`).
    pub fn restore_state(&mut self, state: &VcpuState) -> Result<(), KvmVcpuError> {
        if state.hart_id != u64::from(self.index) {
            return Err(KvmVcpuError::HartMismatch(
                state.hart_id,
                u64::from(self.index),
            ));
        }
        restore_registers(&self.fd, &state.regs).map_err(KvmVcpuError::RestoreState)?;
        self.set_mpstate(state.mp_state)
            .map_err(KvmVcpuError::RestoreState)?;
        self.pinned_reg_ids = Some(state.regs.0.iter().map(|reg| reg.id).collect());
        Ok(())
    }

    /// Restore deferred guest clock counter registers right before resuming a paused snapshot.
    pub fn restore_clock(&self, counters: &ClockRestore) -> Result<ClockRestored, KvmVcpuError> {
        restore_timer_counters(&self.fd, counters).map_err(KvmVcpuError::RestoreCounters)?;
        Ok(())
    }

    /// Dumps CPU configuration.
    pub fn dump_cpu_config(&self) -> Result<CpuConfiguration, KvmVcpuError> {
        warn!("dump_cpu_config on riscv64 returning default CpuConfiguration");
        Ok(CpuConfiguration {})
    }
}

/// Structure holding VCPU state for riscv64 snapshot/restore.
#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
pub struct VcpuState {
    /// Hart ID of this vCPU.
    pub hart_id: u64,
    /// Multiprocessor state (`RUNNABLE` / `STOPPED`).
    pub mp_state: kvm_mp_state,
    /// Saved RISC-V `ONE_REG` register values.
    pub regs: Riscv64RegisterVec,
}

impl VcpuState {
    /// Returns counter/timer registers (`REG_TIMER_TIME`) for deferred clock restore.
    pub fn counters(&self) -> ClockRestore {
        extract_timer_counters(&self.regs)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::arch::riscv64::regs::get_one_reg_u64;
    use crate::vstate::memory::{Bytes, GuestAddress};
    use crate::vstate::vcpu::Vcpu;
    use crate::vstate::vcpu::tests::setup_vcpu;

    pub(crate) const MMIO_LOAD_SIZE: u64 = 4;

    /// Load one byte just outside RAM, increment a marker, then exit on an MMIO store.
    pub(crate) fn setup_mmio_load_vcpu() -> (KvmVm, Vcpu) {
        let (vm, vcpu) = setup_vcpu(0x4000);
        let entry = GuestAddress(0x1000);
        let code = [
            0x0000_42b7u32, // lui t0, 4
            0x0002_c503,    // lbu a0, 0(t0)
            0x0015_8593,    // addi a1, a1, 1
            0x00a2_8023,    // sb a0, 0(t0)
        ];
        vm.guest_memory()
            .write_slice(code.map(u32::to_le_bytes).as_flattened(), entry)
            .unwrap();
        let fd = &vcpu.kvm_vcpu.fd;
        set_one_reg_u64(fd, REG_CORE_PC, entry.0).unwrap();
        set_one_reg_u64(fd, REG_CORE_A0, 0xa5).unwrap();
        set_one_reg_u64(fd, REG_CORE_A1, 0).unwrap();
        (vm, vcpu)
    }

    /// Return the loaded byte, progress marker and program counter.
    pub(crate) fn read_mmio_load_regs(vcpu: &Vcpu) -> (u64, u64, u64) {
        let [loaded, marker, pc] = [REG_CORE_A0, REG_CORE_A1, REG_CORE_PC]
            .map(|id| get_one_reg_u64(&vcpu.kvm_vcpu.fd, id).unwrap());
        (loaded, marker, pc)
    }

    #[test]
    fn test_restore_rejects_a_different_hart() {
        let (_vm, mut vcpu) = setup_vcpu(0x4000);
        let mut state = vcpu.kvm_vcpu.save_state().unwrap();
        state.hart_id = 1;
        assert_eq!(
            vcpu.kvm_vcpu.restore_state(&state),
            Err(KvmVcpuError::HartMismatch(1, 0))
        );
    }

    #[test]
    fn test_restored_registers_keep_ids_but_read_live_values() {
        let (_source_vm, source) = setup_vcpu(0x4000);
        let mut state = source.kvm_vcpu.save_state().unwrap();
        state.regs.0.retain(|reg| reg.id != REG_CORE_A0);
        state.regs.0.reverse();

        let (_vm, mut vcpu) = setup_vcpu(0x4000);
        vcpu.kvm_vcpu.restore_state(&state).unwrap();
        for value in [42u64, 123] {
            set_one_reg_u64(&vcpu.kvm_vcpu.fd, REG_CORE_A1, value).unwrap();
            let saved = vcpu.kvm_vcpu.save_state().unwrap();
            assert!(
                saved
                    .regs
                    .0
                    .iter()
                    .map(|r| r.id)
                    .eq(state.regs.0.iter().map(|r| r.id))
            );
            let a1 = saved.regs.0.iter().find(|r| r.id == REG_CORE_A1).unwrap();
            assert_eq!(a1.value, value.to_le_bytes());
        }
    }
}
