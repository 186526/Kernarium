// SPDX-License-Identifier: GPL-2.0-or-later
//! The virtio-mmio register window a device is reached through.
//!
//! A guest store or load to a device reaches the run loop as a stage-2 data
//! abort whose faulting IPA falls inside the window `fdt.rs` gives the node, so
//! [`Devices`] subtracts the window's base and asks the device's [`Transport`]
//! to serve the register. The transport answers a load with the value the guest
//! reads, and reports the queue a store notified, which is how a store reaches
//! the device behind the window. [`Decoded::of`] is the decode on its own: a
//! pure function of the faulting address and the access width, so the register
//! layout is checked without a hypervisor.
//!
//! The transport is version 2, the modern layout whose features are split into
//! two 32-bit halves.
//!
//! A device's configuration space is answered by the device behind the window:
//! a block device's [`BlockDevice::config`] is the eight bytes `capacity`
//! occupies, so a load of those bytes reads the encoding the device states. A
//! queue notification is handed on the same way: the run loop starts the
//! device's queue at the rings the transport negotiated and posts the guest's
//! memory to it, which is the point the vCPU thread stops waiting for the
//! device.
//!
//! The used-ring line is raised when the entry it advertises exists, not when
//! the guest notifies: [`Devices::pump_completions`] drains the reports the
//! device's worker published and answers the windows whose entries are now
//! readable, and the run loop raises each of those lines. A report follows its
//! entries into guest memory, so a guest that acknowledges one entry leaves the
//! line low until the next report raises it again.

use std::sync::Arc;
use std::sync::mpsc;

use vm_memory::GuestMemoryMmap;

use crate::block::{BlockDevice, CompletionHook};
use crate::fdt::DeviceTable;
use crate::net::{NetDevice, Packets};

/// `VIRTIO_MMIO_MAGIC_VALUE`: the four bytes `"virt"`.
pub const MAGIC_VALUE: u32 = 0x7472_6976;

/// `VIRTIO_MMIO_VERSION`: the modern, version 2 layout.
pub const VERSION: u32 = 2;

/// The vendor id the transport reports, which virtio leaves unassigned.
pub const VENDOR_ID: u32 = 0;

/// The size of one device's register window, as `fdt.rs` gives its node.
pub const WINDOW_SIZE: u64 = 0x200;

/// The offset the device-specific configuration space starts at.
pub const CONFIG_OFFSET: u64 = 0x100;

/// `VIRTIO_MMIO_INT_VRING`: the used ring has a new entry.
pub const INTERRUPT_USED_RING: u32 = 1 << 0;

/// `VIRTIO_MMIO_INT_CONFIG`: the device configuration changed.
pub const INTERRUPT_CONFIG_CHANGE: u32 = 1 << 1;

/// `VIRTIO_CONFIG_S_ACKNOWLEDGE`.
pub const STATUS_ACKNOWLEDGE: u32 = 1;
/// `VIRTIO_CONFIG_S_DRIVER`.
pub const STATUS_DRIVER: u32 = 2;
/// `VIRTIO_CONFIG_S_DRIVER_OK`.
pub const STATUS_DRIVER_OK: u32 = 4;
/// `VIRTIO_CONFIG_S_FEATURES_OK`.
pub const STATUS_FEATURES_OK: u32 = 8;
/// `VIRTIO_CONFIG_S_NEEDS_RESET`.
pub const STATUS_NEEDS_RESET: u32 = 64;
/// `VIRTIO_CONFIG_S_FAILED`.
pub const STATUS_FAILED: u32 = 128;

/// The status bits the transport keeps, which fit in the word's low byte.
const STATUS_MASK: u32 = 0xff;

/// The mask of one register half.
const HALF_MASK: u64 = 0xffff_ffff;

/// What one offset inside a device's window names.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Register {
    /// The transport's magic value.
    MagicValue,
    /// The transport's version.
    Version,
    /// The device type.
    DeviceId,
    /// The vendor id.
    VendorId,
    /// The selected half of the device's feature bits.
    DeviceFeatures,
    /// Which half of the feature bits the next device-feature read names.
    DeviceFeaturesSelect,
    /// The selected half of the driver's accepted feature bits.
    DriverFeatures,
    /// Which half of the feature bits the next driver-feature write names.
    DriverFeaturesSelect,
    /// Which queue the queue-register block below addresses.
    QueueSelect,
    /// The selected queue's maximum size.
    QueueNumMax,
    /// The selected queue's negotiated size.
    QueueNum,
    /// Whether the selected queue is ready.
    QueueReady,
    /// The selected queue to notify.
    QueueNotify,
    /// The lines the device has raised.
    InterruptStatus,
    /// The lines the guest has handled.
    InterruptAck,
    /// The device's status word.
    Status,
    /// The low half of the selected queue's descriptor table address.
    QueueDescriptorLow,
    /// The high half of the selected queue's descriptor table address.
    QueueDescriptorHigh,
    /// The low half of the selected queue's driver-area address.
    QueueDriverLow,
    /// The high half of the selected queue's driver-area address.
    QueueDriverHigh,
    /// The low half of the selected queue's device-area address.
    QueueDeviceLow,
    /// The high half of the selected queue's device-area address.
    QueueDeviceHigh,
    /// The configuration generation the guest compares across reads.
    ConfigGeneration,
    /// The device-specific configuration space.
    Config,
    /// An offset the modern transport does not define.
    Unknown(u64),
}

impl Register {
    /// What `offset` inside a window names.
    pub fn of(offset: u64) -> Self {
        match offset {
            0x000 => Register::MagicValue,
            0x004 => Register::Version,
            0x008 => Register::DeviceId,
            0x00c => Register::VendorId,
            0x010 => Register::DeviceFeatures,
            0x014 => Register::DeviceFeaturesSelect,
            0x020 => Register::DriverFeatures,
            0x024 => Register::DriverFeaturesSelect,
            0x030 => Register::QueueSelect,
            0x034 => Register::QueueNumMax,
            0x038 => Register::QueueNum,
            0x044 => Register::QueueReady,
            0x050 => Register::QueueNotify,
            0x060 => Register::InterruptStatus,
            0x064 => Register::InterruptAck,
            0x070 => Register::Status,
            0x080 => Register::QueueDescriptorLow,
            0x084 => Register::QueueDescriptorHigh,
            0x090 => Register::QueueDriverLow,
            0x094 => Register::QueueDriverHigh,
            0x0a0 => Register::QueueDeviceLow,
            0x0a4 => Register::QueueDeviceHigh,
            0x0fc => Register::ConfigGeneration,
            offset if offset >= CONFIG_OFFSET => Register::Config,
            offset => Register::Unknown(offset),
        }
    }
}

/// Which of the selected queue's three ring addresses a register carries.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Address {
    /// The descriptor table.
    Descriptor,
    /// The driver area, the available ring.
    Driver,
    /// The device area, the used ring.
    Device,
}

/// The width of one register, which a data abort's syndrome also carries; a
/// mismatch is the guest's error, not the transport's.
pub fn register_width(register: Register) -> u32 {
    match register {
        Register::Config | Register::Unknown(_) => 0,
        _ => 4,
    }
}

/// One queue's ring, as the driver has negotiated it.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Queue {
    /// The size the driver negotiated, zero until it writes `QueueNum`.
    pub size: u32,
    /// Whether the driver has written `QueueReady`, which is what allows the
    /// device to touch the ring.
    pub ready: bool,
    /// The guest physical address of the descriptor table.
    pub descriptor: u64,
    /// The guest physical address of the driver area.
    pub driver: u64,
    /// The guest physical address of the device area.
    pub device: u64,
}

impl Queue {
    /// Records the half of one ring address the register carries.
    fn set_address(&mut self, address: Address, high: bool, value: u32) {
        let field = match address {
            Address::Descriptor => &mut self.descriptor,
            Address::Driver => &mut self.driver,
            Address::Device => &mut self.device,
        };
        *field = if high {
            (*field & HALF_MASK) | (u64::from(value) << 32)
        } else {
            (*field & !HALF_MASK) | u64::from(value)
        };
    }
}

/// What one device's transport reports about the device behind it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Device {
    /// The virtio device type, as `DeviceId` reports it.
    pub device_id: u32,
    /// The feature bits the device offers, in the two halves the selects name.
    pub features: u64,
    /// The number of queues the device serves.
    pub queue_count: u32,
    /// The largest queue size the device serves.
    pub queue_size: u32,
}

/// One access the guest made to a device window, decoded against the windows.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Decoded {
    /// The index of the device whose window the access landed in.
    pub device: usize,
    /// The offset inside that window.
    pub offset: u64,
    /// The access width in bytes, as the data abort reports it.
    pub width: usize,
}

impl Decoded {
    /// The access `address` makes in the window table `bases`, or `None` when
    /// no window covers all `width` bytes and the guest must fault instead.
    pub fn of(bases: &[u64], address: u64, width: usize) -> Option<Self> {
        let width_bytes = u64::try_from(width).ok()?;
        bases.iter().enumerate().find_map(|(device, base)| {
            let offset = address.checked_sub(*base)?;
            let end = offset.checked_add(width_bytes)?;
            (end <= WINDOW_SIZE).then_some(Decoded {
                device,
                offset,
                width,
            })
        })
    }

    /// What the offset names.
    pub fn register(&self) -> Register {
        Register::of(self.offset)
    }

    /// Whether the access carries as many bytes as `width` names.
    fn carries(&self, width: u32) -> bool {
        u32::try_from(self.width).ok() == Some(width)
    }

    /// Whether the access carries the register's own width. The configuration
    /// space has no width of its own, and an offset the layout leaves undefined
    /// names no register to check against.
    fn carries_register(&self, register: Register) -> bool {
        match register {
            Register::Config | Register::Unknown(_) => true,
            register => self.carries(register_width(register)),
        }
    }
}

