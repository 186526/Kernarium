// SPDX-License-Identifier: GPL-2.0-or-later
//! The devices a machine assembles, and the tree that describes them.
//!
//! A `Machine::wire_devices` call turns the plans a configuration produces
//! into the [`Devices`] a run serves: each plan installs its window, its device
//! and the tree entry the guest finds it by, and the wiring attaches the guest
//! memory the queues read. `Machine::write_tree` writes the blob the loader
//! places, from the same device table.
//!
//! A plan opens its device before the hypervisor is asked for anything, so a
//! configuration the host refuses ends creation with no VM, mapping or worker
//! behind it.

use hvf_sys::mem::GuestRam;

use crate::block::{self, BlockDevice};
use crate::fdt::{self, DeviceTable, Node};
use crate::gic::GicModel;
use crate::machine::{DEVICE_WINDOW_BASE, GUEST_RAM_BASE, Machine, MachineConfig};
use crate::net::NetDevice;
use crate::run::device_line;
use crate::virtio_mmio::{Device, Devices};
use crate::{Error, Result};

/// The largest queue the block device serves.
const BLOCK_QUEUE_SIZE: u32 = block::QUEUE_SIZE;

/// The block device the machine builds from `block_images`, and the window it
/// occupies.
pub(crate) struct BlockPlan {
    /// The device itself, opened before the hypervisor is asked for anything.
    device: BlockDevice,
    /// The guest-physical base of the device's register window.
    window: u64,
}

impl BlockPlan {
    /// The block device the configuration asks for, or `None` when it names no
    /// image.
    ///
    /// Every image is opened here, before the hypervisor is asked for
    /// anything, so an image the host refuses ends the machine's creation with
    /// no VM, mapping or worker behind it. Each image keeps the access mode its
    /// configuration gives it, which is what the device's feature bits and its
    /// write refusal are decided from.
    pub(crate) fn of(config: &MachineConfig) -> Result<Option<Self>> {
        let Some(first) = config.block_images.first() else {
            return Ok(None);
        };
        let images = config
            .block_images
            .iter()
            .map(|image| block::Image {
                path: image.path.clone(),
                read_only: image.read_only,
            })
            .collect::<Vec<_>>();
        let device = BlockDevice::new(images).map_err(|source| Error::Device {
            device: first.name.clone(),
            source: Box::new(source),
        })?;
        Ok(Some(BlockPlan {
            device,
            window: DEVICE_WINDOW_BASE,
        }))
    }

    /// What the transport reports about the device behind the window.
    fn transport(&self) -> Device {
        Device {
            device_id: block::DEVICE_ID,
            features: self.device.features(),
            queue_count: 1,
            queue_size: BLOCK_QUEUE_SIZE,
        }
    }

    /// The tree entry the window is described by.
    fn node(&self) -> Node {
        Node::virtio_mmio(
            "block",
            fdt::MmioWindow {
                base: self.window,
                interrupt: device_line(0).0,
            },
            BLOCK_QUEUE_SIZE,
        )
    }
}

/// The network device the machine builds when `net` is set, and the window it
/// occupies.
pub(crate) struct NetPlan {
    /// The device itself, opened before the hypervisor is asked for anything.
    device: NetDevice<Box<dyn crate::net::Packets>>,
    /// The guest-physical base of the device's register window.
    window: u64,
    /// The device's index in the window table, which is what names its line.
    index: usize,
}

impl NetPlan {
    /// The network device the configuration asks for, or `None` when it asks
    /// for none.
    ///
    /// The provider is opened here, before the hypervisor is asked for
    /// anything, so a host without the device layer ends the machine's
    /// creation with no VM or mapping behind it. The window follows the block
    /// device's because a device table keeps its windows in ascending order.
    pub(crate) fn of(config: &MachineConfig, has_block: bool) -> Result<Option<Self>> {
        if !config.net {
            return Ok(None);
        }
        let device = NetDevice::open().map_err(|source| Error::Device {
            device: "net".to_owned(),
            source: Box::new(source),
        })?;
        let (window, index) = Self::placement(has_block);
        Ok(Some(NetPlan {
            device: device.erase(),
            window,
            index,
        }))
    }

    /// The window and the index the network device takes beside a block
    /// device, or without one.
    ///
    /// The device table keeps its windows in order, so a machine with a block
    /// device puts the network device behind the window after it and on the
    /// line after it.
    fn placement(has_block: bool) -> (u64, usize) {
        if has_block {
            (DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE, 1)
        } else {
            (DEVICE_WINDOW_BASE, 0)
        }
    }

