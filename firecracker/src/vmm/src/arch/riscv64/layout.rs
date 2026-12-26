#![allow(missing_docs)]
// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! Guest physical memory and interrupt layout for RISC-V 64-bit MicroVMs.
//!
//! Address Map:
//!   0x0c00_0000 .. 0x0c00_4000  APLIC (16 KiB, MSI delivery mode -> IMSIC)
//!   0x2800_0000 .. 0x2810_0000  IMSIC (4 KiB per vCPU interrupt file)
//!   0x4000_0000 .. 0x7000_0000  32-bit MMIO device space (BootTimer, NS16550A UART, Virtio-MMIO)
//!   0x7000_0000 .. 0x8000_0000  PCIe ECAM (256 MiB, reserved for optional PCI transport)
//!   0x8000_0000 ..              Guest DRAM (kernel loaded at +2 MiB text_offset, FDT at end)

use crate::device_manager::mmio::MMIO_LEN;

/// Start of RAM on RISC-V 64-bit.
pub const DRAM_MEM_START: u64 = 0x8000_0000; // 2 GiB
/// Maximum guest RAM size.
pub const DRAM_MEM_MAX_SIZE: usize = 0x00FF_8000_0000;

/// Start of the loader's allocation window at the beginning of DRAM.
pub const SYSTEM_MEM_START: u64 = DRAM_MEM_START;
/// Space before the kernel Image (RISC-V `text_offset`). The FDT exposes this
/// window as ordinary guest RAM. Devices must not write to it on restore.
pub const SYSTEM_MEM_SIZE: u64 = 0x20_0000;

/// Maximum kernel command line size.
pub const CMDLINE_MAX_SIZE: usize = 2048;

/// Maximum size of the Flattened Device Tree blob.
pub const FDT_MAX_SIZE: usize = 0x20_0000;

/// RISC-V AIA APLIC base address and size (16 KiB).
pub const APLIC_MEM_START: u64 = 0x0c00_0000;
pub const APLIC_MEM_SIZE: u64 = 0x0000_4000;

/// RISC-V AIA IMSIC base address and per-hart interrupt file stride (4 KiB).
pub const IMSIC_MEM_START: u64 = 0x2800_0000;
pub const IMSIC_FILE_SIZE: u64 = 0x0000_1000;

/// RISC-V AIA wired IRQ sources: APLIC source 0 is reserved; valid sources start at 1.
pub const GSI_LEGACY_START: u32 = 1;
/// Number of legacy wired APLIC interrupt sources.
pub const GSI_LEGACY_NUM: u32 = 96;
/// Last legacy wired APLIC interrupt source.
pub const GSI_LEGACY_END: u32 = GSI_LEGACY_START + GSI_LEGACY_NUM - 1;

/// First GSI used by MSI after legacy GSIs.
pub const GSI_MSI_START: u32 = GSI_LEGACY_END + 1;
/// Highest available GSI in KVM.
pub const GSI_MSI_END: u32 = 4095;
/// Number of GSIs available for MSI.
pub const GSI_MSI_NUM: u32 = GSI_MSI_END - GSI_MSI_START + 1;

/// Start of 32-bit MMIO region (above AIA devices, below DRAM).
pub const MMIO32_MEM_START: u64 = 1 << 30; // 1 GiB (0x4000_0000)
/// Size of 32-bit MMIO region.
pub const MMIO32_MEM_SIZE: u64 = DRAM_MEM_START - MMIO32_MEM_START;

/// Size of MMIO region reserved for PCIe ECAM configuration accesses.
pub const PCI_MMCONFIG_SIZE: u64 = 256 << 20;
/// Start of MMIO region reserved for PCIe ECAM configuration accesses.
pub const PCI_MMCONFIG_START: u64 = DRAM_MEM_START - PCI_MMCONFIG_SIZE;

/// Memory region start for BootTimer pseudo device.
pub const BOOT_DEVICE_MEM_START: u64 = MMIO32_MEM_START;
/// Memory region start for NS16550A MMIO serial console.
pub const SERIAL_MEM_START: u64 = BOOT_DEVICE_MEM_START + MMIO_LEN;

/// Beginning of memory region for general 32-bit MMIO / Virtio devices.
pub const MEM_32BIT_DEVICES_START: u64 = SERIAL_MEM_START + MMIO_LEN;
/// Size of memory region for general 32-bit MMIO / Virtio devices.
pub const MEM_32BIT_DEVICES_SIZE: u64 = PCI_MMCONFIG_START - MEM_32BIT_DEVICES_START;

/// Start of 64-bit MMIO region.
pub const MMIO64_MEM_START: u64 = 256 << 30;
/// Size of 64-bit MMIO region.
pub const MMIO64_MEM_SIZE: u64 = 256 << 30;

/// Beginning of 64-bit MMIO device region.
pub const MEM_64BIT_DEVICES_START: u64 = MMIO64_MEM_START;
/// Size of 64-bit MMIO device region.
pub const MEM_64BIT_DEVICES_SIZE: u64 = MMIO64_MEM_SIZE;
/// First address past the 64-bit MMIO gap.
pub const FIRST_ADDR_PAST_64BITS_MMIO: u64 = MMIO64_MEM_START + MMIO64_MEM_SIZE;
/// Size of memory past the 64-bit MMIO gap.
pub const PAST_64BITS_MMIO_SIZE: u64 = 512 << 30;
