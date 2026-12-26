// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

/// Module for custom CPU templates on riscv64.
pub mod custom_cpu_template;
/// Module for static CPU templates on riscv64.
pub mod static_cpu_templates;

use super::templates::CustomCpuTemplate;
use crate::Vcpu;
use crate::arch::riscv64::vcpu::VcpuArchError;
use crate::vstate::vcpu::KvmVcpuError;

/// Errors thrown while configuring templates on riscv64.
#[derive(Debug, PartialEq, Eq, thiserror::Error, displaydoc::Display)]
pub enum CpuConfigurationError {
    /// Error initializing the vcpu: {0}
    VcpuInit(#[from] KvmVcpuError),
    /// Error reading vcpu registers: {0}
    VcpuGetRegs(#[from] VcpuArchError),
}

/// CPU configuration for riscv64.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct CpuConfiguration {}

impl CpuConfiguration {
    /// Create new CpuConfiguration.
    pub fn new(
        _cpu_template: &CustomCpuTemplate,
        _vcpus: &mut [Vcpu],
    ) -> Result<Self, CpuConfigurationError> {
        Ok(CpuConfiguration {})
    }

    /// Creates new guest CPU config based on the provided template.
    pub fn apply_template(self, _template: &CustomCpuTemplate) -> Self {
        self
    }

    /// Returns ids of registers that are changed by this template.
    pub fn register_ids(&self) -> Vec<u64> {
        Vec::new()
    }
}
