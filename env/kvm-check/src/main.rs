//! Phase 1 Verification Program: RISC-V KVM Environment & First vCPU Execution
//!
//! Zero external crate dependencies; directly invokes Linux 6.12 RISC-V KVM UAPI
//! ioctls via musl libc to verify:
//!   1. /dev/kvm API version (== 12) and key RISC-V KVM capabilities
//!   2. VM & vCPU creation, ISA/timer register inspection via KVM_GET_ONE_REG
//!   3. RISC-V AIA (APLIC + IMSIC) in-kernel irqchip creation & initialization
//!   4. Guest RAM mapping at 0x8000_0000 and real RV64I guest code execution
//!      performing MMIO writes (KVM_EXIT_MMIO), memory computation, and
//!      SBI SRST shutdown (KVM_EXIT_SYSTEM_EVENT).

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
const MAP_PRIVATE: c_int = 0x02;
const MAP_ANONYMOUS: c_int = 0x20;
const MAP_FAILED: *mut c_void = !0usize as *mut c_void;

// Generic Linux _IO/_IOW/_IOR/_IOWR helpers (asm-generic/ioctl.h, used by riscv64)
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
const KVM_CHECK_EXTENSION: c_ulong = io_req(KVMIO, 0x03);
const KVM_GET_VCPU_MMAP_SIZE: c_ulong = io_req(KVMIO, 0x04);
const KVM_CREATE_VCPU: c_ulong = io_req(KVMIO, 0x41);
const KVM_SET_USER_MEMORY_REGION: c_ulong = iow_req::<KvmUserspaceMemoryRegion>(KVMIO, 0x46);
const KVM_RUN: c_ulong = io_req(KVMIO, 0x80);
const KVM_GET_ONE_REG: c_ulong = iow_req::<KvmOneReg>(KVMIO, 0xab);
const KVM_SET_ONE_REG: c_ulong = iow_req::<KvmOneReg>(KVMIO, 0xac);
const KVM_CREATE_DEVICE: c_ulong = iowr_req::<KvmCreateDevice>(KVMIO, 0xe0);
const KVM_SET_DEVICE_ATTR: c_ulong = iow_req::<KvmDeviceAttr>(KVMIO, 0xe1);
const KVM_GET_DEVICE_ATTR: c_ulong = iow_req::<KvmDeviceAttr>(KVMIO, 0xe2);

// KVM capabilities
const KVM_CAP_USER_MEMORY: c_ulong = 3;
const KVM_CAP_MP_STATE: c_ulong = 14;
const KVM_CAP_IRQFD: c_ulong = 32;
const KVM_CAP_IOEVENTFD: c_ulong = 36;
const KVM_CAP_MAX_VCPUS: c_ulong = 66;
const KVM_CAP_ONE_REG: c_ulong = 70;
const KVM_CAP_DEVICE_CTRL: c_ulong = 89;

// KVM exit reasons
const KVM_EXIT_MMIO: u32 = 6;
const KVM_EXIT_SYSTEM_EVENT: u32 = 24;
const KVM_EXIT_RISCV_SBI: u32 = 35;

// RISC-V KVM register IDs (arch/riscv/include/uapi/asm/kvm.h)
const KVM_REG_RISCV: u64 = 0x8000_0000_0000_0000;
const KVM_REG_SIZE_U64: u64 = 0x0030_0000_0000_0000;
const KVM_REG_RISCV_CONFIG: u64 = 0x01 << 24;
const KVM_REG_RISCV_CORE: u64 = 0x02 << 24;
const KVM_REG_RISCV_TIMER: u64 = 0x04 << 24;

const REG_CONFIG_ISA: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CONFIG;
const REG_CORE_PC: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CORE;
const REG_CORE_A0: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CORE | 10;
const REG_CORE_MODE: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_CORE | 32;
const REG_TIMER_FREQ: u64 = KVM_REG_RISCV | KVM_REG_SIZE_U64 | KVM_REG_RISCV_TIMER;

