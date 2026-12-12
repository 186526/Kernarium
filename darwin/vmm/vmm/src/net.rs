// SPDX-License-Identifier: GPL-2.0-or-later
//! The virtio-net front end over the existing Darwin provider.
//!
//! The packet path stays in `darwin/device/network`: this module calls the four
//! provider entry points through `net-sys`'s safe wrappers, so it adds no
//! second network stack. One readiness of the provider's descriptor drains it,
//! and one interrupt covers the whole batch. The transmit side recycles a batch
//! of completions the way `VhostUserServer` does: every completion appends its
//! used-ring entry, and one notification follows the batch.
//!
//! The receive queue's frames land in the buffers the driver posted: a frame
//! is read only while a buffer is posted, because the provider dequeues a frame
//! on every read, and the buffer returns to the guest through the used ring.
//! The transmit queue's frames are read from the buffers the driver posted and
//! written to the provider, which returns their buffers the same way.

use std::sync::atomic::Ordering;

use net_sys::{MacAddress, Provider};
use vm_memory::{GuestAddress, GuestMemoryBackend, GuestMemoryMmap};

use crate::Result;
use crate::block::{
    DESCRIPTOR_WRITE, Descriptor, QueueLayout, Served, Used, chain, load_u16, publish_used,
};

/// The virtio device type the transport reports, `VIRTIO_ID_NET`.
pub const DEVICE_ID: u32 = 1;

/// The largest queue size the device serves.
pub const QUEUE_SIZE: u32 = 256;

/// The number of queues the device serves, a receive and a transmit queue.
pub const QUEUE_COUNT: u32 = 2;

/// The receive queue's index, `virtqueue 0`.
pub const RX_QUEUE: u32 = 0;

/// The transmit queue's index, `virtqueue 1`.
pub const TX_QUEUE: u32 = 1;

/// `VIRTIO_NET_F_MAC`: the device offers the guest's hardware address.
pub const FEATURE_MAC: u64 = 1 << 5;
/// `VIRTIO_NET_F_STATUS`: the device reports link status.
pub const FEATURE_STATUS: u64 = 1 << 16;
/// `VIRTIO_F_VERSION_1`.
pub const FEATURE_VERSION_1: u64 = 1 << 32;

/// `VIRTIO_NET_S_LINK_UP`.
pub const STATUS_LINK_UP: u16 = 1;

/// The twelve-byte header every virtio-net frame starts with, as
/// `struct virtio_net_hdr` declares it under `VIRTIO_F_VERSION_1`.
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
///
/// The layout is `struct virtio_net_config`'s prefix: `mac[6]` then a 16-bit
/// `status` at offset 6. `max_virtqueue_pairs` (8..10) and `mtu` (10..12)
/// follow, and the device omits them because it advertises neither
/// `VIRTIO_NET_F_MQ` nor `VIRTIO_NET_F_MTU`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Config {
    /// The guest's hardware address.
    pub mac: MacAddress,
    /// The link status word, at offset 6.
    pub status: u16,
}

impl Config {
    /// The configuration space's size.
    pub const SIZE: usize = 8;

    /// The offset `status` occupies, which is `mac`'s length.
    pub const STATUS_OFFSET: usize = 6;

    /// The bytes the guest reads.
    pub fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..6].copy_from_slice(&self.mac.octets());
        bytes[Self::STATUS_OFFSET..Self::STATUS_OFFSET + 2]
            .copy_from_slice(&self.status.to_le_bytes());
        bytes
    }

    /// The `width` bytes a guest reads at `offset` into the configuration
    /// space, zero past the bytes the device states and zero-extended to the
    /// register width a load writes back.
    pub fn value_at(self, offset: u64, width: usize) -> u64 {
        let bytes = self.encode();
        let start = usize::try_from(offset).unwrap_or(usize::MAX);
        let mut value = [0_u8; 8];
        for (index, byte) in value.iter_mut().enumerate().take(width) {
            *byte = bytes.get(start.saturating_add(index)).copied().unwrap_or(0);
        }
        u64::from_le_bytes(value)
    }
}

/// The provider's four calls, as the front end uses them.
///
/// The shipped slice binds this to [`net_sys::Provider`], which reaches the
/// device layer's entry points. A host without that layer gets the provider's
/// stub, which answers `ENOTSUP`; this module's tests bind the trait to a
/// provider they drive, so the batch semantics are still exercised there.
///
/// The transport stores the front end behind `Box<dyn Packets>`, so a provider
/// must be sendable between the thread that opens it and the machine's own.
pub trait Packets: Send + std::fmt::Debug {
    /// Opens the provider and answers its MAC address and MTU.
    fn open(&self) -> Result<(MacAddress, u32)>;

    /// The descriptor that becomes readable when the provider has frames.
    fn irq_fd(&self) -> Result<i32>;

    /// Reads one whole frame, answering its length, zero when none is pending.
    fn read(&self, buffer: &mut [u8]) -> Result<usize>;

    /// Writes one whole frame.
    fn write(&self, frame: &[u8]) -> Result<()>;
}

impl Packets for Box<dyn Packets> {
    fn open(&self) -> Result<(MacAddress, u32)> {
        (**self).open()
    }

    fn irq_fd(&self) -> Result<i32> {
        (**self).irq_fd()
    }

    fn read(&self, buffer: &mut [u8]) -> Result<usize> {
        (**self).read(buffer)
    }

    fn write(&self, frame: &[u8]) -> Result<()> {
        (**self).write(frame)
    }
}

impl Packets for Provider {
    fn open(&self) -> Result<(MacAddress, u32)> {
        Ok(Provider::open(self)?)
    }

    fn irq_fd(&self) -> Result<i32> {
        Ok(Provider::irq_fd(self)?)
    }

    fn read(&self, buffer: &mut [u8]) -> Result<usize> {
        Ok(Provider::read(self, buffer)?)
    }

