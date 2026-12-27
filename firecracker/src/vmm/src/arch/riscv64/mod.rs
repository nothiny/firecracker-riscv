// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

//! RISC-V 64-bit architecture backend for Firecracker VMM.

/// Module for the RISC-V AIA (APLIC + IMSIC) interrupt controller.
pub mod aia;
mod fdt;
/// Architecture specific KVM-related code.
pub mod kvm;
/// Physical memory and IRQ layout for riscv64.
pub mod layout;
/// Logic for configuring and probing riscv64 registers.
pub mod regs;
/// Architecture specific vCPU code.
pub mod vcpu;
/// Architecture specific VM state code.
pub mod vm;

use std::fmt::Debug;
use std::fs::File;

use linux_loader::loader::pe::PE as Loader;
use linux_loader::loader::{Cmdline, KernelLoader};
use vm_memory::{GuestMemoryBackend, GuestMemoryError, GuestMemoryRegion};

use crate::arch::{BootProtocol, EntryPoint, arch_memory_regions_with_gap};
use crate::cpu_config::riscv64::{CpuConfiguration, CpuConfigurationError};
use crate::cpu_config::templates::CustomCpuTemplate;
use crate::initrd::InitrdConfig;
use crate::utils::{u64_to_usize, usize_to_u64};
use crate::vstate::memory::{
    Address, Bytes, GuestAddress, GuestMemoryMmap, GuestRegionType, MemoryError,
};
use crate::vstate::vcpu::KvmVcpuError;
use crate::vstate::vm::KvmVm;
use crate::{DeviceManager, Kvm, Vcpu, VcpuConfig, align_up};

