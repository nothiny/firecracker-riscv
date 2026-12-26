// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! In-kernel KVM RISC-V AIA (Advanced Interrupt Architecture: APLIC + IMSIC) management.

pub mod regs;

use kvm_bindings::{
    KVM_DEV_RISCV_AIA_ADDR_APLIC, KVM_DEV_RISCV_AIA_CONFIG_HART_BITS, KVM_DEV_RISCV_AIA_CONFIG_IDS,
    KVM_DEV_RISCV_AIA_CONFIG_MODE, KVM_DEV_RISCV_AIA_CONFIG_SRCS, KVM_DEV_RISCV_AIA_CTRL_INIT,
    KVM_DEV_RISCV_AIA_GRP_ADDR, KVM_DEV_RISCV_AIA_GRP_APLIC, KVM_DEV_RISCV_AIA_GRP_CONFIG,
    KVM_DEV_RISCV_AIA_GRP_CTRL, KVM_DEV_RISCV_AIA_GRP_IMSIC, KVM_DEV_RISCV_AIA_MODE_AUTO,
    KVM_DEV_RISCV_AIA_MODE_EMUL, kvm_create_device, kvm_device_attr,
    kvm_device_type_KVM_DEV_TYPE_RISCV_AIA,
};
use kvm_ioctls::{DeviceFd, VmFd};

use crate::arch::riscv64::aia::regs::{
    APLIC_DOMAINCFG, APLIC_GENMSI, APLIC_SETIE_BASE, APLIC_SETIP_BASE, APLIC_SOURCECFG_BASE,
    APLIC_TARGET_BASE, AiaAplicReg, AiaImsicReg, AiaState, IMSIC_EIDELIVERY, IMSIC_EIE0,
    IMSIC_EIP0, IMSIC_EITHRESHOLD, imsic_mkattr,
};
use crate::arch::riscv64::layout::{
    APLIC_MEM_SIZE, APLIC_MEM_START, GSI_LEGACY_NUM, IMSIC_FILE_SIZE, IMSIC_MEM_START,
};

/// Errors thrown while configuring or saving/restoring the RISC-V AIA device.
#[derive(Debug, PartialEq, Eq, thiserror::Error, displaydoc::Display)]
pub enum AiaError {
    /// Error while creating KVM AIA device: {0}
    CreateAia(kvm_ioctls::Error),
    /// Error while setting KVM AIA device attribute: {0}
    SetDeviceAttribute(kvm_ioctls::Error),
    /// Error while getting KVM AIA device attribute: {0}
    GetDeviceAttribute(kvm_ioctls::Error),
}

/// Handle to the in-kernel KVM RISC-V AIA interrupt controller.
#[derive(Debug)]
pub struct AiaDevice {
    fd: DeviceFd,
    vcpu_count: u64,
    num_ids: u32,
    num_srcs: u32,
    hart_bits: u32,
    aplic_addr: u64,
    aplic_size: u64,
    imsic_addr: u64,
    imsic_size: u64,
}

impl AiaDevice {
    /// Returns the underlying KVM device file descriptor.
    pub fn device_fd(&self) -> &DeviceFd {
        &self.fd
    }

    /// Returns number of vCPUs wired into this AIA.
    pub fn vcpu_count(&self) -> u64 {
        self.vcpu_count
    }

    /// Returns number of IMSIC interrupt identities per hart.
    pub fn num_ids(&self) -> u32 {
        self.num_ids
    }

    /// Returns number of APLIC wired interrupt sources.
    pub fn num_srcs(&self) -> u32 {
        self.num_srcs
    }

    /// Returns `hart-index-bits` configured in KVM AIA.
    pub fn hart_bits(&self) -> u32 {
        self.hart_bits
    }

    /// Returns APLIC (base_addr, size).
    pub fn aplic_region(&self) -> (u64, u64) {
        (self.aplic_addr, self.aplic_size)
    }

    /// Returns IMSIC (base_addr, total_size).
    pub fn imsic_region(&self) -> (u64, u64) {
        (self.imsic_addr, self.imsic_size)
    }

    fn set_attr_u32(&self, group: u32, attr: u64, val: &u32) -> Result<(), AiaError> {
        let dev_attr = kvm_device_attr {
            flags: 0,
            group,
            attr,
            addr: std::ptr::from_ref(val) as u64,
        };
        self.fd
            .set_device_attr(&dev_attr)
            .map_err(AiaError::SetDeviceAttribute)
    }