    fn write(&self, frame: &[u8]) -> Result<()> {
        Ok(Provider::write(self, frame)?)
    }
}

/// What one drain of the provider did.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct Drain {
    /// The frames the provider answered.
    pub frames: usize,
    /// The used-ring entries the drain published, in receive order.
    pub used: Vec<Used>,
    /// The lines the front end raised, which is one for a non-empty drain.
    pub interrupts: u32,
}

/// What one transmit batch published.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct Transmit {
    /// The frames the provider accepted.
    pub frames: usize,
    /// The used-ring entries the batch published, in send order.
    pub used: Vec<Used>,
    /// The guest notifications the batch costs, which is one for a non-empty
    /// batch.
    pub notifications: u32,
}

/// The virtio-net front end.
#[derive(Debug)]
pub struct NetDevice<P: Packets = Provider> {
    config: Config,
    provider: P,
}

impl NetDevice<Provider> {
    /// Opens the provider and reads the address it answers.
    pub fn open() -> Result<Self> {
        let provider = Provider;
        let (mac, _mtu) = provider.open()?;
        Ok(NetDevice {
            config: Config {
                mac,
                status: STATUS_LINK_UP,
            },
            provider,
        })
    }
}

impl<P: Packets> NetDevice<P> {
    /// A device over an already-opened provider.
    pub fn with_provider(provider: P) -> Result<Self> {
        let (mac, _mtu) = provider.open()?;
        Ok(NetDevice {
            config: Config {
                mac,
                status: STATUS_LINK_UP,
            },
            provider,
        })
    }

    /// A device over an already-read provider answer, which a test supplies.
    pub fn with_config(provider: P, config: Config) -> Self {
        NetDevice { config, provider }
    }

    /// The configuration space the guest reads.
    pub fn config(&self) -> Config {
        self.config
    }

    /// The feature bits this device offers.
    pub fn features(&self) -> u64 {
        FEATURE_MAC | FEATURE_STATUS | FEATURE_VERSION_1
    }

    /// The same device behind the erased provider the transport stores, which
    /// lets one window table hold a device whatever provider it was opened
    /// with.
    pub fn erase(self) -> NetDevice<Box<dyn Packets>>
    where
        P: 'static,
    {
        NetDevice {
            config: self.config,
            provider: Box::new(self.provider),
        }
    }

    /// The descriptor that becomes readable when the provider has frames.
    pub fn irq_fd(&self) -> Result<i32> {
        self.provider.irq_fd()
    }

    /// Reads frames until the provider answers none, publishes their used-ring
    /// entries once, and raises one interrupt for the whole batch.
    ///
    /// A frame the provider refuses with a "not now" ends the drain without an
    /// error: the frames read before the refusal are published first, so the
    /// guest learns their buffers returned, and the next readiness asks the
    /// provider again. A frame a congested provider drops is what TCP's own
    /// retransmission recovers, so it must not end the run. Any other refusal
    /// is reported, and so is a fault in the used ring.
    pub fn drain(
        &self,
        memory: &GuestMemoryMmap<()>,
        layout: QueueLayout,
        receive: impl FnMut(&[u8]) -> Result<Served>,
    ) -> Result<Drain> {
        let mut drained = Drain::default();
        let outcome = self.receive_frames(&mut drained, receive);
        publish_used(memory, layout, &drained.used)?;
        outcome?;
        if drained.frames > 0 {
            drained.interrupts = 1;
        }
        Ok(drained)
    }

    /// Reads frames into `drained` until the provider answers none or refuses
    /// one, which is logged and stops the drain. The entries collected before
    /// the refusal stay in `drained`, so the caller completes those frames.
    /// A refusal the next read would repeat is reported; one that may clear
    /// leaves the frame to the next readiness.
    fn receive_frames(
        &self,
        drained: &mut Drain,
        mut receive: impl FnMut(&[u8]) -> Result<Served>,
    ) -> Result<()> {
        let mut buffer = [0_u8; net_sys::FRAME_SIZE];
        loop {
            let length = match self.provider.read(&mut buffer) {
                Ok(length) => length,
                Err(error) => return stop_on_refusal(error),
            };
            if length == 0 {
                return Ok(());
            }
            drained.used.push(receive(&buffer[..length])?.used());
            drained.frames += 1;
        }
    }

    /// Writes one whole frame.
    pub fn transmit(&self, frame: &[u8]) -> Result<()> {
        self.provider.write(frame)
    }

    /// Writes a batch of frames and publishes the batch's used-ring entries
    /// once, so the guest is notified once rather than once per frame.
    ///
    /// Every frame starts with the `virtio_net_hdr`, which the provider must
    /// not see; the entry's `written` counts only the payload, as the driver
    /// expects. A frame shorter than that header is rejected before anything
    /// reaches the provider.
    ///
    /// A frame the provider refuses ends the batch without an error, after the
    /// frames written before it are published: the network already accepted
    /// them, so the guest must learn their buffers returned. The refused chain
    /// stays at the head of the next readiness, which writes it again. A fault
    /// in the used ring is reported instead, because it is the more urgent of
    /// the two.
    pub fn transmit_batch(
        &self,
        memory: &GuestMemoryMmap<()>,
        layout: QueueLayout,
        frames: impl IntoIterator<Item = (u16, Vec<u8>)>,
    ) -> Result<Transmit> {
        let mut batch = Transmit::default();
        let outcome = self.send_frames(&mut batch, frames);
        publish_used(memory, layout, &batch.used)?;
        outcome?;
        if batch.frames > 0 {
            batch.notifications = 1;
        }
        Ok(batch)
    }

