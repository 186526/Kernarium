// SPDX-License-Identifier: GPL-2.0-or-later
//! The vhost-user wire protocol and the split-ring layout beside it.
//!
//! The header is three `u32` values, and the request number selects the
//! payload behind it. The numbers are the ones
//! `vhost_user_protocol.hpp:17-40` gives them.
//!
//! [`Frontend`] is one device's session: it owns the socket, the queues whose
//! notification descriptors replace the `eventfd` Darwin does not have, and
//! the features the guest negotiated. The functions below the payload
//! structures are the split-ring rules on their own, so a ring can be checked
//! without a device or a hypervisor.

use std::fs::File;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::path::Path;

use crate::vhost_user::{Connection, Queue, receive_frame, send_frame};
use crate::{Error, Result};

/// The header's size on the wire.
pub const HEADER_SIZE: usize = 12;

/// The version word's mask, in the low bits of the flags word.
pub const VERSION_MASK: u32 = 0x3;

/// The version this side speaks.
pub const VERSION: u32 = 1;

/// The flag that marks a message as a reply.
pub const FLAG_REPLY: u32 = 1 << 2;

/// The flag that asks the peer to reply.
pub const FLAG_NEED_REPLY: u32 = 1 << 3;

/// The largest payload either side may send.
pub const MAXIMUM_PAYLOAD: usize = 1 << 20;

/// The vhost-user protocol feature bit, which is not a virtio one.
pub const VHOST_FEATURE_PROTOCOL: u64 = 1 << 30;

/// `VIRTIO_F_VERSION_1`, the one virtio bit the transport offers itself.
pub const VIRTIO_FEATURE_VERSION_1: u64 = 1 << 32;

/// `VIRTIO_F_EVENT_IDX`: each ring carries the notification threshold.
pub const VIRTIO_FEATURE_EVENT_IDX: u64 = 1 << 29;

/// `VIRTIO_F_INDIRECT_DESC`: a ring entry may name a descriptor table.
pub const VIRTIO_FEATURE_INDIRECT_DESC: u64 = 1 << 28;

/// `VHOST_USER_PROTOCOL_F_MQ`.
pub const PROTOCOL_FEATURE_MULTIPLE_QUEUES: u64 = 1 << 0;
/// `VHOST_USER_PROTOCOL_F_REPLY_ACK`.
pub const PROTOCOL_FEATURE_REPLY_ACK: u64 = 1 << 3;
/// `VHOST_USER_PROTOCOL_F_SLAVE_REQ`.
pub const PROTOCOL_FEATURE_SLAVE_REQUEST: u64 = 1 << 5;
/// `VHOST_USER_PROTOCOL_F_CONFIG`.
pub const PROTOCOL_FEATURE_CONFIG: u64 = 1 << 9;
/// `VHOST_USER_PROTOCOL_F_INBAND_NOTIFICATIONS`.
pub const PROTOCOL_FEATURE_INBAND_NOTIFICATIONS: u64 = 1 << 14;

/// The alignment a published guest-memory region keeps, which is also the host
/// page size `hv_vm_map` takes.
pub const SHARED_MEMORY_MAP_ALIGNMENT: u64 = 16 * 1024;

/// The largest queue a device server configures.
pub const MAXIMUM_VIRTQUEUE_SIZE: u16 = 256;

/// The largest chain or descriptor table the front end walks.
pub const MAXIMUM_DESCRIPTORS: usize = 64;

/// The largest number of queues one device can have.
///
/// A `SET_VRING_*` request names its queue in the low byte of the queue index,
/// so a device that answered more than this could not be configured for the
/// queues past it.
pub const MAXIMUM_QUEUES: u64 = 256;

/// The flags and producer index a split ring starts with.
pub const SPLIT_RING_HEADER_SIZE: usize = 4;

/// One available-ring entry's size.
pub const DESCRIPTOR_SIZE: usize = 16;

/// One used-ring entry's size, which is shorter than a descriptor.
///
/// `vhost_user_protocol.hpp:125-128` declares `VirtqueueUsedElement` as
/// `{ u32 id; u32 length; }`, and the device server indexes the used ring with
/// `sizeof(protocol::VirtqueueUsedElement)`.
pub const USED_ELEMENT_SIZE: usize = 8;

/// `VRING_DESC_F_NEXT`: another entry follows.
pub const DESCRIPTOR_FLAG_NEXT: u16 = 1;
/// `VRING_DESC_F_WRITE`: the device writes the buffer.
pub const DESCRIPTOR_FLAG_WRITE: u16 = 2;
/// `VRING_DESC_F_INDIRECT`: the entry names a descriptor table.
pub const DESCRIPTOR_FLAG_INDIRECT: u16 = 4;

/// `VRING_AVAIL_F_NO_INTERRUPT`, which the available ring carries when
/// `EVENT_IDX` is not negotiated.
pub const AVAILABLE_FLAG_NO_INTERRUPT: u16 = 1;

/// The requests a front end sends, with the numbers the device server reads.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Request {
    /// `GET_FEATURES`.
    GetFeatures,
    /// `SET_FEATURES`.
    SetFeatures,
    /// `SET_OWNER`.
    SetOwner,
    /// `RESET_OWNER`.
    ResetOwner,
    /// `SET_MEM_TABLE`.
    SetMemTable,
    /// `SET_VRING_NUM`.
    SetVringNum,
    /// `SET_VRING_ADDR`.
    SetVringAddr,
    /// `SET_VRING_BASE`.
    SetVringBase,
    /// `GET_VRING_BASE`.
    GetVringBase,
    /// `SET_VRING_KICK`.
    SetVringKick,
    /// `SET_VRING_CALL`.
    SetVringCall,
    /// `GET_PROTOCOL_FEATURES`.
    GetProtocolFeatures,
    /// `SET_PROTOCOL_FEATURES`.
    SetProtocolFeatures,
    /// `GET_QUEUE_NUM`.
    GetQueueNum,
    /// `SET_VRING_ENABLE`.
    SetVringEnable,
    /// `GET_CONFIG`.
    GetConfig,
    /// `SET_CONFIG`.
    SetConfig,
    /// `VRING_KICK`, the in-band notification.
    VringKick,
    /// A request number this build does not send.
    Unknown(u32),
}

impl Request {
    /// The request a header word names.
    pub fn of(code: u32) -> Self {
        match code {
            1 => Request::GetFeatures,
            2 => Request::SetFeatures,
            3 => Request::SetOwner,
            4 => Request::ResetOwner,
            5 => Request::SetMemTable,
            8 => Request::SetVringNum,
            9 => Request::SetVringAddr,
            10 => Request::SetVringBase,
            11 => Request::GetVringBase,
            12 => Request::SetVringKick,
            13 => Request::SetVringCall,
            15 => Request::GetProtocolFeatures,
            16 => Request::SetProtocolFeatures,
            17 => Request::GetQueueNum,
            18 => Request::SetVringEnable,
            24 => Request::GetConfig,
            25 => Request::SetConfig,
            35 => Request::VringKick,
            code => Request::Unknown(code),
        }
    }