/// What the run loop does with one access it served.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Completion {
    /// The value the guest's load returns.
    ///
    /// A register is four bytes wide and the configuration space has no width
    /// of its own, so this carries the eight bytes a device answers its
    /// configuration space with as well as one register's four.
    Value(u64),
    /// The store is recorded and the run loop resumes the guest.
    Recorded,
    /// The store notified a queue, which the run loop hands to the device that
    /// owns it.
    Notified {
        /// The queue's index, as `QueueNotify` named it.
        queue: u32,
    },
    /// The store notified a queue whose device took it, which answers the
    /// entries itself: the device's line is raised once the entries are
    /// published, so the run loop resumes the guest and waits for
    /// [`Devices::pump_completions`].
    Handed {
        /// The queue's index, as `QueueNotify` named it.
        queue: u32,
    },
    /// The store cleared the last bit of the device's interrupt status, so the
    /// line the run loop raised for it is now low.
    Lowered,
    /// The access names the device's own configuration space, which the device
    /// answers, at this offset past `CONFIG_OFFSET`.
    DeviceConfig {
        /// The offset inside the configuration space.
        offset: u64,
    },
}

/// What one access to a device window served.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Served {
    /// The device whose window the access landed in.
    pub device: usize,
    /// What the run loop does with the access.
    pub completion: Completion,
}

/// A guest access the transport does not serve.
#[derive(Debug, thiserror::Error)]
pub enum AccessError {
    /// No window the run loop knows covers every byte of the access.
    #[error("the guest's access is outside every device window")]
    Unmapped,
    /// The access width is not the width the register has.
    #[error("the guest's {width}-byte access does not carry the {register:?} register")]
    Width {
        /// The register the offset names.
        register: Register,
        /// The width the guest used.
        width: usize,
    },
    /// A store to a register that answers loads only.
    #[error("the guest stored to the read-only register {0:?}")]
    ReadOnly(Register),
    /// A store to an offset the modern layout leaves undefined.
    #[error("the guest stored to the undefined offset {offset:#x}")]
    Undefined {
        /// The offset inside the window.
        offset: u64,
    },
    /// A queue the device does not have.
    #[error("the device has no queue {0}")]
    NoSuchQueue(u32),
    /// A queue the driver has not marked ready.
    #[error("the guest notified queue {0}, which the driver has not marked ready")]
    QueueNotReady(u32),
    /// A notify before the driver marked the device started.
    #[error("the guest notified a queue before it wrote DRIVER_OK")]
    DeviceNotReady,
    /// A queue size that is not a power of two no larger than the maximum.
    #[error("queue size {value} is past the maximum {max} or not a power of two")]
    QueueSize {
        /// The size the guest asked for.
        value: u32,
        /// The largest size the device serves.
        max: u32,
    },
    /// A notify reached a device with no guest memory attached, so the device
    /// has no rings to read.
    #[error("the device has no guest memory to read its rings through")]
    MissingMemory,
    /// The device behind a window the run loop served is absent.
    #[error("the device {0} has no device behind it")]
    NoSuchDevice(usize),
    /// The block device behind a window failed to start or take a readiness.
    #[error("the block device behind device {device} refused the notify: {source}")]
    Block {
        /// The index of the device behind the window.
        device: usize,
        /// The failure the block device reported.
        #[source]
        source: Box<crate::Error>,
    },
    /// The network device behind a window refused the readiness.
    #[error("the network device behind device {device} refused the notify: {source}")]
    Net {
        /// The index of the device behind the window.
        device: usize,
        /// The failure the network device reported.
        #[source]
        source: Box<crate::Error>,
    },
}

/// One device's transport registers and the state a driver has driven them to.
#[derive(Clone, Debug)]
pub struct Transport {
    device: Device,
    status: u32,
    interrupt_status: u32,
    device_features_select: u32,
    driver_features_select: u32,
    driver_features: u64,
    queue_select: u32,
    queues: Vec<Queue>,
    config_generation: u32,
}

impl Transport {
    /// A transport for `device`, in the state a device that no driver has
    /// touched is in.
    pub fn new(device: Device) -> Self {
        Transport {
            device,
            status: 0,
            interrupt_status: 0,
            device_features_select: 0,
            driver_features_select: 0,
            driver_features: 0,
            queue_select: 0,
            queues: vec![Queue::default(); device.queue_count as usize],
            config_generation: 0,
        }
    }

    /// The device the transport speaks for.
    pub fn device(&self) -> Device {
        self.device
    }

    /// The driver's status word.
    pub fn status(&self) -> u32 {
        self.status
    }

    /// Whether the driver has finished feature negotiation and started the
    /// device, which is the state a queue is served in.
    pub fn is_driver_ok(&self) -> bool {
        self.status & STATUS_DRIVER_OK != 0
    }

    /// The feature bits the driver accepted, which are the offered bits it
    /// wrote.
    pub fn driver_features(&self) -> u64 {
        self.driver_features
    }

    /// The lines the device has raised and the driver has not acknowledged.
    pub fn interrupt_status(&self) -> u32 {
        self.interrupt_status
    }

    /// The queue at `index`, or `None` when the device has no such queue.
    pub fn queue(&self, index: u32) -> Option<&Queue> {
        self.queues.get(index as usize)
    }

    /// Records that the device raised `lines`.
    pub fn raise(&mut self, lines: u32) {
        self.interrupt_status |= lines;
    }

    /// Records that the bytes of the device's configuration space changed,
    /// which the guest notices through the generation and the raised line.
    pub fn config_changed(&mut self) {
        self.config_generation = self.config_generation.wrapping_add(1);
        self.raise(INTERRUPT_CONFIG_CHANGE);
    }

    /// Serves a load of the register `access` names.
    pub fn load(&self, access: Decoded) -> Result<Completion, AccessError> {
        let register = access.register();
        let value = match register {
            Register::Config => {
                return Ok(Completion::DeviceConfig {
                    offset: access.offset - CONFIG_OFFSET,
                });
            }
            // An offset the layout leaves undefined reads as zero, which is
            // what the guest sees from a register a device does not drive.
            Register::Unknown(_) => return Ok(Completion::Value(0)),
            Register::MagicValue => MAGIC_VALUE,
            Register::Version => VERSION,
            Register::DeviceId => self.device.device_id,
            Register::VendorId => VENDOR_ID,
            Register::DeviceFeatures => {
                feature_half(self.device.features, self.device_features_select)
            }
            Register::DriverFeatures => {
                feature_half(self.driver_features, self.driver_features_select)
            }
            Register::QueueNumMax => self.selected().map_or(0, |_| self.device.queue_size),
            Register::QueueNum => self.selected().map_or(0, |queue| queue.size),
            Register::QueueReady => self.selected().map_or(0, |queue| u32::from(queue.ready)),
            Register::InterruptStatus => self.interrupt_status,
            Register::Status => self.status,
            Register::QueueDescriptorLow => self
                .selected()
                .map_or(0, |queue| low_half(queue.descriptor)),
            Register::QueueDescriptorHigh => self
                .selected()
                .map_or(0, |queue| high_half(queue.descriptor)),
            Register::QueueDriverLow => self.selected().map_or(0, |queue| low_half(queue.driver)),
            Register::QueueDriverHigh => self.selected().map_or(0, |queue| high_half(queue.driver)),
            Register::QueueDeviceLow => self.selected().map_or(0, |queue| low_half(queue.device)),
            Register::QueueDeviceHigh => self.selected().map_or(0, |queue| high_half(queue.device)),
            Register::ConfigGeneration => self.config_generation,
            // The registers the driver only writes answer a load with zero.
            Register::DeviceFeaturesSelect
            | Register::DriverFeaturesSelect
            | Register::QueueSelect
            | Register::QueueNotify
            | Register::InterruptAck => 0,
        };
        if !access.carries_register(register) {
            return Err(AccessError::Width {
                register,
                width: access.width,
            });
        }
        Ok(Completion::Value(u64::from(value)))
    }

    /// Serves a store of `value` to the register `access` names.
    pub fn store(&mut self, access: Decoded, value: u32) -> Result<Completion, AccessError> {
        let register = access.register();
        if !access.carries_register(register) {
            return Err(AccessError::Width {
                register,
                width: access.width,
            });
        }
        let completion = match register {
            Register::Config => Completion::DeviceConfig {
                offset: access.offset - CONFIG_OFFSET,
            },
            Register::DeviceFeaturesSelect => {
                self.device_features_select = value;
                Completion::Recorded
            }
            Register::DriverFeaturesSelect => {
                self.driver_features_select = value;
                Completion::Recorded
            }
            Register::DriverFeatures => {
                self.accept_driver_features(value);
                Completion::Recorded
            }
            Register::QueueSelect => {
                self.queue_select = value;
                Completion::Recorded
            }
            Register::QueueNum => {
                self.set_queue_num(value)?;
                Completion::Recorded
            }
            Register::QueueReady => {
                self.set_queue_ready(value);
                Completion::Recorded
            }
            Register::QueueNotify => Completion::Notified {
                queue: self.notify(value)?,
            },
            Register::InterruptAck => {
                self.interrupt_status &= !value;
                if self.interrupt_status == 0 {
                    Completion::Lowered
                } else {
                    Completion::Recorded
                }
            }
            Register::Status => {
                self.set_status(value);
                Completion::Recorded
            }
            Register::QueueDescriptorLow => {
                self.set_queue_address(Address::Descriptor, false, value)?;
                Completion::Recorded
            }
            Register::QueueDescriptorHigh => {
                self.set_queue_address(Address::Descriptor, true, value)?;
                Completion::Recorded
            }
            Register::QueueDriverLow => {
                self.set_queue_address(Address::Driver, false, value)?;
                Completion::Recorded
            }
            Register::QueueDriverHigh => {
                self.set_queue_address(Address::Driver, true, value)?;
                Completion::Recorded
            }
            Register::QueueDeviceLow => {
                self.set_queue_address(Address::Device, false, value)?;
                Completion::Recorded
            }
            Register::QueueDeviceHigh => {
                self.set_queue_address(Address::Device, true, value)?;
                Completion::Recorded
            }
            // Every other register answers loads only, and an offset the
            // layout leaves undefined is not a register at all.
            register => {
                return Err(match register {
                    Register::Unknown(offset) => AccessError::Undefined { offset },
                    register => AccessError::ReadOnly(register),
                });
            }
        };
        Ok(completion)
    }

    /// The queue `QueueSelect` names.
    fn selected(&self) -> Option<&Queue> {
        self.queues.get(self.queue_select as usize)
    }

