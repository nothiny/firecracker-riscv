// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! Dynamic Flattened Device Tree (FDT) generation for RISC-V 64-bit MicroVMs.

use std::ffi::CString;
use std::fmt::Debug;

use aws_lc_rs::rand;
use vm_fdt::{Error as VmFdtError, FdtWriter};
use vm_memory::{Address, GuestMemoryBackend, GuestMemoryError, GuestMemoryRegion};

use crate::DeviceManager;
use crate::arch::riscv64::aia::AiaDevice;
use crate::arch::riscv64::regs::Riscv64CpuInfo;
use crate::device_manager::mmio::MMIODeviceInfo;
use crate::initrd::InitrdConfig;
use crate::vstate::memory::{GuestMemoryMmap, GuestRegionType};

const ADDRESS_CELLS: u32 = 0x2;
const SIZE_CELLS: u32 = 0x2;

// RISC-V Supervisor External Interrupt (IRQ_S_EXT = 9)
const IRQ_S_EXT: u32 = 9;
// Edge-rising trigger for EventFd-backed KVM_IRQFD (ns16550a + virtio-mmio)
const IRQ_TYPE_EDGE_RISING: u32 = 1;

/// Errors thrown while constructing the Flattened Device Tree for riscv64.
#[derive(Debug, thiserror::Error, displaydoc::Display)]
pub enum FdtError {
    /// Create FDT error: {0}
    CreateFdt(#[from] VmFdtError),
    /// Failure in writing FDT in memory: {0}
    WriteFdtToMemory(#[from] GuestMemoryError),
    /// PCI transport is not supported in riscv64 FDT generation
    UnsupportedPci,
}

/// Creates the Flattened Device Tree blob for a riscv64 microVM.
#[allow(clippy::too_many_arguments)]
pub fn create_fdt(
    guest_mem: &GuestMemoryMmap,
    vcpu_count: u32,
    cpu_info: &Riscv64CpuInfo,
    cmdline: CString,
    device_manager: &DeviceManager,
    aia_device: &AiaDevice,
    initrd: &Option<InitrdConfig>,
) -> Result<Vec<u8>, FdtError> {
    let mut fdt = FdtWriter::new()?;

    let imsic_phandle: u32 = vcpu_count * 2 + 1;
    let aplic_phandle: u32 = vcpu_count * 2 + 2;

    let root = fdt.begin_node("")?;
    fdt.property_string("compatible", "riscv-virtio")?;
    fdt.property_string("model", "firecracker,riscv64")?;
    fdt.property_u32("#address-cells", ADDRESS_CELLS)?;
    fdt.property_u32("#size-cells", SIZE_CELLS)?;

    create_chosen_node(&mut fdt, cmdline, device_manager, initrd)?;
    create_memory_node(&mut fdt, guest_mem)?;
    create_cpu_nodes(&mut fdt, vcpu_count, cpu_info)?;
    create_soc_node(
        &mut fdt,
        vcpu_count,
        device_manager,
        aia_device,
        imsic_phandle,
        aplic_phandle,
    )?;

    fdt.end_node(root)?;
    Ok(fdt.finish()?)
}

fn create_chosen_node(
    fdt: &mut FdtWriter,
    cmdline: CString,
    device_manager: &DeviceManager,
    initrd: &Option<InitrdConfig>,
) -> Result<(), FdtError> {
    let chosen = fdt.begin_node("chosen")?;
    fdt.property_string("bootargs", cmdline.to_str().unwrap_or(""))?;

    if let Some(serial_info) = device_manager.mmio_platform_devices.serial_device_info() {
        fdt.property_string(
            "stdout-path",
            &format!("/soc/serial@{:x}", serial_info.addr),
        )?;
    }

    if let Some(initrd_config) = initrd {
        let start = initrd_config.address.raw_value();
        let end = start + initrd_config.size as u64;
        fdt.property_u64("linux,initrd-start", start)?;
        fdt.property_u64("linux,initrd-end", end)?;
    }

    let mut seed = [0u8; 64];
    if rand::fill(&mut seed).is_ok() {
        fdt.property("rng-seed", &seed)?;
    }

    fdt.end_node(chosen)?;
    Ok(())
}

fn create_memory_node(fdt: &mut FdtWriter, guest_mem: &GuestMemoryMmap) -> Result<(), FdtError> {
    let mut mem_reg = Vec::new();
    let mut first_base = None;
    for region in guest_mem
        .iter()
        .filter(|r| r.region_type == GuestRegionType::Dram)
    {
        let base = region.start_addr().raw_value();
        if first_base.is_none() {
            first_base = Some(base);
        }
        mem_reg.push(base);
        mem_reg.push(region.len());
    }
    let base = first_base.unwrap_or(crate::arch::riscv64::layout::DRAM_MEM_START);
    let mem_node = fdt.begin_node(&format!("memory@{base:x}"))?;
    fdt.property_string("device_type", "memory")?;
    fdt.property_array_u64("reg", &mem_reg)?;
    fdt.end_node(mem_node)?;
    Ok(())
}

fn create_cpu_nodes(
    fdt: &mut FdtWriter,
    vcpu_count: u32,
    cpu_info: &Riscv64CpuInfo,
) -> Result<(), FdtError> {
    let cpus = fdt.begin_node("cpus")?;
    fdt.property_u32("#address-cells", 1)?;
    fdt.property_u32("#size-cells", 0)?;
    fdt.property_u32("timebase-frequency", cpu_info.timer_freq)?;

    for cpu_idx in 0..vcpu_count {
        let intc_phandle = cpu_idx + 1;
        let cpu_phandle = vcpu_count + 1 + cpu_idx;
        let cpu = fdt.begin_node(&format!("cpu@{cpu_idx:x}"))?;
        fdt.property_u32("phandle", cpu_phandle)?;
        fdt.property_string("device_type", "cpu")?;
        fdt.property_string("compatible", "riscv")?;
        fdt.property_u32("reg", cpu_idx)?;
        fdt.property_string("status", "okay")?;
        fdt.property_string("mmu-type", cpu_info.mmu_type)?;
        fdt.property_string("riscv,isa", &cpu_info.isa_string)?;
        fdt.property_string("riscv,isa-base", "rv64i")?;
        if !cpu_info.isa_extensions.is_empty() {
            fdt.property_string_list("riscv,isa-extensions", cpu_info.isa_extensions.clone())?;
        }
        if let Some(sz) = cpu_info.cbom_block_size {
            fdt.property_u32("riscv,cbom-block-size", sz)?;
        }
        if let Some(sz) = cpu_info.cboz_block_size {
            fdt.property_u32("riscv,cboz-block-size", sz)?;
        }

        let intc = fdt.begin_node("interrupt-controller")?;
        fdt.property_u32("#interrupt-cells", 1)?;
        fdt.property_null("interrupt-controller")?;
        fdt.property_string("compatible", "riscv,cpu-intc")?;
        fdt.property_u32("phandle", intc_phandle)?;
        fdt.end_node(intc)?;

        fdt.end_node(cpu)?;
    }

    let cpu_map = fdt.begin_node("cpu-map")?;
    let cluster0 = fdt.begin_node("cluster0")?;
    for cpu_idx in 0..vcpu_count {
        let cpu_phandle = vcpu_count + 1 + cpu_idx;
        let core = fdt.begin_node(&format!("core{cpu_idx}"))?;
        fdt.property_u32("cpu", cpu_phandle)?;
        fdt.end_node(core)?;
    }
    fdt.end_node(cluster0)?;
    fdt.end_node(cpu_map)?;

    fdt.end_node(cpus)?;
    Ok(())
}

fn create_soc_node(
    fdt: &mut FdtWriter,
    vcpu_count: u32,
    device_manager: &DeviceManager,
    aia_device: &AiaDevice,
    imsic_phandle: u32,
    aplic_phandle: u32,
) -> Result<(), FdtError> {
    let soc = fdt.begin_node("soc")?;
    fdt.property_u32("#address-cells", ADDRESS_CELLS)?;
    fdt.property_u32("#size-cells", SIZE_CELLS)?;
    fdt.property_string("compatible", "simple-bus")?;
    fdt.property_null("ranges")?;

    // IMSIC node
    let (imsic_base, imsic_size) = aia_device.imsic_region();
    let imsic = fdt.begin_node(&format!("imsics@{imsic_base:x}"))?;
    fdt.property_string("compatible", "riscv,imsics")?;
    fdt.property_null("interrupt-controller")?;
    fdt.property_u32("#interrupt-cells", 0)?;
    fdt.property_null("msi-controller")?;
    fdt.property_u32("#msi-cells", 0)?;
    fdt.property_array_u64("reg", &[imsic_base, imsic_size])?;
    let mut irq_ext = Vec::with_capacity((vcpu_count as usize) * 2);
    for cpu_idx in 0..vcpu_count {
        irq_ext.push(cpu_idx + 1);
        irq_ext.push(IRQ_S_EXT);
    }
    fdt.property_array_u32("interrupts-extended", &irq_ext)?;
    fdt.property_u32("riscv,num-ids", aia_device.num_ids())?;
    if aia_device.hart_bits() > 0 {
        fdt.property_u32("riscv,hart-index-bits", aia_device.hart_bits())?;
    }
    fdt.property_u32("phandle", imsic_phandle)?;
    fdt.end_node(imsic)?;

    // APLIC node (MSI delivery mode -> IMSIC)
    let (aplic_base, aplic_size) = aia_device.aplic_region();
    let aplic = fdt.begin_node(&format!("aplic@{aplic_base:x}"))?;
    fdt.property_string("compatible", "riscv,aplic")?;
    fdt.property_null("interrupt-controller")?;
    fdt.property_u32("#interrupt-cells", 2)?;
    fdt.property_array_u64("reg", &[aplic_base, aplic_size])?;
    fdt.property_u32("riscv,num-sources", aia_device.num_srcs())?;
    fdt.property_u32("msi-parent", imsic_phandle)?;
    fdt.property_u32("phandle", aplic_phandle)?;
    fdt.end_node(aplic)?;

    // NS16550A MMIO serial console
    if let Some(serial_info) = device_manager.mmio_platform_devices.serial_device_info() {
        create_serial_node(fdt, serial_info, aplic_phandle)?;
    }

    if device_manager.pci_devices().is_some() {
        return Err(FdtError::UnsupportedPci);
    }

    // Virtio-MMIO devices sorted by address
    if let Some(mmio_virtio_devices) = device_manager.mmio_virtio_devices() {
        let mut virtio_mmio = mmio_virtio_devices.virtio_device_info();
        virtio_mmio.sort_by_key(|a| a.addr);
        for dev_info in virtio_mmio {
            create_virtio_node(fdt, dev_info, aplic_phandle)?;
        }
    }

    fdt.end_node(soc)?;
    Ok(())
}

fn create_serial_node(
    fdt: &mut FdtWriter,
    dev_info: &MMIODeviceInfo,
    aplic_phandle: u32,
) -> Result<(), FdtError> {
    let serial = fdt.begin_node(&format!("serial@{:x}", dev_info.addr))?;
    fdt.property_string("compatible", "ns16550a")?;
    fdt.property_array_u64("reg", &[dev_info.addr, dev_info.len])?;
    fdt.property_u32("clock-frequency", 3_686_400)?;
    fdt.property_u32("interrupt-parent", aplic_phandle)?;
    fdt.property_array_u32("interrupts", &[dev_info.gsi.unwrap(), IRQ_TYPE_EDGE_RISING])?;
    fdt.end_node(serial)?;
    Ok(())
}

fn create_virtio_node(
    fdt: &mut FdtWriter,
    dev_info: &MMIODeviceInfo,
    aplic_phandle: u32,
) -> Result<(), FdtError> {
    let node = fdt.begin_node(&format!("virtio_mmio@{:x}", dev_info.addr))?;
    fdt.property_null("dma-coherent")?;
    fdt.property_string("compatible", "virtio,mmio")?;
    fdt.property_array_u64("reg", &[dev_info.addr, dev_info.len])?;
    fdt.property_u32("interrupt-parent", aplic_phandle)?;
    fdt.property_array_u32("interrupts", &[dev_info.gsi.unwrap(), IRQ_TYPE_EDGE_RISING])?;
    fdt.end_node(node)?;
    Ok(())
}
