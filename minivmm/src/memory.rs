//! Guest Physical Memory allocation and RISC-V Linux Image / initrd / FDT loader.

use std::fs;
use std::io;
use std::os::raw::{c_int, c_void};
use std::path::Path;
use std::ptr;

extern "C" {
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

const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const MAP_PRIVATE: c_int = 0x02;
const MAP_ANONYMOUS: c_int = 0x20;
const MAP_FAILED: *mut c_void = !0usize as *mut c_void;

// RISC-V Guest Physical Address Map
pub const APLIC_BASE: u64 = 0x0c00_0000;
pub const APLIC_SIZE: u64 = 0x0000_4000;
pub const UART_BASE: u64 = 0x1000_0000;
pub const UART_SIZE: u64 = 0x0000_0100;
pub const UART_IRQ: u32 = 1;
pub const IMSIC_BASE: u64 = 0x2800_0000;
pub const IMSIC_STRIDE: u64 = 0x0000_1000;
pub const DRAM_BASE: u64 = 0x8000_0000;

pub const AIA_NUM_IDS: u64 = 63;
pub const AIA_NUM_SRCS: u64 = 32;

const ALIGN_2M: u64 = 2 * 1024 * 1024;
const ALIGN_4K: u64 = 4096;

pub fn align_up(val: u64, align: u64) -> u64 {
    (val + align - 1) & !(align - 1)
}

pub struct GuestMemory {
    base_gpa: u64,
    size: usize,
    host_ptr: *mut u8,
}

unsafe impl Send for GuestMemory {}
unsafe impl Sync for GuestMemory {}

impl GuestMemory {
    pub fn new(base_gpa: u64, size: usize) -> io::Result<Self> {
        let ptr = unsafe {
            mmap(
                ptr::null_mut(),
                size,
                PROT_READ | PROT_WRITE,
                MAP_PRIVATE | MAP_ANONYMOUS,
                -1,
                0,
            )
        };
        if ptr == MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        Ok(Self {
            base_gpa,
            size,
            host_ptr: ptr as *mut u8,
        })
    }

    pub fn base_gpa(&self) -> u64 {
        self.base_gpa
    }

    pub fn size(&self) -> u64 {
        self.size as u64
    }

    pub fn host_addr(&self) -> u64 {
        self.host_ptr as u64
    }

    pub fn write_bytes(&self, gpa: u64, data: &[u8]) -> io::Result<()> {
        if gpa < self.base_gpa {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "GPA below DRAM_BASE"));
        }
        let off = (gpa - self.base_gpa) as usize;
        if off.checked_add(data.len()).map_or(true, |end| end > self.size) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "Write exceeds guest RAM"));
        }
        unsafe {
            ptr::copy_nonoverlapping(data.as_ptr(), self.host_ptr.add(off), data.len());
        }
        Ok(())
    }

    /// Read a byte slice from guest memory (used for SBI DBCN string output).
    pub fn read_bytes(&self, gpa: u64, buf: &mut [u8]) -> io::Result<()> {
        if gpa < self.base_gpa {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "GPA below DRAM_BASE"));
        }
        let off = (gpa - self.base_gpa) as usize;
        if off.checked_add(buf.len()).map_or(true, |end| end > self.size) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "Read exceeds guest RAM"));
        }
        unsafe {
            ptr::copy_nonoverlapping(self.host_ptr.add(off), buf.as_mut_ptr(), buf.len());
        }
        Ok(())
    }

    /// Load a RISC-V Linux `Image` binary according to Documentation/arch/riscv/boot-image-header.rst.
    /// Returns (kernel_entry_gpa, kernel_end_gpa).
    pub fn load_kernel_image(&self, path: &Path) -> io::Result<(u64, u64)> {
        let bytes = fs::read(path)?;
        if bytes.len() < 64 {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Kernel Image too small"));
        }
        let text_offset = u64::from_le_bytes(bytes[8..16].try_into().unwrap());
        let image_size = u64::from_le_bytes(bytes[16..24].try_into().unwrap());
        let magic = &bytes[48..53];
        if magic != b"RISCV" {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("Invalid RISC-V Image magic: {:?}", magic),
            ));
        }

        let offset = if text_offset == 0 { ALIGN_2M } else { text_offset };
        let entry_gpa = self.base_gpa + offset;
        let effective_size = image_size.max(bytes.len() as u64);
        self.write_bytes(entry_gpa, &bytes)?;
        let end_gpa = align_up(entry_gpa + effective_size, ALIGN_2M);
        Ok((entry_gpa, end_gpa))
    }

    /// Load optional initramfs right after kernel footprint (2 MiB aligned).
    /// Returns (start_gpa, end_gpa).
    pub fn load_initrd(&self, path: &Path, after_gpa: u64) -> io::Result<(u64, u64)> {
        let bytes = fs::read(path)?;
        let start = align_up(after_gpa, ALIGN_2M);
        self.write_bytes(start, &bytes)?;
        let end = start + (bytes.len() as u64);
        Ok((start, end))
    }

    /// Load FDT near the top of guest RAM (4 KiB aligned).
    pub fn load_fdt(&self, dtb: &[u8]) -> io::Result<u64> {
        let reserve = align_up((dtb.len() as u64).max(64 * 1024), ALIGN_4K);
        let fdt_gpa = (self.base_gpa + self.size as u64 - reserve) & !(ALIGN_4K - 1);
        self.write_bytes(fdt_gpa, dtb)?;
        Ok(fdt_gpa)
    }
}

impl Drop for GuestMemory {
    fn drop(&mut self) {
        unsafe {
            munmap(self.host_ptr as *mut c_void, self.size);
        }
    }
}
