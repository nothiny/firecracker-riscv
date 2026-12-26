//! Pure-Rust Flattened Device Tree (FDT v17) builder for RISC-V Linux 6.12 + AIA.

use std::collections::HashMap;

use crate::memory::{
    AIA_NUM_IDS, AIA_NUM_SRCS, APLIC_BASE, APLIC_SIZE, DRAM_BASE, IMSIC_BASE, IMSIC_STRIDE,
    UART_BASE, UART_IRQ, UART_SIZE,
};

const FDT_MAGIC: u32 = 0xd00d_feed;
const FDT_BEGIN_NODE: u32 = 1;
const FDT_END_NODE: u32 = 2;
const FDT_PROP: u32 = 3;
const FDT_END: u32 = 9;

struct FdtWriter {
    structs: Vec<u8>,
    strings: Vec<u8>,
    string_offsets: HashMap<String, u32>,
}

impl FdtWriter {
    fn new() -> Self {
        Self {
            structs: Vec::with_capacity(4096),
            strings: Vec::with_capacity(1024),
            string_offsets: HashMap::new(),
        }
    }

    fn push_u32(&mut self, v: u32) {
        self.structs.extend_from_slice(&v.to_be_bytes());
    }

    fn pad4(&mut self) {
        while !self.structs.len().is_multiple_of(4) {
            self.structs.push(0);
        }
    }

    fn intern_string(&mut self, s: &str) -> u32 {
        if let Some(&off) = self.string_offsets.get(s) {
            return off;
        }
        let off = self.strings.len() as u32;
        self.strings.extend_from_slice(s.as_bytes());
        self.strings.push(0);
        self.string_offsets.insert(s.to_string(), off);
        off
    }

    fn begin_node(&mut self, name: &str) {
        self.push_u32(FDT_BEGIN_NODE);
        self.structs.extend_from_slice(name.as_bytes());
        self.structs.push(0);
        self.pad4();
    }

    fn end_node(&mut self) {
        self.push_u32(FDT_END_NODE);
    }

    fn prop_raw(&mut self, name: &str, data: &[u8]) {
        let nameoff = self.intern_string(name);
        self.push_u32(FDT_PROP);
        self.push_u32(data.len() as u32);
        self.push_u32(nameoff);
        self.structs.extend_from_slice(data);
        self.pad4();
    }

    fn prop_empty(&mut self, name: &str) {
        self.prop_raw(name, &[]);
    }

    fn prop_u32(&mut self, name: &str, val: u32) {
        self.prop_raw(name, &val.to_be_bytes());
    }

    fn prop_u64(&mut self, name: &str, val: u64) {
        self.prop_raw(name, &val.to_be_bytes());
    }

    fn prop_u32_list(&mut self, name: &str, vals: &[u32]) {
        let mut buf = Vec::with_capacity(vals.len() * 4);
        for &v in vals {
            buf.extend_from_slice(&v.to_be_bytes());
        }
        self.prop_raw(name, &buf);
    }

    fn prop_u64_list(&mut self, name: &str, vals: &[u64]) {
        let mut buf = Vec::with_capacity(vals.len() * 8);
        for &v in vals {
            buf.extend_from_slice(&v.to_be_bytes());
        }
        self.prop_raw(name, &buf);
    }

    fn prop_str(&mut self, name: &str, s: &str) {
        let mut buf = Vec::with_capacity(s.len() + 1);
        buf.extend_from_slice(s.as_bytes());
        buf.push(0);
        self.prop_raw(name, &buf);
    }

    fn prop_str_list(&mut self, name: &str, items: &[String]) {
        let mut buf = Vec::new();
        for s in items {
            buf.extend_from_slice(s.as_bytes());
            buf.push(0);
        }
        self.prop_raw(name, &buf);
    }

    fn finish(mut self) -> Vec<u8> {
        self.push_u32(FDT_END);
        let header_size: u32 = 40;
        let rsvmap_size: u32 = 16;
        let off_mem_rsvmap = header_size;
        let off_dt_struct = off_mem_rsvmap + rsvmap_size;
        let size_dt_struct = self.structs.len() as u32;
        let off_dt_strings = off_dt_struct + size_dt_struct;
        let size_dt_strings = self.strings.len() as u32;
        let totalsize = off_dt_strings + size_dt_strings;

        let mut out = Vec::with_capacity(totalsize as usize);
        for word in [
            FDT_MAGIC,
            totalsize,
            off_dt_struct,
            off_dt_strings,
            off_mem_rsvmap,
            17,
            16,
            0,
            size_dt_strings,
            size_dt_struct,
        ] {
            out.extend_from_slice(&word.to_be_bytes());
        }
        out.extend_from_slice(&[0u8; 16]);
        out.extend_from_slice(&self.structs);
        out.extend_from_slice(&self.strings);
        out
    }
}

pub struct FdtConfig<'a> {
    pub num_vcpus: u32,
    pub mem_size: u64,
    pub timer_freq: u32,
    pub isa_string: &'a str,
    pub isa_extensions: &'a [String],
    pub mmu_type: &'a str,
    pub cbom_block_size: Option<u32>,
    pub cboz_block_size: Option<u32>,
    pub cmdline: &'a str,
    pub initrd: Option<(u64, u64)>,
}

