//! Phase 2: Standalone Rust MiniVMM booting RISC-V Linux on KVM + AIA.
//!
//! Usage:
//!   minivmm --kernel <Image> [--initrd <initramfs.cpio.gz>] [--mem <MiB>]
//!           [--cmdline <bootargs>] [--dump-dtb <file>]

mod fdt;
mod kvm;
mod memory;
mod uart;

use std::env;
use std::ffi::OsString;
use std::fs;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use fdt::{build_fdt, FdtConfig};
use kvm::{
    Kvm, VcpuExit, REG_CONFIG_SATP_MODE, REG_CONFIG_ZICBOM_BLOCK_SIZE,
    REG_CONFIG_ZICBOZ_BLOCK_SIZE, REG_CORE_A0, REG_CORE_A1, REG_CORE_PC, REG_TIMER_FREQ,
};
use memory::{
    GuestMemory, AIA_NUM_IDS, AIA_NUM_SRCS, APLIC_BASE, DRAM_BASE, IMSIC_BASE, UART_BASE, UART_SIZE,
};
use uart::Uart16550;

const SBI_EXT_0_1_CONSOLE_PUTCHAR: u64 = 0x01;
const SBI_EXT_0_1_CONSOLE_GETCHAR: u64 = 0x02;
const SBI_EXT_DBCN: u64 = 0x4442_434e;
const SBI_SUCCESS: u64 = 0;
const SBI_ERR_NOT_SUPPORTED: u64 = (-2i64) as u64;

const MIB: usize = 1024 * 1024;
const USAGE: &str = "Usage: minivmm --kernel <Image> [--initrd <cpio.gz>] [--mem <MiB>] [--cmdline <str>] [--dump-dtb <path>]";

struct CliArgs {
    kernel: PathBuf,
    initrd: Option<PathBuf>,
    mem_bytes: usize,
    cmdline: String,
    dump_dtb: Option<PathBuf>,
}

fn parse_args(mut args: impl Iterator<Item = OsString>) -> Result<Option<CliArgs>, String> {
    let mut kernel: Option<PathBuf> = None;
    let mut initrd: Option<PathBuf> = None;
    let mut mem_bytes = 128 * MIB;
    let mut cmdline = String::from("console=ttyS0 earlycon=sbi rdinit=/init");
    let mut dump_dtb: Option<PathBuf> = None;

    while let Some(arg) = args.next() {
        let flag = arg.to_string_lossy();
        let mut value = || {
            args.next()
                .filter(|v| !v.as_encoded_bytes().starts_with(b"--") && v != "-h")
                .ok_or_else(|| format!("{flag} requires a value"))
        };
        match flag.as_ref() {
            "--kernel" => kernel = Some(value()?.into()),
            "--initrd" => initrd = Some(value()?.into()),
            "--mem" => {
                mem_bytes = value()?
                    .to_str()
                    .and_then(|s| s.parse::<usize>().ok())
                    .and_then(|mib| mib.checked_mul(MIB))
                    .filter(|&bytes| bytes != 0 && bytes <= isize::MAX as usize)
                    .ok_or("--mem must specify a positive, addressable size in MiB")?;
            }
            "--cmdline" => {
                cmdline = value()?
                    .into_string()
                    .map_err(|_| "--cmdline must be UTF-8")?;
            }
            "--dump-dtb" => dump_dtb = Some(value()?.into()),
            "-h" | "--help" => return Ok(None),
            other => return Err(format!("Unknown argument: {other}")),
        }
    }

    Ok(Some(CliArgs {
        kernel: kernel.ok_or("Missing required --kernel <Image>")?,
        initrd,
        mem_bytes,
        cmdline,
        dump_dtb,
    }))
}

fn satp_mode_to_mmu_type(satp_mode: u64) -> &'static str {
    match satp_mode {
        8 => "riscv,sv39",
        9 => "riscv,sv48",
        10 => "riscv,sv57",
        _ => "riscv,sv48",
    }
}

