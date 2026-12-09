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
use crate::loader::GUEST_RAM_BASE;
use crate::virtio_mmio::WINDOW_SIZE;
use crate::{Error, Result};

/// `/cpus`'s `#address-cells`, which one `MPIDR` affinity word fits.
pub const CPU_ADDRESS_CELLS: u32 = 1;

/// The phandle the `/intc` node carries, which every device's `interrupts`
/// property names.
pub const GIC_PHANDLE: u32 = 1;

/// The guest physical base of RAM, which is also the base `loader.rs` places
/// the image at.
pub const MEMORY_BASE: u64 = GUEST_RAM_BASE;

/// The GICv3 distributor's guest physical window.
pub const GICV3_DISTRIBUTOR_BASE: u64 = 0x0800_0000;
/// The size of the GICv3 distributor's window.
pub const GICV3_DISTRIBUTOR_SIZE: u64 = 0x0001_0000;
pub const GICV3_REDISTRIBUTOR_BASE: u64 = 0x080a_0000;
/// The registers one GICv3 redistributor occupies: an `RD_base` frame and an
/// `SGI_base` frame of 64 KiB each.
pub const GICV3_REDISTRIBUTOR_STRIDE: u64 = 0x0002_0000;

/// The GICv2 distributor's (`GICD`) guest physical window.
pub const GICV2_DISTRIBUTOR_BASE: u64 = 0x0800_0000;
/// The size of the GICv2 distributor's window.
pub const GICV2_DISTRIBUTOR_SIZE: u64 = 0x0000_1000;
/// The GICv2 CPU interface's (`GICC`) guest physical window.
pub const GICV2_CPU_INTERFACE_BASE: u64 = 0x0801_0000;
/// The GICv2 CPU interface's window, which carries the `GICC_DIR` alias.
pub const GICV2_CPU_INTERFACE_SIZE: u64 = 0x0000_2000;

/// The first INTID a device may route to, which is the first SPI.
pub const FIRST_SPI: u32 = 32;
/// The last INTID either controller variant maps, which is INTID 1019 (SPI
/// 987). Both bindings state the SPI range as `[0-987]`, and Linux caps its
/// mapped range at `1020`.
pub const LAST_INTERRUPT: u32 = 1019;

/// The `interrupts` flag cell of a `virtio,mmio` node: level-sensitive,
/// active high, as the GIC binding encodes it.
pub const MMIO_INTERRUPT_FLAGS: u32 = 4;

/// The largest queue a virtio-mmio transport serves, as virtio fixes it.
pub const MAX_QUEUE_SIZE: u32 = 32768;

/// Where a device's register window sits in guest physical memory.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MmioWindow {
    /// The window's guest physical base.
    pub base: u64,
    /// The interrupt id the device raises: an INTID, so the value
    /// `hv_gic_set_spi` takes and the one the userspace models inject. The
    /// tree writes it as the binding's SPI number, [`FIRST_SPI`] less than
    /// this.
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

/// Every device the guest is given, in node order.
///
/// The tree writes one node per entry from this table, so a device's window,
/// interrupt line and queue size are stated here once. The table refuses two
/// devices that would share a window, a line or a name, because the tree
/// cannot name either of them apart.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct DeviceTable {
    nodes: Vec<Node>,
}

impl DeviceTable {
    /// The table the nodes describe, refused when two devices would collide.
    pub fn new(nodes: Vec<Node>) -> Result<Self> {
        for (index, node) in nodes.iter().enumerate() {
            if node.name.is_empty() {
                return Err(Error::InvalidConfiguration(
                    "a device node carries no name".to_owned(),
                ));
            }
            if node.window.base % WINDOW_SIZE != 0 {
                return Err(Error::InvalidConfiguration(format!(
                    "device {} states a window at {:#x}, not {WINDOW_SIZE:#x} aligned",
                    node.name, node.window.base
                )));
            }
            if !(FIRST_SPI..=LAST_INTERRUPT).contains(&node.window.interrupt) {
                return Err(Error::InvalidConfiguration(format!(
                    "device {} states INTID {}, outside {FIRST_SPI}..={LAST_INTERRUPT}",
                    node.name, node.window.interrupt
                )));
            }
            if node.queue_size == 0
                || !node.queue_size.is_power_of_two()
                || node.queue_size > MAX_QUEUE_SIZE
            {
                return Err(Error::InvalidConfiguration(format!(
                    "device {} states a queue of {} entries, not a power of two up to {MAX_QUEUE_SIZE}",
                    node.name, node.queue_size
                )));
            }
            for earlier in &nodes[..index] {
                if earlier.name == node.name {
                    return Err(Error::InvalidConfiguration(format!(
                        "two devices are named {}",
                        node.name
                    )));
                }
                let overlaps = node.window.base < earlier.window.base + WINDOW_SIZE
                    && earlier.window.base < node.window.base + WINDOW_SIZE;
                if overlaps {
                    return Err(Error::InvalidConfiguration(format!(
                        "devices {} and {} share the window at {:#x}",
                        earlier.name, node.name, node.window.base
                    )));
                }
                if earlier.window.interrupt == node.window.interrupt {
                    return Err(Error::InvalidConfiguration(format!(
                        "devices {} and {} share INTID {}",
                        earlier.name, node.name, node.window.interrupt
                    )));
                }
            }
        }
        Ok(DeviceTable { nodes })
    }

