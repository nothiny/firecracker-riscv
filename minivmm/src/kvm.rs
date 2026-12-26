//! Safe, zero-dependency Rust wrapper over Linux 6.12 RISC-V KVM UAPI.

use std::ffi::CString;
use std::io;
use std::mem::size_of;
use std::os::raw::{c_char, c_int, c_ulong, c_void};
use std::ptr;

extern "C" {
    fn open(path: *const c_char, oflag: c_int, ...) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn ioctl(fd: c_int, request: c_ulong, ...) -> c_int;
    fn mmap(
        addr: *mut c_void,
        length: usize,
        prot: c_int,
        flags: c_int,
        fd: c_int,
        offset: i64,
    ) -> *mut c_void;
    fn munmap(addr: *mut c_void, length: usize) -> c_int;
}

const O_RDWR: c_int = 2;
const O_CLOEXEC: c_int = 0o2000000;
const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const MAP_SHARED: c_int = 0x01;
const MAP_FAILED: *mut c_void = !0usize as *mut c_void;

const fn ioc(dir: u32, ty: u32, nr: u32, size: u32) -> c_ulong {
    (((dir) << 30) | ((size) << 16) | ((ty) << 8) | (nr)) as c_ulong
}
const fn io_req(ty: u32, nr: u32) -> c_ulong {
    ioc(0, ty, nr, 0)
}
const fn iow_req<T>(ty: u32, nr: u32) -> c_ulong {
    ioc(1, ty, nr, size_of::<T>() as u32)
}
const fn iowr_req<T>(ty: u32, nr: u32) -> c_ulong {
    ioc(3, ty, nr, size_of::<T>() as u32)
}

const KVMIO: u32 = 0xAE;
const KVM_GET_API_VERSION: c_ulong = io_req(KVMIO, 0x00);
const KVM_CREATE_VM: c_ulong = io_req(KVMIO, 0x01);
const KVM_GET_VCPU_MMAP_SIZE: c_ulong = io_req(KVMIO, 0x04);
const KVM_CREATE_VCPU: c_ulong = io_req(KVMIO, 0x41);
const KVM_SET_USER_MEMORY_REGION: c_ulong = iow_req::<KvmUserspaceMemoryRegion>(KVMIO, 0x46);
const KVM_IRQ_LINE: c_ulong = iow_req::<KvmIrqLevel>(KVMIO, 0x61);
const KVM_RUN: c_ulong = io_req(KVMIO, 0x80);
const KVM_GET_ONE_REG: c_ulong = iow_req::<KvmOneReg>(KVMIO, 0xab);
const KVM_SET_ONE_REG: c_ulong = iow_req::<KvmOneReg>(KVMIO, 0xac);
const KVM_CREATE_DEVICE: c_ulong = iowr_req::<KvmCreateDevice>(KVMIO, 0xe0);
const KVM_SET_DEVICE_ATTR: c_ulong = iow_req::<KvmDeviceAttr>(KVMIO, 0xe1);
const KVM_GET_DEVICE_ATTR: c_ulong = iow_req::<KvmDeviceAttr>(KVMIO, 0xe2);

const KVM_EXIT_MMIO: u32 = 6;
const KVM_EXIT_INTR: u32 = 10;
const KVM_EXIT_SYSTEM_EVENT: u32 = 24;
const KVM_EXIT_RISCV_SBI: u32 = 35;

// RISC-V KVM ONE_REG identifiers (arch/riscv/include/uapi/asm/kvm.h)
pub const KVM_REG_RISCV: u64 = 0x8000_0000_0000_0000;
pub const KVM_REG_SIZE_U64: u64 = 0x0030_0000_0000_0000;
pub const KVM_REG_RISCV_CONFIG: u64 = 0x01 << 24;
pub const KVM_REG_RISCV_CORE: u64 = 0x02 << 24;
pub const KVM_REG_RISCV_TIMER: u64 = 0x04 << 24;
pub const KVM_REG_RISCV_ISA_EXT: u64 = 0x07 << 24;

