#![allow(missing_docs)]
// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! RISC-V KVM `ONE_REG` definitions, register probing, and full snapshot save/restore helpers.

use std::mem::offset_of;

use kvm_bindings::{
    KVM_REG_RISCV, KVM_REG_RISCV_CONFIG, KVM_REG_RISCV_CORE, KVM_REG_RISCV_CSR, KVM_REG_RISCV_FP_D,
    KVM_REG_RISCV_FP_F, KVM_REG_RISCV_ISA_EXT, KVM_REG_RISCV_SBI_EXT, KVM_REG_RISCV_SBI_STATE,
    KVM_REG_RISCV_TIMER, KVM_REG_RISCV_TYPE_MASK, KVM_REG_RISCV_VECTOR, KVM_REG_SIZE_MASK,
    KVM_REG_SIZE_SHIFT, KVM_REG_SIZE_U64, RegList, kvm_riscv_config, kvm_riscv_core,
    kvm_riscv_timer, user_regs_struct,
};
use kvm_ioctls::VcpuFd;
use serde::{Deserialize, Serialize};

use crate::arch::riscv64::vcpu::VcpuArchError;

const fn reg_size_u64() -> u64 {
    KVM_REG_RISCV.cast_unsigned() | KVM_REG_SIZE_U64
}

/// Returns the byte width encoded in a KVM `ONE_REG` identifier.
pub const fn reg_size_bytes(reg_id: u64) -> usize {
    let shift = ((reg_id & KVM_REG_SIZE_MASK) >> KVM_REG_SIZE_SHIFT) as u32;
    1usize << shift
}

/// Helper for `KVM_REG_RISCV_CORE` register IDs.
pub const fn core_reg_id(byte_offset: usize) -> u64 {
    reg_size_u64() | (KVM_REG_RISCV_CORE as u64) | ((byte_offset / size_of::<u64>()) as u64)
}

/// Helper for `KVM_REG_RISCV_CONFIG` register IDs.
pub const fn config_reg_id(byte_offset: usize) -> u64 {
    reg_size_u64() | (KVM_REG_RISCV_CONFIG as u64) | ((byte_offset / size_of::<u64>()) as u64)
}

/// Helper for `KVM_REG_RISCV_TIMER` register IDs.
pub const fn timer_reg_id(byte_offset: usize) -> u64 {
    reg_size_u64() | (KVM_REG_RISCV_TIMER as u64) | ((byte_offset / size_of::<u64>()) as u64)
}

/// Helper for `KVM_REG_RISCV_ISA_EXT` single extension register IDs.
pub const fn isa_ext_single_reg_id(ext_id: u64) -> u64 {
    reg_size_u64() | (KVM_REG_RISCV_ISA_EXT as u64) | ext_id
}

pub const REG_CORE_PC: u64 =
    core_reg_id(offset_of!(kvm_riscv_core, regs) + offset_of!(user_regs_struct, pc));
pub const REG_CORE_A0: u64 =
    core_reg_id(offset_of!(kvm_riscv_core, regs) + offset_of!(user_regs_struct, a0));
pub const REG_CORE_A1: u64 =
    core_reg_id(offset_of!(kvm_riscv_core, regs) + offset_of!(user_regs_struct, a1));

pub const REG_CONFIG_ISA: u64 = config_reg_id(offset_of!(kvm_riscv_config, isa));
pub const REG_CONFIG_ZICBOM_BLOCK_SIZE: u64 =
    config_reg_id(offset_of!(kvm_riscv_config, zicbom_block_size));
pub const REG_CONFIG_ZICBOZ_BLOCK_SIZE: u64 =
    config_reg_id(offset_of!(kvm_riscv_config, zicboz_block_size));
pub const REG_CONFIG_SATP_MODE: u64 = config_reg_id(offset_of!(kvm_riscv_config, satp_mode));

pub const REG_TIMER_FREQ: u64 = timer_reg_id(offset_of!(kvm_riscv_timer, frequency));
pub const REG_TIMER_TIME: u64 = timer_reg_id(offset_of!(kvm_riscv_timer, time));
pub const REG_TIMER_COMPARE: u64 = timer_reg_id(offset_of!(kvm_riscv_timer, compare));
pub const REG_TIMER_STATE: u64 = timer_reg_id(offset_of!(kvm_riscv_timer, state));

/// `KVM_RISCV_ISA_EXT_SSTC` single-extension register ID.
const ISA_EXT_SSTC: u64 = 8;