pub fn build_fdt(cfg: &FdtConfig) -> Vec<u8> {
    let mut w = FdtWriter::new();

    let imsic_phandle: u32 = cfg.num_vcpus + 1;
    let aplic_phandle: u32 = cfg.num_vcpus + 2;

    w.begin_node("");
    w.prop_u32("#address-cells", 2);
    w.prop_u32("#size-cells", 2);
    w.prop_str("compatible", "riscv-virtio");
    w.prop_str("model", "firecracker-minivmm,riscv64");

    // /chosen
    w.begin_node("chosen");
    w.prop_str("bootargs", cfg.cmdline);
    w.prop_str("stdout-path", &format!("/soc/serial@{:x}", UART_BASE));
    if let Some((start, end)) = cfg.initrd {
        w.prop_u64("linux,initrd-start", start);
        w.prop_u64("linux,initrd-end", end);
    }
    w.end_node();

    // /memory@80000000
    w.begin_node(&format!("memory@{:x}", DRAM_BASE));
    w.prop_str("device_type", "memory");
    w.prop_u64_list("reg", &[DRAM_BASE, cfg.mem_size]);
    w.end_node();

    // /cpus
    w.begin_node("cpus");
    w.prop_u32("#address-cells", 1);
    w.prop_u32("#size-cells", 0);
    w.prop_u32("timebase-frequency", cfg.timer_freq);

    for cpu in 0..cfg.num_vcpus {
        let intc_phandle = cpu + 1;
        w.begin_node(&format!("cpu@{cpu}"));
        w.prop_str("device_type", "cpu");
        w.prop_str("compatible", "riscv");
        w.prop_u32("reg", cpu);
        w.prop_str("status", "okay");
        w.prop_str("mmu-type", cfg.mmu_type);
        w.prop_str("riscv,isa", cfg.isa_string);
        w.prop_str("riscv,isa-base", "rv64i");
        if !cfg.isa_extensions.is_empty() {
            w.prop_str_list("riscv,isa-extensions", cfg.isa_extensions);
        }
        if let Some(sz) = cfg.cbom_block_size {
            if sz > 0 {
                w.prop_u32("riscv,cbom-block-size", sz);
            }
        }
        if let Some(sz) = cfg.cboz_block_size {
            if sz > 0 {
                w.prop_u32("riscv,cboz-block-size", sz);
            }
        }

        w.begin_node("interrupt-controller");
        w.prop_u32("#interrupt-cells", 1);
        w.prop_empty("interrupt-controller");
        w.prop_str("compatible", "riscv,cpu-intc");
        w.prop_u32("phandle", intc_phandle);
        w.end_node();

        w.end_node();
    }
    w.end_node();

    // /soc
    w.begin_node("soc");
    w.prop_u32("#address-cells", 2);
    w.prop_u32("#size-cells", 2);
    w.prop_str("compatible", "simple-bus");
    w.prop_empty("ranges");

    // /soc/imsics@28000000
    w.begin_node(&format!("imsics@{:x}", IMSIC_BASE));
    w.prop_str("compatible", "riscv,imsics");
    w.prop_empty("interrupt-controller");
    w.prop_u32("#interrupt-cells", 0);
    w.prop_empty("msi-controller");
    w.prop_u32("#msi-cells", 0);
    w.prop_u64_list("reg", &[IMSIC_BASE, IMSIC_STRIDE * (cfg.num_vcpus as u64)]);
    let mut irq_ext = Vec::with_capacity((cfg.num_vcpus as usize) * 2);
    for cpu in 0..cfg.num_vcpus {
        irq_ext.push(cpu + 1);
        irq_ext.push(9); // IRQ_S_EXT
    }
    w.prop_u32_list("interrupts-extended", &irq_ext);
    w.prop_u32("riscv,num-ids", AIA_NUM_IDS as u32);
    w.prop_u32("phandle", imsic_phandle);
    w.end_node();

    // /soc/aplic@c000000 (MSI delivery mode -> imsic)
    w.begin_node(&format!("aplic@{:x}", APLIC_BASE));
    w.prop_str("compatible", "riscv,aplic");
    w.prop_empty("interrupt-controller");
    w.prop_u32("#interrupt-cells", 2);
    w.prop_u64_list("reg", &[APLIC_BASE, APLIC_SIZE]);
    w.prop_u32("riscv,num-sources", AIA_NUM_SRCS as u32);
    w.prop_u32("msi-parent", imsic_phandle);
    w.prop_u32("phandle", aplic_phandle);
    w.end_node();

    // /soc/serial@10000000 (NS16550A UART -> APLIC IRQ source 1, level-high=4)
    w.begin_node(&format!("serial@{:x}", UART_BASE));
    w.prop_str("compatible", "ns16550a");
    w.prop_u64_list("reg", &[UART_BASE, UART_SIZE]);
    w.prop_u32("clock-frequency", 3_686_400);
    w.prop_u32("interrupt-parent", aplic_phandle);
    w.prop_u32_list("interrupts", &[UART_IRQ, 4]);
    w.end_node();

    w.end_node(); // /soc
    w.end_node(); // /

    w.finish()
}