    fn get_attr_u32(&self, group: u32, attr: u64) -> Result<u32, AiaError> {
        let mut val: u32 = 0;
        let mut dev_attr = kvm_device_attr {
            flags: 0,
            group,
            attr,
            addr: std::ptr::from_mut(&mut val) as u64,
        };
        // SAFETY: `dev_attr.addr` points to a valid local `val` matching KVM attribute width.
        unsafe { self.fd.get_device_attr(&mut dev_attr) }.map_err(AiaError::GetDeviceAttribute)?;
        Ok(val)
    }

    fn set_attr_u64(&self, group: u32, attr: u64, val: &u64) -> Result<(), AiaError> {
        let dev_attr = kvm_device_attr {
            flags: 0,
            group,
            attr,
            addr: std::ptr::from_ref(val) as u64,
        };
        self.fd
            .set_device_attr(&dev_attr)
            .map_err(AiaError::SetDeviceAttribute)
    }

    fn get_attr_u64(&self, group: u32, attr: u64) -> Result<u64, AiaError> {
        let mut val: u64 = 0;
        let mut dev_attr = kvm_device_attr {
            flags: 0,
            group,
            attr,
            addr: std::ptr::from_mut(&mut val) as u64,
        };
        // SAFETY: `dev_attr.addr` points to a valid local `val` matching KVM attribute width.
        unsafe { self.fd.get_device_attr(&mut dev_attr) }.map_err(AiaError::GetDeviceAttribute)?;
        Ok(val)
    }

    /// Save complete AIA state (APLIC registers + per-vCPU 64-bit IMSIC registers).
    pub fn save_device(&self) -> Result<AiaState, AiaError> {
        let mut aplic_regs = Vec::new();

        // 1. SOURCECFG[1..=num_srcs] (must be restored before TARGET/SETIE/SETIP)
        for src in 1..=u64::from(self.num_srcs) {
            let attr = APLIC_SOURCECFG_BASE + (src - 1) * 4;
            let val = self.get_attr_u32(KVM_DEV_RISCV_AIA_GRP_APLIC, attr)?;
            aplic_regs.push(AiaAplicReg { attr, val });
        }

        // 2. TARGET[1..=num_srcs]
        for src in 1..=u64::from(self.num_srcs) {
            let attr = APLIC_TARGET_BASE + (src - 1) * 4;
            let val = self.get_attr_u32(KVM_DEV_RISCV_AIA_GRP_APLIC, attr)?;
            aplic_regs.push(AiaAplicReg { attr, val });
        }

        // 3. SETIE[0..nr_words] and SETIP[0..nr_words]
        let nr_irqs = u64::from(self.num_srcs) + 1;
        let nr_words = nr_irqs.div_ceil(32);
        for word in 0..nr_words {
            let attr = APLIC_SETIE_BASE + word * 4;
            let val = self.get_attr_u32(KVM_DEV_RISCV_AIA_GRP_APLIC, attr)?;
            aplic_regs.push(AiaAplicReg { attr, val });
        }
        for word in 0..nr_words {
            let attr = APLIC_SETIP_BASE + word * 4;
            let val = self.get_attr_u32(KVM_DEV_RISCV_AIA_GRP_APLIC, attr)?;
            aplic_regs.push(AiaAplicReg { attr, val });
        }

        // 4. GENMSI & DOMAINCFG (DOMAINCFG restored last so global IE enables after routing)
        let genmsi = self.get_attr_u32(KVM_DEV_RISCV_AIA_GRP_APLIC, APLIC_GENMSI)?;
        aplic_regs.push(AiaAplicReg {
            attr: APLIC_GENMSI,
            val: genmsi,
        });
        let domaincfg = self.get_attr_u32(KVM_DEV_RISCV_AIA_GRP_APLIC, APLIC_DOMAINCFG)?;
        aplic_regs.push(AiaAplicReg {
            attr: APLIC_DOMAINCFG,
            val: domaincfg,
        });

        // 5. Per-vCPU 64-bit IMSIC registers (`unsigned long` on riscv64).
        // On 64-bit RISC-V, EIP/EIE are accessed only at even indices (0, 2, 4, ...),
        // with each 64-bit register covering 64 interrupt IDs.
        let mut imsic_regs = Vec::new();
        let nr_eix = u64::from(self.num_ids + 64) / 64;
        for vcpu in 0..self.vcpu_count {
            for isel in [IMSIC_EIDELIVERY, IMSIC_EITHRESHOLD] {
                let attr = imsic_mkattr(vcpu, isel);
                let val = self.get_attr_u64(KVM_DEV_RISCV_AIA_GRP_IMSIC, attr)?;
                imsic_regs.push(AiaImsicReg { attr, val });
            }
            for k in 0..nr_eix {
                let eie_attr = imsic_mkattr(vcpu, IMSIC_EIE0 + k * 2);
                let eie_val = self.get_attr_u64(KVM_DEV_RISCV_AIA_GRP_IMSIC, eie_attr)?;
                imsic_regs.push(AiaImsicReg {
                    attr: eie_attr,
                    val: eie_val,
                });

                let eip_attr = imsic_mkattr(vcpu, IMSIC_EIP0 + k * 2);
                let eip_val = self.get_attr_u64(KVM_DEV_RISCV_AIA_GRP_IMSIC, eip_attr)?;
                imsic_regs.push(AiaImsicReg {
                    attr: eip_attr,
                    val: eip_val,
                });
            }
        }

        Ok(AiaState {
            aplic_regs,
            imsic_regs,
        })
    }

