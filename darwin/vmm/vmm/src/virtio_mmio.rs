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
    Value(u32),
    /// The store is recorded and the run loop resumes the guest.
    Recorded,
    /// The store notified a queue, which the run loop hands to the device that
    /// owns it.
    Notified {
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
        Ok(Completion::Value(value))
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

/// The devices' windows, in the order the tree names them.
///
/// The run loop owns one of these beside its guest RAM: a data abort's faulting
/// address and width go in, and the device and the queue a store reached come
/// back out.
#[derive(Clone, Debug)]
pub struct Devices {
    windows: Vec<u64>,
    transports: Vec<Transport>,
}

impl Devices {
    /// The devices behind `windows`, each entry pairing a window base with the
    /// device it reaches.
    pub fn new(devices: impl IntoIterator<Item = (u64, Device)>) -> Self {
        let mut windows = Vec::new();
        let mut transports = Vec::new();
        for (base, device) in devices {
            windows.push(base);
            transports.push(Transport::new(device));
        }
        Devices {
            windows,
            transports,
        }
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
        let completion = self.transports[access.device].load(access)?;
        Ok(Served {
            device: access.device,
            completion,
        })
    }

    /// Serves the store of `value` the guest made to `address` at `width` bytes.
    pub fn store(&mut self, address: u64, width: usize, value: u32) -> Result<Served, AccessError> {
        let access = Decoded::of(&self.windows, address, width).ok_or(AccessError::Unmapped)?;
        let completion = self.transports[access.device].store(access, value)?;
        Ok(Served {
            device: access.device,
            completion,
        })
    }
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
}