    /// Writes `frames` into `batch` until one is refused, which is logged and
    /// stops the batch. The entries collected before it stay in `batch`, so the
    /// caller completes the frames the provider did accept.
    fn send_frames(
        &self,
        batch: &mut Transmit,
        frames: impl IntoIterator<Item = (u16, Vec<u8>)>,
    ) -> Result<()> {
        for (head, frame) in frames {
            let payload_length = frame_payload_length(frame.len()).ok_or_else(|| {
                crate::Error::InvalidConfiguration(format!(
                    "the frame at head {head} is shorter than the virtio-net header"
                ))
            })?;
            let payload = &frame[FrameHeader::SIZE..];
            if let Err(error) = self.provider.write(payload) {
                refused(&error);
                return Ok(());
            }
            batch.used.push(Used {
                head,
                written: u32::try_from(payload_length).unwrap_or(u32::MAX),
            });
            batch.frames += 1;
        }
        Ok(())
    }
    /// Serves the receive queue's posted buffers, one provider frame per buffer.
    ///
    /// The driver publishes a chain per buffer, and the device reads a frame
    /// only when a chain is available. The frame's twelve-byte header and its
    /// bytes go into the chain's buffers, and one used-ring entry returns the
    /// chain to the guest. A provider that answers no frame leaves the posted
    /// chain untouched, so the next readiness serves it.
    ///
    /// A provider that refuses a frame with a "not now" ends the drain without
    /// an error, and the chain stays posted for the next readiness, which reads
    /// it then. Any other refusal, such as the `EMSGSIZE` a frame longer than
    /// the buffer answers, is reported after the entries the drain published,
    /// because the next read would meet the same frame. A chain the device
    /// cannot write into ends the batch with the fault reported; the frames
    /// served before it are published first. `cursor` advances by the entries
    /// actually published, so a refused readiness can be retried.
    pub fn drain_queue(
        &self,
        memory: &GuestMemoryMmap<()>,
        layout: QueueLayout,
        cursor: &mut u16,
    ) -> Result<Drain> {
        if layout.size == 0 {
            return Err(guest("the queue has no descriptors"));
        }
        let available = load_u16(memory, layout.available_index(), Ordering::Acquire)?;
        if available.wrapping_sub(*cursor) > layout.size {
            return Err(guest("the available ring advanced beyond the queue size"));
        }
        let mut drained = Drain::default();
        let mut next = *cursor;
        let outcome = self.receive_into_guest(memory, layout, available, &mut next, &mut drained);
        publish_used(memory, layout, &drained.used)?;
        *cursor = cursor.wrapping_add(u16::try_from(drained.used.len()).unwrap_or(u16::MAX));
        outcome?;
        if drained.frames > 0 {
            drained.interrupts = 1;
        }
        Ok(drained)
    }

    /// Reads frames into `drained` while the driver has a chain posted, until
    /// the provider answers none or refuses one, which is logged and stops the
    /// drain. The entries collected before the refusal stay in `drained`.
    fn receive_into_guest(
        &self,
        memory: &GuestMemoryMmap<()>,
        layout: QueueLayout,
        available: u16,
        next: &mut u16,
        drained: &mut Drain,
    ) -> Result<()> {
        let mut buffer = [0_u8; net_sys::FRAME_SIZE];
        while *next != available {
            let address = layout.available_ring() + u64::from(*next % layout.size) * 2;
            let head = load_u16(memory, address, Ordering::Acquire)?;
            let descriptors = chain(memory, layout, head)?;
            if descriptors
                .iter()
                .any(|descriptor| descriptor.flags & DESCRIPTOR_WRITE == 0)
            {
                return Err(guest("a receive buffer is not device-writable"));
            }
            let capacity: usize = descriptors
                .iter()
                .map(|descriptor| usize::try_from(descriptor.length).unwrap_or(usize::MAX))
                .sum();
            let room = capacity
                .checked_sub(FrameHeader::SIZE)
                .ok_or_else(|| guest("a receive buffer is shorter than the frame header"))?;
            let length = match self
                .provider
                .read(&mut buffer[..room.min(net_sys::FRAME_SIZE)])
            {
                Ok(length) => length,
                Err(error) => return stop_on_refusal(error),
            };
            if length == 0 {
                return Ok(());
            }
            write_frame(memory, &descriptors, &buffer[..length])?;
            drained.used.push(Used {
                head,
                written: u32::try_from(FrameHeader::SIZE.saturating_add(length))
                    .unwrap_or(u32::MAX),
            });
            drained.frames += 1;
            *next = next.wrapping_add(1);
        }
        Ok(())
    }

    /// Serves the transmit queue's posted chains, one provider frame per chain.
    ///
    /// Each chain's buffers carry a whole frame, header included. The batch is
    /// written through [`NetDevice::transmit_batch`], which publishes one
    /// used-ring entry per accepted frame. `cursor` advances by the entries the
    /// batch published, even when the provider refused a frame, so the refused
    /// chain stays at the head of the next readiness.
    pub fn transmit_queue(
        &self,
        memory: &GuestMemoryMmap<()>,
        layout: QueueLayout,
        cursor: &mut u16,
    ) -> Result<Transmit> {
        if layout.size == 0 {
            return Err(guest("the queue has no descriptors"));
        }
        let available = load_u16(memory, layout.available_index(), Ordering::Acquire)?;
        if available.wrapping_sub(*cursor) > layout.size {
            return Err(guest("the available ring advanced beyond the queue size"));
        }
        let before = load_u16(memory, layout.used_index(), Ordering::Acquire)?;
        let mut frames = Vec::new();
        let mut next = *cursor;
        while next != available {
            let address = layout.available_ring() + u64::from(next % layout.size) * 2;
            let head = load_u16(memory, address, Ordering::Acquire)?;
            let descriptors = chain(memory, layout, head)?;
            frames.push((head, read_frame(memory, &descriptors)?));
            next = next.wrapping_add(1);
        }
        let batch = self.transmit_batch(memory, layout, frames);
        let after = load_u16(memory, layout.used_index(), Ordering::Acquire)?;
        *cursor = cursor.wrapping_add(after.wrapping_sub(before));
        batch
    }
}