fn main() -> io::Result<()> {
    let cli = match parse_args(env::args_os().skip(1)) {
        Ok(Some(cli)) => cli,
        Ok(None) => {
            println!("{USAGE}");
            return Ok(());
        }
        Err(message) => {
            eprintln!("{message}\n{USAGE}");
            std::process::exit(2);
        }
    };
    let num_vcpus: u32 = 1;

    eprintln!(
        "[minivmm] Starting RISC-V MiniVMM: kernel={}, mem={} MiB",
        cli.kernel.display(),
        cli.mem_bytes / MIB
    );

    let kvm = Kvm::open()?;
    let vm = Arc::new(kvm.create_vm()?);

    let guest_mem = GuestMemory::new(DRAM_BASE, cli.mem_bytes)?;
    vm.set_user_memory_region(
        0,
        guest_mem.base_gpa(),
        guest_mem.size(),
        guest_mem.host_addr(),
    )?;

    let (kernel_entry, kernel_end) = guest_mem.load_kernel_image(&fs::read(&cli.kernel)?)?;
    let initrd_range = match &cli.initrd {
        Some(path) => Some(guest_mem.load_initrd(&fs::read(path)?, kernel_end)?),
        None => None,
    };
    eprintln!(
        "[minivmm] Loaded kernel at {kernel_entry:#x} (end {kernel_end:#x}), initrd={:x?}",
        initrd_range
    );

    let mut vcpu = vm.create_vcpu(0)?;
    let timer_freq = vcpu.get_one_reg(REG_TIMER_FREQ)? as u32;
    let satp_mode = vcpu.get_one_reg(REG_CONFIG_SATP_MODE).unwrap_or(9);
    let mmu_type = satp_mode_to_mmu_type(satp_mode);
    let (isa_string, isa_exts) = vcpu.probe_isa()?;
    let cbom_sz = vcpu
        .get_one_reg(REG_CONFIG_ZICBOM_BLOCK_SIZE)
        .ok()
        .map(|v| v as u32);
    let cboz_sz = vcpu
        .get_one_reg(REG_CONFIG_ZICBOZ_BLOCK_SIZE)
        .ok()
        .map(|v| v as u32);
    eprintln!(
        "[minivmm] vCPU 0 probed: timer={} Hz, mmu={}, isa={}",
        timer_freq, mmu_type, isa_string
    );

    let aia = vm.create_aia(num_vcpus, AIA_NUM_IDS, AIA_NUM_SRCS, APLIC_BASE, IMSIC_BASE)?;
    eprintln!(
        "[minivmm] KVM AIA initialized (mode={}, APLIC={:#x}, IMSIC0={:#x})",
        aia.mode().unwrap_or(99),
        APLIC_BASE,
        IMSIC_BASE
    );

    let dtb = build_fdt(&FdtConfig {
        num_vcpus,
        mem_size: guest_mem.size(),
        timer_freq,
        isa_string: &isa_string,
        isa_extensions: &isa_exts,
        mmu_type,
        cbom_block_size: cbom_sz,
        cboz_block_size: cboz_sz,
        cmdline: &cli.cmdline,
        initrd: initrd_range,
    });
    let payload_end = initrd_range.map_or(kernel_end, |(_, end)| end);
    let fdt_gpa = guest_mem.load_fdt(&dtb, payload_end)?;
    if let Some(dtb_path) = &cli.dump_dtb {
        fs::write(dtb_path, &dtb)?;
        eprintln!(
            "[minivmm] Dumped FDT ({} bytes) to {}",
            dtb.len(),
            dtb_path.display()
        );
    }
    eprintln!(
        "[minivmm] Loaded FDT ({} bytes) at GPA {fdt_gpa:#x}",
        dtb.len()
    );

    vcpu.set_one_reg(REG_CORE_PC, kernel_entry)?;
    vcpu.set_one_reg(REG_CORE_A0, 0)?;
    vcpu.set_one_reg(REG_CORE_A1, fdt_gpa)?;

    let uart = Arc::new(Mutex::new(Uart16550::new(Arc::clone(&vm))));
    let stop_flag = Arc::new(AtomicBool::new(false));
    {
        let uart_rx = Arc::clone(&uart);
        let stop = Arc::clone(&stop_flag);
        thread::spawn(move || {
            let mut stdin = io::stdin().lock();
            let mut buf = [0u8; 64];
            while !stop.load(Ordering::Relaxed) {
                match stdin.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        let mut u = uart_rx.lock().unwrap();
                        u.push_input(&buf[..n]);
                    }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                }
            }
        });
    }

    eprintln!("[minivmm] Entering vCPU 0 KVM_RUN loop...");
    let _keep_aia_alive = aia;

    loop {
        match vcpu.run()? {
            VcpuExit::MmioWrite { addr, data, len } => {
                if (UART_BASE..UART_BASE + UART_SIZE).contains(&addr) && len >= 1 {
                    let mut u = uart.lock().unwrap();
                    u.mmio_write(addr - UART_BASE, data[0]);
                }
            }
            VcpuExit::MmioRead { addr, len } => {
                let mut resp = [0u8; 8];
                if (UART_BASE..UART_BASE + UART_SIZE).contains(&addr) && len >= 1 {
                    let mut u = uart.lock().unwrap();
                    resp[0] = u.mmio_read(addr - UART_BASE);
                }
                vcpu.complete_mmio_read(&resp[..len.min(8)]);
            }
            VcpuExit::RiscvSbi {
                ext_id,
                func_id,
                args,
            } => match ext_id {
                SBI_EXT_0_1_CONSOLE_PUTCHAR => {
                    let ch = (args[0] & 0xff) as u8;
                    let mut out = io::stdout().lock();
                    let _ = out.write_all(&[ch]);
                    let _ = out.flush();
                    vcpu.complete_sbi(SBI_SUCCESS, 0);
                }
                SBI_EXT_0_1_CONSOLE_GETCHAR => {
                    vcpu.complete_sbi((-1i64) as u64, 0);
                }
                SBI_EXT_DBCN => {
                    if func_id == 0 {
                        let num = (args[0] as usize).min(4096);
                        let gpa = args[1] | (args[2] << 32);
                        let mut tmp = vec![0u8; num];
                        if guest_mem.read_bytes(gpa, &mut tmp).is_ok() {
                            let mut out = io::stdout().lock();
                            let _ = out.write_all(&tmp);
                            let _ = out.flush();
                            vcpu.complete_sbi(SBI_SUCCESS, num as u64);
                        } else {
                            vcpu.complete_sbi(SBI_ERR_NOT_SUPPORTED, 0);
                        }
                    } else if func_id == 2 {
                        let ch = (args[0] & 0xff) as u8;
                        let mut out = io::stdout().lock();
                        let _ = out.write_all(&[ch]);
                        let _ = out.flush();
                        vcpu.complete_sbi(SBI_SUCCESS, 0);
                    } else {
                        vcpu.complete_sbi(SBI_ERR_NOT_SUPPORTED, 0);
                    }
                }
                _ => {
                    vcpu.complete_sbi(SBI_ERR_NOT_SUPPORTED, 0);
                }
            },
            VcpuExit::SystemEvent { ty } => {
                eprintln!("\n[minivmm] Guest SystemEvent (type={ty}: 1=shutdown, 2=reset), exiting cleanly.");
                stop_flag.store(true, Ordering::Relaxed);
                break;
            }
            VcpuExit::Intr => continue,
            VcpuExit::Unknown(reason) => {
                let pc = vcpu.get_one_reg(REG_CORE_PC).unwrap_or(0);
                eprintln!("\n[minivmm] Unexpected KVM exit reason={reason} at PC={pc:#x}");
                stop_flag.store(true, Ordering::Relaxed);
                return Err(io::Error::other(format!("Unexpected KVM exit {reason}")));
            }
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(args: &[&str]) -> Result<Option<CliArgs>, String> {
        parse_args(args.iter().map(OsString::from))
    }

    #[test]
    fn defaults_and_help() {
        assert!(parse(&["--help"]).unwrap().is_none());
        let cli = parse(&["--kernel", "Image"]).unwrap().unwrap();
        assert_eq!(cli.mem_bytes, 128 * MIB);
        assert_eq!(cli.kernel, PathBuf::from("Image"));
    }

    #[test]
    fn reject_missing_values_and_unknown_options() {
        assert!(parse(&[]).is_err());
        assert!(parse(&["--kernel", "--mem", "128"]).is_err());
        for flag in [
            "--kernel",
            "--initrd",
            "--mem",
            "--cmdline",
            "--dump-dtb",
            "--bad",
        ] {
            assert!(parse(&["--kernel", "Image", flag]).is_err(), "{flag}");
        }
    }

    #[test]
    fn reject_invalid_or_wrapping_memory_sizes() {
        let overflow = (usize::MAX / MIB + 2).to_string();
        for size in ["0", "abc", "-1", &overflow] {
            assert!(
                parse(&["--kernel", "Image", "--mem", size]).is_err(),
                "{size}"
            );
        }
    }
}
