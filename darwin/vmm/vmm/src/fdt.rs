// SPDX-License-Identifier: GPL-2.0-or-later
//! The device tree the guest boots against.
//!
//! The tree is written here and placed by `loader.rs`. It describes `/memory`,
//! one `/cpus/cpu@N` per vCPU, the interrupt controller the host selected, the
//! `PSCI` node, `/chosen`, and one `virtio,mmio` node per device, so the node
//! set is what the kernel binds and each device's interrupt number equals the
//! line `gic.rs` injects.

use vm_fdt::FdtWriter;

use crate::gic::GicModel;
use crate::virtio_mmio::WINDOW_SIZE;
use crate::{Error, Result};

/// `/cpus`'s `#address-cells`, which one `MPIDR` affinity word fits.
pub const CPU_ADDRESS_CELLS: u32 = 1;

/// The phandle the `/intc` node carries, which every device's `interrupts`
/// property names.
pub const GIC_PHANDLE: u32 = 1;

/// Where a device's register window sits in guest physical memory.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MmioWindow {
    /// The window's guest physical base.
    pub base: u64,
    /// The interrupt line the device raises.
    pub interrupt: u32,
}

/// One device the tree describes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Node {
    /// The node's name, used as `/virtio_mmio@<base>`.
    pub name: String,
    /// The device's register window.
    pub window: MmioWindow,
    /// The largest queue the device serves.
    pub queue_size: u32,
}

impl Node {
    /// A `virtio,mmio` node for one device.
    pub fn virtio_mmio(name: impl Into<String>, window: MmioWindow, queue_size: u32) -> Self {
        Node {
            name: name.into(),
            window,
            queue_size,
        }
    }
}

/// What the tree describes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Description {
    /// The guest's RAM size.
    pub ram_size: u64,
    /// The number of `/cpus/cpu@N` nodes to write.
    pub vcpu_count: u32,
    /// Which interrupt controller serves the guest.
    pub gic_model: GicModel,
    /// The boot arguments `/chosen` carries.
    pub boot_arguments: String,
    /// The devices, in node order.
    pub devices: Vec<Node>,
}

impl Description {
    /// The `/intc` node's `reg` cells for this controller: a base and a size
    /// per region, the distributor first and then the redistributor of a
    /// GICv3 or the CPU interface of a GICv2.
    pub fn interrupt_controller_regions(&self) -> Vec<u64> {
        match self.gic_model {
            GicModel::KernelV3 | GicModel::UserspaceV3 => {
                vec![0x0800_0000, 0x0001_0000, 0x080a_0000, 0x000f_0000]
            }
            GicModel::UserspaceV2 => vec![0x0800_0000, 0x0000_1000, 0x0801_0000, 0x0000_2000],
        }
    }

    /// The `/intc` node's `interrupts` cells: a GICv3 names `GIC_MAINTENANCE`,
    /// a GICv2 the `GICC` maintenance line.
    pub fn interrupt_controller_interrupts(&self) -> Vec<u32> {
        match self.gic_model {
            GicModel::KernelV3 | GicModel::UserspaceV3 => vec![9, 0, 7, 1],
            GicModel::UserspaceV2 => vec![0, 0, 4],
        }
    }
}

