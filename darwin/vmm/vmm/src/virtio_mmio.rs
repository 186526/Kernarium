// SPDX-License-Identifier: GPL-2.0-or-later
//! The virtio-mmio register window a device is reached through.
//!
//! A guest store or load to a device reaches the run loop as a stage-2 data
//! abort whose faulting IPA falls inside the window `fdt.rs` gives the node,
//! so the handler subtracts the window's base and asks [`Register::of`] what
//! the offset names. The transport is version 2, the modern layout whose
//! features are split into two 32-bit halves.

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

    /// Whether the register is part of the selected queue's address block,
    /// whose value is a guest physical address the device resolves.
    pub fn is_queue_address(self) -> bool {
        matches!(
            self,
            Register::QueueDescriptorLow
                | Register::QueueDescriptorHigh
                | Register::QueueDriverLow
                | Register::QueueDriverHigh
                | Register::QueueDeviceLow
                | Register::QueueDeviceHigh
        )
    }

    /// Whether the register is a queue address's low half.
    pub fn is_low_address_half(self) -> bool {
        matches!(
            self,
            Register::QueueDescriptorLow | Register::QueueDriverLow | Register::QueueDeviceLow
        )
    }
}

/// The width of one register, which a data abort's syndrome also carries; a
/// mismatch is the guest's error, not the transport's.
pub fn register_width(register: Register) -> u32 {
    match register {
        Register::Config | Register::Unknown(_) => 0,
        _ => 4,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
    fn only_the_six_queue_address_registers_are_addresses() {
        assert!(Register::QueueDescriptorLow.is_queue_address());
        assert!(Register::QueueDeviceHigh.is_queue_address());
        assert!(!Register::QueueSelect.is_queue_address());
        assert!(Register::QueueDriverLow.is_low_address_half());
        assert!(!Register::QueueDriverHigh.is_low_address_half());
    }
}