    /// The queue `QueueSelect` names, which a store to a queue register needs.
    fn selected_queue_mut(&mut self) -> Result<&mut Queue, AccessError> {
        let index = self.queue_select;
        self.queues
            .get_mut(index as usize)
            .ok_or(AccessError::NoSuchQueue(index))
    }

    /// Records the half of the selected queue's address the register carries.
    fn set_queue_address(
        &mut self,
        address: Address,
        high: bool,
        value: u32,
    ) -> Result<(), AccessError> {
        self.selected_queue_mut()?.set_address(address, high, value);
        Ok(())
    }

    /// Records the size the driver chose for the selected queue.
    fn set_queue_num(&mut self, value: u32) -> Result<(), AccessError> {
        let max = self.device.queue_size;
        if !value.is_power_of_two() || value > max {
            return Err(AccessError::QueueSize { value, max });
        }
        self.selected_queue_mut()?.size = value;
        Ok(())
    }

    /// Records whether the driver has marked the selected queue ready; a store
    /// of zero returns the queue to the state a reset device is in.
    fn set_queue_ready(&mut self, value: u32) {
        let ready = value & 1 != 0;
        if let Ok(queue) = self.selected_queue_mut() {
            if ready {
                queue.ready = true;
            } else {
                *queue = Queue::default();
            }
        }
    }

    /// The queue a notify names, which the run loop then hands to the device.
    fn notify(&self, value: u32) -> Result<u32, AccessError> {
        if !self.is_driver_ok() {
            return Err(AccessError::DeviceNotReady);
        }
        match self.queues.get(value as usize) {
            Some(queue) if queue.ready => Ok(value),
            Some(_) => Err(AccessError::QueueNotReady(value)),
            None => Err(AccessError::NoSuchQueue(value)),
        }
    }

    /// Records the feature bits the driver accepted, which are the offered bits
    /// it wrote into the selected half.
    fn accept_driver_features(&mut self, value: u32) {
        let select = self.driver_features_select;
        let offered = feature_half(self.device.features, select);
        self.driver_features = with_feature_half(self.driver_features, select, value & offered);
    }

    /// Records the driver's status word; a store of zero is the reset the
    /// driver sends to return the device to its starting state.
    fn set_status(&mut self, value: u32) {
        let status = value & STATUS_MASK;
        if status == 0 {
            self.reset();
        } else {
            self.status = status;
        }
    }

    /// Returns the transport to the state a freshly reset device is in: no
    /// queue negotiated, no features accepted and no line raised. The
    /// configuration generation is the device's own and outlives a reset.
    ///
    /// A device behind the window keeps the rings its worker was started at,
    /// so a driver that resets the transport and negotiates new rings is still
    /// served from the first set. One boot negotiates once, so this bounds the
    /// transport to a single driver initialization.
    fn reset(&mut self) {
        self.status = 0;
        self.interrupt_status = 0;
        self.device_features_select = 0;
        self.driver_features_select = 0;
        self.driver_features = 0;
        self.queue_select = 0;
        self.queues.fill(Queue::default());
    }
}

/// One network device's front end behind a window: the device and the
/// avail-ring cursors each of its two queues has been served up to.
#[derive(Debug)]
struct NetFront {
    device: NetDevice<Box<dyn Packets>>,
    rx: u16,
    tx: u16,
    /// Whether the device published entries the pump has not raised yet.
    pending: bool,
}

/// The devices' windows, in the order the tree names them.
///
/// The run loop owns one of these beside its guest RAM: a data abort's faulting
/// address and width go in, and the device and the queue a store reached come
/// back out.
///
/// A window whose device is a block or network device carries that device
/// behind it: its configuration space is answered from the device's own
/// configuration, and a queue notify reaches the device. The guest memory view
/// the device reads the rings through is [`Devices::attach_memory`]'s.
#[derive(Debug)]
pub struct Devices {
    windows: Vec<u64>,
    transports: Vec<Transport>,
    blocks: Vec<Option<BlockDevice>>,
    nets: Vec<Option<NetFront>>,
    memory: Option<GuestMemoryMmap<()>>,
    table: DeviceTable,
    completion_wake: Option<mpsc::Sender<()>>,
}

impl Devices {
    /// The devices behind `windows`, each entry pairing a window base with the
    /// device it reaches.
    pub fn new(devices: impl IntoIterator<Item = (u64, Device)>) -> Self {
        let mut windows = Vec::new();
        let mut transports = Vec::new();
        let mut blocks = Vec::new();
        let mut nets = Vec::new();
        for (base, device) in devices {
            windows.push(base);
            transports.push(Transport::new(device));
            blocks.push(None);
            nets.push(None);
        }
        Devices {
            windows,
            transports,
            blocks,
            nets,
            memory: None,
            table: DeviceTable::default(),
            completion_wake: None,
        }
    }

    /// Puts `device` behind the window at `index`, which is the one
    /// [`Devices::new`] took in that position.
    pub fn install_block(&mut self, index: usize, device: BlockDevice) {
        if let Some(slot) = self.blocks.get_mut(index) {
            *slot = Some(device);
        }
    }