    /// The devices, in node order.
    pub fn nodes(&self) -> &[Node] {
        &self.nodes
    }

    /// The device with this name.
    pub fn node(&self, name: &str) -> Option<&Node> {
        self.nodes.iter().find(|node| node.name == name)
    }

    /// The interrupt line this device raises, which the injection reads.
    pub fn interrupt(&self, name: &str) -> Option<u32> {
        self.node(name).map(|node| node.window.interrupt)
    }

    /// The register window this device is reached through.
    pub fn window(&self, name: &str) -> Option<MmioWindow> {
        self.node(name).map(|node| node.window)
    }
}

/// Where an initramfs sits, when the guest is given one.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Initrd {
    /// `linux,initrd-start`: the first byte of the initramfs.
    pub start: u64,
    /// `linux,initrd-end`: the first byte past it.
    pub end: u64,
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
    /// The initramfs `/chosen` names, when one is present.
    pub initrd: Option<Initrd>,
    /// The devices, in node order.
    pub devices: DeviceTable,
}

impl Description {
    /// The `/intc` node's `reg` cells for this controller: a base and a size
    /// per region, the distributor first and then the redistributor of a
    /// GICv3 or the CPU interface of a GICv2.
    ///
    /// The redistributor region covers one 128 KiB frame pair per vCPU, which
    /// is the region the kernel walks to find each CPU's own frame.
    pub fn interrupt_controller_regions(&self) -> Vec<u64> {
        match self.gic_model {
            GicModel::KernelV3 | GicModel::UserspaceV3 => vec![
                GICV3_DISTRIBUTOR_BASE,
                GICV3_DISTRIBUTOR_SIZE,
                GICV3_REDISTRIBUTOR_BASE,
                GICV3_REDISTRIBUTOR_STRIDE * u64::from(self.vcpu_count.max(1)),
            ],
            GicModel::UserspaceV2 => vec![
                GICV2_DISTRIBUTOR_BASE,
                GICV2_DISTRIBUTOR_SIZE,
                GICV2_CPU_INTERFACE_BASE,
                GICV2_CPU_INTERFACE_SIZE,
            ],
        }
    }