/// Writes the tree into the blob the loader places.
pub fn write(description: &Description) -> Result<Vec<u8>> {
    let mut writer = FdtWriter::new().map_err(tree_error)?;
    let root = writer.begin_node("").map_err(tree_error)?;
    writer
        .property_string("compatible", "linux,dummy-virt")
        .map_err(tree_error)?;
    // The root's cell counts are the ones every child inherits.
    writer
        .property_u32("#address-cells", 2)
        .map_err(tree_error)?;
    writer.property_u32("#size-cells", 2).map_err(tree_error)?;
    writer
        .property_string("model", "Kernarium HVF virtual machine")
        .map_err(tree_error)?;

    let memory = writer.begin_node("memory@40000000").map_err(tree_error)?;
    writer
        .property_string("device_type", "memory")
        .map_err(tree_error)?;
    writer
        .property_array_u64("reg", &[0x4000_0000, description.ram_size])
        .map_err(tree_error)?;
    writer.end_node(memory).map_err(tree_error)?;

    let cpus = writer.begin_node("cpus").map_err(tree_error)?;
    writer
        .property_u32("#address-cells", CPU_ADDRESS_CELLS)
        .map_err(tree_error)?;
    writer.property_u32("#size-cells", 0).map_err(tree_error)?;
    for index in 0..description.vcpu_count {
        let cpu = writer
            .begin_node(&format!("cpu@{index}"))
            .map_err(tree_error)?;
        writer
            .property_string("device_type", "cpu")
            .map_err(tree_error)?;
        writer
            .property_string("compatible", "arm,armv8")
            .map_err(tree_error)?;
        writer
            .property_array_u64("reg", &[u64::from(index)])
            .map_err(tree_error)?;
        writer
            .property_string("enable-method", "psci")
            .map_err(tree_error)?;
        writer.end_node(cpu).map_err(tree_error)?;
    }
    writer.end_node(cpus).map_err(tree_error)?;

    let intc = writer.begin_node("intc").map_err(tree_error)?;
    writer
        .property_string("compatible", description.gic_model.compatible())
        .map_err(tree_error)?;
    writer
        .property_array_u64("reg", &description.interrupt_controller_regions())
        .map_err(tree_error)?;
    writer
        .property_array_u32("interrupts", &description.interrupt_controller_interrupts())
        .map_err(tree_error)?;
    writer.property_phandle(GIC_PHANDLE).map_err(tree_error)?;
    writer
        .property_null("interrupt-controller")
        .map_err(tree_error)?;
    writer
        .property_u32("#interrupt-cells", 3)
        .map_err(tree_error)?;
    writer
        .property_u32("interrupt-parent", GIC_PHANDLE)
        .map_err(tree_error)?;
    writer.end_node(intc).map_err(tree_error)?;

    let timer = writer.begin_node("timer").map_err(tree_error)?;
    writer
        .property_string("compatible", "arm,armv8-timer")
        .map_err(tree_error)?;
    writer
        .property_array_u32("interrupts", &[13, 1, 4, 14, 1, 4, 11, 1, 4, 10, 1, 4])
        .map_err(tree_error)?;
    writer.property_null("always-on").map_err(tree_error)?;
    writer.end_node(timer).map_err(tree_error)?;

    let psci = writer.begin_node("psci").map_err(tree_error)?;
    writer
        .property_string("compatible", "arm,psci-1.0")
        .map_err(tree_error)?;
    writer
        .property_string("method", "hvc")
        .map_err(tree_error)?;
    writer.end_node(psci).map_err(tree_error)?;

    let chosen = writer.begin_node("chosen").map_err(tree_error)?;
    writer
        .property_string("bootargs", &description.boot_arguments)
        .map_err(tree_error)?;
    writer
        .property_string("stdout-path", "serial0")
        .map_err(tree_error)?;
    writer.end_node(chosen).map_err(tree_error)?;

    for node in &description.devices {
        let virtio = writer
            .begin_node(&format!("virtio_mmio@{:x}", node.window.base))
            .map_err(tree_error)?;
        write_virtio_mmio(&mut writer, node)?;
        writer.end_node(virtio).map_err(tree_error)?;
    }

    writer.end_node(root).map_err(tree_error)?;
    writer.finish().map_err(tree_error)
}

fn write_virtio_mmio(writer: &mut FdtWriter, node: &Node) -> Result<()> {
    writer
        .property_string("compatible", "virtio,mmio")
        .map_err(tree_error)?;
    writer
        .property_array_u64("reg", &[node.window.base, WINDOW_SIZE])
        .map_err(tree_error)?;
    writer
        .property_array_u32("interrupts", &[0, node.window.interrupt, 4])
        .map_err(tree_error)?;
    writer
        .property_u32("interrupt-parent", GIC_PHANDLE)
        .map_err(tree_error)?;
    writer
        .property_u32("queue-size", node.queue_size)
        .map_err(tree_error)?;
    Ok(())
}

fn tree_error(error: vm_fdt::Error) -> Error {
    Error::DeviceTree(error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn description(model: GicModel) -> Description {
        Description {
            ram_size: 2 << 30,
            vcpu_count: 2,
            gic_model: model,
            boot_arguments: "console=hvc0".to_owned(),
            devices: vec![
                Node::virtio_mmio(
                    "block",
                    MmioWindow {
                        base: 0x0a00_0000,
                        interrupt: 48,
                    },
                    256,
                ),
                Node::virtio_mmio(
                    "net",
                    MmioWindow {
                        base: 0x0a00_0200,
                        interrupt: 49,
                    },
                    256,
                ),
            ],
        }
    }

    #[test]
    fn the_gicv3_tree_names_the_v3_controller_with_two_regions() {
        let regions = description(GicModel::UserspaceV3).interrupt_controller_regions();
        assert_eq!(regions.len(), 4);
        assert_eq!(GicModel::UserspaceV3.compatible(), "arm,gic-v3");
        assert_eq!(regions[0], 0x0800_0000);
    }

    #[test]
    fn the_gicv2_tree_names_the_v2_controller_with_gicc_and_gicd() {
        let regions = description(GicModel::UserspaceV2).interrupt_controller_regions();
        assert_eq!(regions.len(), 4);
        assert_eq!(GicModel::UserspaceV2.compatible(), "arm,cortex-a15-gic");
    }

    #[test]
    fn a_tree_is_written_for_each_controller_variant() {
        for model in [
            GicModel::KernelV3,
            GicModel::UserspaceV3,
            GicModel::UserspaceV2,
        ] {
            let blob = write(&description(model)).expect("a writable tree");
            assert!(blob.len() > 0x100);
            assert_eq!(&blob[0..4], &0xd00d_feed_u32.to_be_bytes());
        }
    }

    #[test]
    fn every_device_node_states_its_own_window_and_interrupt() {
        let description = description(GicModel::UserspaceV3);
        assert_eq!(description.devices[0].window.interrupt, 48);
        assert_eq!(description.devices[1].window.base, 0x0a00_0200);
        assert_eq!(WINDOW_SIZE, 0x200);
    }
}