    /// Restore complete AIA state (IMSIC per-vCPU files first, then APLIC routing & enables).
    pub fn restore_device(&self, state: &AiaState) -> Result<(), AiaError> {
        for reg in &state.imsic_regs {
            self.set_attr_u64(KVM_DEV_RISCV_AIA_GRP_IMSIC, reg.attr, &reg.val)?;
        }
        for reg in &state.aplic_regs {
            // GENMSI is a command. Writing it would inject a second MSI after
            // the snapshot's pending interrupt bits have already been restored.
            if reg.attr == APLIC_GENMSI {
                continue;
            }
            self.set_attr_u32(KVM_DEV_RISCV_AIA_GRP_APLIC, reg.attr, &reg.val)?;
        }
        Ok(())
    }
}

/// Compute `ceil(log2(vcpu_count))` for AIA IMSIC `hart-index-bits`.
fn calc_hart_bits(vcpu_count: u64) -> u32 {
    if vcpu_count <= 1 {
        0
    } else {
        64 - (vcpu_count - 1).leading_zeros()
    }
}

/// Create and initialize the in-kernel KVM RISC-V AIA irqchip (APLIC + IMSIC).
///
/// Must be called AFTER all vCPUs are created via `KVM_CREATE_VCPU` and BEFORE first `KVM_RUN`.
pub fn create_aia(vm: &VmFd, vcpu_count: u64) -> Result<AiaDevice, AiaError> {
    let mut create_dev = kvm_create_device {
        type_: kvm_device_type_KVM_DEV_TYPE_RISCV_AIA,
        fd: 0,
        flags: 0,
    };
    let fd = vm
        .create_device(&mut create_dev)
        .map_err(AiaError::CreateAia)?;

    // Linux KVM AIA requires:
    // 1. nr_ids >= nr_sources
    // 2. (nr_ids & 63) == 63 (valid values: 63, 127, 191, 255, ...)
    // 3. nr_ids < host_max_ids (host QEMU IMSIC exposes 255 IDs -> 127 is always valid for 96 sources)
    let num_srcs = GSI_LEGACY_NUM;
    let num_ids = ((num_srcs + 64) & !63) - 1; // 96 -> 127
    let hart_bits = calc_hart_bits(vcpu_count);
    let imsic_size = IMSIC_FILE_SIZE * (1u64 << hart_bits);

    let aia = AiaDevice {
        fd,
        vcpu_count,
        num_ids,
        num_srcs,
        hart_bits,
        aplic_addr: APLIC_MEM_START,
        aplic_size: APLIC_MEM_SIZE,
        imsic_addr: IMSIC_MEM_START,
        imsic_size,
    };

    // Default to in-kernel software IMSIC emulation (KVM_DEV_RISCV_AIA_MODE_EMUL):
    // 1. Works on all RISC-V KVM hosts regardless of HGEI / aia-guests hardware count.
    // 2. Avoids lost cross-hart IMSIC IPIs during vCPU migration under QEMU TCG + Linux 6.12
    //    KVM HWACCEL/AUTO VS-file remapping.
    // 3. Keeps all IMSIC interrupt state deterministically in swfile for snapshot/restore.
    // Users on physical RISC-V servers with hardware IMSIC guest files can opt into AUTO
    // via `FC_RISCV_AIA_MODE=auto`.
    let prefer_auto = std::env::var("FC_RISCV_AIA_MODE")
        .map(|v| v.eq_ignore_ascii_case("auto"))
        .unwrap_or(false);
    let mode = if prefer_auto {
        KVM_DEV_RISCV_AIA_MODE_AUTO
    } else {
        KVM_DEV_RISCV_AIA_MODE_EMUL
    };
    if let Err(err) = aia.set_attr_u32(
        KVM_DEV_RISCV_AIA_GRP_CONFIG,
        u64::from(KVM_DEV_RISCV_AIA_CONFIG_MODE),
        &mode,
    ) {
        if mode == KVM_DEV_RISCV_AIA_MODE_EMUL {
            return Err(err);
        }
        let fallback = KVM_DEV_RISCV_AIA_MODE_EMUL;
        aia.set_attr_u32(
            KVM_DEV_RISCV_AIA_GRP_CONFIG,
            u64::from(KVM_DEV_RISCV_AIA_CONFIG_MODE),
            &fallback,
        )?;
    }

    aia.set_attr_u32(
        KVM_DEV_RISCV_AIA_GRP_CONFIG,
        u64::from(KVM_DEV_RISCV_AIA_CONFIG_IDS),
        &num_ids,
    )?;

    aia.set_attr_u32(
        KVM_DEV_RISCV_AIA_GRP_CONFIG,
        u64::from(KVM_DEV_RISCV_AIA_CONFIG_SRCS),
        &num_srcs,
    )?;

    aia.set_attr_u32(
        KVM_DEV_RISCV_AIA_GRP_CONFIG,
        u64::from(KVM_DEV_RISCV_AIA_CONFIG_HART_BITS),
        &hart_bits,
    )?;

    aia.set_attr_u64(
        KVM_DEV_RISCV_AIA_GRP_ADDR,
        u64::from(KVM_DEV_RISCV_AIA_ADDR_APLIC),
        &aia.aplic_addr,
    )?;

    for cpu in 0..vcpu_count {
        let imsic_addr = IMSIC_MEM_START + cpu * IMSIC_FILE_SIZE;
        aia.set_attr_u64(KVM_DEV_RISCV_AIA_GRP_ADDR, 1 + cpu, &imsic_addr)?;
    }

    let init_dummy: u64 = 0;
    aia.set_attr_u64(
        KVM_DEV_RISCV_AIA_GRP_CTRL,
        u64::from(KVM_DEV_RISCV_AIA_CTRL_INIT),
        &init_dummy,
    )?;

    Ok(aia)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_restore_does_not_replay_genmsi() {
        use crate::vstate::vcpu::tests::setup_vcpu;

        let (source, _vcpu) = setup_vcpu(0x4000);
        let mut state = source.get_irqchip().save_device().unwrap();
        let attr = imsic_mkattr(0, IMSIC_EIP0);
        let command = state
            .aplic_regs
            .iter_mut()
            .find(|r| r.attr == APLIC_GENMSI)
            .unwrap();
        command.val = 42;
        let pending = state
            .imsic_regs
            .iter_mut()
            .find(|r| r.attr == attr)
            .unwrap();
        pending.val &= !(1 << 42);

        let (target, _vcpu) = setup_vcpu(0x4000);
        target.get_irqchip().restore_device(&state).unwrap();
        let after = target.get_irqchip().save_device().unwrap();
        let pending = after.imsic_regs.iter().find(|r| r.attr == attr).unwrap();
        assert_eq!(pending.val & (1 << 42), 0);
    }

    #[test]
    fn test_hart_bits_cover_non_power_of_two_topologies() {
        for (count, bits) in [(1, 0), (2, 1), (3, 2), (4, 2), (5, 3), (8, 3)] {
            assert_eq!(calc_hart_bits(count), bits, "{count} harts");
        }
    }
}