    /// Puts the network `device` behind the window at `index`, which is the
    /// one [`Devices::new`] took in that position.
    pub fn install_net<P: Packets + 'static>(&mut self, index: usize, device: NetDevice<P>) {
        if let Some(slot) = self.nets.get_mut(index) {
            *slot = Some(NetFront {
                device: device.erase(),
                rx: 0,
                tx: 0,
                pending: false,
            });
        }
    }

    /// The descriptors that become readable when a network device behind a
    /// window has frames for the guest, which is what the run loop watches.
    ///
    /// A provider that cannot name its descriptor is reported as the device's
    /// failure, because a run that cannot watch the device must not start.
    pub fn net_irqs(&self) -> crate::Result<Vec<i32>> {
        self.nets
            .iter()
            .flatten()
            .map(|front| {
                front
                    .device
                    .irq_fd()
                    .map_err(|source| crate::Error::Device {
                        device: "net".to_owned(),
                        source: Box::new(source),
                    })
            })
            .collect()
    }

    /// Serves every network device a readiness of one of its interrupt
    /// descriptors and answers how many frames it delivered.
    ///
    /// A device whose receive queue serves frames marks itself pending and
    /// wakes the completion pump, which is what raises its line once the
    /// entries exist. The watched descriptor is level-triggered, so a readiness
    /// that delivers no frame, because the driver has not started the device or
    /// has posted no buffer, answers zero and its caller backs off instead of
    /// spinning on it. A serve that faults answers the device's error.
    pub fn receive(&mut self) -> Result<usize, AccessError> {
        let memory = self.memory.clone().ok_or(AccessError::MissingMemory)?;
        let mut served = 0_usize;
        let mut frames = 0_usize;
        for (index, slot) in self.nets.iter_mut().enumerate() {
            let Some(front) = slot.as_mut() else {
                continue;
            };
            let transport = &self.transports[index];
            if !transport.is_driver_ok() {
                continue;
            }
            let layout = queue_layout(transport, crate::net::RX_QUEUE)?;
            let drained = front
                .device
                .drain_queue(&memory, layout, &mut front.rx)
                .map_err(|source| AccessError::Net {
                    device: index,
                    source: Box::new(source),
                })?;
            if drained.frames > 0 {
                front.pending = true;
                frames += drained.frames;
                served += 1;
            }
        }
        if let Some(wake) = &self.completion_wake {
            for _ in 0..served {
                let _ = wake.send(());
            }
        }
        Ok(frames)
    }

    /// Records the table the machine's own tree describes these devices with,
    /// so the run loop writes the tree that matches the windows it serves.
    pub fn install_table(&mut self, table: DeviceTable) {
        self.table = table;
    }

    /// The table this machine's tree describes its devices with.
    pub fn table(&self) -> &DeviceTable {
        &self.table
    }

    /// Installs the guest memory the block devices read their rings through.
    pub fn attach_memory(&mut self, memory: GuestMemoryMmap<()>) {
        self.memory = Some(memory);
    }

    /// Installs the channel whose sends report that a block device published
    /// used-ring entries, which is what wakes the run loop's completion pump.
    pub fn install_completion_wake(&mut self, wake: mpsc::Sender<()>) {
        self.completion_wake = Some(wake);
    }

    /// Drains the used-ring reports every device has published and answers the
    /// index of each window whose entries are now readable.
    ///
    /// A report follows the entries it describes into guest memory, so a
    /// window whose count is non-zero has the line its guest must see raised.
    pub fn pump_completions(&mut self) -> Vec<usize> {
        let mut raised = Vec::new();
        for (index, slot) in self.blocks.iter().enumerate() {
            let drained = slot
                .as_ref()
                .and_then(BlockDevice::queue)
                .map_or(0, |queue| queue.drain_completions());
            if drained > 0 {
                self.transports[index].raise(INTERRUPT_USED_RING);
                raised.push(index);
            }
        }
        for (index, slot) in self.nets.iter_mut().enumerate() {
            let Some(front) = slot.as_mut() else {
                continue;
            };
            if front.pending {
                front.pending = false;
                self.transports[index].raise(INTERRUPT_USED_RING);
                raised.push(index);
            }
        }
        raised
    }

    /// The base of each device's window, in the order [`Devices::new`] took
    /// them, which is what [`Decoded::of`] decodes an address against.
    pub fn windows(&self) -> &[u64] {
        &self.windows
    }

    /// The transport of the device at `index`.
    pub fn transport(&self, index: usize) -> Option<&Transport> {
        self.transports.get(index)
    }

    /// The mutable transport of the device at `index`.
    pub fn transport_mut(&mut self, index: usize) -> Option<&mut Transport> {
        self.transports.get_mut(index)
    }

    /// Serves the load the guest made to `address` at `width` bytes.
    pub fn load(&self, address: u64, width: usize) -> Result<Served, AccessError> {
        let access = Decoded::of(&self.windows, address, width).ok_or(AccessError::Unmapped)?;
        let transport = &self.transports[access.device];
        if let Register::Config = access.register() {
            if let Some(net) = self.net(access.device) {
                let value = net
                    .device
                    .config()
                    .value_at(access.offset - CONFIG_OFFSET, width);
                return Ok(Served {
                    device: access.device,
                    completion: Completion::Value(value),
                });
            }
            if let Some(block) = self.block(access.device) {
                let value = block
                    .config()
                    .value_at(access.offset - CONFIG_OFFSET, width);
                return Ok(Served {
                    device: access.device,
                    completion: Completion::Value(value),
                });
            }
        }
        let completion = transport.load(access)?;
        Ok(Served {
            device: access.device,
            completion,
        })
    }

    /// Serves the store of `value` the guest made to `address` at `width` bytes.
    pub fn store(&mut self, address: u64, width: usize, value: u32) -> Result<Served, AccessError> {
        let access = Decoded::of(&self.windows, address, width).ok_or(AccessError::Unmapped)?;
        if let Register::Config = access.register() {
            if self.block(access.device).is_some() || self.net(access.device).is_some() {
                return Err(AccessError::ReadOnly(Register::Config));
            }
        }
        let completion = self.transports[access.device].store(access, value)?;
        let completion = match completion {
            Completion::Notified { queue } if self.block(access.device).is_some() => {
                self.notify_block(access.device, queue)?;
                // The device owns the line from here: its worker raises no
                // interrupt, and the run loop raises this window's line when
                // [`Devices::pump_completions`] sees the entries published.
                Completion::Handed { queue }
            }
            Completion::Notified { queue } if self.net(access.device).is_some() => {
                self.notify_net(access.device, queue)?;
                Completion::Handed { queue }
            }
            completion => completion,
        };
        Ok(Served {
            device: access.device,
            completion,
        })
    }

    /// The block device at `index`, when the window at that index is served by
    /// one.
    fn block(&self, index: usize) -> Option<&BlockDevice> {
        self.blocks.get(index).and_then(Option::as_ref)
    }

    /// The network device at `index`, when the window at that index is served
    /// by one.
    fn net(&self, index: usize) -> Option<&NetFront> {
        self.nets.get(index).and_then(Option::as_ref)
    }

    /// Hands queue `queue` of device `index` to its network device: the receive
    /// queue drains the frames the provider has, and the transmit queue writes
    /// the frames the driver posted.
    ///
    /// The drain runs here, on the calling thread, so the vCPU thread waits for
    /// the provider's frames and no more; the entries land in guest memory
    /// before the store returns. The pump raises the line, as it does for a
    /// block device.
    fn notify_net(&mut self, index: usize, queue: u32) -> Result<(), AccessError> {
        let transport = &self.transports[index];
        let rings = transport
            .queue(queue)
            .ok_or(AccessError::NoSuchQueue(queue))?;
        if !rings.ready {
            return Err(AccessError::QueueNotReady(queue));
        }
        let layout = queue_layout(transport, queue)?;
        let memory = self.memory.clone().ok_or(AccessError::MissingMemory)?;
        let front = self
            .nets
            .get_mut(index)
            .and_then(Option::as_mut)
            .ok_or(AccessError::NoSuchDevice(index))?;
        if queue == crate::net::RX_QUEUE {
            let drained = front
                .device
                .drain_queue(&memory, layout, &mut front.rx)
                .map_err(|source| AccessError::Net {
                    device: index,
                    source: Box::new(source),
                })?;
            if drained.frames > 0 {
                front.pending = true;
            }
        } else if queue == crate::net::TX_QUEUE {
            let batch = front
                .device
                .transmit_queue(&memory, layout, &mut front.tx)
                .map_err(|source| AccessError::Net {
                    device: index,
                    source: Box::new(source),
                })?;
            if batch.frames > 0 {
                front.pending = true;
            }
        }
        if front.pending {
            if let Some(wake) = &self.completion_wake {
                let _ = wake.send(());
            }
        }
        Ok(())
    }

    /// Hands queue `queue` of device `index` to its block device: the worker
    /// starts at the rings the transport negotiated and the guest's memory is
    /// posted to it.
    ///
    /// The post returns here, before the worker's I/O or its `fsync` has run,
    /// so the vCPU thread never waits for the device. The worker's report
    /// wakes the run loop's pump, which is what raises this window's line once
    /// the used-ring entry the report describes is readable.
    fn notify_block(&mut self, index: usize, queue: u32) -> Result<(), AccessError> {
        let transport = &self.transports[index];
        let rings = transport
            .queue(queue)
            .ok_or(AccessError::NoSuchQueue(queue))?;
        let layout = crate::block::QueueLayout {
            descriptor: rings.descriptor,
            driver: rings.driver,
            device: rings.device,
            size: u16::try_from(rings.size).map_err(|_| AccessError::QueueSize {
                value: rings.size,
                max: transport.device().queue_size,
            })?,
        };
        let memory = self.memory.clone().ok_or(AccessError::MissingMemory)?;
        let block = self
            .blocks
            .get_mut(index)
            .and_then(Option::as_mut)
            .ok_or(AccessError::NoSuchDevice(index))?;
        let hook: Option<CompletionHook> = self.completion_wake.clone().map(|wake| {
            Arc::new(move || {
                let _ = wake.send(());
            }) as CompletionHook
        });
        let started = block
            .start_queue(layout, hook)
            .map_err(|source| AccessError::Block {
                device: index,
                source: Box::new(source),
            })?;
        started.kick(memory).map_err(|source| AccessError::Block {
            device: index,
            source: Box::new(source),
        })
    }
}

/// The split-ring layout of queue `queue` on `transport`, as the driver
/// negotiated it.
fn queue_layout(
    transport: &Transport,
    queue: u32,
) -> Result<crate::block::QueueLayout, AccessError> {
    let rings = transport
        .queue(queue)
        .ok_or(AccessError::NoSuchQueue(queue))?;
    Ok(crate::block::QueueLayout {
        descriptor: rings.descriptor,
        driver: rings.driver,
        device: rings.device,
        size: u16::try_from(rings.size).map_err(|_| AccessError::QueueSize {
            value: rings.size,
            max: transport.device().queue_size,
        })?,
    })
}

/// The low 32 bits a queue address's low-half register carries.
fn low_half(address: u64) -> u32 {
    (address & HALF_MASK) as u32
}

/// The high 32 bits a queue address's high-half register carries.
fn high_half(address: u64) -> u32 {
    (address >> 32) as u32
}

/// The 32-bit half of `features` that `select` names, zero past the second.
fn feature_half(features: u64, select: u32) -> u32 {
    match select {
        0 => low_half(features),
        1 => high_half(features),
        _ => 0,
    }
}