/// Mapping of `KVM_RISCV_ISA_EXT_*` IDs to Device Tree ISA extension names.
const ISA_EXT_TABLE: &[(u64, &str)] = &[
    (7, "svpbmt"),
    (8, "sstc"),
    (9, "svinval"),
    (10, "zihintpause"),
    (11, "zicbom"),
    (12, "zicboz"),
    (13, "zbb"),
    (14, "ssaia"),
    (16, "svnapot"),
    (17, "zba"),
    (18, "zbs"),
    (19, "zicntr"),
    (20, "zicsr"),
    (21, "zifencei"),
    (22, "zihpm"),
    (23, "smstateen"),
    (24, "zicond"),
    (25, "zbc"),
    (54, "sscofpmf"),
    (56, "zca"),
    (57, "zcb"),
    (58, "zcd"),
    (61, "zawrs"),
];

/// Serializable RISC-V register (id, raw little-endian bytes).
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Riscv64Register {
    /// KVM `ONE_REG` identifier.
    pub id: u64,
    /// Little-endian register value bytes.
    pub value: Vec<u8>,
}

/// Collection of RISC-V registers saved in a snapshot.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Riscv64RegisterVec(pub Vec<Riscv64Register>);

/// Probed vCPU ISA and platform properties for FDT generation.
#[derive(Debug, Clone)]
pub struct Riscv64CpuInfo {
    pub timer_freq: u32,
    pub mmu_type: &'static str,
    pub isa_string: String,
    pub isa_extensions: Vec<String>,
    pub cbom_block_size: Option<u32>,
    pub cboz_block_size: Option<u32>,
}

/// Read a single 64-bit register via `KVM_GET_ONE_REG`.
pub fn get_one_reg_u64(vcpu: &VcpuFd, id: u64) -> Result<u64, VcpuArchError> {
    let mut buf = [0u8; 8];
    vcpu.get_one_reg(id, &mut buf)
        .map_err(|e| VcpuArchError::GetOneReg(id, e))?;
    Ok(u64::from_le_bytes(buf))
}

/// Write a single 64-bit register via `KVM_SET_ONE_REG`.
pub fn set_one_reg_u64(vcpu: &VcpuFd, id: u64, val: u64) -> Result<(), VcpuArchError> {
    vcpu.set_one_reg(id, &val.to_le_bytes())
        .map(|_| ())
        .map_err(|e| VcpuArchError::SetOneReg(id, format!("{val:#x}"), e))
}

/// Enumerate all KVM `ONE_REG` register IDs supported by this vCPU.
pub fn get_reg_list(vcpu: &VcpuFd) -> Result<Vec<u64>, VcpuArchError> {
    let mut reg_list = RegList::new(0)
        .map_err(|_| VcpuArchError::GetRegList(kvm_ioctls::Error::new(libc::ENOMEM)))?;

    match vcpu.get_reg_list(&mut reg_list) {
        Ok(()) => {}
        Err(err) if err.errno() == libc::E2BIG => {
            let needed = usize::try_from(reg_list.as_fam_struct_ref().n).map_err(|_| VcpuArchError::GetRegList(kvm_ioctls::Error::new(libc::ENOMEM)))?;
            reg_list = RegList::new(needed)
                .map_err(|_| VcpuArchError::GetRegList(kvm_ioctls::Error::new(libc::ENOMEM)))?;
            vcpu.get_reg_list(&mut reg_list)
                .map_err(VcpuArchError::GetRegList)?;
        }
        Err(err) => return Err(VcpuArchError::GetRegList(err)),
    }

    Ok(reg_list.as_slice().to_vec())
}

/// Save all KVM `ONE_REG` registers for a RISC-V vCPU.
pub fn save_registers(vcpu: &VcpuFd) -> Result<Riscv64RegisterVec, VcpuArchError> {
    save_snapshot_registers(vcpu, None)
}

/// Read live values in the restored snapshot's order, or enumerate KVM on a fresh boot.
pub(super) fn save_snapshot_registers(
    vcpu: &VcpuFd,
    pinned_ids: Option<&[u64]>,
) -> Result<Riscv64RegisterVec, VcpuArchError> {
    let host_ids;
    let ids = match pinned_ids {
        Some(ids) => ids,
        None => {
            host_ids = get_reg_list(vcpu)?;
            &host_ids
        }
    };
    let mut regs = Vec::with_capacity(ids.len());

    for &id in ids {
        let size = reg_size_bytes(id);
        let mut buf = vec![0u8; size];
        match vcpu.get_one_reg(id, &mut buf) {
            Ok(_) => regs.push(Riscv64Register { id, value: buf }),
            Err(err) if pinned_ids.is_none() && err.errno() == libc::ENOENT => {
                // Discovery can report inactive registers. Never drop a pinned register.
            }
            Err(err) => return Err(VcpuArchError::GetOneReg(id, err)),
        }
    }

    Ok(Riscv64RegisterVec(regs))
}