/// The length of a frame the guest posted less the header every virtio-net
/// frame carries, or `None` when the descriptor is shorter than that header.
pub fn frame_payload_length(length: usize) -> Option<usize> {
    length.checked_sub(FrameHeader::SIZE)
}

fn guest(what: &str) -> crate::Error {
    crate::Error::InvalidConfiguration(what.to_string())
}

/// Logs a frame the provider refused. What the refusal does to the caller's
/// batch is decided where it is handled, not here.
fn refused(error: &crate::Error) {
    log::warn!("virtio-net: the provider refused a frame: {error}");
}

/// Decides what a provider's refusal does to the drain that met it.
///
/// The provider answers "not now" on a ring that stays full or a build with no
/// network layer, and a drain that stops there is retried by the next
/// readiness. Every other answer, such as the `-EMSGSIZE` a frame longer than
/// the buffer gets, is the same on the next read, so it is reported.
fn stop_on_refusal(error: crate::Error) -> Result<()> {
    refused(&error);
    if is_not_now(&error) {
        Ok(())
    } else {
        Err(error)
    }
}

/// Whether `error` is a refusal the next readiness may retry: a provider that
/// is busy, or a build with no provider behind the entry points.
fn is_not_now(error: &crate::Error) -> bool {
    match error {
        crate::Error::Io(error) => error.kind() == std::io::ErrorKind::WouldBlock,
        crate::Error::Network(error) => error.is_not_supported(),
        _ => false,
    }
}

/// Writes a frame's header and bytes across the chain's buffers, in order.
fn write_frame(
    memory: &GuestMemoryMmap<()>,
    descriptors: &[Descriptor],
    frame: &[u8],
) -> Result<()> {
    let mut framed = vec![0_u8; FrameHeader::SIZE];
    framed.extend_from_slice(frame);
    let mut position = 0_usize;
    for descriptor in descriptors {
        let length = usize::try_from(descriptor.length).unwrap_or(usize::MAX);
        let slice = memory
            .get_slice(GuestAddress(descriptor.address), length)
            .map_err(|error| guest(&format!("the receive buffer: {error}")))?;
        let start = position.min(framed.len());
        let end = position.saturating_add(length).min(framed.len());
        if end > start {
            let part = slice
                .subslice(0, end - start)
                .map_err(|error| guest(&format!("the receive buffer: {error}")))?;
            part.copy_from(&framed[start..end]);
        }
        position = position.saturating_add(length);
    }
    Ok(())
}