    /// What the transport reports about the device behind the window.
    fn transport(&self) -> Device {
        Device {
            device_id: crate::net::DEVICE_ID,
            features: self.device.features(),
            queue_count: crate::net::QUEUE_COUNT,
            queue_size: crate::net::QUEUE_SIZE,
        }
    }

    /// The tree entry the window is described by.
    fn node(&self) -> Node {
        Node::virtio_mmio(
            "net",
            fdt::MmioWindow {
                base: self.window,
                interrupt: device_line(self.index).0,
            },
            crate::net::QUEUE_SIZE,
        )
    }
}

impl Machine {
    /// The tree a machine writes when the configuration names no blob, built
    /// from the device table the assembly installed, so the guest finds the
    /// devices the machine serves.
    pub(crate) fn write_tree(
        config: &MachineConfig,
        model: GicModel,
        devices: &Devices,
    ) -> Result<Vec<u8>> {
        fdt::write(&fdt::Description {
            ram_size: config.guest_ram_bytes,
            vcpu_count: config.vcpu_count,
            gic_model: model,
            boot_arguments: String::new(),
            initrd: None,
            devices: devices.table().clone(),
        })
    }

    /// The devices one block plan asks for: a plan installs its window, its
    /// device and the tree entry the guest finds it by, and an empty plan
    /// installs neither a window nor a device.
    ///
    /// The guest memory is attached here rather than by the caller, so a
    /// `Devices` this answers is ready to serve a queue: a window with no
    /// memory would answer a notify with [`crate::virtio_mmio::AccessError::MissingMemory`].
    pub(crate) fn wire_devices(
        block: Option<BlockPlan>,
        net: Option<NetPlan>,
        ram: &GuestRam,
    ) -> Result<Devices> {
        let mut nodes = Vec::new();
        let mut windows = Vec::new();
        if let Some(plan) = &block {
            nodes.push(plan.node());
            windows.push((plan.window, plan.transport()));
        }
        if let Some(plan) = &net {
            nodes.push(plan.node());
            windows.push((plan.window, plan.transport()));
        }
        let table = DeviceTable::new(nodes)?;
        let mut devices = Devices::new(windows);
        if let Some(plan) = block {
            devices.install_block(0, plan.device);
        }
        if let Some(plan) = net {
            devices.install_net(plan.index, plan.device);
        }
        devices.install_table(table);
        devices.attach_memory(
            ram.guest_memory(GUEST_RAM_BASE)
                .map_err(Error::Hypervisor)?,
        );
        Ok(devices)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Mutex, PoisonError};
    use std::time::{Duration, Instant};

    use hvf_sys::mem::GuestRam;

    use super::*;
    use crate::block;
    use crate::fdt::{self, DeviceTable};
    use crate::gic::SpiLine;
    use crate::machine::Machine;
    use crate::net::NetDevice;
    use crate::run::device_line;

    /// A writable configured image, which every test here but the read-only
    /// one configures.
    fn image(name: &str, path: &std::path::Path) -> crate::machine::BlockImage {
        crate::machine::BlockImage {
            name: name.to_owned(),
            path: path.to_path_buf(),
            read_only: false,
        }
    }

    /// A network provider the test drives without the device layer.
    #[derive(Clone, Debug, Default)]
    struct TestPackets {
        state: std::sync::Arc<Mutex<PacketState>>,
    }

    #[derive(Debug, Default)]
    struct PacketState {
        pending: Vec<Vec<u8>>,
    }

