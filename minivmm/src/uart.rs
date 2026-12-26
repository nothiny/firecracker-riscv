//! NS16550A UART MMIO device model with RX FIFO and level-triggered KVM AIA IRQ injection.

use std::collections::VecDeque;
use std::io::{self, Write};
use std::sync::Arc;

use crate::kvm::Vm;
use crate::memory::UART_IRQ;

const IER_RDI: u8 = 0x01;
const IER_THRI: u8 = 0x02;

const IIR_NO_INT: u8 = 0x01;
const IIR_THRI: u8 = 0x02;
const IIR_RDI: u8 = 0x04;
const IIR_FIFO_EN: u8 = 0xc0;

const LCR_DLAB: u8 = 0x80;

const LSR_DR: u8 = 0x01;
const LSR_THRE: u8 = 0x20;
const LSR_TEMT: u8 = 0x40;

const MSR_CTS: u8 = 0x10;
const MSR_DSR: u8 = 0x20;
const MSR_DCD: u8 = 0x80;

pub struct Uart16550 {
    vm: Arc<Vm>,
    ier: u8,
    fcr: u8,
    lcr: u8,
    mcr: u8,
    scr: u8,
    dll: u8,
    dlm: u8,
    thr_empty_irq: bool,
    irq_asserted: bool,
    rx_fifo: VecDeque<u8>,
}

impl Uart16550 {
    pub fn new(vm: Arc<Vm>) -> Self {
        Self {
            vm,
            ier: 0,
            fcr: 0,
            lcr: 0x03,
            mcr: 0x08,
            scr: 0,
            dll: 0x0c,
            dlm: 0,
            thr_empty_irq: false,
            irq_asserted: false,
            rx_fifo: VecDeque::with_capacity(256),
        }
    }

    fn update_irq(&mut self) {
        let rx_pending = (self.ier & IER_RDI) != 0 && !self.rx_fifo.is_empty();
        let tx_pending = (self.ier & IER_THRI) != 0 && self.thr_empty_irq;
        let should_assert = rx_pending || tx_pending;
        if should_assert != self.irq_asserted {
            self.irq_asserted = should_assert;
            let _ = self.vm.set_irq_line(UART_IRQ, should_assert);
        }
    }

    pub fn push_input(&mut self, bytes: &[u8]) {
        for &b in bytes {
            if self.rx_fifo.len() < 4096 {
                self.rx_fifo.push_back(b);
            }
        }
        self.update_irq();
    }

    pub fn mmio_read(&mut self, offset: u64) -> u8 {
        let dlab = (self.lcr & LCR_DLAB) != 0;
        match offset {
            0 => {
                if dlab {
                    self.dll
                } else {
                    let b = self.rx_fifo.pop_front().unwrap_or(0);
                    self.update_irq();
                    b
                }
            }
            1 => {
                if dlab {
                    self.dlm
                } else {
                    self.ier
                }
            }
            2 => {
                let fifo_bits = if (self.fcr & 0x01) != 0 {
                    IIR_FIFO_EN
                } else {
                    0
                };
                let id = if (self.ier & IER_RDI) != 0 && !self.rx_fifo.is_empty() {
                    IIR_RDI
                } else if (self.ier & IER_THRI) != 0 && self.thr_empty_irq {
                    self.thr_empty_irq = false;
                    IIR_THRI
                } else {
                    IIR_NO_INT
                };
                self.update_irq();
                fifo_bits | id
            }
            3 => self.lcr,
            4 => self.mcr,
            5 => {
                let mut lsr = LSR_THRE | LSR_TEMT;
                if !self.rx_fifo.is_empty() {
                    lsr |= LSR_DR;
                }
                lsr
            }
            6 => MSR_CTS | MSR_DSR | MSR_DCD,
            7 => self.scr,
            _ => 0,
        }
    }

    pub fn mmio_write(&mut self, offset: u64, val: u8) {
        let dlab = (self.lcr & LCR_DLAB) != 0;
        match offset {
            0 => {
                if dlab {
                    self.dll = val;
                } else {
                    let mut out = io::stdout().lock();
                    let _ = out.write_all(&[val]);
                    let _ = out.flush();
                    self.thr_empty_irq = true;
                    self.update_irq();
                }
            }
            1 => {
                if dlab {
                    self.dlm = val;
                } else {
                    let prev_thri = (self.ier & IER_THRI) != 0;
                    self.ier = val & 0x0f;
                    if !prev_thri && (self.ier & IER_THRI) != 0 {
                        self.thr_empty_irq = true;
                    }
                    self.update_irq();
                }
            }
            2 => {
                self.fcr = val;
                if (val & 0x02) != 0 {
                    self.rx_fifo.clear();
                    self.update_irq();
                }
            }
            3 => self.lcr = val,
            4 => self.mcr = val,
            7 => self.scr = val,
            _ => {}
        }
    }
}