// RISC-V AIA device (linux/kvm.h & arch/riscv/include/uapi/asm/kvm.h)
const KVM_DEV_TYPE_RISCV_AIA: u32 = 11;
const KVM_DEV_RISCV_AIA_GRP_CONFIG: u32 = 0;
const KVM_DEV_RISCV_AIA_CONFIG_MODE: u64 = 0;
const KVM_DEV_RISCV_AIA_CONFIG_IDS: u64 = 1;
const KVM_DEV_RISCV_AIA_CONFIG_SRCS: u64 = 2;
const KVM_DEV_RISCV_AIA_GRP_ADDR: u32 = 1;
const KVM_DEV_RISCV_AIA_ADDR_APLIC: u64 = 0;
const KVM_DEV_RISCV_AIA_ADDR_IMSIC_0: u64 = 1;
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
union KvmRunExit {
    mmio: KvmRunMmio,
    system_event: KvmRunSystemEvent,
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

fn check_ret(ret: c_int, ctx: &str) -> c_int {
    if ret < 0 {
        panic!("{ctx} failed: {}", io::Error::last_os_error());
    }
    ret
}

fn get_one_reg(vcpu_fd: c_int, id: u64) -> u64 {
    let mut val: u64 = 0;
    let reg = KvmOneReg {
        id,
        addr: (&mut val as *mut u64) as u64,
    };
    unsafe {
        check_ret(ioctl(vcpu_fd, KVM_GET_ONE_REG, &reg), "KVM_GET_ONE_REG");
    }
    val
}

fn set_one_reg(vcpu_fd: c_int, id: u64, val: u64) {
    let mut v = val;
    let reg = KvmOneReg {
        id,
        addr: (&mut v as *mut u64) as u64,
    };
    unsafe {
        check_ret(ioctl(vcpu_fd, KVM_SET_ONE_REG, &reg), "KVM_SET_ONE_REG");
    }
}

fn set_dev_attr(dev_fd: c_int, group: u32, attr: u64, val: &u64) {
    let da = KvmDeviceAttr {
        flags: 0,
        group,
        attr,
        addr: (val as *const u64) as u64,
    };
    unsafe {
        check_ret(
            ioctl(dev_fd, KVM_SET_DEVICE_ATTR, &da),
            "KVM_SET_DEVICE_ATTR",
        );
    }
}

fn get_dev_attr(dev_fd: c_int, group: u32, attr: u64) -> u64 {
    let mut val: u64 = 0;
    let da = KvmDeviceAttr {
        flags: 0,
        group,
        attr,
        addr: (&mut val as *mut u64) as u64,
    };
    unsafe {
        check_ret(
            ioctl(dev_fd, KVM_GET_DEVICE_ATTR, &da),
            "KVM_GET_DEVICE_ATTR",
        );
    }
    val
}

/// Encode RV64I guest code that:
/// 1. Writes every byte of `msg` to MMIO address 0x1000_0000 (triggers KVM_EXIT_MMIO)
/// 2. Computes 0x1234 + 0x5678 = 0x68ac and stores it at GPA 0x8000_1000
/// 3. Invokes SBI SRST Shutdown (ecall, a7=0x53525354, a6=0, a0=0, a1=0)
fn build_guest_program(msg: &[u8]) -> Vec<u32> {
    let mut code = Vec::new();
    // lui t0, 0x10000  (t0 = x5 = 0x1000_0000)
    code.push((0x10000u32 << 12) | (5 << 7) | 0x37);

    for &b in msg {
        // addi t1, zero, b  (t1 = x6)
        code.push(((b as u32) << 20) | (6 << 7) | 0x13);
        // sb t1, 0(t0)
        code.push((6 << 20) | (5 << 15) | 0x23);
    }

    // Compute 0x1234 + 0x5678 into a0 (x10), store to 0x8000_1000:
    // lui t2, 0x1 (t2 = x7 = 0x1000); addi t2, t2, 0x234 -> 0x1234
    code.push((0x1u32 << 12) | (7 << 7) | 0x37);
    code.push((0x234u32 << 20) | (7 << 15) | (7 << 7) | 0x13);
    // lui t3, 0x5 (t3 = x28 = 0x5000); addi t3, t3, 0x678 -> 0x5678
    code.push((0x5u32 << 12) | (28 << 7) | 0x37);
    code.push((0x678u32 << 20) | (28 << 15) | (28 << 7) | 0x13);
    // add a0, t2, t3  (rd=10, rs1=7, rs2=28, op=0x33)
    code.push((28 << 20) | (7 << 15) | (10 << 7) | 0x33);

    // Build GPA 0x8000_1000 in t4 (x29) without sign-extension issues:
    // lui t4, 0x40000 -> 0x4000_0000; slli t4, t4, 1 -> 0x8000_0000
    // lui t5, 0x1 -> 0x1000; add t4, t4, t5 -> 0x8000_1000
    code.push((0x40000u32 << 12) | (29 << 7) | 0x37);
    code.push((1u32 << 20) | (29 << 15) | (1 << 12) | (29 << 7) | 0x13); // slli t4, t4, 1
    code.push((0x1u32 << 12) | (30 << 7) | 0x37); // lui t5, 1
    code.push((30 << 20) | (29 << 15) | (29 << 7) | 0x33); // add t4, t4, t5
                                                           // sd a0, 0(t4)  (rs2=10, rs1=29, funct3=3, op=0x23)
    code.push((10 << 20) | (29 << 15) | (3 << 12) | 0x23);

    // SBI SRST Shutdown: a7 (x17) = 0x5352_5354, a6 (x16) = 0, a0 (x10) = 0, a1 (x11) = 0
    // lui a7, 0x53525; addi a7, a7, 0x354
    code.push((0x53525u32 << 12) | (17 << 7) | 0x37);
    code.push((0x354u32 << 20) | (17 << 15) | (17 << 7) | 0x13);
    code.push((16 << 7) | 0x13); // addi a6, zero, 0
    code.push((10 << 7) | 0x13); // addi a0, zero, 0 (SHUTDOWN)
    code.push((11 << 7) | 0x13); // addi a1, zero, 0 (NO_REASON)
    code.push(0x0000_0073); // ecall

    code
}

fn main() {
    println!("=== Phase 1: RISC-V KVM Environment & First vCPU Check ===");

    let kvm_path = CString::new("/dev/kvm").unwrap();
    let kvm_fd = unsafe {
        check_ret(
            open(kvm_path.as_ptr(), O_RDWR | O_CLOEXEC),
            "open(/dev/kvm)",
        )
    };

    let api_ver =
        unsafe { check_ret(ioctl(kvm_fd, KVM_GET_API_VERSION, 0), "KVM_GET_API_VERSION") };
    println!("[1/5] KVM API version: {api_ver}");
    assert_eq!(api_ver, 12, "Expected KVM API version 12");

    let caps = [
        ("USER_MEMORY", KVM_CAP_USER_MEMORY),
        ("ONE_REG", KVM_CAP_ONE_REG),
        ("MAX_VCPUS", KVM_CAP_MAX_VCPUS),
        ("MP_STATE", KVM_CAP_MP_STATE),
        ("IOEVENTFD", KVM_CAP_IOEVENTFD),
        ("IRQFD", KVM_CAP_IRQFD),
        ("DEVICE_CTRL", KVM_CAP_DEVICE_CTRL),
    ];
    print!("[1/5] KVM capabilities:");
    for (name, cap) in caps {
        let val = unsafe { ioctl(kvm_fd, KVM_CHECK_EXTENSION, cap) };
        print!(" {name}={val}");
    }
    println!();

    let vm_fd = unsafe { check_ret(ioctl(kvm_fd, KVM_CREATE_VM, 0), "KVM_CREATE_VM") };
    println!("[2/5] Created KVM VM (fd={vm_fd})");

    // Map 1 MiB guest RAM at GPA 0x8000_0000
    let mem_size: usize = 1024 * 1024;
    let guest_base: u64 = 0x8000_0000;
    let mem_ptr = unsafe {
        mmap(
            ptr::null_mut(),
            mem_size,
            PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS,
            -1,
            0,
        )
    };
    assert_ne!(mem_ptr, MAP_FAILED, "mmap guest RAM failed");

    let region = KvmUserspaceMemoryRegion {
        slot: 0,
        flags: 0,
        guest_phys_addr: guest_base,
        memory_size: mem_size as u64,
        userspace_addr: mem_ptr as u64,
    };
    unsafe {
        check_ret(
            ioctl(vm_fd, KVM_SET_USER_MEMORY_REGION, &region),
            "KVM_SET_USER_MEMORY_REGION",
        );
    }
    println!("[2/5] Mapped {mem_size} bytes guest RAM at GPA {guest_base:#x}");

    // Write RV64I test payload into GPA 0x8000_0000
    let expected_msg = b"Hello from RISC-V KVM vCPU!\n";
    let code = build_guest_program(expected_msg);
    unsafe {
        let dst = mem_ptr as *mut u32;
        for (i, &insn) in code.iter().enumerate() {
            ptr::write_volatile(dst.add(i), insn.to_le());
        }
    }

    // Create vCPU 0
    let vcpu_fd = unsafe { check_ret(ioctl(vm_fd, KVM_CREATE_VCPU, 0), "KVM_CREATE_VCPU") };
    let isa = get_one_reg(vcpu_fd, REG_CONFIG_ISA);
    let freq = get_one_reg(vcpu_fd, REG_TIMER_FREQ);
    let mode = get_one_reg(vcpu_fd, REG_CORE_MODE);
    println!(
        "[3/5] Created vCPU 0 (fd={vcpu_fd}): ISA={isa:#x}, timer_freq={freq} Hz, priv_mode={mode}"
    );

    // Create & initialize RISC-V AIA in-kernel interrupt controller (APLIC + IMSIC)
    let mut aia_dev = KvmCreateDevice {
        ty: KVM_DEV_TYPE_RISCV_AIA,
        fd: 0,
        flags: 0,
    };
    unsafe {
        check_ret(
            ioctl(vm_fd, KVM_CREATE_DEVICE, &mut aia_dev),
            "KVM_CREATE_DEVICE(RISCV_AIA)",
        );
    }
    let aia_fd = aia_dev.fd as c_int;
    // Linux KVM defaults to AUTO with guest IMSIC files and EMUL without them.
    set_dev_attr(
        aia_fd,
        KVM_DEV_RISCV_AIA_GRP_CONFIG,
        KVM_DEV_RISCV_AIA_CONFIG_IDS,
        &63,
    );
    set_dev_attr(
        aia_fd,
        KVM_DEV_RISCV_AIA_GRP_CONFIG,
        KVM_DEV_RISCV_AIA_CONFIG_SRCS,
        &32,
    );
    set_dev_attr(
        aia_fd,
        KVM_DEV_RISCV_AIA_GRP_ADDR,
        KVM_DEV_RISCV_AIA_ADDR_APLIC,
        &0x0c00_0000,
    );
    set_dev_attr(
        aia_fd,
        KVM_DEV_RISCV_AIA_GRP_ADDR,
        KVM_DEV_RISCV_AIA_ADDR_IMSIC_0,
        &0x2800_0000,
    );
    let aia_mode = get_dev_attr(
        aia_fd,
        KVM_DEV_RISCV_AIA_GRP_CONFIG,
        KVM_DEV_RISCV_AIA_CONFIG_MODE,
    );
    let init_dummy: u64 = 0;
    set_dev_attr(
        aia_fd,
        KVM_DEV_RISCV_AIA_GRP_CTRL,
        KVM_DEV_RISCV_AIA_CTRL_INIT,
        &init_dummy,
    );
    let mode_str = match aia_mode {
        0 => "EMUL",
        1 => "HWACCEL",
        2 => "AUTO",
        _ => "UNKNOWN",
    };
    println!("[4/5] Initialized KVM RISC-V AIA irqchip (fd={aia_fd}, mode={mode_str}({aia_mode}), APLIC=0x0c000000, IMSIC0=0x28000000)");

    // Map kvm_run struct
    let mmap_size = unsafe {
        check_ret(
            ioctl(kvm_fd, KVM_GET_VCPU_MMAP_SIZE, 0),
            "KVM_GET_VCPU_MMAP_SIZE",
        )
    } as usize;
    let run_ptr = unsafe {
        mmap(
            ptr::null_mut(),
            mmap_size,
            PROT_READ | PROT_WRITE,
            MAP_SHARED,
            vcpu_fd,
            0,
        )
    };
    assert_ne!(run_ptr, MAP_FAILED, "mmap kvm_run failed");
    let kvm_run = run_ptr as *mut KvmRun;

    // Set initial PC = 0x8000_0000
    set_one_reg(vcpu_fd, REG_CORE_PC, guest_base);
    println!("[5/5] Entering KVM_RUN loop at PC={guest_base:#x} ...");

    let mut mmio_out: Vec<u8> = Vec::new();
    let mut exit_count: usize = 0;
    let shutdown_ok;

    loop {
        unsafe {
            check_ret(ioctl(vcpu_fd, KVM_RUN, 0), "KVM_RUN");
        }
        exit_count += 1;
        let reason = unsafe { (*kvm_run).exit_reason };
        match reason {
            KVM_EXIT_MMIO => {
                let mmio = unsafe { (*kvm_run).exit.mmio };
                if mmio.is_write != 0 && mmio.phys_addr == 0x1000_0000 && mmio.len == 1 {
                    mmio_out.push(mmio.data[0]);
                } else {
                    panic!(
                        "Unexpected MMIO: addr={:#x} len={} is_write={}",
                        mmio.phys_addr, mmio.len, mmio.is_write
                    );
                }
            }
            KVM_EXIT_SYSTEM_EVENT => {
                let ev = unsafe { (*kvm_run).exit.system_event };
                println!("[5/5] Received KVM_EXIT_SYSTEM_EVENT (type={}, ndata={}) after {exit_count} exits", ev.ty, ev.ndata);
                assert_eq!(ev.ty, 1, "Expected KVM_SYSTEM_EVENT_SHUTDOWN (1)");
                shutdown_ok = true;
                break;
            }
            KVM_EXIT_RISCV_SBI => {
                panic!("Unexpected unhandled KVM_EXIT_RISCV_SBI exit");
            }
            other => {
                let pc = get_one_reg(vcpu_fd, REG_CORE_PC);
                panic!("Unexpected KVM exit reason={other} at PC={pc:#x}");
            }
        }
        assert!(exit_count < 1024, "Too many vCPU exits without shutdown");
    }

    let result_word =
        unsafe { ptr::read_volatile((mem_ptr as *const u8).add(0x1000) as *const u64) };
    let final_pc = get_one_reg(vcpu_fd, REG_CORE_PC);
    let final_a0 = get_one_reg(vcpu_fd, REG_CORE_A0);
    let captured = String::from_utf8_lossy(&mmio_out);

    println!("[5/5] Guest MMIO output : {:?}", captured);
    println!("[5/5] Guest RAM[0x1000] : {result_word:#x} (expected 0x68ac)");
    println!("[5/5] Final vCPU state  : PC={final_pc:#x}, a0={final_a0:#x}");

    assert!(shutdown_ok);
    assert_eq!(
        mmio_out.as_slice(),
        expected_msg,
        "Guest MMIO output mismatch"
    );
    assert_eq!(result_word, 0x68ac, "Guest computation result mismatch");

    unsafe {
        munmap(run_ptr, mmap_size);
        munmap(mem_ptr, mem_size);
        close(aia_fd);
        close(vcpu_fd);
        close(vm_fd);
        close(kvm_fd);
    }

    println!("=== PHASE 1 PASS: RISC-V KVM + AIA + vCPU Execution Verified! ===");
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::offset_of;

    #[test]
    fn kvm_run_offsets_match_linux_uapi() {
        // We map only the prefix of struct kvm_run, through its exit union.
        assert_eq!(offset_of!(KvmRun, exit_reason), 8);
        assert_eq!(offset_of!(KvmRun, exit), 32);
        assert_eq!(offset_of!(KvmRunMmio, data), 8);
        assert_eq!(offset_of!(KvmRunMmio, len), 16);
        assert_eq!(offset_of!(KvmRunMmio, is_write), 20);
        assert_eq!(size_of::<KvmDeviceAttr>(), 24);
        assert_eq!(size_of::<KvmUserspaceMemoryRegion>(), 32);
    }
}