    /// The header word the request is encoded as.
    pub fn code(self) -> u32 {
        match self {
            Request::GetFeatures => 1,
            Request::SetFeatures => 2,
            Request::SetOwner => 3,
            Request::ResetOwner => 4,
            Request::SetMemTable => 5,
            Request::SetVringNum => 8,
            Request::SetVringAddr => 9,
            Request::SetVringBase => 10,
            Request::GetVringBase => 11,
            Request::SetVringKick => 12,
            Request::SetVringCall => 13,
            Request::GetProtocolFeatures => 15,
            Request::SetProtocolFeatures => 16,
            Request::GetQueueNum => 17,
            Request::SetVringEnable => 18,
            Request::GetConfig => 24,
            Request::SetConfig => 25,
            Request::VringKick => 35,
            Request::Unknown(code) => code,
        }
    }

    /// Whether the frame carries one descriptor per region or per queue.
    pub fn carries_descriptor(self) -> bool {
        matches!(
            self,
            Request::SetMemTable | Request::SetVringKick | Request::SetVringCall
        )
    }

    /// Whether the device answers with a payload rather than a bare
    /// acknowledgement.
    pub fn expects_reply(self) -> bool {
        matches!(
            self,
            Request::GetFeatures
                | Request::GetVringBase
                | Request::GetProtocolFeatures
                | Request::GetQueueNum
                | Request::GetConfig
        )
    }
}

/// The three words every message starts with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Header {
    /// The request number.
    pub request: u32,
    /// The version, and the need-reply and reply flags.
    pub flags: u32,
    /// The payload's length.
    pub size: u32,
}

impl Header {
    /// The header a request is sent with, which asks the server to answer.
    pub fn new(request: Request, payload_size: usize) -> Self {
        Header {
            request: request.code(),
            flags: VERSION | FLAG_NEED_REPLY,
            size: payload_size as u32,
        }
    }

    /// The header a reply is sent with, which echoes the request number.
    pub fn reply(request: Request, payload_size: usize) -> Self {
        Header {
            request: request.code(),
            flags: VERSION | FLAG_REPLY,
            size: payload_size as u32,
        }
    }

    /// The request the header names.
    pub fn request(&self) -> Request {
        Request::of(self.request)
    }

    /// Whether the message is a reply.
    pub fn is_reply(&self) -> bool {
        self.flags & FLAG_REPLY != 0
    }

    /// Whether the message asks its peer to reply.
    pub fn needs_reply(&self) -> bool {
        self.flags & FLAG_NEED_REPLY != 0
    }

    /// The bytes the header is sent as.
    pub fn encode(&self) -> [u8; HEADER_SIZE] {
        let mut bytes = [0_u8; HEADER_SIZE];
        bytes[0..4].copy_from_slice(&self.request.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.flags.to_le_bytes());
        bytes[8..12].copy_from_slice(&self.size.to_le_bytes());
        bytes
    }

    /// The header a message's first twelve bytes carry, or `None` when they
    /// are shorter than a header or name another version.
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; HEADER_SIZE] = bytes.get(..HEADER_SIZE)?.try_into().ok()?;
        let header = Header {
            request: u32::from_le_bytes(bytes[0..4].try_into().ok()?),
            flags: u32::from_le_bytes(bytes[4..8].try_into().ok()?),
            size: u32::from_le_bytes(bytes[8..12].try_into().ok()?),
        };
        (header.flags & VERSION_MASK == VERSION).then_some(header)
    }
}

/// `VringState`: a queue index and the value the request gives it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct VringState {
    /// The queue the value belongs to.
    pub index: u32,
    /// The value, whose meaning the request gives it.
    pub value: u32,
}

impl VringState {
    /// The struct's size on the wire.
    pub const SIZE: usize = 8;

    fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..4].copy_from_slice(&self.index.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.value.to_le_bytes());
        bytes
    }

    fn decode(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; Self::SIZE] = bytes.get(..Self::SIZE)?.try_into().ok()?;
        Some(VringState {
            index: u32::from_le_bytes(bytes[0..4].try_into().ok()?),
            value: u32::from_le_bytes(bytes[4..8].try_into().ok()?),
        })
    }
}

/// `VringAddress`: where one queue's three rings sit in guest memory.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct VringAddress {
    /// The queue the addresses belong to.
    pub index: u32,
    /// Reserved; the server rejects a non-zero value.
    pub flags: u32,
    /// The descriptor table.
    pub descriptor: u64,
    /// The used ring.
    pub used: u64,
    /// The available ring.
    pub available: u64,
    /// The log base, which no device here uses.
    pub log: u64,
}

impl VringAddress {
    /// The struct's size on the wire.
    pub const SIZE: usize = 40;

    fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..4].copy_from_slice(&self.index.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.flags.to_le_bytes());
        bytes[8..16].copy_from_slice(&self.descriptor.to_le_bytes());
        bytes[16..24].copy_from_slice(&self.used.to_le_bytes());
        bytes[24..32].copy_from_slice(&self.available.to_le_bytes());
        bytes[32..40].copy_from_slice(&self.log.to_le_bytes());
        bytes
    }
}

/// One region of `SET_MEM_TABLE`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MemoryRegion {
    /// The guest address the region starts at.
    pub guest_address: u64,
    /// The region's length.
    pub size: u64,
    /// The address the same bytes have in this process, or zero.
    pub user_address: u64,
    /// The offset inside the region's descriptor.
    pub mmap_offset: u64,
}

impl MemoryRegion {
    /// The struct's size on the wire.
    pub const SIZE: usize = 32;

    fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..8].copy_from_slice(&self.guest_address.to_le_bytes());
        bytes[8..16].copy_from_slice(&self.size.to_le_bytes());
        bytes[16..24].copy_from_slice(&self.user_address.to_le_bytes());
        bytes[24..32].copy_from_slice(&self.mmap_offset.to_le_bytes());
        bytes
    }
}

/// `MemoryTableHeader`: how many regions follow.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MemoryTableHeader {
    /// The number of regions, each with its own descriptor.
    pub region_count: u32,
    /// Reserved; the server rejects a non-zero value.
    pub padding: u32,
}

impl MemoryTableHeader {
    /// The struct's size on the wire.
    pub const SIZE: usize = 8;

    fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..4].copy_from_slice(&self.region_count.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.padding.to_le_bytes());
        bytes
    }
}

/// `ConfigHeader`: which bytes of the device configuration a request names.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ConfigHeader {
    /// The first byte the request names.
    pub offset: u32,
    /// How many bytes it names.
    pub size: u32,
    /// `configFlagWritable` or `configFlagMigration`.
    pub flags: u32,
}

impl ConfigHeader {
    /// The struct's size on the wire.
    pub const SIZE: usize = 12;