/// Errors thrown while configuring riscv64 system.
#[derive(Debug, thiserror::Error, displaydoc::Display)]
pub enum ConfigurationError {
    /// Failed to create a Flattened Device Tree for this riscv64 microVM: {0}
    SetupFDT(#[from] fdt::FdtError),
    /// Failed to write to guest memory: {0}
    MemoryError(#[from] GuestMemoryError),
    /// Cannot copy kernel file fd
    KernelFile,
    /// Cannot load kernel due to invalid memory configuration or invalid kernel image: {0}
    KernelLoader(#[from] linux_loader::loader::Error),
    /// Error creating vcpu configuration: {0}
    VcpuConfig(#[from] CpuConfigurationError),
    /// Error configuring the vcpu: {0}
    VcpuConfigure(#[from] KvmVcpuError),
    /// FDT blob size ({0} bytes) exceeds FDT_MAX_SIZE ({1} bytes)
    FdtTooLarge(usize, usize),
    /// Guest DRAM ({0} bytes) is too small to hold the kernel and FDT (need at least {1} bytes)
    MemoryTooSmall(u64, u64),
    /// Initrd region at {0:#x} overlaps loaded kernel starting at {1:#x}
    InitrdOverlapsKernel(u64, u64),
}

/// Largest guest memory size the fixed DRAM window can hold.
pub const MAX_GUEST_MEM_SIZE: usize = layout::DRAM_MEM_MAX_SIZE;

/// Returns a Vec of valid guest physical memory regions for riscv64.
pub fn arch_memory_regions(size: usize) -> Result<Vec<(GuestAddress, usize)>, MemoryError> {
    assert!(size > 0, "Attempt to allocate guest memory of length 0");

    if size > MAX_GUEST_MEM_SIZE {
        return Err(MemoryError::GuestMemoryTooLarge(size, MAX_GUEST_MEM_SIZE));
    }

    let mut regions = vec![];
    if let Some((start_past_64bit_gap, remaining_past_64bit_gap)) = arch_memory_regions_with_gap(
        &mut regions,
        u64_to_usize(layout::DRAM_MEM_START),
        size,
        u64_to_usize(layout::MMIO64_MEM_START),
        u64_to_usize(layout::MMIO64_MEM_SIZE),
    ) && let Some((start_past_pmem_gap, remaining_past_pmem_gap)) = arch_memory_regions_with_gap(
        &mut regions,
        start_past_64bit_gap,
        remaining_past_64bit_gap,
        u64_to_usize(layout::FIRST_ADDR_PAST_64BITS_MMIO),
        u64_to_usize(layout::PAST_64BITS_MMIO_SIZE),
    ) {
        regions.push((
            GuestAddress(start_past_pmem_gap as u64),
            remaining_past_pmem_gap,
        ));
    }

    Ok(regions)
}

/// Configures the riscv64 microVM for booting Linux.
#[allow(clippy::too_many_arguments)]
pub fn configure_system_for_boot(
    kvm: &Kvm,
    vm: &KvmVm,
    device_manager: &mut DeviceManager,
    vcpus: &mut [Vcpu],
    vcpu_count: u8,
    smt: bool,
    cpu_template: &CustomCpuTemplate,
    entry_point: EntryPoint,
    initrd: &Option<InitrdConfig>,
    boot_cmdline: Cmdline,
) -> Result<(), ConfigurationError> {
    let cpu_config = CpuConfiguration::new(cpu_template, vcpus)?;
    let cpu_config = CpuConfiguration::apply_template(cpu_config, cpu_template);

    let vcpu_config = VcpuConfig {
        vcpu_count,
        smt,
        cpu_config,
    };

    let optional_capabilities = kvm.optional_capabilities();
    for vcpu in vcpus.iter_mut() {
        vcpu.kvm_vcpu.configure(
            vm.guest_memory(),
            entry_point,
            &vcpu_config,
            &optional_capabilities,
        )?;
    }

    let cpu_info = vcpus[0]
        .kvm_vcpu
        .probe_cpu_info()
        .map_err(KvmVcpuError::ConfigureRegisters)?;

    let cmdline = boot_cmdline
        .as_cstring()
        .expect("Cannot create cstring from cmdline string");

    let fdt_bytes = fdt::create_fdt(
        vm.guest_memory(),
        u32::from(vcpu_count),
        &cpu_info,
        cmdline,
        device_manager,
        vm.get_irqchip(),
        initrd,
    )?;

    if fdt_bytes.len() > layout::FDT_MAX_SIZE {
        return Err(ConfigurationError::FdtTooLarge(
            fdt_bytes.len(),
            layout::FDT_MAX_SIZE,
        ));
    }

    let first_dram_len = vm
        .guest_memory()
        .iter()
        .find(|region| region.region_type == GuestRegionType::Dram)
        .map(|region| region.len())
        .unwrap_or(0);
    let min_dram_len = layout::SYSTEM_MEM_SIZE + layout::FDT_MAX_SIZE as u64;
    if first_dram_len < min_dram_len {
        return Err(ConfigurationError::MemoryTooSmall(
            first_dram_len,
            min_dram_len,
        ));
    }

    let fdt_address = GuestAddress(get_fdt_addr(vm.guest_memory()));
    if let Some(initrd_cfg) = initrd
        && initrd_cfg.address.raw_value() < entry_point.entry_addr.raw_value()
    {
        return Err(ConfigurationError::InitrdOverlapsKernel(
            initrd_cfg.address.raw_value(),
            entry_point.entry_addr.raw_value(),
        ));
    }
    vm.guest_memory()
        .write_slice(fdt_bytes.as_slice(), fdt_address)?;

    Ok(())
}

/// Returns the guest physical address where the RISC-V Linux Image is loaded.
pub fn get_kernel_start() -> u64 {
    layout::SYSTEM_MEM_START + layout::SYSTEM_MEM_SIZE
}

/// Returns the guest physical address where initrd can be loaded (just below FDT).
pub fn initrd_load_addr(guest_mem: &GuestMemoryMmap, initrd_size: usize) -> Option<u64> {
    let rounded_size = align_up!(
        usize_to_u64(initrd_size),
        usize_to_u64(super::GUEST_PAGE_SIZE)
    );
    GuestAddress(get_fdt_addr(guest_mem))
        .checked_sub(rounded_size)
        .filter(|&addr| guest_mem.address_in_range(addr))
        .map(|addr| addr.raw_value())
}

/// Returns the guest physical address where the FDT blob is placed (top of first DRAM region).
pub(crate) fn get_fdt_addr(mem: &GuestMemoryMmap) -> u64 {
    let dram_region = mem
        .iter()
        .find(|region| region.region_type == GuestRegionType::Dram)
        .unwrap();

    dram_region
        .last_addr()
        .checked_sub(layout::FDT_MAX_SIZE as u64 - 1)
        .filter(|&addr| mem.address_in_range(addr))
        .map(|addr| addr.raw_value())
        .unwrap_or(layout::DRAM_MEM_START)
}

/// Loads a RISC-V Linux `Image` into guest memory via `linux_loader::loader::pe::PE`.
pub fn load_kernel(
    kernel: &File,
    guest_memory: &GuestMemoryMmap,
) -> Result<EntryPoint, ConfigurationError> {
    let mut kernel_file = kernel
        .try_clone()
        .map_err(|_| ConfigurationError::KernelFile)?;

    let entry_addr = Loader::load(
        guest_memory,
        Some(GuestAddress(get_kernel_start())),
        &mut kernel_file,
        None,
    )?;

    Ok(EntryPoint {
        entry_addr: entry_addr.kernel_load,
        protocol: BootProtocol::LinuxBoot,
    })
}

/// Checks that an initrd of `initrd_size` bytes placed below FDT does not overlap `[0, kernel_end)`.
pub fn initrd_fits_above_kernel(
    guest_mem: &GuestMemoryMmap,
    initrd_size: usize,
    kernel_end: u64,
) -> bool {
    initrd_load_addr(guest_mem, initrd_size).is_some_and(|addr| addr >= kernel_end)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::arch::GUEST_PAGE_SIZE;
    use crate::test_utils::arch_mem;
    use crate::test_utils::mock_resources::kernel_image_path;

    #[test]
    fn test_boot_image_and_initrd_layout() {
        let ram_size = 64 << 20;
        let mem = arch_mem(ram_size);
        let image = File::open(kernel_image_path(None)).unwrap();
        let entry = load_kernel(&image, &mem).unwrap().entry_addr;
        assert_eq!(entry.0, get_kernel_start() + 0x20_0000);
        assert_eq!(mem.read_obj::<u32>(entry).unwrap(), 0x6f);

        let fdt = get_fdt_addr(&mem);
        assert_eq!(
            fdt,
            layout::DRAM_MEM_START + (ram_size - layout::FDT_MAX_SIZE) as u64
        );
        let initrd = initrd_load_addr(&mem, GUEST_PAGE_SIZE + 1).unwrap();
        assert_eq!(fdt - initrd, 2 * GUEST_PAGE_SIZE as u64);
        assert_eq!(initrd_load_addr(&mem, ram_size), None);
    }

    #[test]
    fn test_pci_rejected_on_riscv64() {
        use std::sync::Arc;

        use event_manager::EventManager;

        use crate::device_manager::pci_mngr::PciManagerError;
        use crate::device_manager::{DeviceManager, DeviceManagerCreateError};
        use crate::vstate::vcpu::tests::setup_vcpu;

        let (vm, _vcpu) = setup_vcpu(0x4000);
        let vm = Arc::new(vm);
        let mut event_manager = EventManager::new().unwrap();
        let err = DeviceManager::new(
            &mut event_manager,
            vm.vcpus_exit_evt(),
            &vm,
            None,
            None,
            true,
            0,
            None,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            DeviceManagerCreateError::PciDeviceManager(PciManagerError::UnsupportedArch)
        ));
    }

    #[test]
    fn test_initrd_kernel_overlap_guard() {
        let ram_size = 8 << 20;
        let mem = arch_mem(ram_size);
        let kernel_entry = get_kernel_start() + 0x20_0000; // 0x8040_0000
        let kernel_end = kernel_entry + (4 << 20); // 0x8080_0000 (hits FDT/initrd zone)
        // Only 2 MiB between kernel_end (8 MiB offset? actually 4+4=8 MiB, top=8 MiB, FDT at 6 MiB)
        let initrd_addr = initrd_load_addr(&mem, 1 << 20).unwrap();
        assert!(initrd_addr < kernel_end);
        assert!(!initrd_fits_above_kernel(&mem, 1 << 20, kernel_end));
        assert!(initrd_fits_above_kernel(
            &mem,
            1 << 20,
            kernel_entry + (1 << 20)
        ));
    }
}

