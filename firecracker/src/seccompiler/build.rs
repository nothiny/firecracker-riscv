// Copyright 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

fn main() {
    println!("cargo:rerun-if-env-changed=FC_RV_PREFIX");
    if let Ok(prefix) = std::env::var("FC_RV_PREFIX") {
        let lib_dir = format!("{prefix}/lib");
        if std::path::Path::new(&lib_dir).exists() {
            println!("cargo:rustc-link-search=native={lib_dir}");
        }
    }
}
