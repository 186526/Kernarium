// SPDX-License-Identifier: GPL-2.0-or-later
//! The HVF virtual machine monitor.
//!
//! The crate owns the guest's address translation, its exit loop, its
//! interrupt routing and its vhost-user front end. It holds no `unsafe`: every
//! hypervisor and Darwin call arrives through `hvf-sys`, and every network call
//! through `net-sys`. Its C entry points are in `vmm-ffi`, which is the crate
//! the archive exports, so this one never dereferences a pointer a caller
//! passes in.
//!
//! The module list below is complete: a change that fills one module owns that
//! file alone and adds no module.
//!
//! `machine` owns the configuration, the machine's lifecycle and the shared run
//! state; `run` owns the carriers, their exit loop and the threads beside them;
//! `assembly` owns the device plans, their wiring and the written tree.

#![forbid(unsafe_code)]

pub mod assembly;
pub mod block;
pub mod exit;
pub mod fdt;
pub mod gic;
pub mod loader;
pub mod machine;
pub mod net;
pub mod psci;
pub mod run;
pub mod vhost_user;
pub mod virtio_mmio;
pub mod vtimer;

use std::io;

pub use exit::{ExitAction, ExitClass};
pub use gic::{GicHost, GicModel};
pub use machine::{BlockImage, Machine, MachineConfig, RunEnd};

/// A failure the monitor reports to its caller.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// A hypervisor call answered something other than success.
    #[error(transparent)]
    Hypervisor(#[from] hvf_sys::HvError),
    /// A provider call answered something other than success.
    #[error(transparent)]
    Network(#[from] net_sys::Error),
    /// The machine configuration cannot describe a guest.
    #[error("invalid configuration: {0}")]
    InvalidConfiguration(String),
    /// The guest image cannot be loaded.
    #[error("cannot load the guest image: {0}")]
    Load(String),
    /// The device tree cannot be built or parsed.
    #[error("device tree: {0}")]
    DeviceTree(String),
    /// A device could not be served.
    #[error("device {device}: {source}")]
    Device {
        /// The device's name, as the configuration names it.
        device: String,
        /// The failure the device reported.
        #[source]
        source: Box<Error>,
    },
    /// The host refused a file, socket or descriptor operation.
    #[error(transparent)]
    Io(#[from] io::Error),
    /// The shim this build carries does not answer this call yet.
    #[error("{0} is not implemented in this build")]
    Unsupported(&'static str),
}

impl Error {
    /// Whether the failure means the call does not exist on this backend,
    /// which is the one condition a caller may report as "not available here".
    pub fn is_unsupported(&self) -> bool {
        match self {
            Error::Unsupported(_) => true,
            Error::Hypervisor(error) => error.is_unsupported(),
            _ => false,
        }
    }
}

/// The monitor's result type.
pub type Result<T> = std::result::Result<T, Error>;
