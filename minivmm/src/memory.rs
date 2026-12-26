//! Guest Physical Memory allocation and RISC-V Linux Image / initrd / FDT loader.

use std::io;
use std::os::raw::{c_int, c_void};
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

pub struct GuestMemory {
    base_gpa: u64,
    size: usize,
    host_ptr: *mut u8,
}

impl GuestMemory {
    pub fn new(base_gpa: u64, size: usize) -> io::Result<Self> {
        if size == 0 || size > isize::MAX as usize || base_gpa.checked_add(size as u64).is_none() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid guest RAM range",
            ));
        }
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
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "GPA below DRAM_BASE",
            ));
        }
        let off = (gpa - self.base_gpa) as usize;
        if off
            .checked_add(data.len())
            .is_none_or(|end| end > self.size)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Write exceeds guest RAM",
            ));
        }
        unsafe {
            ptr::copy_nonoverlapping(data.as_ptr(), self.host_ptr.add(off), data.len());
        }
        Ok(())
    }

    /// Read a byte slice from guest memory (used for SBI DBCN string output).
    pub fn read_bytes(&self, gpa: u64, buf: &mut [u8]) -> io::Result<()> {
        if gpa < self.base_gpa {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "GPA below DRAM_BASE",
            ));
        }
        let off = (gpa - self.base_gpa) as usize;
        if off.checked_add(buf.len()).is_none_or(|end| end > self.size) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Read exceeds guest RAM",
            ));
        }
        unsafe {
            ptr::copy_nonoverlapping(self.host_ptr.add(off), buf.as_mut_ptr(), buf.len());
        }
        Ok(())
    }

    /// Load a RISC-V Linux `Image` binary according to Documentation/arch/riscv/boot-image-header.rst.
    /// Returns (kernel_entry_gpa, kernel_end_gpa).
    pub fn load_kernel_image(&self, bytes: &[u8]) -> io::Result<(u64, u64)> {
        if bytes.len() < 64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Kernel Image too small",
            ));
        }
        let text_offset = u64::from_le_bytes(bytes[8..16].try_into().unwrap());
        let image_size = u64::from_le_bytes(bytes[16..24].try_into().unwrap());
        // Version 0.2 superseded the original RISCV signature with magic2.
        let version = u32::from_le_bytes(bytes[32..36].try_into().unwrap());
        if (version < 2 && &bytes[48..53] != b"RISCV")
            || (version >= 2 && &bytes[56..60] != b"RSC\x05")
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Invalid RISC-V Image magic",
            ));
        }

        let offset = if text_offset == 0 {
            ALIGN_2M
        } else {
            text_offset
        };
        // The effective size includes zero-filled kernel data absent from the file.
        let effective_size = image_size.max(bytes.len() as u64);
        let end_offset = offset
            .checked_add(effective_size)
            .filter(|&end| end <= self.size())
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Kernel footprint exceeds guest RAM",
                )
            })?;
        let entry_gpa = self.base_gpa + offset;
        let end_gpa = self.base_gpa + end_offset;
        self.write_bytes(entry_gpa, bytes)?;
        Ok((entry_gpa, end_gpa))
    }

    /// Load optional initramfs right after kernel footprint (2 MiB aligned).
    /// Returns (start_gpa, end_gpa).
    pub fn load_initrd(&self, bytes: &[u8], after_gpa: u64) -> io::Result<(u64, u64)> {
        let start = after_gpa
            .checked_next_multiple_of(ALIGN_2M)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Invalid initrd address"))?;
        self.write_bytes(start, bytes)?;
        let end = start + (bytes.len() as u64);
        Ok((start, end))
    }

    /// Load FDT near the top of guest RAM (4 KiB aligned).
    pub fn load_fdt(&self, dtb: &[u8], payload_end: u64) -> io::Result<u64> {
        let reserve = (dtb.len() as u64).max(64 * 1024);
        let fdt_gpa = (self.base_gpa + self.size())
            .checked_sub(reserve)
            .map(|addr| addr & !(ALIGN_4K - 1))
            .filter(|&addr| addr >= payload_end)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Insufficient guest RAM for FDT after kernel and initrd",
                )
            })?;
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

#[cfg(test)]
mod tests {
    use super::*;

    fn image(offset: u64, size: u64) -> [u8; 64] {
        let mut bytes = [0u8; 64];
        bytes[8..16].copy_from_slice(&offset.to_le_bytes());
        bytes[16..24].copy_from_slice(&size.to_le_bytes());
        bytes[32..36].copy_from_slice(&2u32.to_le_bytes());
        bytes[56..60].copy_from_slice(b"RSC\x05");
        bytes
    }

    #[test]
    fn reject_truncated_or_invalid_kernel_headers() {
        let ram = GuestMemory::new(DRAM_BASE, 8 << 20).unwrap();
        assert!(ram.load_kernel_image(&[0; 63]).is_err());
        let mut bytes = image(ALIGN_2M, 4096);
        bytes[56] = 0;
        assert!(ram.load_kernel_image(&bytes).is_err());
    }

    #[test]
    fn reject_overflow_and_oversized_kernel_footprints() {
        assert!(GuestMemory::new(u64::MAX, 4096).is_err());
        let ram = GuestMemory::new(DRAM_BASE, 8 << 20).unwrap();
        for header in [
            image(u64::MAX, 4096),
            image(ALIGN_2M, u64::MAX),
            image(ALIGN_2M, 7 << 20),
        ] {
            assert!(ram.load_kernel_image(&header).is_err());
        }
    }

    #[test]
    fn fdt_must_not_overwrite_the_kernel_or_initrd() {
        let ram = GuestMemory::new(DRAM_BASE, 9 << 20).unwrap();
        let (_, end) = ram.load_kernel_image(&image(ALIGN_2M, 5 << 20)).unwrap();
        let (start, initrd_end) = ram.load_initrd(&vec![0x5a; 1 << 20], end).unwrap();
        assert_eq!(start, DRAM_BASE + (8 << 20));
        assert!(ram.load_fdt(&[1; 32], initrd_end).is_err());
        let fdt_start = initrd_end - 64 * 1024;
        let mut original = [0; 32];
        ram.read_bytes(fdt_start, &mut original).unwrap();
        assert_eq!(original, [0x5a; 32]);
        assert_eq!(ram.load_fdt(&[1; 32], fdt_start).unwrap(), fdt_start);
        let (_, kernel_end) = ram.load_kernel_image(&image(ALIGN_2M, 7 << 20)).unwrap();
        assert!(ram.load_fdt(&[1; 32], kernel_end).is_err());
    }
}