/// `features` with the half `select` names replaced by `value`, which a select
/// past the second leaves alone.
fn with_feature_half(features: u64, select: u32, value: u32) -> u64 {
    match select {
        0 => (features & !HALF_MASK) | u64::from(value),
        1 => (features & HALF_MASK) | (u64::from(value) << 32),
        _ => features,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::block;
    use crate::net;

    const BLOCK_WINDOW: u64 = 0x0a00_0000;
    const NET_WINDOW: u64 = 0x0a00_0200;

    const BLOCK_FEATURES: u64 = (1 << 5) | (1 << 9) | (1 << 32);
    const NET_FEATURES: u64 = (1 << 5) | (1 << 16) | (1 << 32);

    const NET_QUEUES: u32 = 2;

    fn devices() -> Devices {
        Devices::new([
            (
                BLOCK_WINDOW,
                Device {
                    device_id: 2,
                    features: BLOCK_FEATURES,
                    queue_count: 1,
                    queue_size: 256,
                },
            ),
            (
                NET_WINDOW,
                Device {
                    device_id: 1,
                    features: NET_FEATURES,
                    queue_count: NET_QUEUES,
                    queue_size: 256,
                },
            ),
        ])
    }

    fn value(devices: &Devices, address: u64) -> u32 {
        u32::try_from(load(devices, address)).expect("the register is four bytes wide")
    }

    fn load(devices: &Devices, address: u64) -> u64 {
        match devices
            .load(address, 4)
            .expect("the transport serves the load")
            .completion
        {
            Completion::Value(value) => value,
            completion => panic!("a load of {address:#x} answered {completion:?}"),
        }
    }

    fn store(devices: &mut Devices, address: u64, value: u32) -> Completion {
        devices
            .store(address, 4, value)
            .expect("the transport serves the store")
            .completion
    }

    #[test]
    fn the_window_decodes_every_register_the_modern_layout_defines() {
        assert_eq!(Register::of(0x000), Register::MagicValue);
        assert_eq!(Register::of(0x004), Register::Version);
        assert_eq!(Register::of(0x070), Register::Status);
        assert_eq!(Register::of(0x0a4), Register::QueueDeviceHigh);
        assert_eq!(Register::of(0x0fc), Register::ConfigGeneration);
    }

    #[test]
    fn the_configuration_space_starts_at_its_own_offset() {
        assert_eq!(Register::of(CONFIG_OFFSET), Register::Config);
        assert_eq!(Register::of(CONFIG_OFFSET + 0x40), Register::Config);
    }

    #[test]
    fn an_offset_the_layout_does_not_define_keeps_its_value() {
        assert_eq!(Register::of(0x018), Register::Unknown(0x018));
        assert_eq!(Register::of(0x1000), Register::Config);
        assert_eq!(register_width(Register::Unknown(0x018)), 0);
    }

    #[test]
    fn the_decode_names_the_device_and_the_offset_the_address_lands_in() {
        let bases = [BLOCK_WINDOW, NET_WINDOW];
        assert_eq!(
            Decoded::of(&bases, BLOCK_WINDOW, 4),
            Some(Decoded {
                device: 0,
                offset: 0,
                width: 4,
            })
        );
        assert_eq!(
            Decoded::of(&bases, NET_WINDOW + 0x070, 4),
            Some(Decoded {
                device: 1,
                offset: 0x070,
                width: 4,
            })
        );
        // The last four bytes of a window are inside it, a four-byte access
        // that starts inside and ends outside it covers no window, and neither
        // does one that ends where the window starts.
        assert_eq!(
            Decoded::of(&bases, NET_WINDOW + WINDOW_SIZE - 4, 4).map(|access| access.offset),
            Some(WINDOW_SIZE - 4)
        );
        assert_eq!(Decoded::of(&bases, NET_WINDOW + WINDOW_SIZE - 2, 4), None);
        assert_eq!(Decoded::of(&bases, NET_WINDOW + WINDOW_SIZE, 4), None);
        assert_eq!(Decoded::of(&bases, BLOCK_WINDOW - 4, 4), None);
    }

    #[test]
    fn a_walk_that_negotiates_a_queue_reaches_that_devices_queue() {
        let mut devices = devices();
        // The driver selects the net device's second queue and describes its
        // ring through the six address registers.
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x030, 1),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x038, 128),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x080, 0x1000_0000),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x084, 1),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x090, 0x2000_0000),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x094, 1),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x0a0, 0x3000_0000),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x0a4, 1),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x044, 1),
            Completion::Recorded
        );
        assert_eq!(
            store(
                &mut devices,
                NET_WINDOW + 0x070,
                STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK
            ),
            Completion::Recorded
        );
        assert_eq!(
            devices
                .store(NET_WINDOW + 0x050, 4, 1)
                .expect("the notify is recorded"),
            Served {
                device: 1,
                completion: Completion::Notified { queue: 1 },
            }
        );

        let queue = devices
            .transport(1)
            .expect("the net transport")
            .queue(1)
            .expect("the net device has a second queue");
        assert_eq!(queue.size, 128);
        assert!(queue.ready);
        assert_eq!(queue.descriptor, 0x1_1000_0000);
        assert_eq!(queue.driver, 0x1_2000_0000);
        assert_eq!(queue.device, 0x1_3000_0000);
        // The block device's only queue was never selected, so the walk left it
        // in the state a reset device is in.
        let untouched = devices
            .transport(0)
            .expect("the block transport")
            .queue(0)
            .expect("the block device has a queue");
        assert_eq!(*untouched, Queue::default());
    }

    #[test]
    fn the_identity_registers_name_the_transport_and_the_device() {
        let devices = devices();
        assert_eq!(value(&devices, BLOCK_WINDOW), MAGIC_VALUE);
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x004), VERSION);
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x008), 2);
        assert_eq!(value(&devices, NET_WINDOW + 0x008), 1);
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x00c), VENDOR_ID);
    }

    #[test]
    fn each_feature_half_follows_its_select_and_stops_at_the_second() {
        let mut devices = devices();
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x010), (1 << 5) | (1 << 9));
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x014, 1),
            Completion::Recorded
        );
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x010), 1);
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x014, 2),
            Completion::Recorded
        );
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x010), 0);

        // The driver accepts the read-only feature the device offers and a bit
        // it does not, which the transport keeps out of the accepted set.
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x024, 0),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x020, (1 << 5) | (1 << 6)),
            Completion::Recorded
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .driver_features(),
            1 << 5
        );
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x024, 1),
            Completion::Recorded
        );
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x020, 1),
            Completion::Recorded
        );
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x020), 1);
    }

    #[test]
    fn a_store_to_a_register_that_answers_loads_only_is_refused() {
        let mut devices = devices();
        assert!(matches!(
            devices.store(BLOCK_WINDOW, 4, 0),
            Err(AccessError::ReadOnly(Register::MagicValue))
        ));
        assert!(matches!(
            devices.store(BLOCK_WINDOW + 0x034, 4, 0),
            Err(AccessError::ReadOnly(Register::QueueNumMax))
        ));
        assert!(matches!(
            devices.store(BLOCK_WINDOW + 0x018, 4, 0),
            Err(AccessError::Undefined { offset: 0x018 })
        ));
        assert_eq!(
            devices
                .load(BLOCK_WINDOW + 0x018, 4)
                .expect("an undefined offset reads as zero")
                .completion,
            Completion::Value(0)
        );
    }

    #[test]
    fn an_access_of_another_width_or_outside_every_window_is_refused() {
        let mut devices = devices();
        assert!(matches!(
            devices.store(BLOCK_WINDOW + 0x070, 2, 0),
            Err(AccessError::Width {
                register: Register::Status,
                width: 2
            })
        ));
        assert!(matches!(
            devices.load(BLOCK_WINDOW + 0x070, 1),
            Err(AccessError::Width {
                register: Register::Status,
                width: 1
            })
        ));
        assert!(matches!(
            devices.store(BLOCK_WINDOW + 0x1000, 4, 0),
            Err(AccessError::Unmapped)
        ));
    }

    #[test]
    fn a_queue_size_is_a_power_of_two_no_larger_than_the_maximum() {
        let mut devices = devices();
        assert!(matches!(
            devices.store(NET_WINDOW + 0x038, 4, 100),
            Err(AccessError::QueueSize {
                value: 100,
                max: 256
            })
        ));
        assert!(matches!(
            devices.store(NET_WINDOW + 0x038, 4, 512),
            Err(AccessError::QueueSize {
                value: 512,
                max: 256
            })
        ));
        assert_eq!(value(&devices, NET_WINDOW + 0x034), 256);
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x038, 64),
            Completion::Recorded
        );
        assert_eq!(value(&devices, NET_WINDOW + 0x038), 64);
        // A select past the last queue names no queue to size.
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x030, NET_QUEUES),
            Completion::Recorded
        );
        assert!(matches!(
            devices.store(NET_WINDOW + 0x038, 4, 64),
            Err(AccessError::NoSuchQueue(NET_QUEUES))
        ));
        assert_eq!(value(&devices, NET_WINDOW + 0x034), 0);
    }

    #[test]
    fn a_notify_needs_a_ready_queue_and_a_started_device() {
        let mut devices = devices();
        assert!(matches!(
            devices.store(NET_WINDOW + 0x050, 4, 0),
            Err(AccessError::DeviceNotReady)
        ));
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK),
            Completion::Recorded
        );
        assert!(matches!(
            devices.store(NET_WINDOW + 0x050, 4, 0),
            Err(AccessError::QueueNotReady(0))
        ));
        assert!(matches!(
            devices.store(NET_WINDOW + 0x050, 4, NET_QUEUES),
            Err(AccessError::NoSuchQueue(NET_QUEUES))
        ));
    }

    #[test]
    fn an_acknowledged_line_is_cleared_and_a_zero_status_resets_the_transport() {
        let mut devices = devices();
        devices
            .transport_mut(0)
            .expect("the block transport")
            .raise(INTERRUPT_USED_RING | INTERRUPT_CONFIG_CHANGE);
        assert_eq!(
            value(&devices, BLOCK_WINDOW + 0x060),
            INTERRUPT_USED_RING | INTERRUPT_CONFIG_CHANGE
        );
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x064, INTERRUPT_USED_RING),
            Completion::Recorded
        );
        assert_eq!(
            value(&devices, BLOCK_WINDOW + 0x060),
            INTERRUPT_CONFIG_CHANGE
        );
        // Clearing the last line the device raised lowers the line the run
        // loop holds high.
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x064, INTERRUPT_CONFIG_CHANGE),
            Completion::Lowered
        );

        store(&mut devices, BLOCK_WINDOW + 0x038, 256);
        store(&mut devices, BLOCK_WINDOW + 0x044, 1);
        store(&mut devices, BLOCK_WINDOW + 0x070, STATUS_DRIVER_OK);
        assert!(
            devices
                .transport(0)
                .expect("the block transport")
                .is_driver_ok()
        );

        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x070, 0),
            Completion::Recorded
        );
        let transport = devices.transport(0).expect("the block transport");
        assert_eq!(transport.status(), 0);
        assert_eq!(transport.interrupt_status(), 0);
        assert_eq!(transport.queue(0), Some(&Queue::default()));
    }

    #[test]
    fn a_configuration_change_bumps_the_generation_and_raises_a_line() {
        let mut devices = devices();
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x0fc), 0);
        devices
            .transport_mut(0)
            .expect("the block transport")
            .config_changed();
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x0fc), 1);
        assert_eq!(
            value(&devices, BLOCK_WINDOW + 0x060),
            INTERRUPT_CONFIG_CHANGE
        );
        // The generation is the device's own and outlives a driver reset.
        store(&mut devices, BLOCK_WINDOW + 0x070, 0);
        assert_eq!(value(&devices, BLOCK_WINDOW + 0x0fc), 1);
    }

    #[test]
    fn a_configuration_space_access_belongs_to_the_device_behind_the_window() {
        let mut devices = devices();
        assert_eq!(
            devices
                .load(NET_WINDOW + CONFIG_OFFSET + 0x8, 4)
                .expect("the access lands in the window")
                .completion,
            Completion::DeviceConfig { offset: 0x8 }
        );
        assert_eq!(
            devices
                .store(NET_WINDOW + CONFIG_OFFSET, 4, 7)
                .expect("the access lands in the window"),
            Served {
                device: 1,
                completion: Completion::DeviceConfig { offset: 0 }
            }
        );
    }

    /// A block device over `capacity_bytes` of one temporary image, in the
    /// window at `BLOCK_WINDOW`, with guest memory the worker reads its rings
    /// through. The directory and the memory are returned so the image outlives
    /// the device and the test can place a ring in it.
    fn block_devices(capacity_bytes: usize) -> (Devices, GuestMemoryMmap<()>, tempfile::TempDir) {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("block.img");
        std::fs::write(&path, vec![0_u8; capacity_bytes]).expect("the image");
        let block = BlockDevice::new(vec![block::Image {
            path,
            read_only: false,
        }])
        .expect("the device opens");
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 4 << 20)])
            .expect("guest memory");
        let mut devices = devices();
        devices.install_block(0, block);
        devices.attach_memory(memory.clone());
        (devices, memory, directory)
    }

    #[test]
    fn a_block_devices_configuration_space_is_answered_by_its_own_capacity() {
        // The eight bytes the configuration space occupies are the encoding
        // `block::Config` states, which is the device's capacity in 512-byte
        // sectors. Nothing else answers them: a load of these bytes never
        // reaches `Completion::DeviceConfig`, which names a device the run loop
        // has no answer for.
        let (devices, _memory, _directory) = block_devices(4 << 20);
        let capacity = (4_u64 << 20) / block::SECTOR_SIZE;
        assert_eq!(
            load(&devices, BLOCK_WINDOW + CONFIG_OFFSET),
            u64::from_le_bytes(capacity.to_le_bytes()),
            "the capacity reads back as the eight bytes the device states"
        );
        // A four-byte read inside those bytes carries the low half, which is
        // what a driver reads before it negotiates the 64-bit feature.
        assert_eq!(
            devices
                .load(BLOCK_WINDOW + CONFIG_OFFSET, 4)
                .expect("the access lands in the window")
                .completion,
            Completion::Value(capacity & 0xffff_ffff)
        );
        // The configuration space of a device with no block device behind it
        // still belongs to that device, so the run loop is told which one it is.
        assert_eq!(
            devices
                .load(NET_WINDOW + CONFIG_OFFSET, 4)
                .expect("the access lands in the window")
                .completion,
            Completion::DeviceConfig { offset: 0 }
        );
    }

    #[test]
    fn a_store_into_a_block_devices_configuration_space_is_refused() {
        let (mut devices, _memory, _directory) = block_devices(4 << 20);
        assert!(matches!(
            devices.store(BLOCK_WINDOW + CONFIG_OFFSET, 4, 0),
            Err(AccessError::ReadOnly(Register::Config))
        ));
        // The window with no block device behind it still names the device
        // whose configuration space was written, so the run loop can report it.
        assert_eq!(
            devices
                .store(NET_WINDOW + CONFIG_OFFSET, 4, 0)
                .expect("the window is served")
                .completion,
            Completion::DeviceConfig { offset: 0 }
        );
    }

    #[test]
    fn a_notify_reaches_the_block_device_and_publishes_a_used_entry() {
        let (mut devices, memory, _directory) = block_devices(4 << 20);
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        // The ring holds one flush request: a header descriptor, then the
        // status byte the device writes.
        let header = block::RequestHeader {
            request_type: block::RequestType::Flush,
            sector: 0,
        };
        let chain = [
            block::Descriptor {
                address: 0x10_0000,
                length: block::RequestHeader::SIZE as u32,
                flags: block::DESCRIPTOR_NEXT,
                next: 1,
            },
            block::Descriptor {
                address: 0x11_0000,
                length: 1,
                flags: block::DESCRIPTOR_WRITE,
                next: 0,
            },
        ];
        vm_memory::Bytes::write(
            &memory,
            &header.encode(),
            vm_memory::GuestAddress(0x10_0000),
        )
        .expect("the request header");
        for (index, descriptor) in chain.iter().enumerate() {
            vm_memory::Bytes::write(
                &memory,
                &descriptor.encode(),
                vm_memory::GuestAddress(layout.descriptor + index as u64 * 16),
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
            (0x038, 8),
            (0x080, 0x1_0000),
            (0x084, 0),
            (0x090, 0x2_0000),
            (0x094, 0),
            (0x0a0, 0x3_0000),
            (0x0a4, 0),
            (0x044, 1),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(BLOCK_WINDOW + offset, 4, value)
                .expect("the driver startup store");
        }
        let served = devices
            .store(BLOCK_WINDOW + 0x050, 4, 0)
            .expect("the notify is served");
        assert_eq!(
            served,
            Served {
                device: 0,
                completion: Completion::Handed { queue: 0 },
            }
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            0,
            "the line waits for the entry it advertises"
        );
        // The worker publishes the entry after the store returned and reports
        // it, which is when the pump raises the line. The test waits for the
        // entry in guest memory and leaves the report for the pump.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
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
                std::time::Instant::now() < deadline,
                "the worker did not publish a used entry within ten seconds"
            );
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        assert_eq!(
            devices.pump_completions(),
            [0],
            "the pump answers the window"
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            INTERRUPT_USED_RING,
            "the line says why it is high"
        );
    }

    #[test]
    fn a_completion_wakes_the_run_loops_pump() {
        // The pump blocks on this channel rather than polling, so a device that
        // never sends is one whose line waits for the pump's next timeout. The
        // send must follow the worker's report, not the notify: a send before
        // the entry exists would wake the pump for nothing.
        let (mut devices, memory, _directory) = block_devices(4 << 20);
        let (wake, wakes) = mpsc::channel::<()>();
        devices.install_completion_wake(wake);
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        let header = block::RequestHeader {
            request_type: block::RequestType::Flush,
            sector: 0,
        };
        let chain = [
            block::Descriptor {
                address: 0x10_0000,
                length: block::RequestHeader::SIZE as u32,
                flags: block::DESCRIPTOR_NEXT,
                next: 1,
            },
            block::Descriptor {
                address: 0x11_0000,
                length: 1,
                flags: block::DESCRIPTOR_WRITE,
                next: 0,
            },
        ];
        vm_memory::Bytes::write(
            &memory,
            &header.encode(),
            vm_memory::GuestAddress(0x10_0000),
        )
        .expect("the request header");
        for (index, descriptor) in chain.iter().enumerate() {
            vm_memory::Bytes::write(
                &memory,
                &descriptor.encode(),
                vm_memory::GuestAddress(layout.descriptor + index as u64 * 16),
            )
            .expect("the descriptor");
        }
        for (offset, value) in [
            (0x030, 0),
            (0x038, 8),
            (0x080, 0x1_0000),
            (0x084, 0),
            (0x090, 0x2_0000),
            (0x094, 0),
            (0x0a0, 0x3_0000),
            (0x0a4, 0),
            (0x044, 1),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(BLOCK_WINDOW + offset, 4, value)
                .expect("the driver startup store");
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
        devices
            .store(BLOCK_WINDOW + 0x050, 4, 0)
            .expect("the notify is served");
        wakes
            .recv_timeout(std::time::Duration::from_secs(10))
            .expect("the worker wakes the pump once its entry is published");
    }

    #[test]
    fn a_worker_with_no_reader_keeps_serving_every_notification() {
        // The queue's reports are drained by the run loop's pump and by no one
        // else, so the worker must never wait for one to be read. Three
        // notifications posted back to back, with no reader between them, all
        // publish their used entries; a bounded report channel stops the worker
        // on the second one and wedges the third request forever.
        let (mut devices, memory, _directory) = block_devices(4 << 20);
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        let header = block::RequestHeader {
            request_type: block::RequestType::Flush,
            sector: 0,
        };
        let chain = [
            block::Descriptor {
                address: 0x10_0000,
                length: block::RequestHeader::SIZE as u32,
                flags: block::DESCRIPTOR_NEXT,
                next: 1,
            },
            block::Descriptor {
                address: 0x11_0000,
                length: 1,
                flags: block::DESCRIPTOR_WRITE,
                next: 0,
            },
        ];
        vm_memory::Bytes::write(
            &memory,
            &header.encode(),
            vm_memory::GuestAddress(0x10_0000),
        )
        .expect("the request header");
        for (index, descriptor) in chain.iter().enumerate() {
            vm_memory::Bytes::write(
                &memory,
                &descriptor.encode(),
                vm_memory::GuestAddress(layout.descriptor + index as u64 * 16),
            )
            .expect("the descriptor");
        }
        for (offset, value) in [
            (0x030, 0),
            (0x038, 8),
            (0x080, 0x1_0000),
            (0x084, 0),
            (0x090, 0x2_0000),
            (0x094, 0),
            (0x0a0, 0x3_0000),
            (0x0a4, 0),
            (0x044, 1),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(BLOCK_WINDOW + offset, 4, value)
                .expect("the driver startup store");
        }
        // Each notification waits for its own entry, so the worker serves one
        // job at a time: writing every available index first would let one job
        // serve every ring, and a worker met only once never shows the stop.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        for available in 1_u16..=3 {
            vm_memory::Bytes::write(
                &memory,
                &available.to_le_bytes(),
                vm_memory::GuestAddress(layout.driver + 2),
            )
            .expect("the available index");
            vm_memory::Bytes::write(
                &memory,
                &0_u16.to_le_bytes(),
                vm_memory::GuestAddress(layout.driver + 4),
            )
            .expect("the available ring");
            let served = devices
                .store(BLOCK_WINDOW + 0x050, 4, 0)
                .expect("the notify is served");
            assert_eq!(served.completion, Completion::Handed { queue: 0 });
            let mut used = [0_u8; 2];
            loop {
                vm_memory::Bytes::read(
                    &memory,
                    &mut used,
                    vm_memory::GuestAddress(layout.device + 2),
                )
                .expect("the used index");
                if u16::from_le_bytes(used) == available {
                    break;
                }
                assert!(
                    std::time::Instant::now() < deadline,
                    "the worker wedged before it served notification {available}"
                );
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        }
        assert_eq!(devices.pump_completions(), [0]);
    }

    #[test]
    fn a_completion_raises_the_used_ring_line_again_after_an_ack() {
        // The guest acknowledges one entry, which lowers the line, and the
        // next completion raises it again. A line raised at notify time would
        // stay low here, because the entry the guest acknowledged was the only
        // reason the line was high.
        let (mut devices, memory, _directory) = block_devices(4 << 20);
        let layout = block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        };
        let header = block::RequestHeader {
            request_type: block::RequestType::Flush,
            sector: 0,
        };
        let chain = [
            block::Descriptor {
                address: 0x10_0000,
                length: block::RequestHeader::SIZE as u32,
                flags: block::DESCRIPTOR_NEXT,
                next: 1,
            },
            block::Descriptor {
                address: 0x11_0000,
                length: 1,
                flags: block::DESCRIPTOR_WRITE,
                next: 0,
            },
        ];
        vm_memory::Bytes::write(
            &memory,
            &header.encode(),
            vm_memory::GuestAddress(0x10_0000),
        )
        .expect("the request header");
        for (index, descriptor) in chain.iter().enumerate() {
            vm_memory::Bytes::write(
                &memory,
                &descriptor.encode(),
                vm_memory::GuestAddress(layout.descriptor + index as u64 * 16),
            )
            .expect("the descriptor");
        }
        for (offset, value) in [
            (0x030, 0),
            (0x038, 8),
            (0x080, 0x1_0000),
            (0x084, 0),
            (0x090, 0x2_0000),
            (0x094, 0),
            (0x0a0, 0x3_0000),
            (0x0a4, 0),
            (0x044, 1),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(BLOCK_WINDOW + offset, 4, value)
                .expect("the driver startup store");
        }
        let notify = |devices: &mut Devices, available: u16, head: u16| {
            vm_memory::Bytes::write(
                &memory,
                &available.to_le_bytes(),
                vm_memory::GuestAddress(layout.driver + 2),
            )
            .expect("the available index");
            vm_memory::Bytes::write(
                &memory,
                &head.to_le_bytes(),
                vm_memory::GuestAddress(layout.driver + 4),
            )
            .expect("the available ring");
            devices
                .store(BLOCK_WINDOW + 0x050, 4, 0)
                .expect("the notify is served");
        };
        let used_index = || {
            let mut used = [0_u8; 2];
            vm_memory::Bytes::read(
                &memory,
                &mut used,
                vm_memory::GuestAddress(layout.device + 2),
            )
            .expect("the used index");
            u16::from_le_bytes(used)
        };
        let wait_for_used = |count: u16| {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
            while used_index() != count {
                assert!(
                    std::time::Instant::now() < deadline,
                    "the worker did not publish {count} used entries within ten seconds"
                );
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        };

        notify(&mut devices, 1, 0);
        wait_for_used(1);
        assert_eq!(devices.pump_completions(), [0]);
        assert_eq!(
            store(&mut devices, BLOCK_WINDOW + 0x064, INTERRUPT_USED_RING),
            Completion::Lowered,
            "the acknowledge retires the one line the device raised"
        );

        notify(&mut devices, 2, 0);
        assert_eq!(
            value(&devices, BLOCK_WINDOW + 0x060),
            0,
            "a fresh notification raises nothing until its entry exists"
        );
        wait_for_used(2);
        assert_eq!(devices.pump_completions(), [0]);
        assert_eq!(used_index(), 2, "the second entry is published");
        assert_eq!(
            value(&devices, BLOCK_WINDOW + 0x060),
            INTERRUPT_USED_RING,
            "the second completion raises the line again"
        );
    }

    /// A provider the test drives through the `Arc` it keeps: reads answer the
    /// frames queued before them, writes are recorded, and the test reads both
    /// counts back.
    #[derive(Clone, Debug, Default)]
    struct TestPackets {
        state: std::sync::Arc<std::sync::Mutex<PacketState>>,
    }

    #[derive(Debug, Default)]
    struct PacketState {
        pending: Vec<Vec<u8>>,
        written: Vec<Vec<u8>>,
        reads: usize,
    }

    impl TestPackets {
        fn new() -> Self {
            Self::default()
        }

        fn queue(&self, frame: Vec<u8>) {
            self.state.lock().expect("the packets").pending.push(frame);
        }

        fn written(&self) -> Vec<Vec<u8>> {
            self.state.lock().expect("the packets").written.clone()
        }

        fn reads(&self) -> usize {
            self.state.lock().expect("the packets").reads
        }
    }

    impl Packets for TestPackets {
        fn open(&self) -> crate::Result<(net_sys::MacAddress, u32)> {
            Ok((net_sys::MacAddress::new([0x02, 0, 0, 0, 0, 9]), 1500))
        }

        fn irq_fd(&self) -> crate::Result<i32> {
            Ok(7)
        }

        fn read(&self, buffer: &mut [u8]) -> crate::Result<usize> {
            let mut state = self.state.lock().expect("the packets");
            state.reads += 1;
            if state.pending.is_empty() {
                return Ok(0);
            }
            let frame = state.pending.remove(0);
            let length = frame.len().min(buffer.len());
            buffer[..length].copy_from_slice(&frame[..length]);
            Ok(length)
        }

        fn write(&self, frame: &[u8]) -> crate::Result<()> {
            self.state
                .lock()
                .expect("the packets")
                .written
                .push(frame.to_vec());
            Ok(())
        }
    }

    const NET_MAC: [u8; 6] = [0x02, 0, 0, 0, 0, 9];

    /// The two windows `devices()` describes with a network device behind the
    /// second one, and the guest memory it reads its rings through.
    fn net_devices(provider: &TestPackets) -> (Devices, GuestMemoryMmap<()>) {
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 4 << 20)])
            .expect("guest memory");
        let mut devices = devices();
        devices.install_net(
            1,
            NetDevice::with_config(
                provider.clone(),
                net::Config {
                    mac: net_sys::MacAddress::new(NET_MAC),
                    status: net::STATUS_LINK_UP,
                },
            ),
        );
        devices.attach_memory(memory.clone());
        (devices, memory)
    }

    /// Writes the driver startup stores for one queue on the net window,
    /// leaving `DRIVER_OK` for the caller.
    fn start_net_queue(devices: &mut Devices, queue: u32, layout: &block::QueueLayout) {
        for (offset, value) in [
            (0x030, queue),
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
                .store(NET_WINDOW + offset, 4, value)
                .expect("the driver startup store");
        }
    }

    fn net_layout() -> block::QueueLayout {
        block::QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        }
    }

    /// Posts one device-writable buffer at `address` and one available head.
    fn post_net_buffer(
        memory: &GuestMemoryMmap<()>,
        layout: &block::QueueLayout,
        head: u16,
        address: u64,
    ) {
        let descriptor = block::Descriptor {
            address,
            length: 2048,
            flags: block::DESCRIPTOR_WRITE,
            next: 0,
        };
        vm_memory::Bytes::write(
            memory,
            &descriptor.encode(),
            vm_memory::GuestAddress(layout.descriptor + u64::from(head) * 16),
        )
        .expect("the descriptor");
        vm_memory::Bytes::write(
            memory,
            &(head + 1).to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        vm_memory::Bytes::write(
            memory,
            &head.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 4 + u64::from(head) * 2),
        )
        .expect("the available ring");
    }

    /// Posts one transmit chain at `address` carrying a whole frame, header
    /// included, as the driver does before it notifies the queue.
    fn post_net_frame(
        memory: &GuestMemoryMmap<()>,
        layout: &block::QueueLayout,
        head: u16,
        address: u64,
        frame: &[u8],
    ) {
        vm_memory::Bytes::write(memory, frame, vm_memory::GuestAddress(address))
            .expect("the frame");
        let descriptor = block::Descriptor {
            address,
            length: frame.len() as u32,
            flags: 0,
            next: 0,
        };
        vm_memory::Bytes::write(
            memory,
            &descriptor.encode(),
            vm_memory::GuestAddress(layout.descriptor + u64::from(head) * 16),
        )
        .expect("the descriptor");
        vm_memory::Bytes::write(
            memory,
            &(head + 1).to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 2),
        )
        .expect("the available index");
        vm_memory::Bytes::write(
            memory,
            &head.to_le_bytes(),
            vm_memory::GuestAddress(layout.driver + 4 + u64::from(head) * 2),
        )
        .expect("the available ring");
    }

    #[test]
    fn a_readiness_drains_several_frames_before_it_raises_one_line() {
        // One readiness of the provider's descriptor serves every frame whose
        // buffer the guest posted, publishes every used entry in the same pass,
        // and raises the line once for the whole batch. The driver reads a
        // second line only after the first is acknowledged.
        let provider = TestPackets::new();
        for byte in [0xa1_u8, 0xa2, 0xa3] {
            provider.queue(vec![byte; 64]);
        }
        let (mut devices, memory) = net_devices(&provider);
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        for (head, address) in [(0_u16, 0x10_0000_u64), (1, 0x12_0000), (2, 0x14_0000)] {
            post_net_buffer(&memory, &layout, head, address);
        }

        let served = devices
            .receive()
            .expect("the readiness drains the provider");
        assert_eq!(served, 3, "every posted buffer takes one frame");
        assert_eq!(
            provider.reads(),
            3,
            "one read serves each posted buffer, and the drain stops when none is left"
        );
        assert_eq!(
            used_entries(&memory, &layout),
            [(0, 76), (1, 76), (2, 76)],
            "every buffer returns with the header and its frame"
        );
        assert_eq!(
            devices
                .transport(1)
                .expect("the net transport")
                .interrupt_status(),
            0,
            "the frame batch raises nothing until the entries are pumped"
        );
        assert_eq!(
            devices.pump_completions(),
            [1],
            "the pump answers the net window once for the whole batch"
        );
        assert_eq!(
            devices
                .transport(1)
                .expect("the net transport")
                .interrupt_status(),
            INTERRUPT_USED_RING,
            "one line covers the three frames"
        );
        assert_eq!(
            store(&mut devices, NET_WINDOW + 0x064, INTERRUPT_USED_RING),
            Completion::Lowered,
            "one acknowledge retires the batch's line"
        );
        assert!(
            devices.pump_completions().is_empty(),
            "nothing is left to raise"
        );
    }

    #[test]
    fn a_transmit_notify_writes_the_posted_batch_and_publishes_one_wake() {
        // One notify of the transmit queue carries every chain the driver
        // posted: each frame reaches the provider without its virtio-net
        // header, one used ring holds one entry per frame, and the device wakes
        // the pump once for the batch rather than once per frame.
        let provider = TestPackets::new();
        let (mut devices, memory) = net_devices(&provider);
        let (wake, wakes) = mpsc::channel();
        devices.install_completion_wake(wake);
        let layout = net_layout();
        start_net_queue(&mut devices, net::TX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        for (head, address, payload) in [
            (0_u16, 0x10_0000_u64, 0x31_u8),
            (1, 0x11_0000, 0x32),
            (2, 0x12_0000, 0x33),
        ] {
            let mut frame = vec![0_u8; net::FrameHeader::SIZE];
            frame.extend([payload; 60]);
            post_net_frame(&memory, &layout, head, address, &frame);
        }

        let served = devices
            .store(NET_WINDOW + 0x050, 4, net::TX_QUEUE)
            .expect("the notify is served");
        assert_eq!(
            served,
            Served {
                device: 1,
                completion: Completion::Handed { queue: 1 },
            }
        );
        assert_eq!(
            provider.written(),
            [vec![0x31_u8; 60], vec![0x32_u8; 60], vec![0x33_u8; 60]],
            "the provider sees each frame's payload without the header"
        );
        assert_eq!(
            used_entries(&memory, &layout),
            [(0, 60), (1, 60), (2, 60)],
            "the batch publishes one entry per frame in send order"
        );
        assert_eq!(wakes.try_recv(), Ok(()), "the batch wakes the pump once");
        assert_eq!(
            wakes.try_recv(),
            Err(mpsc::TryRecvError::Empty),
            "the batch costs one wake, not one per frame"
        );
        assert_eq!(
            devices.pump_completions(),
            [1],
            "the pump raises the window"
        );
    }

    fn used_entries(memory: &GuestMemoryMmap<()>, layout: &block::QueueLayout) -> Vec<(u16, u32)> {
        let mut index = [0_u8; 2];
        vm_memory::Bytes::read(
            memory,
            &mut index,
            vm_memory::GuestAddress(layout.device + 2),
        )
        .expect("the used index");
        let index = u16::from_le_bytes(index);
        (0..index)
            .map(|slot| {
                let mut bytes = [0_u8; 8];
                vm_memory::Bytes::read(
                    memory,
                    &mut bytes,
                    vm_memory::GuestAddress(layout.device + 4 + u64::from(slot % layout.size) * 8),
                )
                .expect("a used entry");
                (
                    u16::from_le_bytes([bytes[0], bytes[1]]),
                    u32::from_le_bytes(bytes[4..8].try_into().unwrap()),
                )
            })
            .collect()
    }

    #[test]
    fn a_net_configuration_space_answers_the_address_and_status_bytes() {
        let provider = TestPackets::new();
        let (mut devices, _memory) = net_devices(&provider);
        let expected = net::Config {
            mac: net_sys::MacAddress::new(NET_MAC),
            status: net::STATUS_LINK_UP,
        }
        .encode();
        assert_eq!(
            devices
                .load(NET_WINDOW + CONFIG_OFFSET, 8)
                .expect("the access lands in the window")
                .completion,
            Completion::Value(u64::from_le_bytes(expected)),
            "the eight bytes are the configuration space the device states"
        );
        assert_eq!(
            load(&devices, NET_WINDOW + CONFIG_OFFSET),
            u64::from_le_bytes(expected) & 0xffff_ffff,
            "a four-byte read carries the low half"
        );
        assert!(matches!(
            devices.store(NET_WINDOW + CONFIG_OFFSET, 4, 0),
            Err(AccessError::ReadOnly(Register::Config))
        ));
    }

    #[test]
    fn a_receive_notify_drains_the_provider_and_the_pump_raises_the_line() {
        let provider = TestPackets::new();
        provider.queue(vec![0xab_u8; 64]);
        let (mut devices, memory) = net_devices(&provider);
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        post_net_buffer(&memory, &layout, 0, 0x10_0000);

        let served = devices
            .store(NET_WINDOW + 0x050, 4, net::RX_QUEUE)
            .expect("the notify is served");
        assert_eq!(
            served,
            Served {
                device: 1,
                completion: Completion::Handed { queue: 0 },
            }
        );
        assert_eq!(provider.reads(), 1, "one posted buffer costs one read");
        assert_eq!(
            used_entries(&memory, &layout),
            [(0, 76)],
            "the buffer returns with the header and the frame"
        );
        assert_eq!(
            devices
                .transport(1)
                .expect("the net transport")
                .interrupt_status(),
            0,
            "the line waits for the pump"
        );
        assert_eq!(
            devices.pump_completions(),
            [1],
            "the pump answers the net window"
        );
        assert_eq!(
            devices
                .transport(1)
                .expect("the net transport")
                .interrupt_status(),
            INTERRUPT_USED_RING
        );
    }

    #[test]
    fn a_transmit_notify_writes_the_provider_and_publishes_a_used_entry() {
        let provider = TestPackets::new();
        let (mut devices, memory) = net_devices(&provider);
        let layout = net_layout();
        start_net_queue(&mut devices, net::TX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        let mut frame = vec![0_u8; net::FrameHeader::SIZE];
        frame.extend([0x5a_u8; 60]);
        vm_memory::Bytes::write(&memory, &frame, vm_memory::GuestAddress(0x10_0000))
            .expect("the frame");
        let descriptor = block::Descriptor {
            address: 0x10_0000,
            length: frame.len() as u32,
            flags: 0,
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

        let served = devices
            .store(NET_WINDOW + 0x050, 4, net::TX_QUEUE)
            .expect("the notify is served");
        assert_eq!(
            served,
            Served {
                device: 1,
                completion: Completion::Handed { queue: 1 },
            }
        );
        assert_eq!(
            provider.written(),
            [vec![0x5a_u8; 60]],
            "the provider sees the payload without the header"
        );
        assert_eq!(used_entries(&memory, &layout), [(0, 60)]);
        assert_eq!(devices.pump_completions(), [1]);
    }

    #[test]
    fn a_readiness_on_the_provider_descriptor_drains_the_receive_queue() {
        let provider = TestPackets::new();
        provider.queue(vec![0xcd_u8; 32]);
        let (mut devices, memory) = net_devices(&provider);
        assert_eq!(
            devices.net_irqs().expect("the descriptor is named"),
            [7],
            "the provider descriptor is watched"
        );
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        post_net_buffer(&memory, &layout, 0, 0x10_0000);

        assert_eq!(
            devices.receive().expect("the readiness is served"),
            1,
            "one frame reaches the guest"
        );

        assert_eq!(provider.reads(), 1);
        assert_eq!(used_entries(&memory, &layout), [(0, 44)]);
        assert_eq!(devices.pump_completions(), [1]);
    }

    #[test]
    fn a_receive_readiness_with_no_frame_publishes_nothing() {
        let provider = TestPackets::new();
        let (mut devices, memory) = net_devices(&provider);
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        post_net_buffer(&memory, &layout, 0, 0x10_0000);

        assert_eq!(
            devices.receive().expect("the readiness is served"),
            0,
            "a provider with no frame delivers none"
        );

        assert_eq!(
            provider.reads(),
            1,
            "the provider is asked once and answers no frame"
        );
        assert_eq!(
            used_entries(&memory, &layout),
            [],
            "the posted buffer stays posted for the frame that follows"
        );
        assert!(devices.pump_completions().is_empty(), "nothing to raise");
    }

    #[test]
    fn a_readiness_before_the_driver_started_the_device_reads_no_frame() {
        // The descriptor is level-triggered, so it stays readable while a frame
        // waits. A device the driver has not started has no queue to serve, and
        // the readiness must answer no progress rather than read the frame
        // into no buffer.
        let provider = TestPackets::new();
        provider.queue(vec![0xef_u8; 32]);
        let (mut devices, memory) = net_devices(&provider);
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        post_net_buffer(&memory, &layout, 0, 0x10_0000);

        assert_eq!(
            devices.receive().expect("the readiness is served"),
            0,
            "an unstarted device delivers no frame"
        );
        assert_eq!(provider.reads(), 0, "the provider is not read yet");
        assert_eq!(used_entries(&memory, &layout), []);
    }

    #[test]
    fn a_readiness_with_no_posted_buffer_reads_no_frame() {
        let provider = TestPackets::new();
        provider.queue(vec![0xef_u8; 32]);
        let (mut devices, _memory) = net_devices(&provider);
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);

        assert_eq!(
            devices.receive().expect("the readiness is served"),
            0,
            "a device with no posted buffer delivers no frame"
        );
        assert_eq!(
            provider.reads(),
            0,
            "the frame waits for the buffer that will carry it"
        );
    }

    /// A provider whose descriptor cannot be named, which is what a host
    /// without the device layer answers.
    #[derive(Clone, Debug, Default)]
    struct FailingIrqPackets;

    impl Packets for FailingIrqPackets {
        fn open(&self) -> crate::Result<(net_sys::MacAddress, u32)> {
            Ok((net_sys::MacAddress::new(NET_MAC), 1500))
        }

        fn irq_fd(&self) -> crate::Result<i32> {
            Err(crate::Error::Io(std::io::Error::from_raw_os_error(9)))
        }

        fn read(&self, _buffer: &mut [u8]) -> crate::Result<usize> {
            Ok(0)
        }

        fn write(&self, _frame: &[u8]) -> crate::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn a_provider_that_cannot_name_its_descriptor_fails_the_irq_list() {
        let provider = FailingIrqPackets;
        let mut devices = devices();
        devices.install_net(
            1,
            NetDevice::with_config(
                provider,
                net::Config {
                    mac: net_sys::MacAddress::new(NET_MAC),
                    status: net::STATUS_LINK_UP,
                },
            ),
        );

        let error = devices
            .net_irqs()
            .expect_err("the descriptor failure is reported");
        match &error {
            crate::Error::Device { device, source } => {
                assert_eq!(device, "net", "the failure names the device");
                assert!(
                    matches!(**source, crate::Error::Io(_)),
                    "the failure carries the provider's answer: {source}"
                );
            }
            other => panic!("the failure is reported as the device's: {other}"),
        }
    }

    #[test]
    fn a_served_readiness_wakes_the_pump_after_the_used_entry_is_published() {
        let provider = TestPackets::new();
        provider.queue(vec![0xab_u8; 64]);
        let (mut devices, memory) = net_devices(&provider);
        let (wake, wakes) = mpsc::channel();
        devices.install_completion_wake(wake);
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        post_net_buffer(&memory, &layout, 0, 0x10_0000);

        assert_eq!(devices.receive().expect("the readiness is served"), 1);
        assert_eq!(
            used_entries(&memory, &layout),
            [(0, 76)],
            "the entry exists before the wake"
        );
        assert_eq!(wakes.try_recv(), Ok(()), "the pump is woken for the entry");
    }

    #[test]
    fn a_served_receive_notify_wakes_the_pump_after_the_used_entry_is_published() {
        let provider = TestPackets::new();
        provider.queue(vec![0xab_u8; 64]);
        let (mut devices, memory) = net_devices(&provider);
        let (wake, wakes) = mpsc::channel();
        devices.install_completion_wake(wake);
        let layout = net_layout();
        start_net_queue(&mut devices, net::RX_QUEUE, &layout);
        store(&mut devices, NET_WINDOW + 0x070, STATUS_DRIVER_OK);
        post_net_buffer(&memory, &layout, 0, 0x10_0000);

        devices
            .store(NET_WINDOW + 0x050, 4, net::RX_QUEUE)
            .expect("the notify is served");
        assert_eq!(
            used_entries(&memory, &layout),
            [(0, 76)],
            "the entry exists before the wake"
        );
        assert_eq!(wakes.try_recv(), Ok(()), "the pump is woken for the entry");
    }
}