    /// `configFlagWritable`: the server answers a read when this is set, and a
    /// write carrying it changes the device's writable configuration.
    pub const CONFIG_FLAG_WRITABLE: u32 = 0;
    /// `configFlagMigration`: the write carries state a migration restores,
    /// which no device here serves.
    pub const CONFIG_FLAG_MIGRATION: u32 = 1;

    fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..4].copy_from_slice(&self.offset.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.size.to_le_bytes());
        bytes[8..12].copy_from_slice(&self.flags.to_le_bytes());
        bytes
    }

    fn decode(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; Self::SIZE] = bytes.get(..Self::SIZE)?.try_into().ok()?;
        Some(ConfigHeader {
            offset: u32::from_le_bytes(bytes[0..4].try_into().ok()?),
            size: u32::from_le_bytes(bytes[4..8].try_into().ok()?),
            flags: u32::from_le_bytes(bytes[8..12].try_into().ok()?),
        })
    }
}

/// One `VirtqueueDescriptor`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Descriptor {
    /// The guest address of the buffer it names.
    pub address: u64,
    /// The buffer's length.
    pub length: u32,
    /// `DESCRIPTOR_FLAG_*`.
    pub flags: u16,
    /// The next entry of the chain.
    pub next: u16,
}

impl Descriptor {
    /// The entry's size on the wire.
    pub const SIZE: usize = DESCRIPTOR_SIZE;

    fn decode(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; Self::SIZE] = bytes.get(..Self::SIZE)?.try_into().ok()?;
        Some(Descriptor {
            address: u64::from_le_bytes(bytes[0..8].try_into().ok()?),
            length: u32::from_le_bytes(bytes[8..12].try_into().ok()?),
            flags: u16::from_le_bytes(bytes[12..14].try_into().ok()?),
            next: u16::from_le_bytes(bytes[14..16].try_into().ok()?),
        })
    }
}

/// The two bytes at `offset`, or `None` when the slice ends first.
fn little_endian_u16(bytes: &[u8], offset: usize) -> Option<u16> {
    let end = offset.checked_add(2)?;
    let bytes: [u8; 2] = bytes.get(offset..end)?.try_into().ok()?;
    Some(u16::from_le_bytes(bytes))
}

/// The bytes an available ring occupies when `EVENT_IDX` is negotiated.
pub fn available_ring_size(queue_size: u16) -> usize {
    SPLIT_RING_HEADER_SIZE + 2 * queue_size as usize + 2
}

/// The bytes a used ring occupies when `EVENT_IDX` is negotiated.
pub fn used_ring_size(queue_size: u16) -> usize {
    used_ring_tail(queue_size) + 2
}

/// The used ring's tail, where `avail_event` sits: the four-byte header
/// followed by one eight-byte element per queue entry.
fn used_ring_tail(queue_size: u16) -> usize {
    SPLIT_RING_HEADER_SIZE + USED_ELEMENT_SIZE * queue_size as usize
}

/// `vring_need_event`: whether the index `new` passes the threshold `event`
/// on the half ring that starts at `old`.
pub fn vring_need_event(event: u16, new: u16, old: u16) -> bool {
    new.wrapping_sub(event).wrapping_sub(1) < new.wrapping_sub(old)
}

/// `used_event`, the threshold past the available ring's entries.
pub fn used_event(available: &[u8], queue_size: u16) -> Option<u16> {
    little_endian_u16(available, SPLIT_RING_HEADER_SIZE + 2 * queue_size as usize)
}

/// `avail_event`, the threshold past the used ring's entries.
pub fn avail_event(used: &[u8], queue_size: u16) -> Option<u16> {
    little_endian_u16(used, used_ring_tail(queue_size))
}

/// Writes `avail_event`, the last available index the driver needs to be told
/// about.
pub fn suppress_kicks(used: &mut [u8], queue_size: u16, index: u16) -> bool {
    let offset = used_ring_tail(queue_size);
    let Some(bytes) = used.get_mut(offset..offset + 2) else {
        return false;
    };
    bytes.copy_from_slice(&index.to_le_bytes());
    true
}

/// Whether the device owes the driver a notification after publishing used
/// entries `old` through `new`.
///
/// The available ring's flag word still suppresses every notification when it
/// is set. With `EVENT_IDX` the threshold decides when it is not; without it
/// any publication notifies.
pub fn wants_notification(
    available: &[u8],
    queue_size: u16,
    event_idx: bool,
    old: u16,
    new: u16,
) -> Option<bool> {
    let flags = little_endian_u16(available, 0)?;
    if flags & !AVAILABLE_FLAG_NO_INTERRUPT != 0 {
        return None;
    }
    if flags & AVAILABLE_FLAG_NO_INTERRUPT != 0 {
        return Some(false);
    }
    if !event_idx {
        return Some(true);
    }
    Some(vring_need_event(
        used_event(available, queue_size)?,
        new,
        old,
    ))
}

/// The entry at `address` of the guest memory image that starts at `base`.
fn descriptor_at(memory: &[u8], base: u64, address: u64) -> Option<Descriptor> {
    let offset = usize::try_from(address.checked_sub(base)?).ok()?;
    Descriptor::decode(memory.get(offset..)?)
}

/// Walks the chain whose head is entry `head`, stopping at the end of the
/// chain, a cycle, or `limit` entries.
pub fn descriptor_chain(
    memory: &[u8],
    base: u64,
    head: u16,
    queue_size: u16,
    limit: usize,
) -> Option<Vec<Descriptor>> {
    let limit = limit.min(queue_size as usize);
    let mut chain = Vec::new();
    let mut index = head;
    while chain.len() < limit {
        if index >= queue_size {
            return None;
        }
        let descriptor = descriptor_at(
            memory,
            base,
            base.checked_add(index as u64 * Descriptor::SIZE as u64)?,
        )?;
        chain.push(descriptor);
        if descriptor.flags & DESCRIPTOR_FLAG_NEXT == 0 {
            return Some(chain);
        }
        index = descriptor.next;
    }
    None
}

/// The entries of the table an indirect descriptor names.
///
/// The table's own length field bounds the walk, and so does `limit`: a `next`
/// that leaves either is a broken chain rather than a longer one. A table
/// entry may not name another table.
pub fn indirect_chain(
    memory: &[u8],
    base: u64,
    descriptor: Descriptor,
    limit: usize,
) -> Option<Vec<Descriptor>> {
    if descriptor.flags & DESCRIPTOR_FLAG_INDIRECT == 0 {
        return Some(vec![descriptor]);
    }
    if descriptor.length as usize % Descriptor::SIZE != 0 {
        return None;
    }
    let entries = descriptor.length as usize / Descriptor::SIZE;
    if entries == 0 || entries > limit.min(MAXIMUM_DESCRIPTORS) {
        return None;
    }
    let mut chain = Vec::new();
    let mut index = 0_usize;
    while chain.len() < entries {
        let entry = descriptor_at(
            memory,
            base,
            descriptor
                .address
                .checked_add(index as u64 * Descriptor::SIZE as u64)?,
        )?;
        if entry.flags & DESCRIPTOR_FLAG_INDIRECT != 0 {
            return None;
        }
        chain.push(entry);
        if entry.flags & DESCRIPTOR_FLAG_NEXT == 0 {
            return Some(chain);
        }
        // The declared entry count bounds every step, so a `next` that leaves
        // the table is a broken chain rather than a longer one. The check sits
        // where the index is taken from the table's own `next`, so an
        // out-of-range value never reaches a descriptor read.
        index = entry.next as usize;
        if index >= entries {
            return None;
        }
    }
    None
}