    /// The `/intc` node's own `interrupts` cells: the maintenance interrupt,
    /// which both controller variants carry as PPI 9, level high.
    ///
    /// The cells are `<type number flags>`: type 1 names a PPI and the flags
    /// `4` a level-high line, as the GIC binding defines them.
    pub fn interrupt_controller_interrupts(&self) -> Vec<u32> {
        vec![1, 9, 4]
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

    let memory = writer
        .begin_node(&format!("memory@{MEMORY_BASE:x}"))
        .map_err(tree_error)?;
    writer
        .property_string("device_type", "memory")
        .map_err(tree_error)?;
    writer
        .property_array_u64("reg", &[MEMORY_BASE, description.ram_size])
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
            .property_array_u32("reg", &[index])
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
    // A node that carries `interrupts` names its parent, and a controller may
    // name itself: `of_irq_find_parent` answers the node itself when it carries
    // `#interrupt-cells`, so the self-reference resolves instead of looping.
    writer
        .property_u32("interrupt-parent", GIC_PHANDLE)
        .map_err(tree_error)?;
    writer.end_node(intc).map_err(tree_error)?;

    let timer = writer.begin_node("timer").map_err(tree_error)?;
    writer
        .property_string("compatible", "arm,armv8-timer")
        .map_err(tree_error)?;
    writer
        .property_array_u32("interrupts", &[1, 13, 4, 1, 14, 4, 1, 11, 4, 1, 10, 4])
        .map_err(tree_error)?;
    writer
        .property_u32("interrupt-parent", GIC_PHANDLE)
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
    if let Some(initrd) = description.initrd {
        writer
            .property_array_u64("linux,initrd-start", &[initrd.start])
            .map_err(tree_error)?;
        writer
            .property_array_u64("linux,initrd-end", &[initrd.end])
            .map_err(tree_error)?;
    }
    writer.end_node(chosen).map_err(tree_error)?;

    for node in description.devices.nodes() {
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
        .property_array_u32(
            "interrupts",
            &[0, node.window.interrupt - FIRST_SPI, MMIO_INTERRUPT_FLAGS],
        )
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

    fn nodes() -> Vec<Node> {
        vec![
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
        ]
    }

    fn description(model: GicModel) -> Description {
        Description {
            ram_size: 2 << 30,
            vcpu_count: 2,
            gic_model: model,
            boot_arguments: "console=hvc0".to_owned(),
            initrd: None,
            devices: DeviceTable::new(nodes()).expect("two distinct devices"),
        }
    }

    #[test]
    fn the_gicv3_tree_names_the_v3_controller_with_two_regions() {
        let description = description(GicModel::UserspaceV3);
        let regions = description.interrupt_controller_regions();
        assert_eq!(regions.len(), 4);
        assert_eq!(GicModel::UserspaceV3.compatible(), "arm,gic-v3");
        assert_eq!(regions[0], GICV3_DISTRIBUTOR_BASE);
        assert_eq!(regions[2], GICV3_REDISTRIBUTOR_BASE);
        assert_eq!(
            regions[3],
            GICV3_REDISTRIBUTOR_STRIDE * u64::from(description.vcpu_count)
        );
    }

    #[test]
    fn the_gicv2_tree_names_the_v2_controller_with_gicd_then_gicc() {
        let regions = description(GicModel::UserspaceV2).interrupt_controller_regions();
        assert_eq!(regions.len(), 4);
        assert_eq!(GicModel::UserspaceV2.compatible(), "arm,cortex-a15-gic");
        assert_eq!(regions[0], GICV2_DISTRIBUTOR_BASE);
        assert_eq!(regions[2], GICV2_CPU_INTERFACE_BASE);
    }

    #[test]
    fn the_controllers_maintenance_interrupt_is_one_three_cell_ppi() {
        for model in [GicModel::UserspaceV3, GicModel::UserspaceV2] {
            let cells = description(model).interrupt_controller_interrupts();
            assert_eq!(cells.len(), 3, "one specifier of #interrupt-cells");
            assert_eq!(cells, vec![1, 9, 4]);
        }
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
    fn an_initramfs_is_named_in_chosen_only_when_one_is_present() {
        let mut with_initrd = description(GicModel::UserspaceV3);
        with_initrd.initrd = Some(Initrd {
            start: 0x4800_0000,
            end: 0x4900_0000,
        });
        let with = write(&with_initrd).expect("a writable tree");
        let without = write(&description(GicModel::UserspaceV3)).expect("a writable tree");
        assert!(contains(&with, b"linux,initrd-start"));
        assert!(contains(&with, b"linux,initrd-end"));
        assert!(!contains(&without, b"linux,initrd-start"));
    }

    fn contains(blob: &[u8], needle: &[u8]) -> bool {
        blob.windows(needle.len()).any(|window| window == needle)
    }

    #[test]
    fn the_device_table_refuses_a_second_device_in_one_window() {
        let overlapping = vec![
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
                    base: 0x0a00_0000,
                    interrupt: 49,
                },
                256,
            ),
        ];
        assert!(DeviceTable::new(overlapping).is_err());
    }

    #[test]
    fn the_device_table_refuses_a_line_outside_the_spis() {
        // INTID 1019 is the last the controller maps, so 1020 is the first
        // value the table must refuse.
        for interrupt in [0, 31, 1020, 1021] {
            let device = Node::virtio_mmio(
                "block",
                MmioWindow {
                    base: 0x0a00_0000,
                    interrupt,
                },
                256,
            );
            assert!(
                DeviceTable::new(vec![device]).is_err(),
                "interrupt {interrupt} is not an SPI"
            );
        }
    }

    #[test]
    fn the_device_table_answers_the_line_the_injection_raises() {
        let table = DeviceTable::new(nodes()).expect("two distinct devices");
        assert_eq!(table.interrupt("block"), Some(48));
        assert_eq!(table.interrupt("net"), Some(49));
        assert_eq!(table.interrupt("unknown"), None);
        assert_eq!(
            table.window("net").map(|window| window.base),
            Some(0x0a00_0200)
        );
        assert_eq!(WINDOW_SIZE, 0x200);
    }

    #[test]
    fn a_queue_that_is_not_a_power_of_two_is_refused() {
        let device = Node::virtio_mmio(
            "block",
            MmioWindow {
                base: 0x0a00_0000,
                interrupt: 48,
            },
            300,
        );
        assert!(DeviceTable::new(vec![device]).is_err());
    }
}
