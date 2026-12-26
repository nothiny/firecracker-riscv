#![allow(missing_docs)]
// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! RISC-V AIA (APLIC + IMSIC) register state definitions for snapshot/restore.

use serde::{Deserialize, Serialize};

/// APLIC MMIO register offsets accepted by `KVM_DEV_RISCV_AIA_GRP_APLIC`.
pub const APLIC_DOMAINCFG: u64 = 0x0000;
pub const APLIC_SOURCECFG_BASE: u64 = 0x0004;
pub const APLIC_SETIP_BASE: u64 = 0x1c00;
pub const APLIC_SETIE_BASE: u64 = 0x1e00;
pub const APLIC_GENMSI: u64 = 0x3000;
pub const APLIC_TARGET_BASE: u64 = 0x3004;

/// IMSIC indirect register selector values accepted by `KVM_DEV_RISCV_AIA_GRP_IMSIC`.
pub const IMSIC_EIDELIVERY: u64 = 0x70;
pub const IMSIC_EITHRESHOLD: u64 = 0x72;
pub const IMSIC_EIP0: u64 = 0x80;
pub const IMSIC_EIE0: u64 = 0xc0;

/// Bit shift separating vCPU ID and IMSIC `iselect` in `KVM_DEV_RISCV_AIA_GRP_IMSIC` attr.
const KVM_DEV_RISCV_AIA_IMSIC_ISEL_BITS: u32 = 12;
const KVM_DEV_RISCV_AIA_IMSIC_ISEL_MASK: u64 = (1u64 << KVM_DEV_RISCV_AIA_IMSIC_ISEL_BITS) - 1;

/// Build a `KVM_DEV_RISCV_AIA_GRP_IMSIC` attribute identifier for `(vcpu_id, isel)`.
pub const fn imsic_mkattr(vcpu_id: u64, isel: u64) -> u64 {
    (vcpu_id << KVM_DEV_RISCV_AIA_IMSIC_ISEL_BITS) | (isel & KVM_DEV_RISCV_AIA_IMSIC_ISEL_MASK)
}

/// Saved state of a single 32-bit APLIC register.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AiaAplicReg {
    /// APLIC register offset within the MMIO page.
    pub attr: u64,
    /// 32-bit register value.
    pub val: u32,
}

/// Saved state of a single 64-bit IMSIC indirect register (`unsigned long` on riscv64).
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AiaImsicReg {
    /// Encoded `(vcpu_id << 12) | isel` attribute identifier.
    pub attr: u64,
    /// 64-bit register value.
    pub val: u64,
}

/// Serializable state of the KVM RISC-V AIA irqchip (APLIC + per-vCPU IMSIC).
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AiaState {
    /// Saved APLIC MMIO register state (ordered for safe restore).
    pub aplic_regs: Vec<AiaAplicReg>,
    /// Saved per-vCPU IMSIC indirect CSR register state.
    pub imsic_regs: Vec<AiaImsicReg>,
}