pub const REG_CONFIG_ISA: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CONFIG;
pub const REG_CONFIG_ZICBOM_BLOCK_SIZE: u64 =
    KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CONFIG | 1;
pub const REG_CONFIG_ZICBOZ_BLOCK_SIZE: u64 =
    KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CONFIG | 5;
pub const REG_CONFIG_SATP_MODE: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CONFIG | 6;

pub const REG_CORE_PC: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CORE;
pub const REG_CORE_A0: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CORE | 10;
pub const REG_CORE_A1: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CORE | 11;

pub const REG_TIMER_FREQ: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_TIMER;

pub const fn reg_isa_ext_single(ext_id: u64) -> u64 {
    KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_ISA_EXT | ext_id
}

// Selected KVM_RISCV_ISA_EXT_ID values from Linux 6.12 arch/riscv/include/uapi/asm/kvm.h
pub const ISA_EXT_TABLE: &[(u64, &str)] = &[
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

// RISC-V AIA KVM Device
const KVM_DEV_TYPE_RISCV_AIA: u32 = 11;
const KVM_DEV_RISCV_AIA_GRP_CONFIG: u32 = 0;
const KVM_DEV_RISCV_AIA_CONFIG_MODE: u64 = 0;
const KVM_DEV_RISCV_AIA_CONFIG_IDS: u64 = 1;
const KVM_DEV_RISCV_AIA_CONFIG_SRCS: u64 = 2;
const KVM_DEV_RISCV_AIA_GRP_ADDR: u32 = 1;
const KVM_DEV_RISCV_AIA_ADDR_APLIC: u64 = 0;
const KVM_DEV_RISCV_AIA_ADDR_IMSIC_BASE: u64 = 1;
const KVM_DEV_RISCV_AIA_GRP_CTRL: u32 = 2;
const KVM_DEV_RISCV_AIA_CTRL_INIT: u64 = 0;

#[repr(C)]
struct KvmUserspaceMemoryRegion {
    slot: u32,
    flags: u32,
    guest_phys_addr: u64,
    memory_size: u64,
    userspace_addr: u64,
}

#[repr(C)]
struct KvmIrqLevel {
    irq: u32,
    level: u32,
}

#[repr(C)]
struct KvmOneReg {
    id: u64,
    addr: u64,
}

#[repr(C)]
struct KvmCreateDevice {
    ty: u32,
    fd: u32,
    flags: u32,
}

#[repr(C)]
struct KvmDeviceAttr {
    flags: u32,
    group: u32,
    attr: u64,
    addr: u64,
}

#[repr(C)]
#[derive(Copy, Clone)]
struct KvmRunMmio {
    phys_addr: u64,
    data: [u8; 8],
    len: u32,
    is_write: u8,
    _pad: [u8; 3],
}

#[repr(C)]
#[derive(Copy, Clone)]
struct KvmRunSystemEvent {
    ty: u32,
    ndata: u32,
    data: [u64; 16],
}

#[repr(C)]
#[derive(Copy, Clone)]
struct KvmRunRiscvSbi {
    extension_id: u64,
    function_id: u64,
    args: [u64; 6],
    ret: [u64; 2],
}

#[repr(C)]
union KvmRunExit {
    mmio: KvmRunMmio,
    system_event: KvmRunSystemEvent,
    riscv_sbi: KvmRunRiscvSbi,
    padding: [u8; 256],
}

#[repr(C)]
struct KvmRun {
    request_interrupt_window: u8,
    immediate_exit: u8,
    padding1: [u8; 6],
    exit_reason: u32,
    ready_for_interrupt_injection: u8,
    if_flag: u8,
    flags: u16,
    cr8: u64,
    apic_base: u64,
    exit: KvmRunExit,
}

fn check_ioctl(ret: c_int, ctx: &str) -> io::Result<c_int> {
    if ret < 0 {
        Err(io::Error::new(
            io::Error::last_os_error().kind(),
            format!("{ctx}: {}", io::Error::last_os_error()),
        ))
    } else {
        Ok(ret)
    }
}

pub struct Kvm {
    fd: c_int,
    vcpu_mmap_size: usize,
}

impl Kvm {
    pub fn open() -> io::Result<Self> {
        let path = CString::new("/dev/kvm").unwrap();
        let fd = check_ioctl(
            unsafe { open(path.as_ptr(), O_RDWR | O_CLOEXEC) },
            "open(/dev/kvm)",
        )?;
        let api = check_ioctl(
            unsafe { ioctl(fd, KVM_GET_API_VERSION, 0) },
            "KVM_GET_API_VERSION",
        )?;
        if api != 12 {
            return Err(io::Error::other(format!(
                "Unsupported KVM API version {api}"
            )));
        }
        let mmap_size = check_ioctl(
            unsafe { ioctl(fd, KVM_GET_VCPU_MMAP_SIZE, 0) },
            "KVM_GET_VCPU_MMAP_SIZE",
        )? as usize;
        Ok(Self {
            fd,
            vcpu_mmap_size: mmap_size,
        })
    }

    pub fn create_vm(&self) -> io::Result<Vm> {
        let vm_fd = check_ioctl(unsafe { ioctl(self.fd, KVM_CREATE_VM, 0) }, "KVM_CREATE_VM")?;
        Ok(Vm {
            fd: vm_fd,
            vcpu_mmap_size: self.vcpu_mmap_size,
        })
    }
}

impl Drop for Kvm {
    fn drop(&mut self) {
        unsafe { close(self.fd) };
    }
}

pub struct Vm {
    fd: c_int,
    vcpu_mmap_size: usize,
}

// KVM VM fd is thread-safe for ioctl(KVM_IRQ_LINE)
unsafe impl Send for Vm {}
unsafe impl Sync for Vm {}

impl Vm {
    pub fn set_user_memory_region(
        &self,
        slot: u32,
        gpa: u64,
        size: u64,
        hva: u64,
    ) -> io::Result<()> {
        let region = KvmUserspaceMemoryRegion {
            slot,
            flags: 0,
            guest_phys_addr: gpa,
            memory_size: size,
            userspace_addr: hva,
        };
        check_ioctl(
            unsafe { ioctl(self.fd, KVM_SET_USER_MEMORY_REGION, &region) },
            "KVM_SET_USER_MEMORY_REGION",
        )?;
        Ok(())
    }

    pub fn create_vcpu(&self, id: u32) -> io::Result<Vcpu> {
        let vcpu_fd = check_ioctl(
            unsafe { ioctl(self.fd, KVM_CREATE_VCPU, id as c_ulong) },
            "KVM_CREATE_VCPU",
        )?;
        let run_ptr = unsafe {
            mmap(
                ptr::null_mut(),
                self.vcpu_mmap_size,
                PROT_READ | PROT_WRITE,
                MAP_SHARED,
                vcpu_fd,
                0,
            )
        };
        if run_ptr == MAP_FAILED {
            unsafe { close(vcpu_fd) };
            return Err(io::Error::last_os_error());
        }
        Ok(Vcpu {
            id,
            fd: vcpu_fd,
            run_ptr: run_ptr as *mut KvmRun,
            mmap_size: self.vcpu_mmap_size,
        })
    }

    pub fn create_aia(
        &self,
        num_vcpus: u32,
        num_ids: u64,
        num_srcs: u64,
        aplic_addr: u64,
        imsic_base_addr: u64,
    ) -> io::Result<AiaDevice> {
        let mut dev = KvmCreateDevice {
            ty: KVM_DEV_TYPE_RISCV_AIA,
            fd: 0,
            flags: 0,
        };
        check_ioctl(
            unsafe { ioctl(self.fd, KVM_CREATE_DEVICE, &mut dev) },
            "KVM_CREATE_DEVICE(AIA)",
        )?;
        let aia = AiaDevice {
            fd: dev.fd as c_int,
        };

        // Linux KVM defaults to AUTO with guest IMSIC files and EMUL without them.
        aia.set_attr(
            KVM_DEV_RISCV_AIA_GRP_CONFIG,
            KVM_DEV_RISCV_AIA_CONFIG_IDS,
            num_ids,
        )?;
        aia.set_attr(
            KVM_DEV_RISCV_AIA_GRP_CONFIG,
            KVM_DEV_RISCV_AIA_CONFIG_SRCS,
            num_srcs,
        )?;
        aia.set_attr(
            KVM_DEV_RISCV_AIA_GRP_ADDR,
            KVM_DEV_RISCV_AIA_ADDR_APLIC,
            aplic_addr,
        )?;
        for cpu in 0..num_vcpus {
            let imsic_addr = imsic_base_addr + (cpu as u64) * 0x1000;
            aia.set_attr(
                KVM_DEV_RISCV_AIA_GRP_ADDR,
                KVM_DEV_RISCV_AIA_ADDR_IMSIC_BASE + (cpu as u64),
                imsic_addr,
            )?;
        }
        aia.set_attr(KVM_DEV_RISCV_AIA_GRP_CTRL, KVM_DEV_RISCV_AIA_CTRL_INIT, 0)?;
        Ok(aia)
    }

    pub fn set_irq_line(&self, irq: u32, level: bool) -> io::Result<()> {
        let irql = KvmIrqLevel {
            irq,
            level: if level { 1 } else { 0 },
        };
        check_ioctl(
            unsafe { ioctl(self.fd, KVM_IRQ_LINE, &irql) },
            "KVM_IRQ_LINE",
        )?;
        Ok(())
    }
}

impl Drop for Vm {
    fn drop(&mut self) {
        unsafe { close(self.fd) };
    }
}

pub struct AiaDevice {
    fd: c_int,
}

impl AiaDevice {
    fn set_attr(&self, group: u32, attr: u64, val: u64) -> io::Result<()> {
        let da = KvmDeviceAttr {
            flags: 0,
            group,
            attr,
            addr: (&val as *const u64) as u64,
        };
        check_ioctl(
            unsafe { ioctl(self.fd, KVM_SET_DEVICE_ATTR, &da) },
            "KVM_SET_DEVICE_ATTR",
        )?;
        Ok(())
    }

    pub fn mode(&self) -> io::Result<u64> {
        let mut val: u64 = 0;
        let da = KvmDeviceAttr {
            flags: 0,
            group: KVM_DEV_RISCV_AIA_GRP_CONFIG,
            attr: KVM_DEV_RISCV_AIA_CONFIG_MODE,
            addr: (&mut val as *mut u64) as u64,
        };
        check_ioctl(
            unsafe { ioctl(self.fd, KVM_GET_DEVICE_ATTR, &da) },
            "KVM_GET_DEVICE_ATTR",
        )?;
        Ok(val)
    }
}

impl Drop for AiaDevice {
    fn drop(&mut self) {
        unsafe { close(self.fd) };
    }
}

pub enum VcpuExit {
    MmioRead {
        addr: u64,
        len: usize,
    },
    MmioWrite {
        addr: u64,
        data: [u8; 8],
        len: usize,
    },
    SystemEvent {
        ty: u32,
    },
    RiscvSbi {
        ext_id: u64,
        func_id: u64,
        args: [u64; 6],
    },
    Intr,
    Unknown(u32),
}

pub struct Vcpu {
    #[allow(dead_code)]
    pub id: u32,
    fd: c_int,
    run_ptr: *mut KvmRun,
    mmap_size: usize,
}

unsafe impl Send for Vcpu {}

impl Vcpu {
    pub fn get_one_reg(&self, id: u64) -> io::Result<u64> {
        let mut val: u64 = 0;
        let reg = KvmOneReg {
            id,
            addr: (&mut val as *mut u64) as u64,
        };
        check_ioctl(
            unsafe { ioctl(self.fd, KVM_GET_ONE_REG, &reg) },
            "KVM_GET_ONE_REG",
        )?;
        Ok(val)
    }

    pub fn set_one_reg(&self, id: u64, val: u64) -> io::Result<()> {
        let reg = KvmOneReg {
            id,
            addr: (&val as *const u64) as u64,
        };
        check_ioctl(
            unsafe { ioctl(self.fd, KVM_SET_ONE_REG, &reg) },
            "KVM_SET_ONE_REG",
        )?;
        Ok(())
    }

    pub fn run(&mut self) -> io::Result<VcpuExit> {
        let ret = unsafe { ioctl(self.fd, KVM_RUN, 0) };
        if ret < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                return Ok(VcpuExit::Intr);
            }
            return Err(err);
        }
        let reason = unsafe { (*self.run_ptr).exit_reason };
        match reason {
            KVM_EXIT_MMIO => {
                let mmio = unsafe { (*self.run_ptr).exit.mmio };
                if mmio.is_write != 0 {
                    Ok(VcpuExit::MmioWrite {
                        addr: mmio.phys_addr,
                        data: mmio.data,
                        len: mmio.len as usize,
                    })
                } else {
                    Ok(VcpuExit::MmioRead {
                        addr: mmio.phys_addr,
                        len: mmio.len as usize,
                    })
                }
            }
            KVM_EXIT_SYSTEM_EVENT => {
                let ev = unsafe { (*self.run_ptr).exit.system_event };
                Ok(VcpuExit::SystemEvent { ty: ev.ty })
            }
            KVM_EXIT_RISCV_SBI => {
                let sbi = unsafe { (*self.run_ptr).exit.riscv_sbi };
                Ok(VcpuExit::RiscvSbi {
                    ext_id: sbi.extension_id,
                    func_id: sbi.function_id,
                    args: sbi.args,
                })
            }
            KVM_EXIT_INTR => Ok(VcpuExit::Intr),
            other => Ok(VcpuExit::Unknown(other)),
        }
    }

    pub fn complete_mmio_read(&mut self, data: &[u8]) {
        unsafe {
            let dst = &mut (*self.run_ptr).exit.mmio.data;
            dst.fill(0);
            let n = data.len().min(8);
            dst[..n].copy_from_slice(&data[..n]);
        }
    }

    pub fn complete_sbi(&mut self, err: u64, val: u64) {
        unsafe {
            (*self.run_ptr).exit.riscv_sbi.ret = [err, val];
        }
    }

    /// Collect enabled ISA string and extension names from KVM ONE_REG.
    pub fn probe_isa(&self) -> io::Result<(String, Vec<String>)> {
        let isa_bits = self.get_one_reg(REG_CONFIG_ISA)?;
        let mut base = String::from("rv64");
        let mut exts = Vec::new();
        for (bit, ch) in [(8, 'i'), (12, 'm'), (0, 'a'), (5, 'f'), (3, 'd'), (2, 'c')] {
            if (isa_bits & (1u64 << bit)) != 0 {
                base.push(ch);
                exts.push(ch.to_string());
            }
        }
        for &(ext_id, name) in ISA_EXT_TABLE {
            if let Ok(1) = self.get_one_reg(reg_isa_ext_single(ext_id)) {
                base.push('_');
                base.push_str(name);
                exts.push(name.to_string());
            }
        }
        Ok((base, exts))
    }
}

impl Drop for Vcpu {
    fn drop(&mut self) {
        unsafe {
            munmap(self.run_ptr as *mut c_void, self.mmap_size);
            close(self.fd);
        }
    }
}
