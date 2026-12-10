// SPDX-License-Identifier: GPL-2.0-or-later
//! Safe wrappers over every call the monitor makes outside Rust.
//!
//! The crate is one of the three that hold `unsafe`, and it owns exactly one
//! boundary: the hypervisor and the Darwin calls the run loop needs. `vmm`
//! reaches all of them through the types below and names no raw descriptor, no
//! Mach entry point and no pthread entry point.
//!
//! `build.rs` selects one of three backends from the target triple, so a single
//! source tree serves all three slices:
//!
//! - `hypervisor` links `Hypervisor.framework` and runs on the Mac's own
//!   hypervisor (`aarch64-apple-darwin`);
//! - `ios-library` links the decompiled library for an iOS device
//!   (`aarch64-apple-ios`);
//! - `stub` answers every hypervisor call with [`hv::Error::Unsupported`]. It
//!   serves the iOS Simulator slice, whose hypervisor is the Mac's and whose
//!   library is built for the device platform, and every non-Apple host, where
//!   the workspace is built only for its lint and unit-test checks.
//!
//! The stub answer is the same `HV_UNSUPPORTED` a host without the call
//! reports, so a caller that decides to skip on that value decides the same way
//! on every slice.

pub mod event;
pub mod file;
pub mod hv;
pub mod mem;
pub mod thread;
pub mod time;

pub use hv::{
    Backend, Error as HvError, Exception, ExitReason, GuestRamRegion, InterruptType, MemoryFlags,
    Register, SystemRegister, Vcpu, VcpuExit, VcpuId, Vm,
};
