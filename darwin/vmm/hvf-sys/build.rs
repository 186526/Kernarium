// SPDX-License-Identifier: GPL-2.0-or-later
//! Selects the hypervisor backend from the target triple.
//!
//! The crate is built for three slices and for the host that runs the
//! workspace's own checks, and each one takes a different backend:
//!
//! - `aarch64-apple-darwin` links `Hypervisor.framework`;
//! - `aarch64-apple-ios` links the decompiled library for the device;
//! - `aarch64-apple-ios-sim` compiles the stub backend, because its hypervisor
//!   is the Mac's while the decompiled library is built for the device
//!   platform, so linking it there is a platform mismatch;
//! - every other target compiles the stub backend, because the workspace is
//!   linted and unit-tested on a host that has no hypervisor.
//!
//! The selection is a `cfg`, not a runtime test: a slice that must not link a
//! library cannot decide that at run time.

use std::env;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=HVF_SYS_IOS_LIBRARY_DIR");

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_abi = env::var("CARGO_CFG_TARGET_ABI").unwrap_or_default();

    // Declared for every build, so the backend that is not selected in this
    // one does not read as an unexpected cfg in the crate next door.
    println!(
        "cargo:rustc-check-cfg=cfg(hvf_backend, values(\"hypervisor\", \"ios-library\", \"stub\"))"
    );

    match (target_os.as_str(), target_abi.as_str()) {
        ("macos", _) => {
            println!("cargo:rustc-cfg=hvf_backend=\"hypervisor\"");
            println!("cargo:rustc-link-lib=framework=Hypervisor");
        }
        ("ios", "sim") => {
            println!("cargo:rustc-cfg=hvf_backend=\"stub\"");
        }
        ("ios", _) => {
            println!("cargo:rustc-cfg=hvf_backend=\"ios-library\"");
            // The decompiled library is a static archive built for the device
            // platform. `darwin/vmm/build.sh` finds the archive in the
            // dependency source checkout and passes its directory in
            // `HVF_SYS_IOS_LIBRARY_DIR`, so no path of a particular machine is
            // recorded here.
            match env::var("HVF_SYS_IOS_LIBRARY_DIR") {
                Ok(directory) if !directory.is_empty() => {
                    println!("cargo:rustc-link-search=native={directory}");
                    println!("cargo:rustc-link-lib=static=Hypervisor");
                }
                _ => {
                    println!(
                        "cargo:warning=HVF_SYS_IOS_LIBRARY_DIR is unset, so the iOS device \
                         slice does not link the decompiled hypervisor library; every \
                         hypervisor call then answers HV_UNSUPPORTED"
                    );
                }
            }
        }
        _ => {
            println!("cargo:rustc-cfg=hvf_backend=\"stub\"");
        }
    }
}