    impl crate::net::Packets for TestPackets {
        fn open(&self) -> Result<(net_sys::MacAddress, u32)> {
            Ok((net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]), 1500))
        }

        fn irq_fd(&self) -> Result<i32> {
            Ok(9)
        }

        fn read(&self, buffer: &mut [u8]) -> Result<usize> {
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            if state.pending.is_empty() {
                return Ok(0);
            }
            let frame = state.pending.remove(0);
            let length = frame.len().min(buffer.len());
            buffer[..length].copy_from_slice(&frame[..length]);
            Ok(length)
        }

        fn write(&self, _frame: &[u8]) -> Result<()> {
            Ok(())
        }
    }

    #[test]
    fn a_machine_assembly_wires_the_block_window_and_serves_a_notify() {
        // `Machine::create` cannot reach its own assembly on a host with no
        // hypervisor, so this drives `wire_devices` with the plan the
        // configuration produces. A window, a device, a tree entry or a
        // memory view that the assembly stops installing fails here, as does
        // an assembly whose window serves no notification.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("root.img");
        std::fs::write(&path, vec![0_u8; 4 << 20]).expect("the image");
        let plan = BlockPlan::of(&MachineConfig {
            block_images: vec![image("root", &path)],
            ..MachineConfig::default()
        })
        .expect("the plan is built")
        .expect("the configuration names an image");
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let mut devices =
            Machine::wire_devices(Some(plan), None, &ram).expect("the devices are wired");

        assert_eq!(devices.windows(), [DEVICE_WINDOW_BASE]);
        assert_eq!(
            devices.table().interrupt("block"),
            Some(device_line(0).0),
            "the tree names the line the run loop raises"
        );

        let memory = ram
            .guest_memory(GUEST_RAM_BASE)
            .expect("the guest memory view");
        let layout = block::QueueLayout {
            descriptor: GUEST_RAM_BASE + 0x1_0000,
            driver: GUEST_RAM_BASE + 0x2_0000,
            device: GUEST_RAM_BASE + 0x3_0000,
            size: 8,
        };
        let header = block::RequestHeader {
            request_type: block::RequestType::Flush,
            sector: 0,
        };
        let chain = [
            block::Descriptor {
                address: GUEST_RAM_BASE + 0x10_0000,
                length: block::RequestHeader::SIZE as u32,
                flags: block::DESCRIPTOR_NEXT,
                next: 1,
            },
            block::Descriptor {
                address: GUEST_RAM_BASE + 0x11_0000,
                length: 1,
                flags: block::DESCRIPTOR_WRITE,
                next: 0,
            },
        ];
        vm_memory::Bytes::write(
            &memory,
            &header.encode(),
            vm_memory::GuestAddress(chain[0].address),
        )
        .expect("the request header");
        for (index, descriptor) in chain.iter().enumerate() {
            vm_memory::Bytes::write(
                &memory,
                &descriptor.encode(),
                vm_memory::GuestAddress(
                    layout.descriptor + index as u64 * block::Descriptor::SIZE as u64,
                ),
            )
            .expect("the descriptor");
        }
        vm_memory::Bytes::write(
            &memory,
            &1_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        vm_memory::Bytes::write(
            &memory,
            &0_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 4),
        )
        .expect("the available ring");

        for (offset, value) in [
            (0x030, 0),
            (0x038, u32::from(layout.size)),
            (0x080, layout.descriptor as u32),
            (0x084, (layout.descriptor >> 32) as u32),
            (0x090, layout.driver as u32),
            (0x094, (layout.driver >> 32) as u32),
            (0x0a0, layout.device as u32),
            (0x0a4, (layout.device >> 32) as u32),
            (0x044, 1),
            (0x070, crate::virtio_mmio::STATUS_DRIVER_OK),
        ] {
            devices
                .store(DEVICE_WINDOW_BASE + offset, 4, value)
                .expect("the driver startup store");
        }
        let served = devices
            .store(DEVICE_WINDOW_BASE + 0x050, 4, 0)
            .expect("the notify is served");
        assert_eq!(
            served.completion,
            crate::virtio_mmio::Completion::Handed { queue: 0 },
            "the device took the notification"
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            0,
            "the line waits for the entry"
        );

        // The worker publishes the entry behind the store, so the test waits
        // for it in guest memory, with a deadline.
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut used = [0_u8; 2];
        loop {
            vm_memory::Bytes::read(
                &memory,
                &mut used,
                vm_memory::GuestAddress(layout.device + 2),
            )
            .expect("the used index");
            if u16::from_le_bytes(used) == 1 {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "the worker did not publish a used entry within ten seconds"
            );
            std::thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(
            devices.pump_completions(),
            [0],
            "the pump answers the window whose entry is readable"
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            crate::virtio_mmio::INTERRUPT_USED_RING
        );
    }

    #[test]
    fn a_written_tree_names_the_block_window_and_its_line() {
        // `Machine::load` writes the tree through `write_tree` from the
        // devices the assembly installed, and `load` has no caller a test can
        // reach. This drives the same helper with the same devices, so a tree
        // built from any other table, or one that moves the window or the
        // line, fails here.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("root.img");
        std::fs::write(&path, vec![0_u8; 1 << 20]).expect("the image");
        let config = MachineConfig {
            block_images: vec![image("root", &path)],
            ..MachineConfig::default()
        };
        let plan = BlockPlan::of(&config)
            .expect("the plan is built")
            .expect("the configuration names an image");
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let devices = Machine::wire_devices(Some(plan), None, &ram).expect("the devices are wired");

        let tree = Machine::write_tree(&config, GicModel::UserspaceV3, &devices)
            .expect("the tree is written");
        let properties = node_properties(&tree, "virtio_mmio@a000000");
        let payload = |name: &str| {
            properties
                .iter()
                .find(|(property, _)| property == name)
                .map(|(_, payload)| payload.as_slice())
                .unwrap_or_else(|| panic!("the node carries {name}"))
        };
        assert_eq!(payload("compatible"), b"virtio,mmio\0");
        let mut register = Vec::new();
        register.extend_from_slice(&DEVICE_WINDOW_BASE.to_be_bytes());
        register.extend_from_slice(&crate::virtio_mmio::WINDOW_SIZE.to_be_bytes());
        assert_eq!(payload("reg"), register, "the window's base and size");
        let mut interrupts = Vec::new();
        for cell in [
            0,
            device_line(0).0 - fdt::FIRST_SPI,
            fdt::MMIO_INTERRUPT_FLAGS,
        ] {
            interrupts.extend_from_slice(&cell.to_be_bytes());
        }
        assert_eq!(
            payload("interrupts"),
            interrupts,
            "the block line as the binding names it"
        );
    }

    /// The properties of the named node in a written tree, read back from the
    /// blob's structure block as `(name, payload)` pairs.
    fn node_properties(blob: &[u8], wanted: &str) -> Vec<(String, Vec<u8>)> {
        const BEGIN_NODE: u32 = 1;
        const END_NODE: u32 = 2;
        const PROP: u32 = 3;

        fn word(blob: &[u8], offset: usize) -> u32 {
            u32::from_be_bytes(blob[offset..offset + 4].try_into().expect("a whole word"))
        }

        let strings = word(blob, 12) as usize;
        let name = blob
            .windows(wanted.len())
            .position(|window| window == wanted.as_bytes())
            .expect("the blob carries the node name");
        assert_eq!(
            word(blob, name - 4),
            BEGIN_NODE,
            "the name is a node's, not a copy inside a property"
        );
        let mut offset = (name + wanted.len() + 4) & !3;
        let mut properties = Vec::new();
        loop {
            match word(blob, offset) {
                END_NODE => break,
                PROP => {
                    let length = word(blob, offset + 4) as usize;
                    let name_offset = strings + word(blob, offset + 8) as usize;
                    let name = &blob[name_offset..];
                    let name = &name[..name.iter().position(|byte| *byte == 0).expect("a name")];
                    let payload = offset + 12;
                    properties.push((
                        String::from_utf8(name.to_vec()).expect("a property name"),
                        blob[payload..payload + length].to_vec(),
                    ));
                    offset = (payload + length + 3) & !3;
                }
                _ => panic!("a device node holds only properties"),
            }
        }
        properties
    }

    #[test]
    fn the_configured_images_become_one_block_window_on_the_first_line() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let root = directory.path().join("root.img");
        let data = directory.path().join("data.img");
        std::fs::write(&root, vec![0_u8; 1 << 20]).expect("the root image");
        std::fs::write(&data, vec![0_u8; 1 << 20]).expect("the data image");
        let plan = BlockPlan::of(&MachineConfig {
            block_images: vec![image("root", &root), image("data", &data)],
            ..MachineConfig::default()
        })
        .expect("the images open")
        .expect("the configuration names images");
        assert_eq!(plan.window, DEVICE_WINDOW_BASE);
        // Both images reach the one device, which presents them back to back.
        assert_eq!(plan.device.images().len(), 2);
        assert_eq!(
            plan.device.config().capacity,
            (2 << 20) / block::SECTOR_SIZE,
            "the capacity covers both images"
        );
        let node = plan.node();
        assert_eq!(node.window.base, DEVICE_WINDOW_BASE);
        assert_eq!(node.window.interrupt, device_line(0).0);
        assert_eq!(node.queue_size, BLOCK_QUEUE_SIZE);
        // The transport reports the block device type and the bits the device
        // offers, which is what the guest negotiates against.
        let transport = plan.transport();
        assert_eq!(transport.device_id, block::DEVICE_ID);
        assert_eq!(transport.features, plan.device.features());
        assert_eq!(transport.queue_count, 1);
        assert_eq!(transport.queue_size, BLOCK_QUEUE_SIZE);
    }

    #[test]
    fn a_configuration_of_read_only_images_offers_the_read_only_feature() {
        // The feature bit is decided from the configured access modes, so a
        // configuration that names only read-only images reaches the guest as
        // a device that offers `VIRTIO_BLK_F_RO`.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("root.img");
        std::fs::write(&path, vec![0_u8; 1 << 20]).expect("the image");
        let plan = BlockPlan::of(&MachineConfig {
            block_images: vec![crate::machine::BlockImage {
                name: "root".to_owned(),
                path,
                read_only: true,
            }],
            ..MachineConfig::default()
        })
        .expect("the image opens")
        .expect("the configuration names an image");
        assert_eq!(
            plan.transport().features,
            block::FEATURE_FLUSH | block::FEATURE_VERSION_1 | block::FEATURE_READ_ONLY
        );
    }

    #[test]
    fn a_net_plan_takes_the_window_after_the_block_device_and_the_second_line() {
        // The device table keeps its windows in ascending order, so a machine
        // with both devices puts the network device behind the second window
        // and on the second line. Neither answer is the block device's.
        assert_eq!(
            NetPlan::placement(true),
            (DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE, 1)
        );
        assert_eq!(device_line(1), SpiLine(fdt::FIRST_SPI + 1));
        // With no block device it takes the first window and the first line.
        assert_eq!(NetPlan::placement(false), (DEVICE_WINDOW_BASE, 0));
        assert_eq!(device_line(0), SpiLine(fdt::FIRST_SPI));
    }

    #[test]
    fn a_net_plan_reports_the_network_devices_own_transport() {
        let plan = NetPlan {
            device: NetDevice::with_config(
                TestPackets::default(),
                crate::net::Config {
                    mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
                    status: crate::net::STATUS_LINK_UP,
                },
            )
            .erase(),
            window: DEVICE_WINDOW_BASE,
            index: 0,
        };
        let transport = plan.transport();
        assert_eq!(transport.device_id, crate::net::DEVICE_ID);
        assert_eq!(transport.queue_count, crate::net::QUEUE_COUNT);
        assert_eq!(transport.queue_size, crate::net::QUEUE_SIZE);
        assert_eq!(transport.features, plan.device.features());
        let node = plan.node();
        assert_eq!(node.name, "net");
        assert_eq!(node.window.base, DEVICE_WINDOW_BASE);
        assert_eq!(node.window.interrupt, device_line(0).0);
        assert_eq!(node.queue_size, crate::net::QUEUE_SIZE);
    }

    #[test]
    fn a_machine_without_the_net_flag_wires_no_network_device() {
        assert!(
            NetPlan::of(&MachineConfig::default(), true)
                .expect("an empty configuration is valid")
                .is_none()
        );
    }

    #[test]
    fn a_machine_with_no_block_image_wires_the_network_device_alone() {
        // The network device alone takes the first window and the first line:
        // neither the block plan's window nor its line may appear, and the
        // configuration space must answer from the installed device.
        let plan = NetPlan {
            device: NetDevice::with_config(
                TestPackets::default(),
                crate::net::Config {
                    mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
                    status: crate::net::STATUS_LINK_UP,
                },
            )
            .erase(),
            window: DEVICE_WINDOW_BASE,
            index: 0,
        };
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let devices = Machine::wire_devices(None, Some(plan), &ram).expect("the devices are wired");

        assert_eq!(devices.windows(), [DEVICE_WINDOW_BASE]);
        assert_eq!(
            devices.table().interrupt("net"),
            Some(device_line(0).0),
            "the tree names the line the run loop raises"
        );
        assert_eq!(device_line(0).0, 32, "the first device sits on FIRST_SPI");
        let config = crate::net::Config {
            mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
            status: crate::net::STATUS_LINK_UP,
        };
        assert_eq!(
            devices
                .load(DEVICE_WINDOW_BASE + crate::virtio_mmio::CONFIG_OFFSET, 8)
                .expect("the net window answers its configuration space")
                .completion,
            crate::virtio_mmio::Completion::Value(u64::from_le_bytes(config.encode())),
            "the installed device answers its own configuration space"
        );
    }

    #[test]
    fn the_network_plans_window_and_line_reach_the_written_tree() {
        // Two windows, the block device first: the tree names both in the
        // order the table holds them, and each interrupt is its own line.
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("root.img");
        std::fs::write(&path, vec![0_u8; 1 << 20]).expect("the image");
        let config = MachineConfig {
            block_images: vec![image("root", &path)],
            ..MachineConfig::default()
        };
        let block = BlockPlan::of(&config)
            .expect("the plan is built")
            .expect("the configuration names an image");
        let net = NetPlan {
            device: NetDevice::with_config(
                TestPackets::default(),
                crate::net::Config {
                    mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
                    status: crate::net::STATUS_LINK_UP,
                },
            )
            .erase(),
            window: DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE,
            index: 1,
        };
        let ram = GuestRam::allocate(16 << 20).expect("guest RAM is allocated");
        let mut devices =
            Machine::wire_devices(Some(block), Some(net), &ram).expect("the devices are wired");
        assert_eq!(
            devices.windows(),
            [
                DEVICE_WINDOW_BASE,
                DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE
            ]
        );
        assert_eq!(devices.table().interrupt("block"), Some(device_line(0).0));
        assert_eq!(devices.table().interrupt("net"), Some(device_line(1).0));
        assert_eq!(
            devices
                .load(
                    DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + 0x008,
                    4
                )
                .expect("the net window answers its device id")
                .completion,
            crate::virtio_mmio::Completion::Value(u64::from(crate::net::DEVICE_ID))
        );
        let config = crate::net::Config {
            mac: net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 3]),
            status: crate::net::STATUS_LINK_UP,
        };
        assert_eq!(
            devices
                .load(
                    DEVICE_WINDOW_BASE
                        + crate::virtio_mmio::WINDOW_SIZE
                        + crate::virtio_mmio::CONFIG_OFFSET,
                    8
                )
                .expect("the net window answers its configuration space")
                .completion,
            crate::virtio_mmio::Completion::Value(u64::from_le_bytes(config.encode())),
            "the installed device answers its own configuration space"
        );
        // A notify only reaches the device through the memory the wiring
        // attached, so serving one here is what the attachment buys.
        let layout = block::QueueLayout {
            descriptor: GUEST_RAM_BASE + 0x1_0000,
            driver: GUEST_RAM_BASE + 0x2_0000,
            device: GUEST_RAM_BASE + 0x3_0000,
            size: 8,
        };
        for (offset, value) in [
            (0x030, crate::net::RX_QUEUE),
            (0x038, u32::from(layout.size)),
            (0x080, (layout.descriptor & 0xffff_ffff) as u32),
            (0x084, (layout.descriptor >> 32) as u32),
            (0x090, (layout.driver & 0xffff_ffff) as u32),
            (0x094, (layout.driver >> 32) as u32),
            (0x0a0, (layout.device & 0xffff_ffff) as u32),
            (0x0a4, (layout.device >> 32) as u32),
            (0x044, 1),
        ] {
            devices
                .store(
                    DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + offset,
                    4,
                    value,
                )
                .expect("the driver startup store");
        }
        devices
            .store(
                DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + 0x070,
                4,
                crate::virtio_mmio::STATUS_DRIVER_OK,
            )
            .expect("the driver status");
        let memory = ram
            .guest_memory(GUEST_RAM_BASE)
            .expect("the guest memory is attached");
        let descriptor = block::Descriptor {
            address: GUEST_RAM_BASE + 0x4_0000,
            length: 2048,
            flags: block::DESCRIPTOR_WRITE,
            next: 0,
        };
        vm_memory::Bytes::write(
            &memory,
            &descriptor.encode(),
            vm_memory::GuestAddress(layout.descriptor),
        )
        .expect("the descriptor");
        vm_memory::Bytes::write(
            &memory,
            &0_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 4),
        )
        .expect("the available ring");
        vm_memory::Bytes::write(
            &memory,
            &1_u16.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        devices
            .store(
                DEVICE_WINDOW_BASE + crate::virtio_mmio::WINDOW_SIZE + 0x050,
                4,
                crate::net::RX_QUEUE,
            )
            .expect("the notify reaches the attached memory");
    }

    #[test]
    fn a_machine_with_no_images_serves_no_window() {
        assert!(
            BlockPlan::of(&MachineConfig::default())
                .expect("an empty configuration is valid")
                .is_none()
        );
        let ram = GuestRam::allocate(4 << 20).expect("guest RAM is allocated");
        let devices = Machine::wire_devices(None, None, &ram).expect("no devices is a valid table");
        assert!(devices.windows().is_empty());
        assert_eq!(devices.table(), &DeviceTable::default());
    }
}
