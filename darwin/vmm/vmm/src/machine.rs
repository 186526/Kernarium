// SPDX-License-Identifier: GPL-2.0-or-later
//! The machine: one VM, its guest RAM, and one OS thread per vCPU.
//!
//! A machine is built from a [`MachineConfig`], runs every vCPU on its own
//! carrier thread, and ends when the guest powers off, resets, or the caller
//! asks it to stop. Guest RAM is allocated once, mapped with one `hv_vm_map`
//! call per contiguous region, and the loader is the only writer to a region's
//! pages before the guest starts.

use std::ops::Range;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use hvf_sys::mem::GuestRam;
use hvf_sys::{GuestRamRegion, MemoryFlags, Vcpu, Vm};

use crate::loader::Layout;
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
    ram: GuestRam,
    vcpus: Vec<Vcpu>,
    config: MachineConfig,
    stopping: StopSignal,
}

impl Machine {
    /// Creates the VM, maps guest RAM and creates one vCPU per configured
    /// count.
    ///
    /// Guest RAM is one allocation and reaches the hypervisor as one region,
    /// so every page the guest owns answers the same VM object.
    pub fn create(config: MachineConfig) -> Result<Self> {
        if config.vcpu_count == 0 {
            return Err(Error::InvalidConfiguration(
                "the vCPU count must be at least one".to_owned(),
            ));
        }
        let vm = Vm::create().map_err(Error::Hypervisor)?;
        let ram = GuestRam::allocate(config.guest_ram_bytes).map_err(Error::Hypervisor)?;
        let regions = [GuestRamRegion {
            guest_address: 0,
            host_address: ram.host_address(),
            length: ram.length(),
            flags: MemoryFlags::READ | MemoryFlags::WRITE | MemoryFlags::EXECUTE,
        }];
        map_regions(&regions, |region| vm.map(region).map_err(Error::Hypervisor))?;
        let mut vcpus = Vec::with_capacity(config.vcpu_count as usize);
        for index in 0..config.vcpu_count {
            vcpus.push(vm.create_vcpu(index).map_err(Error::Hypervisor)?);
        }
        Ok(Machine {
            vm,
            ram,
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

    /// The host allocation the guest's RAM is mapped over.
    pub fn guest_ram(&self) -> &GuestRam {
        &self.ram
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

/// Maps each region through `map`, one call per region.
///
/// A guest with several discontiguous regions needs one call each, and every
/// region of the set-memory-table command goes through the same path, so the
/// two ranges a caller compares are the ones the hypervisor was given.
fn map_regions<F>(regions: &[GuestRamRegion], mut map: F) -> Result<()>
where
    F: FnMut(GuestRamRegion) -> Result<()>,
{
    for region in regions {
        map(*region)?;
    }
    Ok(())
}

/// The guest ranges a layout leaves for zeroing.
///
/// A segment contributes the part of its loaded image that the file does not
/// fill, which is the `.bss` it declares in its headers. The loader writes the
/// file's bytes and leaves the rest as the allocation left it, so these are
/// the ranges a caller may report rather than write.
pub fn zeroing_ranges(layout: &Layout) -> Vec<Range<u64>> {
    layout
        .placements
        .iter()
        .filter(|placement| placement.zero_size > 0)
        .map(|placement| {
            let start = placement.guest_address + placement.copy_size;
            start..start + placement.zero_size
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use hvf_sys::HvError;

    use super::*;
    use crate::loader::{IMAGE_ALIGNMENT, Image, Segment};

    #[test]
    fn a_configuration_with_no_vcpu_is_refused_before_anything_is_created() {
        let error = Machine::create(MachineConfig {
            vcpu_count: 0,
            ..MachineConfig::default()
        })
        .expect_err("a machine needs a vCPU");
        assert!(matches!(error, Error::InvalidConfiguration(_)));
    }

    #[test]
    fn a_zeroed_range_is_the_tail_of_a_segment_its_file_does_not_fill() {
        let image = Image::new(
            vec![
                Segment {
                    offset: 0,
                    physical_address: 0,
                    virtual_address: 0,
                    file_size: 0x2000,
                    memory_size: 0x2000,
                },
                Segment {
                    offset: 0x2000,
                    physical_address: 0x2000,
                    virtual_address: 0x2000,
                    file_size: 0x1000,
                    memory_size: 0x3000,
                },
            ],
            IMAGE_ALIGNMENT,
        )
        .expect("the image describes a kernel");
        let layout = Layout::plan(&image, IMAGE_ALIGNMENT, 0x1000).expect("the image is placeable");
        let ranges = zeroing_ranges(&layout);
        let zeroed: u64 = image.segments().iter().map(Segment::zeroed_size).sum();
        assert_eq!(
            ranges,
            vec![IMAGE_ALIGNMENT + 0x3000..IMAGE_ALIGNMENT + 0x5000]
        );
        assert_eq!(
            ranges
                .iter()
                .map(|range| range.end - range.start)
                .sum::<u64>(),
            zeroed
        );
    }

    #[test]
    fn a_segment_whose_file_fills_it_contributes_no_zeroed_range() {
        let image = Image::new(
            vec![Segment {
                offset: 0,
                physical_address: 0,
                virtual_address: 0,
                file_size: 0x1000,
                memory_size: 0x1000,
            }],
            IMAGE_ALIGNMENT,
        )
        .expect("the image describes a kernel");
        let layout = Layout::plan(&image, IMAGE_ALIGNMENT, 0x1000).expect("the image is placeable");
        assert!(zeroing_ranges(&layout).is_empty());
    }

    #[test]
    fn each_region_reaches_the_mapping_call_once() {
        let regions = [
            GuestRamRegion {
                guest_address: 0,
                host_address: std::ptr::null_mut(),
                length: 0x4000,
                flags: MemoryFlags::READ | MemoryFlags::WRITE,
            },
            GuestRamRegion {
                guest_address: 0x1_0000,
                host_address: std::ptr::null_mut(),
                length: 0x8000,
                flags: MemoryFlags::READ | MemoryFlags::WRITE,
            },
        ];
        let mut mapped = Vec::new();
        map_regions(&regions, |region| {
            mapped.push((region.guest_address, region.length));
            Ok(())
        })
        .expect("every region is mapped");
        assert_eq!(mapped, vec![(0, 0x4000), (0x1_0000, 0x8000)]);
    }

    #[test]
    fn a_mapping_is_not_attempted_when_the_hypervisor_is_absent() {
        let error = Machine::create(MachineConfig {
            guest_ram_bytes: 16 << 20,
            ..MachineConfig::default()
        })
        .expect_err("this host carries no hypervisor");
        assert!(matches!(
            error,
            Error::Hypervisor(HvError::Unsupported { .. })
        ));
    }
}