/// The buffers a ring entry names, following a descriptor table when the head
/// entry names one.
pub fn request_buffers(
    memory: &[u8],
    base: u64,
    head: u16,
    queue_size: u16,
) -> Option<Vec<Descriptor>> {
    let chain = descriptor_chain(memory, base, head, queue_size, MAXIMUM_DESCRIPTORS)?;
    let mut buffers = Vec::new();
    for descriptor in chain {
        let remaining = MAXIMUM_DESCRIPTORS - buffers.len();
        let mut resolved = indirect_chain(memory, base, descriptor, remaining)?;
        if resolved.len() > remaining {
            return None;
        }
        buffers.append(&mut resolved);
    }
    Some(buffers)
}

/// The features the transport offers beside the device's own.
pub fn transport_features() -> u64 {
    VHOST_FEATURE_PROTOCOL | VIRTIO_FEATURE_VERSION_1
}

/// The features the guest is offered: everything the device answered except
/// the vhost-user protocol bit, which is not a virtio one.
pub fn guest_features(device_answer: u64) -> u64 {
    device_answer & !VHOST_FEATURE_PROTOCOL
}

/// The vhost-user protocol feature bits the front end negotiates.
///
/// In-band notifications are included because `VRING_KICK` is only legal once
/// they are, even though the used-ring completion travels on the queue's call
/// descriptor.
pub fn protocol_features() -> u64 {
    PROTOCOL_FEATURE_MULTIPLE_QUEUES
        | PROTOCOL_FEATURE_REPLY_ACK
        | PROTOCOL_FEATURE_SLAVE_REQUEST
        | PROTOCOL_FEATURE_CONFIG
        | PROTOCOL_FEATURE_INBAND_NOTIFICATIONS
}

/// One device's protocol session.
#[derive(Debug)]
pub struct Frontend {
    connection: Connection,
    queues: Vec<Queue>,
    features: u64,
}

impl Frontend {
    /// Connects to the device server listening on `path` and creates the
    /// notification pair of each queue the device answers.
    ///
    /// A caller that must reach a listening server once, such as the machine,
    /// builds its [`Connection`] and passes it to [`adopt`](Self::adopt): this
    /// constructor is that path with the connect included.
    pub fn connect(path: &Path) -> Result<Self> {
        Self::adopt(Connection::connect(path)?)
    }

    /// Runs the protocol handshake on an established connection and creates
    /// the notification pair of each queue the device answers.
    ///
    /// The queue count comes from the device's `GET_QUEUE_NUM`, so the front
    /// end creates the pairs a device with any queue count needs; `vsock` has
    /// three and `battery` one. A device that answers a count this front end
    /// cannot configure is refused by name rather than given a default.
    pub fn adopt(connection: Connection) -> Result<Self> {
        let queue_count = negotiated_queue_count(&connection)?;
        if queue_count == 0 || queue_count > MAXIMUM_QUEUES {
            return Err(Error::Device {
                device: connection.path().display().to_string(),
                source: Box::new(Error::InvalidConfiguration(format!(
                    "the device answered {queue_count} queues, which is outside 1..={MAXIMUM_QUEUES}"
                ))),
            });
        }
        let mut queues = Vec::new();
        for index in 0..queue_count as u32 {
            queues.push(Queue::new(index)?);
        }
        Ok(Frontend {
            connection,
            queues,
            features: 0,
        })
    }

    /// The device's socket.
    pub fn connection(&self) -> &Connection {
        &self.connection
    }

    /// The queues the front end created, one notification pair each.
    pub fn queues(&self) -> &[Queue] {
        &self.queues
    }

    /// The features the device and the guest agreed on, the vhost-user
    /// protocol bit included.
    pub fn features(&self) -> u64 {
        self.features
    }

    /// Writes one kick to a configured queue, and reports whether the pair
    /// took it.
    pub fn kick(&mut self, index: u32) -> Result<bool> {
        self.queue_at(index)?.kick().map_err(Error::Io)
    }

    /// Reads the used-ring notifications the server wrote for a queue.
    pub fn drain_calls(&mut self, index: u32) -> Result<usize> {
        self.queue_at(index)?.drain_calls().map_err(Error::Io)
    }

    /// `GET_FEATURES`: the bits the device offers.
    pub fn get_features(&mut self) -> Result<u64> {
        let reply = self.transact(Request::GetFeatures, &[], &[])?;
        self.integer(&reply, "GET_FEATURES")
    }

    /// The features the guest accepted, as `SET_FEATURES` carries them: the
    /// guest's word with the vhost-user protocol bit set, because the bits
    /// after it are negotiated next.
    pub fn features_to_negotiate(guest_word: u64) -> u64 {
        (guest_word & !VHOST_FEATURE_PROTOCOL) | VHOST_FEATURE_PROTOCOL
    }

    /// `SET_FEATURES`: the bits the guest accepts, which must be a subset of
    /// the ones the device offered.
    pub fn set_features(&mut self, guest_word: u64) -> Result<()> {
        let features = Self::features_to_negotiate(guest_word);
        self.transact(Request::SetFeatures, &features.to_le_bytes(), &[])?;
        self.features = features;
        Ok(())
    }

    /// `SET_OWNER`.
    pub fn set_owner(&mut self) -> Result<()> {
        self.transact(Request::SetOwner, &[], &[])?;
        Ok(())
    }

    /// `RESET_OWNER`.
    pub fn reset_owner(&mut self) -> Result<()> {
        self.transact(Request::ResetOwner, &[], &[])?;
        Ok(())
    }

