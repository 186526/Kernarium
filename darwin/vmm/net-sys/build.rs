// SPDX-License-Identifier: GPL-2.0-or-later
//! Selects whether the four `darwin_uml_net_*` imports are linked.
//!
//! The imports are defined by the device layer, which joins the same archive
//! as this crate in a shipped slice. A unit-test binary carries no device
//! layer, so the default is the stub: every call answers
//! [`Error::Unsupported`](crate::Error::Unsupported) and the workspace's own
//! `cargo test` links without one. The archive build sets
//! `NET_SYS_PROVIDER=linked`, which is the only way the real imports reach a
//! slice.

use std::env;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=NET_SYS_PROVIDER");
    println!("cargo:rustc-check-cfg=cfg(net_provider, values(\"linked\", \"stub\"))");

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let requested = env::var("NET_SYS_PROVIDER").unwrap_or_default();

    if requested == "linked" {
        println!("cargo:rustc-cfg=net_provider=\"linked\"");
    } else {
        println!("cargo:rustc-cfg=net_provider=\"stub\"");
        if target_os == "macos" || target_os == "ios" {
            println!(
                "cargo:warning=NET_SYS_PROVIDER is not linked, so the guest network answers \
                 ENOTSUP; only an archive build links the device layer's imports"
            );
        }
    }
}
