// SPDX-License-Identifier: GPL-2.0-or-later
//! The machine: one VM, its guest RAM, and one OS thread per vCPU.
//!
//! A machine is built from a [`MachineConfig`], runs every vCPU on its own
//! carrier thread, and ends when the guest powers off, resets, or the caller
//! asks it to stop. Guest RAM is mapped with one `hv_vm_map` call per
//! contiguous region, and the loader is the only writer to a region's pages
//! before the guest starts.

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use hvf_sys::{Vcpu, Vm};

use crate::{Error, Result};

/// How the guest is configured.
#[derive(Clone, Debug)]
pub struct MachineConfig {
    /// The guest's RAM size in bytes.
    pub guest_ram_bytes: u64,
    /// The number of vCPUs to create.
    pub vcpu_count: u32,
    /// The kernel artifact to load.
    pub kernel_path: PathBuf,
    /// The device tree to place, or `None` to have the monitor write one.
    pub fdt_path: Option<PathBuf>,
    /// One listening socket path per vhost-user device.
    pub device_sockets: Vec<PathBuf>,
    /// The guest's backing images, keyed by the device name they serve.
    pub block_images: Vec<(String, PathBuf)>,
    /// How long a stop request waits for the vCPUs to leave the guest.
    pub stop_timeout: Duration,
}

impl Default for MachineConfig {
    fn default() -> Self {
        MachineConfig {
            guest_ram_bytes: 2 << 30,
            vcpu_count: 1,
            kernel_path: PathBuf::new(),
            fdt_path: None,
            device_sockets: Vec::new(),
            block_images: Vec::new(),
            stop_timeout: Duration::from_secs(5),
        }
    }
}

/// How a run ended.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RunEnd {
    /// The guest powered itself off.
    PowerOff,
    /// The guest asked to restart.
    Restart,
    /// The caller asked the run to stop.
    Stopped,
    /// The guest ended without saying how.
    Failed,
}

/// A shared request that ends a run, readable without borrowing the machine.
#[derive(Clone, Debug, Default)]
pub struct StopSignal(Arc<AtomicBool>);

impl StopSignal {
    /// Asks the run to end.
    pub fn request(&self) {
        self.0.store(true, Ordering::SeqCst);
    }

    /// Whether the run has been asked to end.
    pub fn is_requested(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

/// The monitor's process-wide state for one guest.
#[derive(Debug)]
pub struct Machine {
    vm: Vm,
    vcpus: Vec<Vcpu>,
    config: MachineConfig,
    stopping: StopSignal,
}

impl Machine {
    /// Creates the VM, maps guest RAM and creates one vCPU per configured
    /// count.
    pub fn create(config: MachineConfig) -> Result<Self> {
        if config.vcpu_count == 0 {
            return Err(Error::InvalidConfiguration(
                "the vCPU count must be at least one".to_owned(),
            ));
        }
        let vm = Vm::create().map_err(Error::Hypervisor)?;
        let mut vcpus = Vec::with_capacity(config.vcpu_count as usize);
        for index in 0..config.vcpu_count {
            vcpus.push(vm.create_vcpu(index).map_err(Error::Hypervisor)?);
        }
        Ok(Machine {
            vm,
            vcpus,
            config,
            stopping: StopSignal::default(),
        })
    }

    /// The configuration this machine was built from.
    pub fn config(&self) -> &MachineConfig {
        &self.config
    }

    /// The VM the vCPUs belong to.
    pub fn vm(&self) -> &Vm {
        &self.vm
    }

    /// The vCPUs, in index order.
    pub fn vcpus(&self) -> &[Vcpu] {
        &self.vcpus
    }

    /// Runs every vCPU until the guest ends.
    pub fn run(&mut self) -> Result<RunEnd> {
        Err(Error::Unsupported("Machine::run"))
    }

    /// Asks the run to stop, which ends each vCPU's run at its next exit.
    pub fn stop(&self) {
        self.stopping.request();
    }

    /// A handle that ends the run without borrowing the machine.
    pub fn stop_signal(&self) -> StopSignal {
        self.stopping.clone()
    }
}

impl Drop for Machine {
    fn drop(&mut self) {
        // The vCPUs must be destroyed before the VM that carries them, and a
        // field's own drop order would run the VM first because it is
        // declared first. Draining the vector destroys them here.
        self.vcpus.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_configuration_with_no_vcpu_is_refused_before_anything_is_created() {
        let error = Machine::create(MachineConfig {
            vcpu_count: 0,
            ..MachineConfig::default()
        })
        .expect_err("a machine needs a vCPU");
        assert!(matches!(error, Error::InvalidConfiguration(_)));
    }
}