/// Reads a chain's buffers into one frame, in chain order.
fn read_frame(memory: &GuestMemoryMmap<()>, descriptors: &[Descriptor]) -> Result<Vec<u8>> {
    let mut frame = Vec::new();
    for descriptor in descriptors {
        let length = usize::try_from(descriptor.length).unwrap_or(usize::MAX);
        let slice = memory
            .get_slice(GuestAddress(descriptor.address), length)
            .map_err(|error| guest(&format!("the transmit buffer: {error}")))?;
        let start = frame.len();
        frame.resize(start.saturating_add(length), 0);
        slice.copy_to(&mut frame[start..]);
    }
    Ok(frame)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::block::STATUS_OK;
    use vm_memory::GuestMemoryBackend;

    /// A ring layout inside the test's guest memory.
    fn test_layout() -> QueueLayout {
        QueueLayout {
            descriptor: 0x1000,
            driver: 0x2000,
            device: 0x3000,
            size: 8,
        }
    }

    #[test]
    fn the_configuration_space_places_the_address_and_status() {
        let config = Config {
            mac: MacAddress::new([0x02, 0, 0, 0, 0, 1]),
            status: STATUS_LINK_UP,
        };
        let bytes = config.encode();
        assert_eq!(bytes.len(), Config::SIZE);
        assert_eq!(&bytes[0..6], &[0x02, 0, 0, 0, 0, 1]);
        assert_eq!(
            &bytes[Config::STATUS_OFFSET..Config::STATUS_OFFSET + 2],
            &[1, 0],
            "status sits at offset 6, where virtio_net_config places it"
        );
        assert_eq!(
            Config::STATUS_OFFSET,
            6,
            "virtio_net_config follows mac[6] with status"
        );
        assert_eq!(
            &bytes[8..],
            &[],
            "the device advertises neither mtu nor max_virtqueue_pairs"
        );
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
        let device = NetDevice::with_config(
            Provider,
            Config {
                mac: MacAddress::new([0; 6]),
                status: STATUS_LINK_UP,
            },
        );
        assert_eq!(
            device.features(),
            FEATURE_MAC | FEATURE_STATUS | FEATURE_VERSION_1
        );
    }

    #[test]
    fn a_transmit_names_the_entry_point_the_stub_answers_for() {
        let device = NetDevice::with_config(
            Provider,
            Config {
                mac: MacAddress::new([0; 6]),
                status: STATUS_LINK_UP,
            },
        );
        let error = device
            .transmit(&[0_u8; 64])
            .expect_err("a stub provider has no network");
        assert!(error.to_string().contains("darwin_uml_net_write"));
    }

    /// A provider the test drives, recording every frame the front end writes.
    #[derive(Debug, Default)]
    struct FakeProvider {
        frames: std::sync::Mutex<Vec<Vec<u8>>>,
        pending: std::sync::Mutex<Vec<Vec<u8>>>,
        reads: std::sync::Mutex<usize>,
    }

    impl Packets for &FakeProvider {
        fn open(&self) -> Result<(MacAddress, u32)> {
            Ok((MacAddress::new([0x02, 0, 0, 0, 0, 7]), 1500))
        }

        fn irq_fd(&self) -> Result<i32> {
            Ok(7)
        }

        fn read(&self, buffer: &mut [u8]) -> Result<usize> {
            let mut pending = self.pending.lock().expect("the pending frames");
            *self.reads.lock().expect("the read count") += 1;
            if pending.is_empty() {
                return Ok(0);
            }
            let frame = pending.remove(0);
            let length = frame.len().min(buffer.len());
            buffer[..length].copy_from_slice(&frame[..length]);
            Ok(length)
        }

        fn write(&self, frame: &[u8]) -> Result<()> {
            self.frames.lock().expect("the frames").push(frame.to_vec());
            Ok(())
        }
    }

    fn fake_device(provider: &FakeProvider) -> NetDevice<&FakeProvider> {
        NetDevice::with_config(
            provider,
            Config {
                mac: MacAddress::new([0x02, 0, 0, 0, 0, 7]),
                status: STATUS_LINK_UP,
            },
        )
    }

    /// The used ring's published entries.
    fn used_entries(memory: &GuestMemoryMmap<()>, layout: QueueLayout) -> Vec<(u16, u32)> {
        let mut index = [0_u8; 2];
        memory
            .get_slice(vm_memory::GuestAddress(layout.device + 2), 2)
            .expect("the used index")
            .copy_to(&mut index);
        let index = u16::from_le_bytes(index);
        (0..index)
            .map(|slot| {
                let mut bytes = [0_u8; 8];
                memory
                    .get_slice(
                        vm_memory::GuestAddress(
                            layout.device + 4 + u64::from(slot % layout.size) * 8,
                        ),
                        8,
                    )
                    .expect("a used entry")
                    .copy_to(&mut bytes);
                (
                    u16::from_le_bytes([bytes[0], bytes[1]]),
                    u32::from_le_bytes(bytes[4..8].try_into().unwrap()),
                )
            })
            .collect()
    }

    /// Writes one descriptor into the table.
    fn post_descriptor(
        memory: &GuestMemoryMmap<()>,
        layout: QueueLayout,
        index: u16,
        descriptor: Descriptor,
    ) {
        memory
            .get_slice(
                vm_memory::GuestAddress(
                    layout.descriptor + u64::from(index) * Descriptor::SIZE as u64,
                ),
                Descriptor::SIZE,
            )
            .expect("the descriptor slot")
            .copy_from(&descriptor.encode());
    }

    /// Posts one head in the available ring and advances its index.
    fn post_available(memory: &GuestMemoryMmap<()>, layout: QueueLayout, head: u16) {
        let mut index = [0_u8; 2];
        memory
            .get_slice(vm_memory::GuestAddress(layout.driver + 2), 2)
            .expect("the available index")
            .copy_to(&mut index);
        let index = u16::from_le_bytes(index);
        memory
            .get_slice(
                vm_memory::GuestAddress(layout.driver + 4 + u64::from(index % layout.size) * 2),
                2,
            )
            .expect("the available ring")
            .copy_from(&head.to_le_bytes());
        memory
            .get_slice(vm_memory::GuestAddress(layout.driver + 2), 2)
            .expect("the available index")
            .copy_from(&index.wrapping_add(1).to_le_bytes());
    }

    /// The bytes at `address`.
    fn bytes_at(memory: &GuestMemoryMmap<()>, address: u64, length: usize) -> Vec<u8> {
        let mut bytes = vec![0_u8; length];
        memory
            .get_slice(vm_memory::GuestAddress(address), length)
            .expect("guest memory")
            .copy_to(&mut bytes);
        bytes
    }

    #[test]
    fn one_posted_buffer_takes_exactly_one_frame() {
        let provider = FakeProvider::default();
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .push(vec![0xab_u8; 64]);
        let device = fake_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        post_descriptor(
            &memory,
            layout,
            0,
            Descriptor {
                address: 0x4000,
                length: 2048,
                flags: DESCRIPTOR_WRITE,
                next: 0,
            },
        );
        post_available(&memory, layout, 0);

        let mut cursor = 0_u16;
        let drained = device
            .drain_queue(&memory, layout, &mut cursor)
            .expect("the queue drains");

        assert_eq!(drained.frames, 1);
        assert_eq!(drained.interrupts, 1, "one interrupt covers the batch");
        assert_eq!(
            drained.used,
            [Used {
                head: 0,
                written: 76,
            }]
        );
        assert_eq!(
            *provider.reads.lock().expect("the read count"),
            1,
            "one posted buffer costs one provider read"
        );
        assert_eq!(
            bytes_at(&memory, 0x4000, 76),
            [vec![0_u8; 12], vec![0xab_u8; 64]].concat(),
            "the buffer carries the zero header and then the frame"
        );
        assert_eq!(cursor, 1);
        assert_eq!(used_entries(&memory, layout), [(0, 76)]);
    }

    #[test]
    fn a_second_frame_waits_when_only_one_buffer_is_posted() {
        let provider = FakeProvider::default();
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .extend([vec![1_u8; 32], vec![2_u8; 32]]);
        let device = fake_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        post_descriptor(
            &memory,
            layout,
            0,
            Descriptor {
                address: 0x4000,
                length: 2048,
                flags: DESCRIPTOR_WRITE,
                next: 0,
            },
        );
        post_available(&memory, layout, 0);

        let mut cursor = 0_u16;
        let first = device
            .drain_queue(&memory, layout, &mut cursor)
            .expect("the first readiness drains");
        assert_eq!(first.frames, 1);
        assert_eq!(
            provider.pending.lock().expect("the pending frames").len(),
            1,
            "the frame behind the one posted buffer waits"
        );

        post_descriptor(
            &memory,
            layout,
            1,
            Descriptor {
                address: 0x4800,
                length: 2048,
                flags: DESCRIPTOR_WRITE,
                next: 0,
            },
        );
        post_available(&memory, layout, 1);
        let second = device
            .drain_queue(&memory, layout, &mut cursor)
            .expect("the second readiness drains");
        assert_eq!(second.frames, 1);
        assert_eq!(cursor, 2, "each served chain advances the cursor once");
        assert!(
            provider
                .pending
                .lock()
                .expect("the pending frames")
                .is_empty()
        );
    }

    #[test]
    fn a_transmit_queue_writes_every_posted_chain_once() {
        let provider = FakeProvider::default();
        let device = fake_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        for (index, length) in [(0_u16, 60_usize), (1, 40)] {
            let address = 0x5000 + u64::from(index) * 0x100;
            let mut frame = vec![0_u8; FrameHeader::SIZE];
            frame.extend(std::iter::repeat(0x11_u8 + index as u8).take(length));
            memory
                .get_slice(vm_memory::GuestAddress(address), frame.len())
                .expect("the transmit buffer")
                .copy_from(&frame);
            post_descriptor(
                &memory,
                layout,
                index,
                Descriptor {
                    address,
                    length: frame.len() as u32,
                    flags: 0,
                    next: 0,
                },
            );
            post_available(&memory, layout, index);
        }

        let mut cursor = 0_u16;
        let batch = device
            .transmit_queue(&memory, layout, &mut cursor)
            .expect("the batch is written");

        assert_eq!(batch.frames, 2);
        assert_eq!(batch.notifications, 1, "the batch costs one notification");
        assert_eq!(cursor, 2);
        assert_eq!(
            *provider.frames.lock().expect("the frames"),
            [vec![0x11_u8; 60], vec![0x12_u8; 40]],
            "the provider sees the payload only"
        );
        assert_eq!(used_entries(&memory, layout), [(0, 60), (1, 40)]);
    }

    #[test]
    fn a_partial_transmit_advances_past_the_chain_it_published() {
        let provider = RefusingProvider::new(1);
        let device = refusing_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        for index in 0_u16..2 {
            let address = 0x5000 + u64::from(index) * 0x100;
            let frame = vec![0_u8; FrameHeader::SIZE + 60];
            memory
                .get_slice(vm_memory::GuestAddress(address), frame.len())
                .expect("the transmit buffer")
                .copy_from(&frame);
            post_descriptor(
                &memory,
                layout,
                index,
                Descriptor {
                    address,
                    length: frame.len() as u32,
                    flags: 0,
                    next: 0,
                },
            );
            post_available(&memory, layout, index);
        }

        let mut cursor = 0_u16;
        let batch = device
            .transmit_queue(&memory, layout, &mut cursor)
            .expect("a refused frame does not fail the queue");

        assert_eq!(batch.frames, 1, "only the accepted frame is published");
        assert_eq!(
            cursor, 1,
            "the cursor advances by the entries the batch published"
        );
        assert_eq!(used_entries(&memory, layout), [(0, 60)]);
    }

    #[test]
    fn a_posted_buffer_shorter_than_the_header_is_refused_before_a_read() {
        let provider = FakeProvider::default();
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .push(vec![1_u8; 32]);
        let device = fake_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        post_descriptor(
            &memory,
            layout,
            0,
            Descriptor {
                address: 0x4000,
                length: 11,
                flags: DESCRIPTOR_WRITE,
                next: 0,
            },
        );
        post_available(&memory, layout, 0);

        let mut cursor = 0_u16;
        let error = device
            .drain_queue(&memory, layout, &mut cursor)
            .expect_err("an eleven-byte buffer cannot carry a frame");

        assert!(error.to_string().contains("shorter than the frame header"));
        assert_eq!(
            *provider.reads.lock().expect("the read count"),
            0,
            "the provider is not read when the buffer cannot hold a frame"
        );
        assert_eq!(cursor, 0);
    }

    #[test]
    fn one_drain_reads_every_frame_and_costs_one_interrupt() {
        let provider = FakeProvider::default();
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .extend([vec![1_u8; 64], vec![2_u8; 64], vec![3_u8; 64]]);
        let device = fake_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");

        let mut received = Vec::new();
        let drained = device
            .drain(&memory, test_layout(), |frame| {
                received.push(frame.to_vec());
                Ok(Served {
                    head: received.len() as u16 - 1,
                    written: frame.len() as u32,
                    status: STATUS_OK,
                })
            })
            .expect("the drain runs");

        assert_eq!(drained.frames, 3);
        assert_eq!(
            drained.interrupts, 1,
            "one interrupt covers the whole batch"
        );
        assert_eq!(received, [vec![1_u8; 64], vec![2_u8; 64], vec![3_u8; 64]]);
        assert_eq!(*provider.reads.lock().expect("the read count"), 4);
        assert_eq!(
            used_entries(&memory, test_layout()),
            [(0, 64), (1, 64), (2, 64)]
        );
    }

    #[test]
    fn a_transmit_batch_uses_the_provider_once_and_publishes_used_once() {
        let provider = FakeProvider::default();
        let device = fake_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");

        let mut frame = vec![0_u8; FrameHeader::SIZE];
        frame.extend([9_u8; 60]);
        let mut other = vec![0_u8; FrameHeader::SIZE];
        other.extend([8_u8; 60]);
        let mut third = vec![0_u8; FrameHeader::SIZE];
        third.extend([7_u8; 60]);
        let batch = device
            .transmit_batch(
                &memory,
                test_layout(),
                vec![(0, frame), (1, other), (2, third)],
            )
            .expect("the batch is written");

        assert_eq!(batch.frames, 3);
        assert_eq!(batch.notifications, 1, "the batch costs one notification");
        assert_eq!(
            *provider.frames.lock().expect("the frames"),
            [vec![9_u8; 60], vec![8_u8; 60], vec![7_u8; 60]],
            "the provider sees each frame's payload without the virtio-net header"
        );
        assert_eq!(
            used_entries(&memory, test_layout()),
            [(0, 60), (1, 60), (2, 60)],
            "the used ring counts the payload, not the header"
        );
    }

    #[test]
    fn a_frame_shorter_than_the_header_is_rejected_before_the_provider_sees_it() {
        let provider = FakeProvider::default();
        let device = fake_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");

        let error = device
            .transmit_batch(&memory, test_layout(), vec![(0, vec![0_u8; 11])])
            .expect_err("a frame without the header is refused");
        assert!(
            error
                .to_string()
                .contains("shorter than the virtio-net header")
        );
        assert!(
            provider.frames.lock().expect("the frames").is_empty(),
            "nothing reaches the provider"
        );
        assert_eq!(
            used_entries(&memory, test_layout()),
            [],
            "the batch publishes no entry for the refused frame"
        );
    }

    /// A provider that serves `limit` frames and then refuses the next one with
    /// `EAGAIN`, which is what a provider answers when its ring stays full.
    #[derive(Debug)]
    struct RefusingProvider {
        limit: usize,
        frames: std::sync::Mutex<Vec<Vec<u8>>>,
        pending: std::sync::Mutex<Vec<Vec<u8>>>,
        reads: std::sync::Mutex<usize>,
    }

    impl RefusingProvider {
        fn new(limit: usize) -> Self {
            RefusingProvider {
                limit,
                frames: std::sync::Mutex::new(Vec::new()),
                pending: std::sync::Mutex::new(Vec::new()),
                reads: std::sync::Mutex::new(0),
            }
        }

        fn busy() -> crate::Error {
            crate::Error::Io(std::io::Error::from(std::io::ErrorKind::WouldBlock))
        }
    }

    impl Packets for &RefusingProvider {
        fn open(&self) -> Result<(MacAddress, u32)> {
            Ok((MacAddress::new([0x02, 0, 0, 0, 0, 7]), 1500))
        }

        fn irq_fd(&self) -> Result<i32> {
            Ok(7)
        }

        fn read(&self, buffer: &mut [u8]) -> Result<usize> {
            let mut pending = self.pending.lock().expect("the pending frames");
            if pending.is_empty() {
                return Ok(0);
            }
            let mut reads = self.reads.lock().expect("the read count");
            if *reads >= self.limit {
                return Err(RefusingProvider::busy());
            }
            *reads += 1;
            let frame = pending.remove(0);
            let length = frame.len().min(buffer.len());
            buffer[..length].copy_from_slice(&frame[..length]);
            Ok(length)
        }

        fn write(&self, frame: &[u8]) -> Result<()> {
            let mut frames = self.frames.lock().expect("the frames");
            if frames.len() >= self.limit {
                return Err(RefusingProvider::busy());
            }
            frames.push(frame.to_vec());
            Ok(())
        }
    }

    fn refusing_device(provider: &RefusingProvider) -> NetDevice<&RefusingProvider> {
        NetDevice::with_config(
            provider,
            Config {
                mac: MacAddress::new([0x02, 0, 0, 0, 0, 7]),
                status: STATUS_LINK_UP,
            },
        )
    }

    #[test]
    fn a_drain_publishes_the_frames_it_read_before_the_provider_refused() {
        let provider = RefusingProvider::new(1);
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .extend([vec![4_u8; 64], vec![5_u8; 64]]);
        let device = refusing_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");

        let mut received = 0_usize;
        let drained = device
            .drain(&memory, test_layout(), |frame| {
                received += 1;
                Ok(Served {
                    head: received as u16 - 1,
                    written: frame.len() as u32,
                    status: STATUS_OK,
                })
            })
            .expect("a refused frame does not fail the drain");
        assert_eq!(
            drained.frames, 1,
            "the drain stops at the frame the provider refused"
        );
        assert_eq!(drained.interrupts, 1, "the served frame costs one line");
        assert_eq!(received, 1, "the first frame reached the receive closure");
        assert_eq!(
            used_entries(&memory, test_layout()),
            [(0, 64)],
            "the frame the guest already delivered returns to it"
        );
    }

    #[test]
    fn a_transmit_batch_publishes_the_frames_the_network_accepted_before_it_refused() {
        let provider = RefusingProvider::new(1);
        let device = refusing_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");

        let mut accepted = vec![0_u8; FrameHeader::SIZE];
        accepted.extend([3_u8; 60]);
        let mut refused = vec![0_u8; FrameHeader::SIZE];
        refused.extend([2_u8; 60]);

        let batch = device
            .transmit_batch(&memory, test_layout(), vec![(0, accepted), (1, refused)])
            .expect("a refused frame does not fail the batch");
        assert_eq!(
            batch.frames, 1,
            "the batch stops at the frame the provider refused"
        );
        assert_eq!(
            *provider.frames.lock().expect("the frames"),
            [vec![3_u8; 60]],
            "only the accepted frame reached the network"
        );
        assert_eq!(
            used_entries(&memory, test_layout()),
            [(0, 60)],
            "the frame the network already accepted returns to the guest"
        );
    }

    #[test]
    fn a_refused_frame_stops_a_drain_without_failing_it() {
        // A provider whose queue stays full answers `-EAGAIN` on the first
        // read. The drain has served nothing, so it answers an empty batch the
        // caller completes without ending the run.
        let provider = RefusingProvider::new(0);
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .push(vec![6_u8; 64]);
        let device = refusing_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");

        let drained = device
            .drain(&memory, test_layout(), |_| Ok(Served::default()))
            .expect("the refusal is a per-frame outcome, not a failure");

        assert_eq!(drained, Drain::default());
        assert_eq!(used_entries(&memory, test_layout()), []);
    }

    #[test]
    fn a_refused_frame_on_the_receive_queue_stops_the_drain_without_failing_it() {
        // The production receive path is `drain_queue`, not `drain`: the
        // transport calls it from a readiness and from a notify. A provider
        // that refuses the first read must leave the posted chain and the
        // cursor where they were, answer an empty batch, and return `Ok` so the
        // run survives.
        let provider = RefusingProvider::new(0);
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .push(vec![7_u8; 64]);
        let device = refusing_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        post_descriptor(
            &memory,
            layout,
            0,
            Descriptor {
                address: 0x4000,
                length: 2048,
                flags: DESCRIPTOR_WRITE,
                next: 0,
            },
        );
        post_available(&memory, layout, 0);

        let mut cursor = 0_u16;
        let drained = device
            .drain_queue(&memory, layout, &mut cursor)
            .expect("the refusal is a per-frame outcome, not a failure");

        assert_eq!(drained, Drain::default(), "no frame and no interrupt");
        assert_eq!(cursor, 0, "the posted chain stays at the head");
        assert_eq!(used_entries(&memory, layout), [], "no entry is published");
        assert_eq!(
            *provider.reads.lock().expect("the read count"),
            0,
            "the refused read serves nothing"
        );
        assert_eq!(
            provider.pending.lock().expect("the pending frames").len(),
            1,
            "the frame stays queued for the next readiness"
        );
    }

    #[test]
    fn a_refused_frame_after_a_served_one_leaves_the_receive_cursor_on_the_refused_chain() {
        // Two chains and a provider that serves one frame: the served chain
        // returns through the used ring and advances the cursor, and the
        // refused chain stays posted for the next readiness.
        let provider = RefusingProvider::new(1);
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .extend([vec![8_u8; 64], vec![9_u8; 64]]);
        let device = refusing_device(&provider);
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        for (head, address) in [(0_u16, 0x4000_u64), (1, 0x4800)] {
            post_descriptor(
                &memory,
                layout,
                head,
                Descriptor {
                    address,
                    length: 2048,
                    flags: DESCRIPTOR_WRITE,
                    next: 0,
                },
            );
            post_available(&memory, layout, head);
        }

        let mut cursor = 0_u16;
        let drained = device
            .drain_queue(&memory, layout, &mut cursor)
            .expect("the refusal does not fail the drain");

        assert_eq!(drained.frames, 1, "only the served frame returns");
        assert_eq!(drained.interrupts, 1, "the served frame costs one line");
        assert_eq!(cursor, 1, "the refused chain stays at the head");
        assert_eq!(used_entries(&memory, layout), [(0, 76)]);
        assert_eq!(
            *provider.reads.lock().expect("the read count"),
            1,
            "one read served the frame and the next was refused"
        );
        assert_eq!(
            provider.pending.lock().expect("the pending frames").len(),
            1,
            "the refused frame stays queued"
        );
    }

    /// A provider whose reads refuse the posted frame outright, with a hard
    /// error the next read would meet again. That is the class the slirp
    /// provider's `-EMSGSIZE` belongs to. The frame stays queued, and the read
    /// count shows whether the drain asked twice.
    #[derive(Debug, Default)]
    struct OversizeProvider {
        pending: std::sync::Mutex<Vec<Vec<u8>>>,
        reads: std::sync::Mutex<usize>,
    }

    impl Packets for &OversizeProvider {
        fn open(&self) -> Result<(MacAddress, u32)> {
            Ok((MacAddress::new([0x02, 0, 0, 0, 0, 7]), 1500))
        }

        fn irq_fd(&self) -> Result<i32> {
            Ok(7)
        }

        fn read(&self, _buffer: &mut [u8]) -> Result<usize> {
            *self.reads.lock().expect("the read count") += 1;
            if self.pending.lock().expect("the pending frames").is_empty() {
                return Ok(0);
            }
            // A `net_sys::Error` has no public constructor, so the fake states
            // the same class through the `Io` variant: a refusal the next read
            // repeats, unlike `WouldBlock`.
            Err(crate::Error::Io(std::io::Error::from(
                std::io::ErrorKind::InvalidInput,
            )))
        }

        fn write(&self, _frame: &[u8]) -> Result<()> {
            Ok(())
        }
    }

    #[test]
    fn a_frame_the_provider_cannot_deliver_ends_the_drain_with_its_error() {
        // The slirp provider answers `-EMSGSIZE` for a frame longer than the
        // buffer, and never `-EAGAIN` on that path, so the next read meets the
        // same frame. The drain reports the refusal instead of returning an
        // empty batch the caller retries, and the posted chain stays where it
        // was because nothing was delivered.
        let provider = OversizeProvider::default();
        provider
            .pending
            .lock()
            .expect("the pending frames")
            .push(vec![1_u8; 64]);
        let device = NetDevice::with_config(
            &provider,
            Config {
                mac: MacAddress::new([0x02, 0, 0, 0, 0, 7]),
                status: STATUS_LINK_UP,
            },
        );
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let layout = test_layout();
        post_descriptor(
            &memory,
            layout,
            0,
            Descriptor {
                address: 0x4000,
                length: 2048,
                flags: DESCRIPTOR_WRITE,
                next: 0,
            },
        );
        post_available(&memory, layout, 0);

        let mut cursor = 0_u16;
        let error = device
            .drain_queue(&memory, layout, &mut cursor)
            .expect_err("the refused frame is reported, not retried");
        assert!(
            error.to_string().contains("invalid input"),
            "the error carries the provider's answer: {error}"
        );
        assert_eq!(
            *provider.reads.lock().expect("the read count"),
            1,
            "the provider is asked once, because the next read answers the same frame"
        );
        assert_eq!(cursor, 0, "nothing was delivered");
        assert_eq!(used_entries(&memory, layout), [], "no entry is published");
        assert_eq!(
            provider.pending.lock().expect("the pending frames").len(),
            1,
            "the frame stays queued for the guest that posts a larger buffer"
        );
    }

    #[test]
    fn a_drain_on_a_stub_provider_leaves_the_queue_to_the_next_readiness() {
        let device = NetDevice::with_config(
            Provider,
            Config {
                mac: MacAddress::new([0; 6]),
                status: STATUS_LINK_UP,
            },
        );
        let memory = GuestMemoryMmap::from_ranges(&[(vm_memory::GuestAddress(0), 0x1_0000)])
            .expect("guest memory");
        let drained = device
            .drain(&memory, test_layout(), |_| Ok(Served::default()))
            .expect("the stub provider's refusal is logged, not reported");
        assert_eq!(drained, Drain::default());
    }
}