fn reg_type(id: u64) -> u32 {
    u32::try_from(id & u64::from(KVM_REG_RISCV_TYPE_MASK)).expect("masked to u32")
}

/// Restoration priority key for RISC-V KVM `ONE_REG` registers:
/// 0..=2: CONFIG / ISA_EXT / SBI_EXT (must be configured before architectural state & first run)
/// 3: CORE / CSR (General + AIA + Smstateen) / FP_F / FP_D / VECTOR / SBI_STATE
/// 4: TIMER_FREQ -> 5: TIMER_TIME -> 6: TIMER_STATE -> 7: TIMER_COMPARE
///
/// Note on TIMER ordering: in Linux 6.12 `arch/riscv/kvm/vcpu_timer.c`, writing
/// `KVM_REG_RISCV_TIMER_REG(state) = ON` passes `reg_val` (1) to `timer_next_event`,
/// overwriting `t->next_cycles`. Writing `REG_TIMER_COMPARE` strictly AFTER `REG_TIMER_STATE`
/// restores the true `next_cycles` / `vstimecmp` deadline cleanly.
fn restore_priority(id: u64) -> (u8, u64) {
    match reg_type(id) {
        KVM_REG_RISCV_CONFIG => (0, id),
        KVM_REG_RISCV_ISA_EXT => (1, id),
        KVM_REG_RISCV_SBI_EXT => (2, id),
        KVM_REG_RISCV_CORE
        | KVM_REG_RISCV_CSR
        | KVM_REG_RISCV_FP_F
        | KVM_REG_RISCV_FP_D
        | KVM_REG_RISCV_VECTOR
        | KVM_REG_RISCV_SBI_STATE => (3, id),
        KVM_REG_RISCV_TIMER => {
            let sub = match id {
                REG_TIMER_FREQ => 4,
                REG_TIMER_TIME => 5,
                REG_TIMER_STATE => 6,
                REG_TIMER_COMPARE => 7,
                _ => 8,
            };
            (sub, id)
        }
        _ => (9, id),
    }
}

fn is_config_like(id: u64) -> bool {
    matches!(
        reg_type(id),
        KVM_REG_RISCV_CONFIG | KVM_REG_RISCV_ISA_EXT | KVM_REG_RISCV_SBI_EXT
    )
}

/// Restore all saved KVM `ONE_REG` registers onto a newly created RISC-V vCPU.
pub fn restore_registers(vcpu: &VcpuFd, regs: &Riscv64RegisterVec) -> Result<(), VcpuArchError> {
    let mut ordered: Vec<&Riscv64Register> = regs.0.iter().collect();
    ordered.sort_by_key(|r| restore_priority(r.id));

    for reg in ordered {
        // On Linux 6.12 `vcpu_timer.c`, `KVM_SET_ONE_REG(REG_TIMER_STATE, OFF)` calls
        // `kvm_riscv_vcpu_timer_cancel()`, which returns `-EINVAL` when `t->next_set` is
        // already false (the initial state of every freshly created vCPU). Skip redundant
        // OFF writes if the live state is already OFF.
        if reg.id == REG_TIMER_STATE && reg.value.len() == 8 {
            let state_val = u64::from_le_bytes(reg.value.as_slice().try_into().unwrap());
            if state_val == 0 {
                if let Ok(0) = get_one_reg_u64(vcpu, REG_TIMER_STATE) {
                    continue;
                }
            } else if get_one_reg_u64(vcpu, isa_ext_single_reg_id(ISA_EXT_SSTC)).unwrap_or(0) == 0 {
                crate::logger::warn!(
                    "Restoring active RISC-V KVM timer on a host without Sstc;                      Linux 6.12 vcpu_timer.c may fire the host hrtimer prematurely"
                );
            }
        }
        match vcpu.set_one_reg(reg.id, &reg.value) {
            Ok(_) => {}
            Err(err) if is_config_like(reg.id) => {
                // For fixed/immutable config or extension bits on identical hardware,
                // accept if the live vCPU already has the exact saved value.
                let mut current = vec![0u8; reg.value.len()];
                if vcpu.get_one_reg(reg.id, &mut current).is_ok() && current == reg.value {
                    continue;
                }
                return Err(VcpuArchError::SetOneReg(
                    reg.id,
                    format!("{:02x?}", reg.value),
                    err,
                ));
            }
            Err(err) => {
                return Err(VcpuArchError::SetOneReg(
                    reg.id,
                    format!("{:02x?}", reg.value),
                    err,
                ));
            }
        }
    }

    Ok(())
}