    /// `SET_MEM_TABLE` for guest RAM that `backing` holds in full.
    ///
    /// The region covers `size` bytes from the start of `backing`, and the
    /// guest sees them at `guest_base`. `size` is a whole host page so the
    /// device can map the descriptor. `user_address` repeats `guest_base`, so
    /// the guest view and this process's view of the region are one address
    /// space: the server resolves a queue's rings through the user base and a
    /// descriptor's buffer through the guest base, and a caller may therefore
    /// name either with the guest address. That range is also what the
    /// hypervisor maps, which is why the guest address has to be the one the
    /// region is registered at.
    pub fn publish_memory(&mut self, guest_base: u64, backing: &File, size: u64) -> Result<()> {
        if size == 0 || size % SHARED_MEMORY_MAP_ALIGNMENT != 0 {
            return Err(Error::InvalidConfiguration(format!(
                "guest memory of {size} bytes is not a whole {SHARED_MEMORY_MAP_ALIGNMENT}-byte page"
            )));
        }
        let mut payload = Vec::with_capacity(MemoryTableHeader::SIZE + MemoryRegion::SIZE);
        payload.extend_from_slice(
            &MemoryTableHeader {
                region_count: 1,
                padding: 0,
            }
            .encode(),
        );
        payload.extend_from_slice(
            &MemoryRegion {
                guest_address: guest_base,
                size,
                user_address: guest_base,
                mmap_offset: 0,
            }
            .encode(),
        );
        self.transact(Request::SetMemTable, &payload, &[backing.as_raw_fd()])?;
        Ok(())
    }

    /// `SET_VRING_NUM`: the queue's ring size, a power of two.
    pub fn set_vring_num(&mut self, index: u32, size: u16) -> Result<()> {
        if size == 0 || size > MAXIMUM_VIRTQUEUE_SIZE || !size.is_power_of_two() {
            return Err(Error::InvalidConfiguration(format!(
                "queue {index} cannot have {size} entries"
            )));
        }
        let state = VringState {
            index,
            value: u32::from(size),
        };
        self.transact(Request::SetVringNum, &state.encode(), &[])?;
        Ok(())
    }

    /// `SET_VRING_ADDR`: where the queue's three rings are.
    ///
    /// Each address is a guest address, and also the address in this process
    /// because [`Frontend::publish_memory`] publishes the region with the same
    /// user base.
    pub fn set_vring_addr(
        &mut self,
        index: u32,
        descriptor: u64,
        used: u64,
        available: u64,
    ) -> Result<()> {
        let address = VringAddress {
            index,
            flags: 0,
            descriptor,
            used,
            available,
            log: 0,
        };
        self.transact(Request::SetVringAddr, &address.encode(), &[])?;
        Ok(())
    }

    /// `SET_VRING_BASE`: the available index the queue resumes at.
    pub fn set_vring_base(&mut self, index: u32, last_available: u16) -> Result<()> {
        let state = VringState {
            index,
            value: u32::from(last_available),
        };
        self.transact(Request::SetVringBase, &state.encode(), &[])?;
        Ok(())
    }

    /// `GET_VRING_BASE`: the available index the queue stopped at.
    pub fn get_vring_base(&mut self, index: u32) -> Result<u16> {
        let request = VringState { index, value: 0 };
        let reply = self.transact(Request::GetVringBase, &request.encode(), &[])?;
        let state = VringState::decode(&reply).ok_or_else(|| {
            self.protocol_error(format!("GET_VRING_BASE answered {} bytes", reply.len()))
        })?;
        if state.index != index || state.value > u32::from(u16::MAX) {
            return Err(self.protocol_error(format!(
                "GET_VRING_BASE answered queue {} with {}",
                state.index, state.value
            )));
        }
        Ok(state.value as u16)
    }

    /// `SET_VRING_KICK`: hands the server the queue's kick descriptor, which
    /// travels once.
    pub fn set_vring_kick(&mut self, index: u32) -> Result<()> {
        let descriptor = self.take_descriptor(index, true)?;
        self.transact(
            Request::SetVringKick,
            &u64::from(index).to_le_bytes(),
            &[descriptor.as_raw_fd()],
        )?;
        Ok(())
    }

    /// `SET_VRING_CALL`: hands the server the queue's completion descriptor,
    /// which travels once.
    pub fn set_vring_call(&mut self, index: u32) -> Result<()> {
        let descriptor = self.take_descriptor(index, false)?;
        self.transact(
            Request::SetVringCall,
            &u64::from(index).to_le_bytes(),
            &[descriptor.as_raw_fd()],
        )?;
        Ok(())
    }

    /// `GET_PROTOCOL_FEATURES`: the vhost-user protocol bits the device
    /// offers.
    pub fn get_protocol_features(&mut self) -> Result<u64> {
        let reply = self.transact(Request::GetProtocolFeatures, &[], &[])?;
        self.integer(&reply, "GET_PROTOCOL_FEATURES")
    }

    /// `SET_PROTOCOL_FEATURES`: the protocol bits both sides use.
    pub fn set_protocol_features(&mut self, features: u64) -> Result<()> {
        self.transact(Request::SetProtocolFeatures, &features.to_le_bytes(), &[])?;
        Ok(())
    }

    /// `GET_QUEUE_NUM`: how many queues the device has.
    pub fn get_queue_num(&mut self) -> Result<u64> {
        let reply = self.transact(Request::GetQueueNum, &[], &[])?;
        self.integer(&reply, "GET_QUEUE_NUM")
    }

    /// `SET_VRING_ENABLE`: whether the queue runs.
    pub fn set_vring_enable(&mut self, index: u32, enable: bool) -> Result<()> {
        let state = VringState {
            index,
            value: u32::from(enable),
        };
        self.transact(Request::SetVringEnable, &state.encode(), &[])?;
        Ok(())
    }

    /// `GET_CONFIG`: `size` bytes of the configuration from `offset`.
    ///
    /// The server answers a range it cannot read with an empty body, which
    /// this returns as an empty vector. A read query carries
    /// `configFlagWritable`, which is the only flag the server serves a read
    /// for.
    pub fn get_config(&mut self, offset: u32, size: u32) -> Result<Vec<u8>> {
        let request = ConfigHeader {
            offset,
            size,
            flags: ConfigHeader::CONFIG_FLAG_WRITABLE,
        };
        let reply = self.transact(Request::GetConfig, &request.encode(), &[])?;
        if reply.is_empty() {
            return Ok(reply);
        }
        let header = ConfigHeader::decode(&reply).ok_or_else(|| {
            self.protocol_error(format!("GET_CONFIG answered {} bytes", reply.len()))
        })?;
        if header.flags != 0 || header.offset != offset || header.size != size {
            return Err(self.protocol_error(format!(
                "GET_CONFIG answered offset {} size {} flags {}",
                header.offset, header.size, header.flags
            )));
        }
        let bytes = reply
            .get(ConfigHeader::SIZE..ConfigHeader::SIZE + size as usize)
            .ok_or_else(|| self.protocol_error("GET_CONFIG answered a short body".to_string()))?;
        Ok(bytes.to_vec())
    }

    /// `SET_CONFIG`: writes `data` at `offset`.
    ///
    /// `flags` reaches the device unchanged: `configFlagWritable` selects its
    /// writable configuration, and `configFlagMigration` state a migration
    /// restores.
    pub fn set_config(&mut self, offset: u32, flags: u32, data: &[u8]) -> Result<()> {
        let mut payload = Vec::with_capacity(ConfigHeader::SIZE + data.len());
        payload.extend_from_slice(
            &ConfigHeader {
                offset,
                size: data.len() as u32,
                flags,
            }
            .encode(),
        );
        payload.extend_from_slice(data);
        self.transact(Request::SetConfig, &payload, &[])?;
        Ok(())
    }

