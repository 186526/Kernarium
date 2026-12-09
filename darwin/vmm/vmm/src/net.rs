// SPDX-License-Identifier: GPL-2.0-or-later
//! The virtio-net front end over the existing Darwin provider.
//!
//! The packet path stays in `darwin/device/network`: this module calls the four
//! provider entry points through `net-sys`'s safe wrappers, so it adds no
//! second network stack. One readiness of the provider's descriptor drains it,
//! and one interrupt covers the whole batch.

use net_sys::{MacAddress, Provider};

use crate::Result;

/// `VIRTIO_NET_F_MAC`: the device offers the guest's hardware address.
pub const FEATURE_MAC: u64 = 1 << 5;
/// `VIRTIO_NET_F_STATUS`: the device reports link status.
pub const FEATURE_STATUS: u64 = 1 << 16;
/// `VIRTIO_F_VERSION_1`.
pub const FEATURE_VERSION_1: u64 = 1 << 32;

/// `VIRTIO_NET_S_LINK_UP`.
pub const STATUS_LINK_UP: u16 = 1;

/// The four-byte header every virtio-net frame starts with.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct FrameHeader {
    /// `flags`, which the mergeable-receive feature uses.
    pub flags: u8,
    /// `gso_type`, zero when segmentation is left to the provider.
    pub gso_type: u8,
    /// The header's own length, including the Ethernet header.
    pub header_length: u16,
}

impl FrameHeader {
    /// The header's size on the wire.
    pub const SIZE: usize = 12;

    /// The header a descriptor's first bytes carry, or `None` when they are
    /// shorter than a header.
    pub fn parse(bytes: &[u8]) -> Option<Self> {
        let fields: [u8; Self::SIZE] = bytes.get(..Self::SIZE)?.try_into().ok()?;
        Some(FrameHeader {
            flags: fields[0],
            gso_type: fields[1],
            header_length: u16::from_le_bytes([fields[2], fields[3]]),
        })
    }
}

/// The device's configuration space, which the guest reads as a byte range.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Config {
    /// The guest's hardware address.
    pub mac: MacAddress,
    /// The link status word.
    pub status: u16,
}

impl Config {
    /// The configuration space's size.
    pub const SIZE: usize = 14;

    /// The bytes the guest reads.
    pub fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..6].copy_from_slice(&self.mac.octets());
        bytes[12..14].copy_from_slice(&self.status.to_le_bytes());
        bytes
    }
}

/// What one drain of the provider did.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Drain {
    /// The frames read, and the bytes they carried.
    pub frames: usize,
    /// Whether the used ring was published for the batch.
    pub used_ring_published: bool,
}

/// The virtio-net front end.
#[derive(Debug)]
pub struct NetDevice {
    config: Config,
    provider: Provider,
}

impl NetDevice {
    /// Opens the provider and reads the address it answers.
    pub fn open() -> Result<Self> {
        let (mac, _mtu) = Provider.open()?;
        Ok(NetDevice {
            config: Config {
                mac,
                status: STATUS_LINK_UP,
            },
            provider: Provider,
        })
    }

    /// A device over an already-read provider answer, which a test supplies.
    pub fn with_config(config: Config) -> Self {
        NetDevice {
            config,
            provider: Provider,
        }
    }

    /// The configuration space the guest reads.
    pub fn config(&self) -> Config {
        self.config
    }

    /// The feature bits this device offers.
    pub fn features(&self) -> u64 {
        FEATURE_MAC | FEATURE_STATUS | FEATURE_VERSION_1
    }

    /// The descriptor that becomes readable when the provider has frames.
    pub fn irq_fd(&self) -> Result<i32> {
        Ok(self.provider.irq_fd()?)
    }

    /// Reads frames until the provider answers none, so one readiness of
    /// [`NetDevice::irq_fd`] costs one interrupt rather than one per frame.
    pub fn drain(&self, mut receive: impl FnMut(&[u8]) -> Result<()>) -> Result<Drain> {
        let mut buffer = [0_u8; net_sys::FRAME_SIZE];
        let mut drained = Drain::default();
        loop {
            let length = self.provider.read(&mut buffer)?;
            if length == 0 {
                break;
            }
            let frame = buffer.get(..length).unwrap_or(&buffer);
            receive(frame)?;
            drained.frames += 1;
        }
        drained.used_ring_published = drained.frames > 0;
        Ok(drained)
    }

    /// Writes one whole frame to the provider.
    pub fn transmit(&self, frame: &[u8]) -> Result<()> {
        Ok(self.provider.write(frame)?)
    }
}

/// The length of a frame the guest posted less the header every virtio-net
/// frame carries, or `None` when the descriptor is shorter than that header.
pub fn frame_payload_length(length: usize) -> Option<usize> {
    length.checked_sub(FrameHeader::SIZE)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_configuration_space_places_the_address_and_status() {
        let config = Config {
            mac: MacAddress::new([0x02, 0, 0, 0, 0, 1]),
            status: STATUS_LINK_UP,
        };
        let bytes = config.encode();
        assert_eq!(bytes.len(), Config::SIZE);
        assert_eq!(&bytes[0..6], &[0x02, 0, 0, 0, 0, 1]);
        assert_eq!(&bytes[6..12], &[0; 6]);
        assert_eq!(&bytes[12..14], &[1, 0]);
    }

    #[test]
    fn a_frame_header_is_read_from_the_first_twelve_bytes() {
        let mut bytes = [0_u8; FrameHeader::SIZE];
        bytes[0] = 1;
        bytes[2..4].copy_from_slice(&64_u16.to_le_bytes());
        let header = FrameHeader::parse(&bytes).expect("a full header");
        assert_eq!(header.flags, 1);
        assert_eq!(header.header_length, 64);
        assert_eq!(FrameHeader::parse(&bytes[..11]), None);
    }

    #[test]
    fn a_descriptor_shorter_than_the_header_carries_no_payload() {
        assert_eq!(frame_payload_length(4), None);
        assert_eq!(frame_payload_length(60), Some(48));
    }

    #[test]
    fn the_offered_features_name_the_address_the_status_and_the_modern_layout() {
        let device = NetDevice::with_config(Config {
            mac: MacAddress::new([0; 6]),
            status: STATUS_LINK_UP,
        });
        assert_eq!(
            device.features(),
            FEATURE_MAC | FEATURE_STATUS | FEATURE_VERSION_1
        );
    }
}
