// Copyright 2018 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0
//
// Portions Copyright 2017 The Chromium OS Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the THIRD-PARTY file.

//! Implements legacy devices (UART, RTC etc).
#[cfg(target_arch = "aarch64")]
pub mod gpio_pl061;
mod i8042;
#[cfg(target_arch = "aarch64")]
pub mod rtc_pl031;
pub mod serial;

use std::io;
use std::ops::Deref;

use serde::Serializer;
use serde::ser::SerializeMap;
use vm_superio::Trigger;
use vmm_sys_util::eventfd::EventFd;

#[cfg(target_arch = "aarch64")]
pub use self::gpio_pl061::{PL061Device, PL061Error, PL061State};
pub use self::i8042::{I8042Device, I8042Error as I8042DeviceError};
#[cfg(target_arch = "aarch64")]
pub use self::rtc_pl031::RTCDevice;
pub use self::serial::{SerialDevice, SerialEventsWrapper, SerialWrapper};

/// Wrapper for implementing the trigger functionality for `EventFd`.
///
/// The trigger is used for handling events in the legacy devices.
#[derive(Debug)]
pub struct EventFdTrigger {
    evt: EventFd,
    #[cfg(target_arch = "riscv64")]
    irq_pulse: std::sync::Arc<std::sync::OnceLock<(std::os::fd::OwnedFd, u32)>>,
}

impl Trigger for EventFdTrigger {
    type E = io::Error;

    fn trigger(&self) -> io::Result<()> {
        #[cfg(target_arch = "riscv64")]
        if let Some((vm_fd, gsi)) = self.irq_pulse.get() {
            return crate::arch::riscv64::vm::pulse_irq_line(vm_fd, *gsi);
        }
        self.evt.write(1)
    }
}

impl Deref for EventFdTrigger {
    type Target = EventFd;
    fn deref(&self) -> &Self::Target {
        &self.evt
    }
}

impl EventFdTrigger {
    /// Clone an `EventFdTrigger`.
    pub fn try_clone(&self) -> io::Result<Self> {
        Ok(EventFdTrigger {
            evt: self.evt.try_clone()?,
            #[cfg(target_arch = "riscv64")]
            irq_pulse: self.irq_pulse.clone(),
        })
    }

    /// Create an `EventFdTrigger`.
    pub fn new(evt: EventFd) -> Self {
        Self {
            evt,
            #[cfg(target_arch = "riscv64")]
            irq_pulse: std::sync::Arc::new(std::sync::OnceLock::new()),
        }
    }

    /// Bind a KVM VM fd and APLIC GSI for direct edge-pulsing on riscv64.
    #[cfg(target_arch = "riscv64")]
    pub fn attach_riscv_irq(&self, vm_fd: &kvm_ioctls::VmFd, gsi: u32) -> io::Result<()> {
        use std::os::fd::{AsRawFd, BorrowedFd};
        // SAFETY: `vm_fd` is a valid live KVM VM file descriptor.
        let cloned = unsafe { BorrowedFd::borrow_raw(vm_fd.as_raw_fd()) }.try_clone_to_owned()?;
        let _ = self.irq_pulse.set((cloned, gsi));
        Ok(())
    }

    /// Get the associated event fd out of an `EventFdTrigger`.
    pub fn get_event(&self) -> EventFd {
        self.evt.try_clone().unwrap()
    }
}

/// Called by METRICS.flush(), this function facilitates serialization of aggregated metrics.
pub fn flush_metrics<S: Serializer>(serializer: S) -> Result<S::Ok, S::Error> {
    let mut seq = serializer.serialize_map(Some(1))?;
    seq.serialize_entry("i8042", &i8042::METRICS)?;
    #[cfg(target_arch = "aarch64")]
    seq.serialize_entry("gpio_pl061", &gpio_pl061::METRICS)?;
    #[cfg(target_arch = "aarch64")]
    seq.serialize_entry("rtc", &rtc_pl031::METRICS)?;
    seq.serialize_entry("uart", &serial::METRICS)?;
    seq.end()
}