    /// `VRING_KICK`: the in-band form of a kick.
    pub fn vring_kick(&mut self, index: u32) -> Result<()> {
        let state = VringState { index, value: 0 };
        self.transact(Request::VringKick, &state.encode(), &[])?;
        Ok(())
    }

    fn queue_at(&mut self, index: u32) -> Result<&mut Queue> {
        self.queues.get_mut(index as usize).ok_or_else(|| {
            Error::InvalidConfiguration(format!("queue {index} is outside the device"))
        })
    }

    /// Takes one end of a queue's notification pair for the server.
    ///
    /// The socket leaves this process with the frame, and the kernel copies
    /// it for the receiver; this end is still this process's to close, so the
    /// caller drops it once the frame has been sent.
    fn take_descriptor(&mut self, index: u32, kick: bool) -> Result<UnixStream> {
        let queue = self.queue_at(index)?;
        let descriptor = if kick {
            queue.take_kick_descriptor()
        } else {
            queue.take_call_descriptor()
        };
        descriptor.ok_or_else(|| {
            Error::InvalidConfiguration(format!(
                "queue {index} already handed over its {} descriptor",
                if kick { "kick" } else { "call" }
            ))
        })
    }

    fn integer(&self, reply: &[u8], request: &str) -> Result<u64> {
        let bytes: [u8; 8] = reply.try_into().map_err(|_| {
            self.protocol_error(format!("{request} answered {} bytes", reply.len()))
        })?;
        Ok(u64::from_le_bytes(bytes))
    }

    fn transact(
        &mut self,
        request: Request,
        payload: &[u8],
        descriptors: &[RawFd],
    ) -> Result<Vec<u8>> {
        send_frame(
            self.connection.stream(),
            &Header::new(request, payload.len()),
            payload,
            descriptors,
        )?;
        let (header, body) = receive_frame(self.connection.stream())?;
        if !header.is_reply() || header.request() != request {
            return Err(self.protocol_error(format!(
                "{request:?} was answered with {:?}",
                header.request()
            )));
        }
        if !request.expects_reply() {
            let status = self.integer(&body, "the acknowledgement")?;
            if status != 0 {
                return Err(self
                    .protocol_error(format!("{request:?} was acknowledged with status {status}")));
            }
        }
        Ok(body)
    }

    fn protocol_error(&self, message: String) -> Error {
        Error::Device {
            device: self.connection.path().display().to_string(),
            source: Box::new(Error::InvalidConfiguration(message)),
        }
    }
}