/// Extract VM-wide guest clock counter (`REG_TIMER_TIME`) for deferred clock restore.
pub fn extract_timer_counters(regs: &Riscv64RegisterVec) -> Riscv64RegisterVec {
    let counters = regs
        .0
        .iter()
        .filter(|r| r.id == REG_TIMER_TIME)
        .cloned()
        .collect();
    Riscv64RegisterVec(counters)
}

/// Restore deferred guest clock counter(s) onto a vCPU right before resuming.
pub fn restore_timer_counters(
    vcpu: &VcpuFd,
    counters: &Riscv64RegisterVec,
) -> Result<(), VcpuArchError> {
    for reg in &counters.0 {
        vcpu.set_one_reg(reg.id, &reg.value)
            .map_err(|e| VcpuArchError::SetOneReg(reg.id, format!("{:02x?}", reg.value), e))?;
    }
    Ok(())
}

fn satp_mode_to_mmu_type(satp_mode: Option<u64>) -> &'static str {
    match satp_mode {
        Some(8) => "riscv,sv39",
        Some(9) => "riscv,sv48",
        Some(10) => "riscv,sv57",
        other => {
            crate::logger::warn!(
                "Unknown or unavailable RISC-V satp_mode {:?}, falling back conservatively to riscv,sv39",
                other
            );
            "riscv,sv39"
        }
    }
}

/// Probe ISA string, extensions, MMU type, timer frequency, and cache block sizes from KVM.
pub fn probe_cpu_info(vcpu: &VcpuFd) -> Result<Riscv64CpuInfo, VcpuArchError> {
    let timer_freq = u32::try_from(get_one_reg_u64(vcpu, REG_TIMER_FREQ)?).unwrap_or(u32::MAX);
    let mmu_type = satp_mode_to_mmu_type(get_one_reg_u64(vcpu, REG_CONFIG_SATP_MODE).ok());

    let base_isa = get_one_reg_u64(vcpu, REG_CONFIG_ISA)?;
    let mut isa_string = String::from("rv64");
    let mut isa_extensions = Vec::new();
    for ch in ['i', 'm', 'a', 'f', 'd', 'c', 'h'] {
        let bit = (ch as u8 - b'a') as u64;
        if (base_isa & (1u64 << bit)) != 0 {
            isa_string.push(ch);
            isa_extensions.push(ch.to_string());
        }
    }

    for &(ext_id, ext_name) in ISA_EXT_TABLE {
        if let Ok(val) = get_one_reg_u64(vcpu, isa_ext_single_reg_id(ext_id))
            && val != 0
        {
            isa_string.push('_');
            isa_string.push_str(ext_name);
            isa_extensions.push(ext_name.to_string());
        }
    }

    let cbom_block_size = get_one_reg_u64(vcpu, REG_CONFIG_ZICBOM_BLOCK_SIZE)
        .ok()
        .filter(|&v| v > 0)
        .and_then(|v| u32::try_from(v).ok());
    let cboz_block_size = get_one_reg_u64(vcpu, REG_CONFIG_ZICBOZ_BLOCK_SIZE)
        .ok()
        .filter(|&v| v > 0)
        .and_then(|v| u32::try_from(v).ok());

    Ok(Riscv64CpuInfo {
        timer_freq,
        mmu_type,
        isa_string,
        isa_extensions,
        cbom_block_size,
        cboz_block_size,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_timer_restore_order() {
        // Linux 6.12 can overwrite the deadline when enabling the timer.
        let mut ids = [
            REG_TIMER_COMPARE,
            REG_TIMER_STATE,
            REG_TIMER_TIME,
            REG_TIMER_FREQ,
        ];
        ids.sort_by_key(|&id| restore_priority(id));
        assert_eq!(
            ids,
            [
                REG_TIMER_FREQ,
                REG_TIMER_TIME,
                REG_TIMER_STATE,
                REG_TIMER_COMPARE,
            ]
        );
    }

    #[test]
    fn test_satp_mode_to_mmu_type() {
        assert_eq!(satp_mode_to_mmu_type(Some(8)), "riscv,sv39");
        assert_eq!(satp_mode_to_mmu_type(Some(9)), "riscv,sv48");
        assert_eq!(satp_mode_to_mmu_type(Some(10)), "riscv,sv57");
        assert_eq!(satp_mode_to_mmu_type(None), "riscv,sv39");
        assert_eq!(satp_mode_to_mmu_type(Some(99)), "riscv,sv39");
    }
}
