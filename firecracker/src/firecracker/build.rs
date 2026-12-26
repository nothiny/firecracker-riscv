// Copyright 2020 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

use std::path::Path;

const ADVANCED_BINARY_FILTER_FILE_NAME: &str = "seccomp_filter.bpf";

const JSON_DIR: &str = "../../resources/seccomp";
const SECCOMPILER_SRC_DIR: &str = "../seccompiler/src";

// The placeholder policy also installs a BPF program, so checking the kernel's
// seccomp mode alone cannot distinguish it from a real allowlist.
fn require_riscv64_policy(path: &str) {
    let json = std::fs::read(path)
        .unwrap_or_else(|err| panic!("Cannot read required RISC-V seccomp policy {path}: {err}"));
    let policy: seccompiler::BpfJson =
        serde_json::from_slice(&json).expect("Invalid RISC-V seccomp policy");
    for name in ["vmm", "api", "vcpu", "blk_worker"] {
        let filter = policy
            .0
            .get(name)
            .unwrap_or_else(|| panic!("Missing {name} policy"));
        assert!(
            matches!(filter.default_action, seccompiler::SeccompAction::Trap)
                && matches!(filter.filter_action, seccompiler::SeccompAction::Allow)
                && !filter.filter.is_empty(),
            "Expected a nonempty, default-deny RISC-V seccomp allowlist for {name}"
        );
    }
}

// This script is run on every modification in the target-specific JSON file in `resources/seccomp`.
// It compiles the JSON seccomp policies into a serializable BPF format, using seccompiler-bin.
// The generated binary code will get included in Firecracker's code, at compile-time.
fn main() {
    // Target triple
    let target = std::env::var("TARGET").expect("Missing target.");
    let debug: bool = std::env::var("DEBUG")
        .expect("Missing debug.")
        .parse()
        .expect("Invalid env variable DEBUG");
    let out_dir = std::env::var("OUT_DIR").expect("Missing build-level OUT_DIR.");
    // Target arch (x86_64 / aarch64 / riscv64)
    let target_arch = std::env::var("CARGO_CFG_TARGET_ARCH").expect("Missing target arch.");

    let seccomp_json_path = format!("{}/{}.json", JSON_DIR, target);
    // Require the target-specific policy for RISC-V, even with debug info.
    // Preserve the upstream debug and unsupported-libc fallback on other architectures.
    let seccomp_json_path = if target_arch == "riscv64" {
        require_riscv64_policy(&seccomp_json_path);
        seccomp_json_path
    } else if debug {
        println!(
            "cargo:warning=Using empty default seccomp policy for debug builds: \
             `resources/seccomp/unimplemented.json`."
        );
        format!("{}/unimplemented.json", JSON_DIR)
    } else if !Path::new(&seccomp_json_path).exists() {
        println!(
            "cargo:warning=No default seccomp policy for target: {}. Defaulting to \
             `resources/seccomp/unimplemented.json`.",
            target
        );
        format!("{}/unimplemented.json", JSON_DIR)
    } else {
        seccomp_json_path
    };

    // Retrigger the build script if the JSON file has changed.
    println!("cargo:rerun-if-changed={}", seccomp_json_path);
    // Also retrigger the build script on any seccompiler source code change.
    println!("cargo:rerun-if-changed={}", SECCOMPILER_SRC_DIR);

    let out_path = format!("{}/{}", out_dir, ADVANCED_BINARY_FILTER_FILE_NAME);
    seccompiler::compile_bpf(&seccomp_json_path, &target_arch, &out_path, false, false)
        .expect("Cannot compile seccomp filters");
}