/// The queue count the device on `connection` answers.
///
/// `GET_QUEUE_NUM` is part of the protocol's feature discovery: the device
/// server handles it before `SET_FEATURES` and `SET_PROTOCOL_FEATURES`, so a
/// front end learns how many queues exist before it creates their notification
/// pairs. A device that answers something other than an eight-byte number is
/// refused against its own socket.
fn negotiated_queue_count(connection: &Connection) -> Result<u64> {
    let request = Request::GetQueueNum;
    let failed = |message: String| Error::Device {
        device: connection.path().display().to_string(),
        source: Box::new(Error::InvalidConfiguration(message)),
    };
    send_frame(connection.stream(), &Header::new(request, 0), &[], &[])?;
    let (header, body) = receive_frame(connection.stream())?;
    if !header.is_reply() || header.request() != request {
        return Err(failed(format!(
            "GET_QUEUE_NUM was answered with {:?}",
            header.request()
        )));
    }
    let answer: [u8; 8] = body
        .as_slice()
        .try_into()
        .map_err(|_| failed(format!("GET_QUEUE_NUM answered {} bytes", body.len())))?;
    Ok(u64::from_le_bytes(answer))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_request_number_the_device_server_knows_round_trips() {
        for code in [
            1_u32, 2, 3, 4, 5, 8, 9, 10, 11, 12, 13, 15, 16, 17, 18, 24, 25, 35,
        ] {
            let request = Request::of(code);
            assert_ne!(request, Request::Unknown(code));
            assert_eq!(request.code(), code);
        }
        assert_eq!(Request::of(99), Request::Unknown(99));
        assert_eq!(Request::Unknown(99).code(), 99);
    }

    #[test]
    fn a_header_round_trips_and_carries_the_version_in_its_flags() {
        let header = Header::new(Request::SetVringNum, 8);
        assert_eq!(Header::decode(&header.encode()), Some(header));
        assert_eq!(header.flags & VERSION_MASK, VERSION);
        assert_eq!(header.request, 8);
        assert_eq!(header.request(), Request::SetVringNum);
        assert!(header.needs_reply());
        assert!(!header.is_reply());
        assert_eq!(header.size, 8);
    }

    #[test]
    fn a_short_message_carries_no_header() {
        assert_eq!(Header::decode(&[0; HEADER_SIZE - 1]), None);
    }

    #[test]
    fn another_version_is_not_this_protocol() {
        let mut bytes = Header::new(Request::SetVringNum, 0).encode();
        bytes[4] = 2;
        assert_eq!(Header::decode(&bytes), None);
    }

    #[test]
    fn the_reply_flag_is_the_one_the_device_server_reads() {
        let reply = Header::reply(Request::GetFeatures, 4);
        assert!(reply.is_reply());
        assert_eq!(reply.flags & VERSION_MASK, VERSION);
        assert_eq!(reply.encode()[4], (VERSION | FLAG_REPLY) as u8);
        assert_eq!(reply.request(), Request::GetFeatures);
    }

    #[test]
    fn the_memory_kick_and_call_requests_carry_a_descriptor() {
        assert!(Request::SetMemTable.carries_descriptor());
        assert!(Request::SetVringKick.carries_descriptor());
        assert!(Request::SetVringCall.carries_descriptor());
        assert!(!Request::SetVringNum.carries_descriptor());
        assert!(Request::GetFeatures.expects_reply());
        assert!(Request::GetVringBase.expects_reply());
        assert!(!Request::SetFeatures.expects_reply());
    }

    #[test]
    fn the_protocol_bit_never_reaches_the_guest() {
        let answer =
            transport_features() | VIRTIO_FEATURE_EVENT_IDX | VIRTIO_FEATURE_INDIRECT_DESC | 1;
        assert_eq!(
            guest_features(answer),
            VIRTIO_FEATURE_VERSION_1 | VIRTIO_FEATURE_EVENT_IDX | VIRTIO_FEATURE_INDIRECT_DESC | 1
        );
        assert_eq!(guest_features(answer) & VHOST_FEATURE_PROTOCOL, 0);
        assert_eq!(
            transport_features() & !VHOST_FEATURE_PROTOCOL,
            VIRTIO_FEATURE_VERSION_1
        );
        assert_eq!(
            protocol_features() & VHOST_FEATURE_PROTOCOL,
            0,
            "a protocol feature must not name the protocol bit"
        );
        assert_eq!(
            protocol_features() & PROTOCOL_FEATURE_INBAND_NOTIFICATIONS,
            PROTOCOL_FEATURE_INBAND_NOTIFICATIONS
        );
    }

    #[test]
    fn the_negotiated_word_sets_the_protocol_bit_and_nothing_else() {
        let guest = VIRTIO_FEATURE_VERSION_1 | VIRTIO_FEATURE_EVENT_IDX;
        assert_eq!(
            Frontend::features_to_negotiate(guest),
            guest | VHOST_FEATURE_PROTOCOL
        );
        assert_eq!(
            Frontend::features_to_negotiate(guest | VHOST_FEATURE_PROTOCOL),
            guest | VHOST_FEATURE_PROTOCOL
        );
    }

    #[test]
    fn the_ring_tails_grow_by_one_queue_index() {
        assert_eq!(available_ring_size(4), 4 + 8 + 2);
        assert_eq!(used_ring_size(4), 4 + 32 + 2);
        assert_eq!(available_ring_size(256), 4 + 512 + 2);
        assert_eq!(used_ring_size(256), 4 + 2048 + 2);
    }

    #[test]
    fn the_used_ring_tail_is_measured_in_used_elements() {
        // `vhost_user_protocol.hpp:125-128` declares `VirtqueueUsedElement` as
        // `{ u32 id; u32 length; }`, and the device server indexes the used
        // ring with `sizeof(protocol::VirtqueueUsedElement)`.
        assert_eq!(USED_ELEMENT_SIZE, 8);
        for size in [1_u16, 2, 4, 8, 16, 256] {
            assert_eq!(
                used_ring_tail(size),
                4 + USED_ELEMENT_SIZE * size as usize,
                "avail_event sits one header and {size} used elements in"
            );
            let used = vec![0_u8; used_ring_size(size)];
            assert_eq!(avail_event(&used, size), Some(0));
        }
        assert_eq!(used_ring_tail(MAXIMUM_VIRTQUEUE_SIZE), 2052);
    }

    #[test]
    fn suppress_kicks_lands_inside_the_used_ring_only() {
        let size = 4_u16;
        let mut used = vec![0_u8; used_ring_size(size)];
        assert!(suppress_kicks(&mut used, size, 12));
        assert_eq!(
            used[SPLIT_RING_HEADER_SIZE..SPLIT_RING_HEADER_SIZE + 2],
            [0, 0]
        );
        assert_eq!(&used[used_ring_tail(size)..], [12, 0]);
    }

    #[test]
    fn a_notification_is_needed_only_across_the_half_ring() {
        assert!(vring_need_event(5, 8, 0));
        assert!(!vring_need_event(8, 8, 0));
        assert!(!vring_need_event(9, 8, 0));
        assert!(vring_need_event(1, 2, 65534));
        assert!(!vring_need_event(3, 2, 65534));
        assert!(vring_need_event(6, 10, 4));
    }

    #[test]
    fn the_event_indexes_sit_past_their_rings() {
        let size = 4_u16;
        let mut available = vec![0_u8; available_ring_size(size)];
        available[SPLIT_RING_HEADER_SIZE + 2 * size as usize..]
            .copy_from_slice(&7_u16.to_le_bytes());
        assert_eq!(used_event(&available, size), Some(7));
        assert_eq!(
            used_event(&available[..available_ring_size(size) - 1], size),
            None
        );

        let mut used = vec![0_u8; used_ring_size(size)];
        assert_eq!(avail_event(&used, size), Some(0));
        assert!(suppress_kicks(&mut used, size, 12));
        assert_eq!(avail_event(&used, size), Some(12));
        assert!(suppress_kicks(&mut used, size, 0));
        assert_eq!(avail_event(&used, size), Some(0));
        assert!(!suppress_kicks(&mut used[..8], size, 12));
    }

    #[test]
    fn the_flag_word_suppresses_every_notification() {
        let size = 4_u16;
        let mut available = vec![0_u8; available_ring_size(size)];
        available[0..2].copy_from_slice(&AVAILABLE_FLAG_NO_INTERRUPT.to_le_bytes());
        assert_eq!(
            wants_notification(&available, size, true, 0, 1),
            Some(false)
        );
        assert_eq!(
            wants_notification(&available, size, false, 0, 1),
            Some(false)
        );
        available[0..2].copy_from_slice(&3_u16.to_le_bytes());
        assert_eq!(wants_notification(&available, size, false, 0, 1), None);
    }

    #[test]
    fn the_threshold_decides_with_event_idx() {
        let size = 4_u16;
        let mut available = vec![0_u8; available_ring_size(size)];
        let tail = SPLIT_RING_HEADER_SIZE + 2 * size as usize;
        available[tail..].copy_from_slice(&5_u16.to_le_bytes());
        assert_eq!(
            wants_notification(&available, size, true, 0, 4),
            Some(false)
        );
        /* The threshold is exclusive: publishing exactly it does not pass it. */
        assert_eq!(
            wants_notification(&available, size, true, 0, 5),
            Some(false)
        );
        assert_eq!(wants_notification(&available, size, true, 5, 6), Some(true));
        assert_eq!(
            wants_notification(&available, size, false, 5, 6),
            Some(true)
        );
    }

    fn guest_memory() -> Vec<u8> {
        vec![0_u8; 4096]
    }

    fn put_descriptor(memory: &mut [u8], offset: usize, descriptor: Descriptor) {
        let mut bytes = [0_u8; Descriptor::SIZE];
        bytes[0..8].copy_from_slice(&descriptor.address.to_le_bytes());
        bytes[8..12].copy_from_slice(&descriptor.length.to_le_bytes());
        bytes[12..14].copy_from_slice(&descriptor.flags.to_le_bytes());
        bytes[14..16].copy_from_slice(&descriptor.next.to_le_bytes());
        memory[offset..offset + Descriptor::SIZE].copy_from_slice(&bytes);
    }

    #[test]
    fn a_chain_walks_to_its_end() {
        let base = 0x1000_u64;
        let mut memory = guest_memory();
        put_descriptor(
            &mut memory,
            0,
            Descriptor {
                address: base + 0x800,
                length: 16,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 1,
            },
        );
        put_descriptor(
            &mut memory,
            Descriptor::SIZE,
            Descriptor {
                address: base + 0x900,
                length: 8,
                flags: DESCRIPTOR_FLAG_WRITE,
                next: 0,
            },
        );
        let chain = descriptor_chain(&memory, base, 0, 4, MAXIMUM_DESCRIPTORS).expect("the chain");
        assert_eq!(chain.len(), 2);
        assert_eq!(chain[1].address, base + 0x900);
    }

    #[test]
    fn a_chain_that_loops_is_refused() {
        let base = 0x1000_u64;
        let mut memory = guest_memory();
        put_descriptor(
            &mut memory,
            0,
            Descriptor {
                address: base + 0x800,
                length: 16,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 0,
            },
        );
        assert_eq!(
            descriptor_chain(&memory, base, 0, 4, MAXIMUM_DESCRIPTORS),
            None
        );
    }

    #[test]
    fn an_indirect_table_is_walked_by_its_own_length() {
        let base = 0x1000_u64;
        let table = 0x1800_u64;
        let mut memory = guest_memory();
        put_descriptor(
            &mut memory,
            0,
            Descriptor {
                address: table,
                length: 2 * Descriptor::SIZE as u32,
                flags: DESCRIPTOR_FLAG_INDIRECT,
                next: 0,
            },
        );
        put_descriptor(
            &mut memory,
            (table - base) as usize,
            Descriptor {
                address: base + 0x100,
                length: 64,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 1,
            },
        );
        put_descriptor(
            &mut memory,
            (table - base) as usize + Descriptor::SIZE,
            Descriptor {
                address: base + 0x300,
                length: 16,
                flags: DESCRIPTOR_FLAG_WRITE,
                next: 0,
            },
        );

        let head = descriptor_at(&memory, base, base).expect("the head");
        let buffers = indirect_chain(&memory, base, head, MAXIMUM_DESCRIPTORS).expect("the table");
        assert_eq!(buffers.len(), 2);
        assert_eq!(buffers[1].address, base + 0x300);

        /* A table shorter than the chain it declares is a broken chain. */
        let mut short = head;
        short.length = Descriptor::SIZE as u32;
        assert_eq!(
            indirect_chain(&memory, base, short, MAXIMUM_DESCRIPTORS),
            None
        );

        /* A length that is not a whole entry count is refused too. */
        let mut odd = head;
        odd.length = Descriptor::SIZE as u32 + 1;
        assert_eq!(
            indirect_chain(&memory, base, odd, MAXIMUM_DESCRIPTORS),
            None
        );

        /* An entry that names a second table is refused rather than followed. */
        put_descriptor(
            &mut memory,
            (table - base) as usize + Descriptor::SIZE,
            Descriptor {
                address: table,
                length: 2 * Descriptor::SIZE as u32,
                flags: DESCRIPTOR_FLAG_INDIRECT,
                next: 0,
            },
        );
        assert_eq!(
            indirect_chain(&memory, base, head, MAXIMUM_DESCRIPTORS),
            None
        );
    }

    #[test]
    fn an_indirect_table_never_follows_a_next_past_its_declared_length() {
        let base = 0x1000_u64;
        let table = base + 0x800;
        let mut memory = guest_memory();

        /* The table's offset of entry `index`, which `indirect_chain` reads. */
        let entry_at = |index: usize| (table - base) as usize + index * Descriptor::SIZE;

        /* A three-entry table whose first entry names entry 5, which holds a
         * valid descriptor outside the declared range. */
        put_descriptor(
            &mut memory,
            entry_at(0),
            Descriptor {
                address: base + 0x100,
                length: 64,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 5,
            },
        );
        put_descriptor(
            &mut memory,
            entry_at(1),
            Descriptor {
                address: base + 0x200,
                length: 32,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 2,
            },
        );
        put_descriptor(
            &mut memory,
            entry_at(2),
            Descriptor {
                address: base + 0x300,
                length: 16,
                flags: DESCRIPTOR_FLAG_WRITE,
                next: 0,
            },
        );
        put_descriptor(
            &mut memory,
            entry_at(5),
            Descriptor {
                address: base + 0x999,
                length: 16,
                flags: DESCRIPTOR_FLAG_WRITE,
                next: 0,
            },
        );

        let three = Descriptor {
            address: table,
            length: 3 * Descriptor::SIZE as u32,
            flags: DESCRIPTOR_FLAG_INDIRECT,
            next: 0,
        };
        assert_eq!(
            indirect_chain(&memory, base, three, MAXIMUM_DESCRIPTORS),
            None
        );

        /* The same table with entry 0 pointing at entry 1 walks its three
         * declared entries, so the refusal above comes from the bound. */
        put_descriptor(
            &mut memory,
            entry_at(0),
            Descriptor {
                address: base + 0x100,
                length: 64,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 1,
            },
        );
        let walked =
            indirect_chain(&memory, base, three, MAXIMUM_DESCRIPTORS).expect("the declared three");
        assert_eq!(walked.len(), 3);
        assert_eq!(walked[2].address, base + 0x300);

        /* A one-entry table whose entry names entry 3 is refused: the bound is
         * checked where the `next` index is taken, so the out-of-range value
         * never reaches a descriptor read. */
        put_descriptor(
            &mut memory,
            entry_at(0),
            Descriptor {
                address: base + 0x100,
                length: 64,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 3,
            },
        );
        let one = Descriptor {
            address: table,
            length: Descriptor::SIZE as u32,
            flags: DESCRIPTOR_FLAG_INDIRECT,
            next: 0,
        };
        assert_eq!(
            indirect_chain(&memory, base, one, MAXIMUM_DESCRIPTORS),
            None
        );
    }

    #[test]
    fn an_indirect_head_resolves_to_the_same_buffers_as_a_direct_chain() {
        let base = 0x1000_u64;
        let mut memory = guest_memory();
        put_descriptor(
            &mut memory,
            0,
            Descriptor {
                address: base + 0x100,
                length: 64,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 1,
            },
        );
        put_descriptor(
            &mut memory,
            Descriptor::SIZE,
            Descriptor {
                address: base + 0x200,
                length: 32,
                flags: DESCRIPTOR_FLAG_WRITE,
                next: 0,
            },
        );
        assert_eq!(
            request_buffers(&memory, base, 0, 4).map(|buffers| buffers.len()),
            Some(2)
        );

        let table = 0x1800_u64;
        put_descriptor(
            &mut memory,
            2 * Descriptor::SIZE,
            Descriptor {
                address: table,
                length: 2 * Descriptor::SIZE as u32,
                flags: DESCRIPTOR_FLAG_INDIRECT,
                next: 0,
            },
        );
        put_descriptor(
            &mut memory,
            (table - base) as usize,
            Descriptor {
                address: base + 0x100,
                length: 64,
                flags: DESCRIPTOR_FLAG_NEXT,
                next: 1,
            },
        );
        put_descriptor(
            &mut memory,
            (table - base) as usize + Descriptor::SIZE,
            Descriptor {
                address: base + 0x200,
                length: 32,
                flags: DESCRIPTOR_FLAG_WRITE,
                next: 0,
            },
        );
        let direct = request_buffers(&memory, base, 0, 4).expect("the direct chain");
        let indirect = request_buffers(&memory, base, 2, 4).expect("the indirect chain");
        assert_eq!(direct, indirect);
    }
}
