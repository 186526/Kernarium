// SPDX-License-Identifier: GPL-2.0-or-later
//! The virtio-blk front end: one device over one or more raw images.
//!
//! The device presents its images back to back in configuration order, so a
//! request addresses one flat extent and the guest reads its own partition
//! table, which the device parses no part of. An image configured read-only
//! refuses a write into its range. A request's I/O and its `fsync` run on the
//! queue's worker thread, and the vCPU thread returns from the exit that
//! queued the request without waiting for either.

use std::io::{Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::thread::{self, JoinHandle, ThreadId};
use std::time::{Duration, Instant};

use hvf_sys::file::{File, RecordedCall};
use vm_memory::{
    Bytes, GuestAddress, GuestMemoryBackend, GuestMemoryMmap, ReadVolatile, VolatileSlice,
    WriteVolatile,
};

use crate::{Error, Result};

/// `VIRTIO_BLK_F_RO`: the device is read-only.
pub const FEATURE_READ_ONLY: u64 = 1 << 5;
/// `VIRTIO_BLK_F_FLUSH`: the guest may ask the device to flush.
pub const FEATURE_FLUSH: u64 = 1 << 9;
/// `VIRTIO_F_VERSION_1`: the modern device layout.
pub const FEATURE_VERSION_1: u64 = 1 << 32;

/// `VIRTIO_BLK_T_IN`: the guest reads into its buffers.
pub const REQUEST_IN: u32 = 0;
/// `VIRTIO_BLK_T_OUT`: the guest writes its buffers to the image.
pub const REQUEST_OUT: u32 = 1;
/// `VIRTIO_BLK_T_FLUSH`.
pub const REQUEST_FLUSH: u32 = 4;
/// `VIRTIO_BLK_T_GET_ID`.
pub const REQUEST_GET_ID: u32 = 8;

/// The sector size a virtio-blk request counts in.
pub const SECTOR_SIZE: u64 = 512;

/// `VIRTIO_BLK_S_OK`.
pub const STATUS_OK: u8 = 0;
/// `VIRTIO_BLK_S_IOERR`.
pub const STATUS_IO_ERROR: u8 = 1;
/// `VIRTIO_BLK_S_UNSUPP`.
pub const STATUS_UNSUPPORTED: u8 = 2;

/// `VRING_DESC_F_NEXT`: the chain continues at `next`.
pub const DESCRIPTOR_NEXT: u16 = 1;
/// `VRING_DESC_F_WRITE`: the device writes the descriptor's buffer.
pub const DESCRIPTOR_WRITE: u16 = 2;

/// The longest serial number a `VIRTIO_BLK_T_GET_ID` request answers.
pub const DEVICE_ID_LENGTH: usize = 20;

/// The virtio device type the transport reports, `VIRTIO_ID_BLOCK`.
pub const DEVICE_ID: u32 = 2;

/// The largest queue size the device serves.
pub const QUEUE_SIZE: u32 = 256;

/// One device's backing image.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Image {
    /// The path the image was configured with.
    pub path: PathBuf,
    /// Whether the guest may write it.
    pub read_only: bool,
}

/// The configuration space a virtio-blk driver reads before it sends a request.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Config {
    /// The device's size in 512-byte sectors, which `virtio_blk_config`
    /// reports first.
    pub capacity: u64,
}

impl Config {
    /// The bytes the configuration space occupies.
    pub const SIZE: usize = 8;

    /// The bytes the guest reads.
    pub fn encode(self) -> [u8; Self::SIZE] {
        self.capacity.to_le_bytes()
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

/// What a request's header word names.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RequestType {
    /// A read of the guest's buffers.
    Read,
    /// A write of the guest's buffers.
    Write,
    /// A flush of the image.
    Flush,
    /// A read of the device's serial number.
    GetId,
    /// A request type this build does not serve.
    Unsupported(u32),
}

impl RequestType {
    /// The type a header word names.
    pub fn of(code: u32) -> Self {
        match code {
            REQUEST_IN => RequestType::Read,
            REQUEST_OUT => RequestType::Write,
            REQUEST_FLUSH => RequestType::Flush,
            REQUEST_GET_ID => RequestType::GetId,
            code => RequestType::Unsupported(code),
        }
    }

    /// The header word the type is encoded as.
    pub fn code(self) -> u32 {
        match self {
            RequestType::Read => REQUEST_IN,
            RequestType::Write => REQUEST_OUT,
            RequestType::Flush => REQUEST_FLUSH,
            RequestType::GetId => REQUEST_GET_ID,
            RequestType::Unsupported(code) => code,
        }
    }
}

/// The 16-byte header every request starts with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RequestHeader {
    /// The request type.
    pub request_type: RequestType,
    /// The sector the request starts at; unused by a flush and an id read.
    pub sector: u64,
}

impl RequestHeader {
    /// The header's size on the wire.
    pub const SIZE: usize = 16;

    /// The header a request's first descriptor carries, or `None` when the
    /// descriptor is shorter than a header.
    pub fn parse(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; Self::SIZE] = bytes.get(..Self::SIZE)?.try_into().ok()?;
        let request_type = u32::from_le_bytes(bytes[0..4].try_into().ok()?);
        let sector = u64::from_le_bytes(bytes[8..16].try_into().ok()?);
        Some(RequestHeader {
            request_type: RequestType::of(request_type),
            sector,
        })
    }

    /// The bytes a request's first descriptor carries.
    pub fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..4].copy_from_slice(&self.request_type.code().to_le_bytes());
        bytes[8..16].copy_from_slice(&self.sector.to_le_bytes());
        bytes
    }

    /// The image offset the request starts at.
    pub fn offset(&self) -> u64 {
        self.sector.saturating_mul(SECTOR_SIZE)
    }
}

/// One entry of the split queue's descriptor table.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Descriptor {
    /// The guest physical address of the buffer.
    pub address: u64,
    /// The buffer's length.
    pub length: u32,
    /// `VRING_DESC_F_*`.
    pub flags: u16,
    /// The next descriptor when [`DESCRIPTOR_NEXT`] is set.
    pub next: u16,
}

impl Descriptor {
    /// The entry's size in the table.
    pub const SIZE: usize = 16;

    /// The entry `bytes` carries, or `None` when they are too short.
    pub fn parse(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; Self::SIZE] = bytes.get(..Self::SIZE)?.try_into().ok()?;
        Some(Descriptor {
            address: u64::from_le_bytes(bytes[0..8].try_into().ok()?),
            length: u32::from_le_bytes(bytes[8..12].try_into().ok()?),
            flags: u16::from_le_bytes(bytes[12..14].try_into().ok()?),
            next: u16::from_le_bytes(bytes[14..16].try_into().ok()?),
        })
    }

    /// The entry's bytes in the table.
    pub fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..8].copy_from_slice(&self.address.to_le_bytes());
        bytes[8..12].copy_from_slice(&self.length.to_le_bytes());
        bytes[12..14].copy_from_slice(&self.flags.to_le_bytes());
        bytes[14..16].copy_from_slice(&self.next.to_le_bytes());
        bytes
    }
}

/// One split queue's ring addresses, as the driver negotiated them. Both front
/// ends address the same split-ring layout.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct QueueLayout {
    /// The guest physical address of the descriptor table.
    pub descriptor: u64,
    /// The guest physical address of the driver area, the available ring.
    pub driver: u64,
    /// The guest physical address of the device area, the used ring.
    pub device: u64,
    /// The queue size the driver negotiated.
    pub size: u16,
}

impl QueueLayout {
    pub(crate) fn available_index(self) -> u64 {
        self.driver + 2
    }

    pub(crate) fn available_ring(self) -> u64 {
        self.driver + 4
    }

    pub(crate) fn used_index(self) -> u64 {
        self.device + 2
    }

    pub(crate) fn used_ring(self) -> u64 {
        self.device + 4
    }

    pub(crate) fn descriptor_address(self, index: u16) -> u64 {
        self.descriptor + u64::from(index) * Descriptor::SIZE as u64
    }
}

/// The feature bits the device offers for its images.
pub fn features(images: &[Image]) -> u64 {
    let mut features = FEATURE_FLUSH | FEATURE_VERSION_1;
    if images.iter().all(|image| image.read_only) {
        features |= FEATURE_READ_ONLY;
    }
    features
}

/// One request the queue served, as its used-ring entry reports it.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Served {
    /// The chain's head descriptor.
    pub head: u16,
    /// The bytes the used-ring entry counts, the status byte included.
    pub written: u32,
    /// The status byte the chain's last buffer carries.
    pub status: u8,
}

impl Served {
    /// The used-ring entry this completion publishes.
    pub fn used(&self) -> Used {
        Used {
            head: self.head,
            written: self.written,
        }
    }
}

/// One used-ring entry: the chain's head and the bytes the device wrote.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Used {
    /// The chain's head descriptor.
    pub head: u16,
    /// The bytes the entry counts.
    pub written: u32,
}

/// What a queue's worker calls once it has published a readiness's used-ring
/// entries.
pub type CompletionHook = Arc<dyn Fn() + Send + Sync>;

/// What the worker reported for one readiness.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Completion {
    /// The thread that served the readiness, which is never the vCPU's.
    pub thread: ThreadId,
    /// The requests the readiness served, in ring order.
    pub served: Vec<Served>,
    /// Whether the image was flushed.
    pub flushed: bool,
}

/// One image opened for serving, with the span it occupies in the device's
/// address space.
#[derive(Debug)]
struct Backing {
    file: File,
    /// The `fcntl` calls the wrapper recorded while opening it.
    calls: Vec<RecordedCall>,
    read_only: bool,
    /// The first byte of this image in the device's flat extent.
    start: u64,
    /// The bytes this image contributes.
    length: u64,
}

impl Backing {
    fn open(image: &Image) -> Result<Self> {
        let opened = if image.read_only {
            File::open_read_only(&image.path)
        } else {
            File::open_read_write(&image.path)
        };
        let file = opened.map_err(|error| guest(&format!("{}: {error}", image.path.display())))?;
        let length = file
            .as_file()
            .metadata()
            .map_err(|error| guest(&format!("{}: {error}", image.path.display())))?
            .len();
        Ok(Backing {
            calls: file.recorded_calls().to_vec(),
            file,
            read_only: image.read_only,
            start: 0,
            length,
        })
    }

    /// The image's last byte in the device's flat extent.
    fn end(&self) -> u64 {
        self.start + self.length
    }

    /// Fills `slice` from the device offset `offset`.
    fn read_into(&mut self, offset: u64, slice: &mut VolatileSlice<'_>) -> Result<()> {
        let length = u64::try_from(slice.len()).map_err(|_| guest("the buffer is too long"))?;
        if offset < self.start || offset.saturating_add(length) > self.end() {
            return Err(guest("the read crosses the image's end"));
        }
        let file = self.file.as_file_mut();
        file.seek(SeekFrom::Start(offset - self.start))?;
        file.read_exact_volatile(slice).map_err(volatile_error)
    }

    /// Writes `slice` at the device offset `offset`.
    fn write_from(&mut self, offset: u64, slice: &VolatileSlice<'_>) -> Result<()> {
        if self.read_only {
            return Err(guest("the image is configured read-only"));
        }
        let length = u64::try_from(slice.len()).map_err(|_| guest("the buffer is too long"))?;
        if offset < self.start || offset.saturating_add(length) > self.end() {
            return Err(guest("the write crosses the image's end"));
        }
        let file = self.file.as_file_mut();
        file.seek(SeekFrom::Start(offset - self.start))?;
        file.write_all_volatile(slice).map_err(volatile_error)
    }

    /// Flushes the image to the medium.
    fn flush(&mut self) -> Result<()> {
        Ok(self.file.as_file().sync_all()?)
    }
}

/// A device's images, presented as one flat extent in configuration order.
#[derive(Debug)]
struct BackingSet {
    images: Vec<Backing>,
    /// The bytes every image contributes together.
    length: u64,
}

impl BackingSet {
    fn open(images: &[Image]) -> Result<Self> {
        if images.is_empty() {
            return Err(guest("the device has no image"));
        }
        let mut opened = Vec::with_capacity(images.len());
        let mut start = 0_u64;
        for image in images {
            let mut backing = Backing::open(image)?;
            backing.start = start;
            start = start
                .checked_add(backing.length)
                .ok_or_else(|| guest("the images are longer than the address space"))?;
            opened.push(backing);
        }
        Ok(BackingSet {
            images: opened,
            length: start,
        })
    }

    /// The device's size in 512-byte sectors.
    fn capacity(&self) -> u64 {
        self.length / SECTOR_SIZE
    }

    /// The images the byte range `offset` for `length` bytes reaches, in order,
    /// with the device offset and the count each of them covers.
    fn parts(&self, offset: u64, length: usize) -> Result<Vec<(usize, u64, usize)>> {
        let end = offset
            .checked_add(u64::try_from(length).map_err(|_| guest("the buffer is too long"))?)
            .ok_or_else(|| guest("the request is past the last image"))?;
        if end > self.length {
            return Err(guest("the request is past the last image"));
        }
        let mut parts = Vec::new();
        let mut cursor = offset;
        while cursor < end {
            let index = self
                .images
                .iter()
                .position(|image| cursor >= image.start && cursor < image.end())
                .ok_or_else(|| guest("the request is past the last image"))?;
            let count = usize::try_from((self.images[index].end() - cursor).min(end - cursor))
                .map_err(|_| guest("the buffer is too long"))?;
            parts.push((index, cursor, count));
            cursor += u64::try_from(count).unwrap_or(0);
        }
        Ok(parts)
    }

    /// Reads `slice` from `offset`, in every image the read reaches.
    fn read_into(&mut self, offset: u64, slice: &mut VolatileSlice<'_>) -> Result<()> {
        let parts = self.parts(offset, slice.len())?;
        let mut position = 0_usize;
        for (index, at, count) in parts {
            let mut part = slice
                .subslice(position, count)
                .map_err(|error| guest(&format!("the read: {error}")))?;
            self.images[index].read_into(at, &mut part)?;
            position += count;
        }
        Ok(())
    }

    /// Writes `slice` at `offset`, in every image the write reaches.
    fn write_from(&mut self, offset: u64, slice: &VolatileSlice<'_>) -> Result<()> {
        let parts = self.parts(offset, slice.len())?;
        let mut position = 0_usize;
        for (index, at, count) in parts {
            let part = slice
                .subslice(position, count)
                .map_err(|error| guest(&format!("the write: {error}")))?;
            self.images[index].write_from(at, &part)?;
            position += count;
        }
        Ok(())
    }

    /// Flushes every image to the medium.
    fn flush(&mut self) -> Result<()> {
        for image in &mut self.images {
            image.flush()?;
        }
        Ok(())
    }
}

/// What one readiness did.
#[derive(Debug)]
struct ServedJob {
    served: Vec<Served>,
    flushed: bool,
}

/// One chain's outcome.
#[derive(Debug)]
struct ChainEntry {
    served: Served,
    flushed: bool,
}

/// What a served request wrote into the guest's buffers.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
struct Answer {
    written: u32,
    flushed: bool,
}

impl Answer {
    fn writing(written: u32) -> Self {
        Answer {
            written,
            flushed: false,
        }
    }
}

/// The ways a request fails, each with the status it reports.
#[derive(Clone, Copy, Debug)]
enum Failure {
    /// The descriptor chain does not describe a request the device serves.
    Guest,
    /// The image, the ring or the host refused the operation.
    Io,
    /// The request type is not served.
    Unsupported,
}

impl From<Error> for Failure {
    fn from(_: Error) -> Self {
        Failure::Io
    }
}

/// Serves every chain the available ring published since the last readiness,
/// then advances the used ring once.
///
/// A chain the device cannot parse is completed with a failure status rather
/// than ending the batch, so a malformed chain never costs the chains queued
/// beside it. Only a fault in the ring itself ends the job, and then
/// `last` is left where the batch began.
///
/// A readiness whose available index advanced further than the queue has
/// slots is refused before any chain is served, because the ring only holds
/// that many heads and a guest could otherwise make one readiness serve up to
/// 65 535 requests from them. The refusal is a job-level error: no used entry
/// is published, the worker reports an empty completion, and `last` stays
/// where the batch began.
fn serve_job(
    backing: &mut BackingSet,
    serial: &[u8],
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    last: &mut u16,
) -> Result<ServedJob> {
    if layout.size == 0 {
        return Err(guest("the queue has no descriptors"));
    }
    let published = load_u16(memory, layout.available_index(), Ordering::Acquire)?;
    let batch_start = *last;
    if published.wrapping_sub(*last) > layout.size {
        return Err(guest("the available ring advanced beyond the queue size"));
    }
    let mut served = Vec::new();
    let mut flushed = false;
    while *last != published {
        let address = layout.available_ring() + u64::from(*last % layout.size) * 2;
        let head = match load_u16(memory, address, Ordering::Acquire) {
            Ok(head) => head,
            Err(error) => {
                *last = batch_start;
                return Err(error);
            }
        };
        let entry = serve_chain(backing, serial, memory, layout, head);
        flushed |= entry.flushed;
        served.push(entry.served);
        *last = last.wrapping_add(1);
    }
    let entries: Vec<Used> = served.iter().map(Served::used).collect();
    if let Err(error) = publish_used(memory, layout, &entries) {
        *last = batch_start;
        return Err(error);
    }
    Ok(ServedJob { served, flushed })
}

/// Serves one descriptor chain.
///
/// The result is always a completion: a chain whose descriptors cannot be
/// parsed, whose buffers lie outside guest memory, or whose status buffer is
/// unwritable is answered with the failure status its placement allows. Only
/// a chain that leaves no status buffer at all reports the failure without a
/// status byte, and still gets its used-ring entry.
fn serve_chain(
    backing: &mut BackingSet,
    serial: &[u8],
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    head: u16,
) -> ChainEntry {
    let (header, data, status) = match prepare(memory, layout, head) {
        Ok(prepared) => prepared,
        Err(error) => {
            log::warn!("virtio-blk: {error}");
            return unpreparable(memory, layout, head);
        }
    };
    let answer = answer(backing, serial, memory, header, &data);
    let (written, status_byte, flushed) = match answer {
        Ok(answer) => (answer.written, STATUS_OK, answer.flushed),
        Err(Failure::Unsupported) => (0, STATUS_UNSUPPORTED, false),
        Err(Failure::Io | Failure::Guest) => (0, STATUS_IO_ERROR, false),
    };
    status.copy_from(&[status_byte]);
    ChainEntry {
        served: Served {
            head,
            written: written.saturating_add(1),
            status: status_byte,
        },
        flushed,
    }
}

/// The chain's request header, its data descriptors, and the buffer its status
/// byte goes in, or the fault that leaves it without one.
///
/// The status buffer must be device-writable: a device must not write a buffer
/// the driver posted as device-readable.
fn prepare(
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    head: u16,
) -> Result<(RequestHeader, Vec<Descriptor>, VolatileSlice<'_>)> {
    let descriptors = chain(memory, layout, head)?;
    if descriptors.len() < 2 {
        return Err(guest("the chain carries no status buffer"));
    }
    let header = header_of(memory, descriptors[0])?;
    let status = writable_buffer(
        memory,
        descriptors.last().expect("at least two descriptors"),
    )?;
    let data = descriptors[1..descriptors.len() - 1].to_vec();
    Ok((header, data, status))
}

/// The completion a chain that describes no request still gets: its status
/// byte carries a failure, or nothing does when the chain names no buffer that
/// could hold one.
fn unpreparable(memory: &GuestMemoryMmap<()>, layout: QueueLayout, head: u16) -> ChainEntry {
    let status_byte = STATUS_IO_ERROR;
    if let Some(status) = status_buffer(memory, layout, head) {
        status.copy_from(&[status_byte]);
    }
    ChainEntry {
        served: Served {
            head,
            written: 0,
            status: status_byte,
        },
        flushed: false,
    }
}

/// The buffer the chain's last descriptor names, when it is device-writable
/// and inside guest memory. A status byte never goes into a device-readable
/// buffer.
fn status_buffer(
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    head: u16,
) -> Option<VolatileSlice<'_>> {
    let descriptors = chain(memory, layout, head).ok()?;
    let last = descriptors.last()?;
    writable_buffer(memory, last).ok()
}

/// Answers one request in the chain's data descriptors.
fn answer(
    backing: &mut BackingSet,
    serial: &[u8],
    memory: &GuestMemoryMmap<()>,
    header: RequestHeader,
    data: &[Descriptor],
) -> std::result::Result<Answer, Failure> {
    match header.request_type {
        RequestType::Read => read_image(backing, memory, data, header.offset()),
        RequestType::Write => write_image(backing, memory, data, header.offset()),
        RequestType::Flush => flush_image(backing),
        RequestType::GetId => device_id(serial, memory, data),
        RequestType::Unsupported(code) => {
            log::warn!("virtio-blk: request type {code} is not served");
            Err(Failure::Unsupported)
        }
    }
}

fn read_image(
    backing: &mut BackingSet,
    memory: &GuestMemoryMmap<()>,
    data: &[Descriptor],
    mut offset: u64,
) -> std::result::Result<Answer, Failure> {
    let mut written = 0_u32;
    for descriptor in data {
        let mut slice = writable_buffer(memory, descriptor).map_err(|_| Failure::Guest)?;
        let length = u32::try_from(slice.len()).map_err(|_| Failure::Guest)?;
        backing
            .read_into(offset, &mut slice)
            .map_err(Failure::from)?;
        written = written.saturating_add(length);
        offset = offset.saturating_add(u64::from(length));
    }
    Ok(Answer::writing(written))
}

fn write_image(
    backing: &mut BackingSet,
    memory: &GuestMemoryMmap<()>,
    data: &[Descriptor],
    mut offset: u64,
) -> std::result::Result<Answer, Failure> {
    for descriptor in data {
        if descriptor.flags & DESCRIPTOR_WRITE != 0 {
            return Err(Failure::Guest);
        }
        let slice = buffer(memory, descriptor).map_err(|_| Failure::Guest)?;
        let length = u32::try_from(slice.len()).map_err(|_| Failure::Guest)?;
        backing.write_from(offset, &slice).map_err(Failure::from)?;
        offset = offset.saturating_add(u64::from(length));
    }
    Ok(Answer::writing(0))
}

fn flush_image(backing: &mut BackingSet) -> std::result::Result<Answer, Failure> {
    backing.flush().map_err(Failure::from)?;
    Ok(Answer {
        written: 0,
        flushed: true,
    })
}

fn device_id(
    serial: &[u8],
    memory: &GuestMemoryMmap<()>,
    data: &[Descriptor],
) -> std::result::Result<Answer, Failure> {
    let mut written = 0_usize;
    for descriptor in data {
        let slice = writable_buffer(memory, descriptor).map_err(|_| Failure::Guest)?;
        let start = written.min(serial.len());
        let end = (start + slice.len()).min(serial.len());
        slice.copy_from(&serial[start..end]);
        written = written.saturating_add(slice.len());
    }
    Ok(Answer::writing(
        u32::try_from(written).map_err(|_| Failure::Guest)?,
    ))
}

fn guest(what: &str) -> Error {
    Error::InvalidConfiguration(what.to_string())
}

/// The chain's descriptors, from `head` along each `next` link.
pub(crate) fn chain(
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    head: u16,
) -> Result<Vec<Descriptor>> {
    let mut descriptors = Vec::new();
    let mut index = head;
    loop {
        if descriptors.len() >= usize::from(layout.size) {
            return Err(guest("the descriptor chain loops"));
        }
        let mut bytes = [0_u8; Descriptor::SIZE];
        read_bytes(memory, layout.descriptor_address(index), &mut bytes)?;
        let descriptor =
            Descriptor::parse(&bytes).ok_or_else(|| guest("the descriptor table is short"))?;
        descriptors.push(descriptor);
        if descriptor.flags & DESCRIPTOR_NEXT == 0 {
            return Ok(descriptors);
        }
        index = descriptor.next;
    }
}

/// The request header the chain's first descriptor carries.
fn header_of(memory: &GuestMemoryMmap<()>, descriptor: Descriptor) -> Result<RequestHeader> {
    if usize::try_from(descriptor.length).unwrap_or(0) < RequestHeader::SIZE {
        return Err(guest(
            "the chain's first buffer is shorter than a request header",
        ));
    }
    let mut bytes = [0_u8; RequestHeader::SIZE];
    read_bytes(memory, descriptor.address, &mut bytes)?;
    RequestHeader::parse(&bytes).ok_or_else(|| guest("the request header is short"))
}

/// The guest buffer one descriptor names.
fn buffer<'a>(
    memory: &'a GuestMemoryMmap<()>,
    descriptor: &Descriptor,
) -> Result<VolatileSlice<'a>> {
    let length = usize::try_from(descriptor.length)
        .map_err(|_| guest("the descriptor's buffer is too long"))?;
    memory
        .get_slice(GuestAddress(descriptor.address), length)
        .map_err(|error| guest(&format!("the buffer: {error}")))
}

/// The guest buffer one descriptor names, when the descriptor marks it
/// device-writable. A device must not write a buffer the driver posted as
/// device-readable.
fn writable_buffer<'a>(
    memory: &'a GuestMemoryMmap<()>,
    descriptor: &Descriptor,
) -> Result<VolatileSlice<'a>> {
    if descriptor.flags & DESCRIPTOR_WRITE == 0 {
        return Err(guest("the descriptor is not device-writable"));
    }
    buffer(memory, descriptor)
}

/// Appends the entries to the used ring and advances its index once.
///
/// The entries are plain stores, so the index is published with a release
/// store: the guest driver reads that index to learn a slot is valid, and the
/// release keeps its slot writes ahead of it.
pub(crate) fn publish_used(
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    entries: &[Used],
) -> Result<()> {
    if entries.is_empty() {
        return Ok(());
    }
    if layout.size == 0 {
        return Err(guest("the queue has no descriptors"));
    }
    let mut used = load_u16(memory, layout.used_index(), Ordering::Acquire)?;
    for entry in entries {
        let address = layout.used_ring() + u64::from(used % layout.size) * 8;
        let mut slot = [0_u8; 8];
        slot[0..4].copy_from_slice(&u32::from(entry.head).to_le_bytes());
        slot[4..8].copy_from_slice(&entry.written.to_le_bytes());
        write_bytes(memory, address, &slot)?;
        used = used.wrapping_add(1);
    }
    store_u16(memory, layout.used_index(), used, Ordering::Release)
}

/// A 16-bit ring field the guest has published, read so the guest's writes
/// ahead of it are visible.
pub(crate) fn load_u16(memory: &GuestMemoryMmap<()>, address: u64, order: Ordering) -> Result<u16> {
    memory
        .load::<u16>(GuestAddress(address), order)
        .map_err(|error| guest(&format!("the ring: {error}")))
}

/// A 16-bit ring field the device publishes, stored with `order`.
pub(crate) fn store_u16(
    memory: &GuestMemoryMmap<()>,
    address: u64,
    value: u16,
    order: Ordering,
) -> Result<()> {
    memory
        .store::<u16>(value, GuestAddress(address), order)
        .map_err(|error| guest(&format!("the ring: {error}")))
}

pub(crate) fn read_bytes(
    memory: &GuestMemoryMmap<()>,
    address: u64,
    bytes: &mut [u8],
) -> Result<()> {
    let slice = memory
        .get_slice(GuestAddress(address), bytes.len())
        .map_err(|error| guest(&format!("the ring: {error}")))?;
    slice.copy_to(bytes);
    Ok(())
}

pub(crate) fn write_bytes(memory: &GuestMemoryMmap<()>, address: u64, bytes: &[u8]) -> Result<()> {
    let slice = memory
        .get_slice(GuestAddress(address), bytes.len())
        .map_err(|error| guest(&format!("the ring: {error}")))?;
    slice.copy_from(bytes);
    Ok(())
}

fn volatile_error(error: vm_memory::VolatileMemoryError) -> Error {
    match error {
        vm_memory::VolatileMemoryError::IOError(error) => Error::Io(error),
        other => guest(&format!("the image: {other}")),
    }
}

/// The serial number a device reports for its image.
fn serial_of(path: &Path) -> Vec<u8> {
    path.file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default()
        .into_bytes()
        .into_iter()
        .take(DEVICE_ID_LENGTH)
        .collect()
}

/// One virtio-blk device: one queue over the images it was configured with.
#[derive(Debug)]
pub struct BlockDevice {
    images: Vec<Image>,
    serial: Vec<u8>,
    config: Config,
    recorded: Vec<Vec<RecordedCall>>,
    backing: Option<BackingSet>,
    queue: Option<BlockQueue>,
}

impl BlockDevice {
    /// A device over the configured images, each opened with `F_NOCACHE`.
    ///
    /// The images keep their configuration order. A guest that negotiated
    /// [`FEATURE_READ_ONLY`] may read all of them; every other guest may write
    /// the writable ones. The device only advertises that bit when no image is
    /// writable, because the bit describes the device and a mixed device that
    /// set it would tell the guest to refuse its own writable image.
    pub fn new(images: Vec<Image>) -> Result<Self> {
        let backing = BackingSet::open(&images)?;
        let config = Config {
            capacity: backing.capacity(),
        };
        let recorded = backing
            .images
            .iter()
            .map(|image| image.calls.clone())
            .collect();
        let serial = images
            .first()
            .map(|image| serial_of(&image.path))
            .unwrap_or_default();
        Ok(BlockDevice {
            images,
            serial,
            config,
            recorded,
            backing: Some(backing),
            queue: None,
        })
    }

    /// The images this device serves, in configuration order.
    pub fn images(&self) -> &[Image] {
        &self.images
    }

    /// The configuration space the guest reads, which carries the device's
    /// capacity in 512-byte sectors.
    pub fn config(&self) -> Config {
        self.config
    }

    /// The feature bits this device offers.
    pub fn features(&self) -> u64 {
        features(&self.images)
    }

    /// The `fcntl` calls the wrapper issued for each image, oldest first, one
    /// slice per image in configuration order. The worker keeps its own copy
    /// once the queue starts, so this stays readable.
    pub fn recorded_calls(&self) -> &[Vec<RecordedCall>] {
        &self.recorded
    }

    /// Starts the queue's worker, which takes the images over, and answers the
    /// queue's handle. The worker serves the readinesses the vCPU thread posts,
    /// calls `hook` once it has published each readiness's used-ring entries,
    /// and leaves the ring addresses fixed at `layout`.
    ///
    /// The second call answers the queue the first one started, so a driver
    /// that notifies again reaches the worker it already woke; the hook the
    /// second call names is not installed. A driver therefore gets one
    /// interrupted queue per device: after `set_status(0)` clears the
    /// transport, a renegotiation at other rings still reaches the worker at
    /// the rings the first notification named.
    pub fn start_queue(
        &mut self,
        layout: QueueLayout,
        hook: Option<CompletionHook>,
    ) -> Result<&BlockQueue> {
        if self.queue.is_none() {
            let backing = self
                .backing
                .take()
                .ok_or_else(|| guest("the queue's worker already owns the images"))?;
            self.queue = Some(BlockQueue::start(
                backing,
                self.serial.clone(),
                layout,
                hook,
            )?);
        }
        Ok(self.queue.as_ref().expect("a queue that is present"))
    }

    /// The queue's handle, once [`BlockDevice::start_queue`] has run.
    pub fn queue(&self) -> Option<&BlockQueue> {
        self.queue.as_ref()
    }
}

/// The queue's worker thread: it owns the images and serves one readiness per
/// job the vCPU thread posts.
#[derive(Debug)]
pub struct BlockQueue {
    jobs: mpsc::Sender<GuestMemoryMmap<()>>,
    completions: mpsc::Receiver<Completion>,
    worker: Option<JoinHandle<()>>,
    thread: ThreadId,
    flushes: Arc<AtomicUsize>,
}

impl BlockQueue {
    fn start(
        backing: BackingSet,
        serial: Vec<u8>,
        layout: QueueLayout,
        hook: Option<CompletionHook>,
    ) -> Result<Self> {
        let (job_sender, job_receiver) = mpsc::channel::<GuestMemoryMmap<()>>();
        // The worker never waits on a report being read: the run loop drains
        // the reports, and a report no one reads yet costs memory instead of
        // stopping the queue.
        let (completion_sender, completion_receiver) = mpsc::channel::<Completion>();
        let (thread_sender, thread_receiver) = mpsc::channel::<ThreadId>();
        let flushes = Arc::new(AtomicUsize::new(0));
        let worker_flushes = Arc::clone(&flushes);
        let worker = thread::Builder::new()
            .name("virtio-blk".to_string())
            .spawn(move || {
                let thread = thread::current();
                let mut backing = backing;
                let mut last = 0_u16;
                let _ = thread_sender.send(thread.id());
                while let Ok(memory) = job_receiver.recv() {
                    let completion =
                        match serve_job(&mut backing, &serial, &memory, layout, &mut last) {
                            Ok(served) => {
                                if served.flushed {
                                    worker_flushes.fetch_add(1, Ordering::SeqCst);
                                }
                                Completion {
                                    thread: thread.id(),
                                    served: served.served,
                                    flushed: served.flushed,
                                }
                            }
                            Err(error) => {
                                log::warn!("virtio-blk: {error}");
                                Completion {
                                    thread: thread.id(),
                                    served: Vec::new(),
                                    flushed: false,
                                }
                            }
                        };
                    if completion_sender.send(completion).is_err() {
                        break;
                    }
                    if let Some(hook) = hook.as_ref() {
                        hook();
                    }
                }
            })?;
        let thread = thread_receiver
            .recv()
            .map_err(|_| guest("the block worker did not start"))?;
        Ok(BlockQueue {
            jobs: job_sender,
            completions: completion_receiver,
            worker: Some(worker),
            thread,
            flushes,
        })
    }

    /// The worker thread's id.
    pub fn thread(&self) -> ThreadId {
        self.thread
    }

    /// How many readinesses the worker flushed.
    pub fn flush_count(&self) -> usize {
        self.flushes.load(Ordering::SeqCst)
    }

    /// Posts one readiness. The vCPU thread returns here, before the job's I/O
    /// or its `fsync` has run.
    pub fn kick(&self, memory: GuestMemoryMmap<()>) -> Result<()> {
        self.jobs
            .send(memory)
            .map_err(|_| guest("the block worker is gone"))
    }

    /// How many reports the worker has published since the last call, without
    /// blocking.
    ///
    /// A report follows the used-ring entries it describes into guest memory,
    /// so a caller that learns a report is waiting may raise the device's line.
    pub fn drain_completions(&self) -> usize {
        let mut drained = 0;
        while self.completions.try_recv().is_ok() {
            drained += 1;
        }
        drained
    }

    /// Blocks until the worker has reported `count` completions, or `timeout`
    /// passes.
    pub fn wait_for(&self, count: usize, timeout: Duration) -> Result<Vec<Completion>> {
        let deadline = Instant::now() + timeout;
        let mut completions = Vec::with_capacity(count);
        for _ in 0..count {
            let remaining = deadline.saturating_duration_since(Instant::now());
            completions.push(
                self.completions
                    .recv_timeout(remaining)
                    .map_err(|_| guest("the block worker did not report in time"))?,
            );
        }
        Ok(completions)
    }
}

impl Drop for BlockQueue {
    fn drop(&mut self) {
        let (sender, _) = mpsc::channel();
        let _ = std::mem::replace(&mut self.jobs, sender);
        // Dropping this side makes the worker's report fail, which ends the
        // worker even when its job channel still looks open.
        let (_sender, completions) = mpsc::channel();
        let _ = std::mem::replace(&mut self.completions, completions);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Condvar, Mutex, PoisonError};

    use hvf_sys::mem::GuestRam;

    use crate::assembly::BlockPlan;
    use crate::machine::{BlockImage, DEVICE_WINDOW_BASE, GUEST_RAM_BASE, Machine, MachineConfig};
    use crate::virtio_mmio::{CONFIG_OFFSET, Devices, INTERRUPT_USED_RING, STATUS_DRIVER_OK};

    fn image(path: &str, read_only: bool) -> Image {
        Image {
            path: PathBuf::from(path),
            read_only,
        }
    }

    #[test]
    fn a_request_header_round_trips_through_its_wire_bytes() {
        let header = RequestHeader {
            request_type: RequestType::Write,
            sector: 0x0102_0304,
        };
        assert_eq!(RequestHeader::parse(&header.encode()), Some(header));
        assert_eq!(header.offset(), 0x0102_0304 * SECTOR_SIZE);
        assert_eq!(header.encode()[4..8], [0, 0, 0, 0]);
    }

    #[test]
    fn a_short_descriptor_carries_no_header() {
        assert_eq!(RequestHeader::parse(&[0; 8]), None);
    }

    #[test]
    fn a_descriptor_round_trips_through_its_table_entry() {
        let descriptor = Descriptor {
            address: 0x4000,
            length: 512,
            flags: DESCRIPTOR_NEXT,
            next: 3,
        };
        assert_eq!(Descriptor::parse(&descriptor.encode()), Some(descriptor));
        assert_eq!(Descriptor::parse(&descriptor.encode()[..15]), None);
    }

    #[test]
    fn an_unknown_request_type_keeps_its_code() {
        assert_eq!(RequestType::of(9), RequestType::Unsupported(9));
        assert_eq!(RequestType::Unsupported(9).code(), 9);
    }

    #[test]
    fn the_read_only_feature_follows_the_image_set() {
        assert_eq!(
            features(&[image("a", true)]),
            FEATURE_FLUSH | FEATURE_VERSION_1 | FEATURE_READ_ONLY
        );
        assert_eq!(
            features(&[image("a", true), image("b", false)]),
            FEATURE_FLUSH | FEATURE_VERSION_1
        );
    }

    #[test]
    fn a_serial_number_is_the_image_name_up_to_the_id_length() {
        assert_eq!(serial_of(Path::new("/images/root.img")), b"root.img");
        assert_eq!(
            serial_of(Path::new(&"n".repeat(64))).len(),
            DEVICE_ID_LENGTH
        );
    }

    /// Guest memory holding the test's ring and buffers.
    fn guest_memory() -> GuestMemoryMmap<()> {
        GuestMemoryMmap::from_ranges(&[(GuestAddress(0), 4 << 20)]).expect("guest memory")
    }

    fn layout() -> QueueLayout {
        QueueLayout {
            descriptor: 0x1_0000,
            driver: 0x2_0000,
            device: 0x3_0000,
            size: 8,
        }
    }

    fn write_guest(memory: &GuestMemoryMmap<()>, address: u64, bytes: &[u8]) {
        memory
            .get_slice(GuestAddress(address), bytes.len())
            .expect("a guest buffer")
            .copy_from(bytes);
    }

    fn read_guest(memory: &GuestMemoryMmap<()>, address: u64, length: usize) -> Vec<u8> {
        let mut bytes = vec![0_u8; length];
        memory
            .get_slice(GuestAddress(address), length)
            .expect("a guest buffer")
            .copy_to(&mut bytes);
        bytes
    }

    /// One chain's header, data buffer and status byte, with its descriptors at
    /// `descriptor_base` of the table. `status_at` may be moved outside guest
    /// memory to model a chain the device cannot complete.
    fn place_chain(
        memory: &GuestMemoryMmap<()>,
        header: RequestHeader,
        data_length: u32,
        device_writes_data: bool,
        descriptor_base: u16,
        buffer_base: u64,
        status_at: u64,
    ) -> (u64, u64) {
        place_chain_with_status_flags(
            memory,
            header,
            data_length,
            device_writes_data,
            descriptor_base,
            buffer_base,
            status_at,
            DESCRIPTOR_WRITE,
        )
    }

    /// The same chain with `status_flags` on its status descriptor, so a test
    /// can post a status buffer the device must not write.
    #[allow(clippy::too_many_arguments)]
    fn place_chain_with_status_flags(
        memory: &GuestMemoryMmap<()>,
        header: RequestHeader,
        data_length: u32,
        device_writes_data: bool,
        descriptor_base: u16,
        buffer_base: u64,
        status_at: u64,
        status_flags: u16,
    ) -> (u64, u64) {
        let layout = layout();
        let header_at = buffer_base;
        let data_at = header_at + 0x1000;
        write_guest(memory, header_at, &header.encode());
        let chain = [
            Descriptor {
                address: header_at,
                length: RequestHeader::SIZE as u32,
                flags: DESCRIPTOR_NEXT,
                next: descriptor_base + 1,
            },
            Descriptor {
                address: data_at,
                length: data_length,
                flags: if device_writes_data {
                    DESCRIPTOR_NEXT | DESCRIPTOR_WRITE
                } else {
                    DESCRIPTOR_NEXT
                },
                next: descriptor_base + 2,
            },
            Descriptor {
                address: status_at,
                length: 1,
                flags: status_flags,
                next: 0,
            },
        ];
        for (position, descriptor) in chain.iter().enumerate() {
            write_guest(
                memory,
                layout.descriptor
                    + u64::from(descriptor_base + position as u16) * Descriptor::SIZE as u64,
                &descriptor.encode(),
            );
        }
        (data_at, status_at)
    }

    /// Appends the chains whose head descriptors `heads` names, in order.
    fn publish_heads(memory: &GuestMemoryMmap<()>, heads: &[u16]) {
        let layout = layout();
        let mut index = [0_u8; 2];
        memory
            .get_slice(GuestAddress(layout.driver + 2), 2)
            .expect("the available index")
            .copy_to(&mut index);
        let first = u16::from_le_bytes(index);
        for (position, head) in heads.iter().enumerate() {
            let slot = u64::from(first.wrapping_add(position as u16) % layout.size);
            write_guest(memory, layout.driver + 4 + slot * 2, &head.to_le_bytes());
        }
        let published = first.wrapping_add(heads.len() as u16);
        write_guest(memory, layout.driver + 2, &published.to_le_bytes());
    }

    /// One chain at the table's start, published alone.
    fn publish_request(
        memory: &GuestMemoryMmap<()>,
        header: RequestHeader,
        data_length: u32,
        device_writes_data: bool,
    ) -> (u64, u64) {
        let placed = place_chain(
            memory,
            header,
            data_length,
            device_writes_data,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );
        publish_heads(memory, &[0]);
        placed
    }

    /// One chain's status byte, `0x2000` past its header buffer.
    fn status_of(buffer_base: u64) -> u64 {
        buffer_base + 0x2000
    }

    /// The used ring's index and the entries below it.
    fn used_entries(memory: &GuestMemoryMmap<()>) -> Vec<(u16, u32)> {
        used_entries_at(memory, layout())
    }

    /// The same, for a queue negotiated at `layout`.
    fn used_entries_at(memory: &GuestMemoryMmap<()>, layout: QueueLayout) -> Vec<(u16, u32)> {
        let index = read_guest(memory, layout.device + 2, 2);
        let index = u16::from_le_bytes([index[0], index[1]]);
        (0..index)
            .map(|slot| {
                let address = layout.device + 4 + u64::from(slot % layout.size) * 8;
                let bytes = read_guest(memory, address, 8);
                (
                    u16::from_le_bytes([bytes[0], bytes[1]]),
                    u32::from_le_bytes(bytes[4..8].try_into().unwrap()),
                )
            })
            .collect()
    }

    /// Starts the queue and drives one readiness through its worker.
    fn serve_once(device: &mut BlockDevice, memory: &GuestMemoryMmap<()>) -> Served {
        device
            .start_queue(layout(), None)
            .expect("the worker starts");
        let queue = device.queue().expect("the queue");
        queue.kick(memory.clone()).expect("the readiness is queued");
        queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0)
            .served
            .remove(0)
    }

    /// Starts the queue and drives one readiness, answering every completion.
    fn serve_batch(device: &mut BlockDevice, memory: &GuestMemoryMmap<()>) -> Completion {
        device
            .start_queue(layout(), None)
            .expect("the worker starts");
        let queue = device.queue().expect("the queue");
        queue.kick(memory.clone()).expect("the readiness is queued");
        queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0)
    }

    fn one_image(path: &Path, read_only: bool) -> Vec<Image> {
        vec![Image {
            path: path.to_path_buf(),
            read_only,
        }]
    }

    #[test]
    fn a_read_request_fills_the_guests_buffers_through_the_used_ring() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let contents: Vec<u8> = (0..SECTOR_SIZE as usize * 4)
            .map(|index| (index % 251) as u8)
            .collect();
        let path = directory.path().join("root.img");
        std::fs::write(&path, &contents).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, true)).expect("the device opens");
        assert_eq!(
            device.recorded_calls().first().expect("the image").first(),
            Some(&RecordedCall {
                command: hvf_sys::file::Command::NoCache,
                argument: Some(1),
            }),
            "the image is opened with the host cache bypassed"
        );

        let memory = guest_memory();
        let (data_at, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Read,
                sector: 2,
            },
            512,
            true,
        );
        let served = serve_once(&mut device, &memory);
        assert_eq!(served.status, STATUS_OK);
        assert_eq!(
            read_guest(&memory, data_at, 512),
            &contents[1024..1536],
            "the read lands the image's bytes in the guest's buffer"
        );
        assert_eq!(used_entries(&memory), [(0, 513)]);
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_OK]);
    }

    #[test]
    fn a_write_request_stores_the_guests_buffers_in_the_image() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("data.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");
        let payload: Vec<u8> = (0..512).map(|index| (index % 240) as u8).collect();

        let memory = guest_memory();
        let (data_at, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 1,
            },
            512,
            false,
        );
        write_guest(&memory, data_at, &payload);
        let served = serve_once(&mut device, &memory);
        assert_eq!(served.status, STATUS_OK);
        assert_eq!(
            &std::fs::read(&path).expect("the image")[512..1024],
            &payload
        );
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_OK]);
    }

    #[test]
    fn a_read_only_image_refuses_a_write_request() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("read-only.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, true)).expect("the device opens");

        let memory = guest_memory();
        let (_, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 0,
            },
            512,
            false,
        );
        let served = serve_once(&mut device, &memory);
        assert_eq!(served.status, STATUS_IO_ERROR);
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_IO_ERROR]);
        assert_eq!(std::fs::read(&path).expect("the image"), [0_u8; 4096]);
    }

    #[test]
    fn a_flush_request_runs_on_the_queues_worker() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("flush.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");

        let memory = guest_memory();
        let (_, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
        );
        let served = serve_once(&mut device, &memory);
        assert_eq!(served.status, STATUS_OK);
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_OK]);
        assert_eq!(device.queue().expect("the queue").flush_count(), 1);
    }

    /// A chain whose status buffer lies past guest memory still gets a used
    /// entry, and the valid write beside it still lands.
    #[test]
    fn a_poisoned_chain_does_not_cost_the_valid_chain_queued_beside_it() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("mixed.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");
        let payload: Vec<u8> = (0..512).map(|index| (index % 200) as u8).collect();

        let memory = guest_memory();
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 0,
            },
            512,
            false,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );
        let payload_at = 0x10_1000_u64;
        write_guest(&memory, payload_at, &payload);
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 1,
            },
            512,
            false,
            3,
            0x20_0000,
            0x60_0000,
        );
        publish_heads(&memory, &[0, 3]);

        let completion = serve_batch(&mut device, &memory);
        assert_eq!(
            completion.served,
            [
                Served {
                    head: 0,
                    written: 1,
                    status: STATUS_OK,
                },
                Served {
                    head: 3,
                    written: 0,
                    status: STATUS_IO_ERROR,
                },
            ],
            "both chains complete, the poisoned one with a failure status"
        );
        assert_eq!(
            &std::fs::read(&path).expect("the image")[..512],
            &payload,
            "the valid write reaches the image"
        );
        assert_eq!(used_entries(&memory), [(0, 1), (3, 0)]);
    }

    /// Two images share one extent: the read-only image's sectors are readable
    /// and refuse a write, and the writable image's sectors both read and write.
    #[test]
    fn two_images_share_one_extent_and_the_read_only_one_refuses_writes() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let read_only_path = directory.path().join("root.img");
        let writable_path = directory.path().join("data.img");
        std::fs::write(&read_only_path, [0x11_u8; 2048]).expect("the read-only image");
        std::fs::write(&writable_path, [0_u8; 2048]).expect("the writable image");
        let images = || {
            vec![
                Image {
                    path: read_only_path.clone(),
                    read_only: true,
                },
                Image {
                    path: writable_path.clone(),
                    read_only: false,
                },
            ]
        };
        let mut device = BlockDevice::new(images()).expect("the device opens");
        assert_eq!(
            device.config().capacity,
            8,
            "the capacity counts both 4-sector images"
        );
        assert_eq!(device.features(), FEATURE_FLUSH | FEATURE_VERSION_1);

        let memory = guest_memory();
        publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Read,
                sector: 1,
            },
            512,
            true,
        );
        assert_eq!(serve_once(&mut device, &memory).status, STATUS_OK);
        assert_eq!(
            read_guest(&memory, 0x10_1000, 512),
            [0x11_u8; 512],
            "sector 1 reads from the read-only image"
        );

        publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 1,
            },
            512,
            false,
        );
        write_guest(&memory, 0x10_1000, &[0x22_u8; 512]);
        assert_eq!(
            serve_once(&mut device, &memory).status,
            STATUS_IO_ERROR,
            "a write into the read-only image's range is refused"
        );
        assert_eq!(
            std::fs::read(&read_only_path).expect("the read-only image"),
            [0x11_u8; 2048]
        );

        publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Read,
                sector: 4,
            },
            512,
            true,
        );
        assert_eq!(serve_once(&mut device, &memory).status, STATUS_OK);
        assert_eq!(
            read_guest(&memory, 0x10_1000, 512),
            [0_u8; 512],
            "sector 4 reads from the writable image"
        );

        publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 4,
            },
            512,
            false,
        );
        write_guest(&memory, 0x10_1000, &[0x33_u8; 512]);
        assert_eq!(serve_once(&mut device, &memory).status, STATUS_OK);
        assert_eq!(
            &std::fs::read(&writable_path).expect("the writable image")[..512],
            [0x33_u8; 512],
            "the write lands in the writable image"
        );
    }

    #[test]
    fn a_write_that_crosses_the_images_is_split_between_them() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let first_path = directory.path().join("first.img");
        let second_path = directory.path().join("second.img");
        std::fs::write(&first_path, [0_u8; 1024]).expect("the first image");
        std::fs::write(&second_path, [0_u8; 1024]).expect("the second image");
        let mut device = BlockDevice::new(vec![
            Image {
                path: first_path.clone(),
                read_only: false,
            },
            Image {
                path: second_path.clone(),
                read_only: false,
            },
        ])
        .expect("the device opens");

        let memory = guest_memory();
        publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 1,
            },
            1024,
            false,
        );
        let payload: Vec<u8> = (0..1024).map(|index| (index % 200) as u8).collect();
        write_guest(&memory, 0x10_1000, &payload);
        assert_eq!(serve_once(&mut device, &memory).status, STATUS_OK);
        assert_eq!(
            std::fs::read(&first_path).expect("the first image")[512..],
            payload[..512]
        );
        assert_eq!(
            std::fs::read(&second_path).expect("the second image")[..512],
            payload[512..],
            "the request's second half lands in the second image"
        );
    }

    /// One chain posted behind the block window: its request header, its data
    /// buffer and its status byte, each at the slot and buffer area the chain
    /// names.
    struct PostedChain {
        header: RequestHeader,
        data_length: u32,
        /// Whether the chain's data descriptor is device-writable, which a
        /// read needs and a write must not set.
        device_writes_data: bool,
        descriptor_base: u16,
        buffer_base: u64,
    }

    impl PostedChain {
        /// Writes the chain into `memory` and answers its data and status
        /// addresses.
        fn place(&self, memory: &GuestMemoryMmap<()>, layout: QueueLayout) -> (u64, u64) {
            let data_at = self.buffer_base + 0x1000;
            let status_at = self.buffer_base + 0x2000;
            write_guest(memory, self.buffer_base, &self.header.encode());
            let chain = [
                Descriptor {
                    address: self.buffer_base,
                    length: RequestHeader::SIZE as u32,
                    flags: DESCRIPTOR_NEXT,
                    next: self.descriptor_base + 1,
                },
                Descriptor {
                    address: data_at,
                    length: self.data_length,
                    flags: if self.device_writes_data {
                        DESCRIPTOR_NEXT | DESCRIPTOR_WRITE
                    } else {
                        DESCRIPTOR_NEXT
                    },
                    next: self.descriptor_base + 2,
                },
                Descriptor {
                    address: status_at,
                    length: 1,
                    flags: DESCRIPTOR_WRITE,
                    next: 0,
                },
            ];
            for (position, descriptor) in chain.iter().enumerate() {
                write_guest(
                    memory,
                    layout.descriptor
                        + u64::from(self.descriptor_base + position as u16)
                            * Descriptor::SIZE as u64,
                    &descriptor.encode(),
                );
            }
            (data_at, status_at)
        }
    }

    /// The window a machine's configured images are served through: the device
    /// the assembly builds from two configured images answers its configuration
    /// space and serves a read and a write the guest posted behind its one
    /// window.
    ///
    /// `Machine::create` cannot reach its own assembly on a host with no
    /// hypervisor, so this drives `BlockPlan::of` and `Machine::wire_devices`
    /// the way the machine does, then speaks to the device through the window
    /// registers as the run loop does.
    #[test]
    fn the_configured_images_are_served_through_the_one_block_window() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let root_path = directory.path().join("root.img");
        let data_path = directory.path().join("data.img");
        // Each of the root image's four sectors carries its own byte, so a
        // read that lands on the wrong sector answers visibly.
        let root: Vec<u8> = (0..2048).map(|index| 0x11 + (index / 512) as u8).collect();
        std::fs::write(&root_path, &root).expect("the root image");
        std::fs::write(&data_path, [0_u8; 2048]).expect("the data image");
        let config = MachineConfig {
            guest_ram_bytes: 16 << 20,
            block_images: vec![
                BlockImage {
                    name: "root".to_owned(),
                    path: root_path,
                    read_only: false,
                },
                BlockImage {
                    name: "data".to_owned(),
                    path: data_path.clone(),
                    read_only: false,
                },
            ],
            ..MachineConfig::default()
        };
        let plan = BlockPlan::of(&config)
            .expect("the images open")
            .expect("the configuration names images");
        let ram = GuestRam::allocate(config.guest_ram_bytes).expect("guest RAM is allocated");
        let mut devices =
            Machine::wire_devices(Some(plan), None, &ram).expect("the devices are wired");
        assert_eq!(
            devices.windows(),
            [DEVICE_WINDOW_BASE],
            "two images share the one block window"
        );
        let memory = ram
            .guest_memory(GUEST_RAM_BASE)
            .expect("the guest memory view");
        let layout = QueueLayout {
            descriptor: GUEST_RAM_BASE + 0x1_0000,
            driver: GUEST_RAM_BASE + 0x2_0000,
            device: GUEST_RAM_BASE + 0x3_0000,
            size: 8,
        };

        // The guest reads sector 1 of the root image and writes 0x33 over
        // sector 0 of the data image, which is sector 4 of the flat extent.
        let read_chain = PostedChain {
            header: RequestHeader {
                request_type: RequestType::Read,
                sector: 1,
            },
            data_length: 512,
            device_writes_data: true,
            descriptor_base: 0,
            buffer_base: GUEST_RAM_BASE + 0x10_0000,
        };
        let write_chain = PostedChain {
            header: RequestHeader {
                request_type: RequestType::Write,
                sector: 4,
            },
            data_length: 512,
            device_writes_data: false,
            descriptor_base: 3,
            buffer_base: GUEST_RAM_BASE + 0x20_0000,
        };
        let (read_at, read_status) = read_chain.place(&memory, layout);
        let (write_at, write_status) = write_chain.place(&memory, layout);
        memory
            .get_slice(GuestAddress(write_at), 512)
            .expect("the write's buffer")
            .copy_from(&[0x33_u8; 512]);
        write_guest(&memory, layout.driver + 4, &[0, 0, 3, 0]);
        write_guest(&memory, layout.driver + 2, &2_u16.to_le_bytes());

        start_driver(&mut devices, layout);
        assert_eq!(
            devices
                .load(DEVICE_WINDOW_BASE + CONFIG_OFFSET, 8)
                .expect("the configuration space")
                .completion,
            crate::virtio_mmio::Completion::Value(8),
            "the window reports both images as one eight-sector extent"
        );

        let served = devices
            .store(DEVICE_WINDOW_BASE + 0x050, 4, 0)
            .expect("the notify is served");
        assert_eq!(
            served.completion,
            crate::virtio_mmio::Completion::Handed { queue: 0 },
            "the device took the notification"
        );
        await_entries(&mut devices, &memory, layout, 2);
        assert_eq!(
            used_entries_at(&memory, layout),
            [(0, 513), (3, 1)],
            "both chains complete, the read counting its 512 bytes and a status byte"
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .interrupt_status(),
            INTERRUPT_USED_RING
        );

        let mut read = vec![0_u8; 512];
        memory
            .get_slice(GuestAddress(read_at), 512)
            .expect("the read's buffer")
            .copy_to(&mut read);
        assert_eq!(
            read, [0x12_u8; 512],
            "the read returns the root image's second sector"
        );
        for status_at in [read_status, write_status] {
            let mut status = [0xff_u8; 1];
            memory
                .get_slice(GuestAddress(status_at), 1)
                .expect("a status byte")
                .copy_to(&mut status);
            assert_eq!(status, [STATUS_OK]);
        }
        assert_eq!(
            &std::fs::read(&data_path).expect("the data image")[..512],
            [0x33_u8; 512],
            "the write lands in the data image, the extent's second half"
        );
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .device()
                .features,
            FEATURE_FLUSH | FEATURE_VERSION_1,
            "two writable images offer flush but not the read-only bit"
        );
    }

    /// The registers a driver stores before it notifies its queue, at the
    /// rings `layout` names.
    fn start_driver(devices: &mut Devices, layout: QueueLayout) {
        for (offset, value) in [
            (0x030, 0),
            (0x038, u32::from(layout.size)),
            (0x080, (layout.descriptor & 0xffff_ffff) as u32),
            (0x084, (layout.descriptor >> 32) as u32),
            (0x090, (layout.driver & 0xffff_ffff) as u32),
            (0x094, (layout.driver >> 32) as u32),
            (0x0a0, (layout.device & 0xffff_ffff) as u32),
            (0x0a4, (layout.device >> 32) as u32),
            (0x044, 1),
            (0x070, STATUS_DRIVER_OK),
        ] {
            devices
                .store(DEVICE_WINDOW_BASE + offset, 4, value)
                .expect("the driver startup store");
        }
    }

    /// Waits, with a deadline, until the worker has published `count` used
    /// entries and the pump has reported the window they are readable through.
    fn await_entries(
        devices: &mut Devices,
        memory: &GuestMemoryMmap<()>,
        layout: QueueLayout,
        count: u16,
    ) {
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut used = [0_u8; 2];
        loop {
            memory
                .get_slice(GuestAddress(layout.device + 2), 2)
                .expect("the used index")
                .copy_to(&mut used);
            if u16::from_le_bytes(used) == count {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "the worker did not publish both used entries within ten seconds"
            );
            thread::sleep(Duration::from_millis(1));
        }
        // The worker stores the used index before it reports on its channel, so
        // the pump is polled until it has the report, with a deadline.
        loop {
            if !devices.pump_completions().is_empty() {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "the worker did not report within ten seconds of publishing its entries"
            );
            thread::sleep(Duration::from_millis(1));
        }
    }

    /// H1's window test: a configuration that names one read-only and one
    /// writable image builds one block window, a read placed behind it returns
    /// the read-only image's bytes, and a write placed behind it is answered
    /// with `STATUS_IO_ERROR` without reaching the medium.
    ///
    /// The device offers the read-only bit only when no image is writable, so a
    /// mixed device offers flush alone: the bit describes the device, and a
    /// mixed device that set it would tell the guest to refuse its own
    /// writable image.
    ///
    /// Both requests are placed behind the window rather than on the device,
    /// so each answer travels the path a guest's request does: the window's
    /// notify store, the queue's worker, the used ring and the status byte.
    #[test]
    fn a_read_only_image_refuses_a_write_through_the_one_block_window() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let root_path = directory.path().join("root.img");
        let data_path = directory.path().join("data.img");
        // The root image's four sectors each carry their own byte, so a read
        // that lands on the wrong sector answers visibly.
        let root: Vec<u8> = (0..2048).map(|index| 0x21 + (index / 512) as u8).collect();
        std::fs::write(&root_path, &root).expect("the read-only image");
        std::fs::write(&data_path, [0_u8; 2048]).expect("the writable image");
        let config = MachineConfig {
            guest_ram_bytes: 16 << 20,
            block_images: vec![
                BlockImage {
                    name: "root".to_owned(),
                    path: root_path.clone(),
                    read_only: true,
                },
                BlockImage {
                    name: "data".to_owned(),
                    path: data_path,
                    read_only: false,
                },
            ],
            ..MachineConfig::default()
        };
        let plan = BlockPlan::of(&config)
            .expect("the images open")
            .expect("the configuration names images");
        let ram = GuestRam::allocate(config.guest_ram_bytes).expect("guest RAM is allocated");
        let mut devices =
            Machine::wire_devices(Some(plan), None, &ram).expect("the devices are wired");
        assert_eq!(devices.windows(), [DEVICE_WINDOW_BASE]);
        let memory = ram
            .guest_memory(GUEST_RAM_BASE)
            .expect("the guest memory view");
        let layout = QueueLayout {
            descriptor: GUEST_RAM_BASE + 0x1_0000,
            driver: GUEST_RAM_BASE + 0x2_0000,
            device: GUEST_RAM_BASE + 0x3_0000,
            size: 8,
        };

        // The guest reads sector 2 of the read-only image and writes 0x44 over
        // sector 0 of it.
        let read_chain = PostedChain {
            header: RequestHeader {
                request_type: RequestType::Read,
                sector: 2,
            },
            data_length: 512,
            device_writes_data: true,
            descriptor_base: 0,
            buffer_base: GUEST_RAM_BASE + 0x10_0000,
        };
        let write_chain = PostedChain {
            header: RequestHeader {
                request_type: RequestType::Write,
                sector: 0,
            },
            data_length: 512,
            device_writes_data: false,
            descriptor_base: 3,
            buffer_base: GUEST_RAM_BASE + 0x20_0000,
        };
        let (read_at, read_status) = read_chain.place(&memory, layout);
        let (write_at, write_status) = write_chain.place(&memory, layout);
        memory
            .get_slice(GuestAddress(write_at), 512)
            .expect("the write's buffer")
            .copy_from(&[0x44_u8; 512]);
        write_guest(&memory, layout.driver + 4, &[0, 0, 3, 0]);
        write_guest(&memory, layout.driver + 2, &2_u16.to_le_bytes());

        start_driver(&mut devices, layout);
        assert_eq!(
            devices
                .transport(0)
                .expect("the block transport")
                .device()
                .features,
            FEATURE_FLUSH | FEATURE_VERSION_1,
            "a device with one writable image offers flush but not the read-only bit"
        );
        let served = devices
            .store(DEVICE_WINDOW_BASE + 0x050, 4, 0)
            .expect("the notify is served");
        assert_eq!(
            served.completion,
            crate::virtio_mmio::Completion::Handed { queue: 0 },
            "the device took the notification"
        );
        await_entries(&mut devices, &memory, layout, 2);

        let mut read = vec![0_u8; 512];
        memory
            .get_slice(GuestAddress(read_at), 512)
            .expect("the read's buffer")
            .copy_to(&mut read);
        assert_eq!(
            read, [0x23_u8; 512],
            "the read returns the read-only image's third sector"
        );
        for (status_at, expected) in [(read_status, STATUS_OK), (write_status, STATUS_IO_ERROR)] {
            let mut status = [0xff_u8; 1];
            memory
                .get_slice(GuestAddress(status_at), 1)
                .expect("a status byte")
                .copy_to(&mut status);
            assert_eq!(status, [expected]);
        }
        assert_eq!(
            std::fs::read(&root_path).expect("the read-only image"),
            root,
            "the refused write leaves the read-only image untouched"
        );
    }

    /// Every image the device opens records `F_NOCACHE` with value 1, the call
    /// that keeps the host VFS from holding a second copy of the blocks the
    /// guest page cache holds.
    ///
    /// `F_NOCACHE` is a vnode flag, so no later `fcntl` reads it back; the
    /// wrapper's recorded calls are the only evidence that the option was set.
    #[test]
    fn every_configured_image_is_opened_with_the_host_cache_bypassed() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let root_path = directory.path().join("root.img");
        let data_path = directory.path().join("data.img");
        std::fs::write(&root_path, [0_u8; 2048]).expect("the read-only image");
        std::fs::write(&data_path, [0_u8; 2048]).expect("the writable image");
        let device = BlockDevice::new(vec![
            Image {
                path: root_path,
                read_only: true,
            },
            Image {
                path: data_path,
                read_only: false,
            },
        ])
        .expect("the device opens");

        let no_cache = RecordedCall {
            command: hvf_sys::file::Command::NoCache,
            argument: Some(1),
        };
        assert_eq!(
            device.recorded_calls().len(),
            2,
            "one recorded set per configured image"
        );
        for (index, calls) in device.recorded_calls().iter().enumerate() {
            assert_eq!(
                calls.first(),
                Some(&no_cache),
                "image {index} is opened with the host cache bypassed"
            );
        }
    }

    /// Holds the worker in its completion hook and lets it through one
    /// completion at a time, so a check made while it is held sees exactly the
    /// work the worker has done.
    #[derive(Debug, Default)]
    struct CompletionGate {
        state: Mutex<GateState>,
        changed: Condvar,
    }

    #[derive(Debug, Default)]
    struct GateState {
        /// The completions the worker published and reached the hook with.
        arrivals: usize,
        /// How many arrivals the test has let through.
        passed: usize,
    }

    impl CompletionGate {
        /// The hook for [`BlockDevice::start_queue`]. It records the arrival,
        /// waits, with a hard bound, until the test lets that many arrivals
        /// through, and never blocks the report itself.
        fn hook(self: &Arc<Self>) -> CompletionHook {
            let gate = Arc::clone(self);
            Arc::new(move || {
                let mut state = gate.state.lock().unwrap_or_else(PoisonError::into_inner);
                state.arrivals += 1;
                gate.changed.notify_all();
                let deadline = Instant::now() + Duration::from_secs(10);
                while state.passed < state.arrivals {
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    if remaining.is_zero() {
                        break;
                    }
                    state = gate
                        .changed
                        .wait_timeout(state, remaining)
                        .unwrap_or_else(PoisonError::into_inner)
                        .0;
                }
            }) as CompletionHook
        }

        /// Waits, with a hard bound, until the worker has reached the hook
        /// `count` times.
        fn wait_until_arrived(&self, count: usize) {
            let deadline = Instant::now() + Duration::from_secs(10);
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            while state.arrivals < count {
                let remaining = deadline.saturating_duration_since(Instant::now());
                assert!(
                    !remaining.is_zero(),
                    "the worker reached the hook {} of {count} times",
                    state.arrivals
                );
                state = self
                    .changed
                    .wait_timeout(state, remaining)
                    .unwrap_or_else(PoisonError::into_inner)
                    .0;
            }
        }

        /// Lets the next arrival through.
        fn pass(&self) {
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            state.passed += 1;
            self.changed.notify_all();
        }
    }

    /// The worker never waits for a report to be read: readinesses queued
    /// behind an unread report return at once, the worker still publishes
    /// every one of them, and each completion is flushed and names the worker's
    /// own thread.
    #[test]
    fn a_readiness_is_served_on_the_workers_thread_and_returns_before_it() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("async.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");
        let gate = Arc::new(CompletionGate::default());
        device
            .start_queue(layout(), Some(gate.hook()))
            .expect("the worker starts");
        let queue = device.queue().expect("the queue");
        assert_ne!(queue.thread(), std::thread::current().id());

        let memory = guest_memory();
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );

        // The worker stops in the hook after its first report, so the second
        // readiness is published and queued while it is held: the first report
        // is still unread, and the kick returns anyway.
        publish_heads(&memory, &[0]);
        queue.kick(memory.clone()).expect("the readiness is queued");
        gate.wait_until_arrived(1);
        publish_heads(&memory, &[0]);
        queue.kick(memory.clone()).expect("the readiness is queued");
        assert_eq!(
            queue.flush_count(),
            1,
            "the second kick returned before the worker served it"
        );

        // Held after its second report with two reports now unread: the third
        // kick returns too, which is what a bounded channel could not do.
        gate.pass();
        gate.wait_until_arrived(2);
        publish_heads(&memory, &[0]);
        queue.kick(memory.clone()).expect("the readiness is queued");
        assert_eq!(
            queue.flush_count(),
            2,
            "the third kick returned with two reports unread"
        );

        gate.pass();
        gate.wait_until_arrived(3);
        gate.pass();
        for completion in queue
            .wait_for(3, Duration::from_secs(10))
            .expect("every readiness reports")
        {
            assert!(completion.flushed);
            assert_eq!(
                completion.thread,
                queue.thread(),
                "the I/O and the fsync run on the queue's worker"
            );
        }
        assert_eq!(queue.flush_count(), 3);
    }

    /// Writes the available index, as a guest driver advances it.
    fn publish_index(memory: &GuestMemoryMmap<()>, index: u16) {
        let layout = layout();
        write_guest(memory, layout.driver + 2, &index.to_le_bytes());
    }

    /// The device must not write a status byte into a buffer the driver
    /// posted as device-readable: VIRTIO 1.4 §2.7.5.1 forbids it. The chain
    /// completes with `STATUS_IO_ERROR`, the readable buffer keeps its bytes,
    /// and the used entry still counts the chain.
    #[test]
    fn a_chain_whose_status_buffer_is_readable_gets_a_failure_and_keeps_the_buffer() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("readable-status.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");

        let memory = guest_memory();
        let status_at = status_of(0x10_0000);
        write_guest(&memory, status_at, &[0xaa_u8]);
        place_chain_with_status_flags(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            0,
            0x10_0000,
            status_at,
            0,
        );
        publish_heads(&memory, &[0]);

        let completion = serve_batch(&mut device, &memory);
        assert_eq!(
            completion.served,
            [Served {
                head: 0,
                written: 0,
                status: STATUS_IO_ERROR,
            }],
            "the chain is refused rather than completed"
        );
        assert_eq!(
            read_guest(&memory, status_at, 1),
            [0xaa],
            "the device-readable buffer keeps its byte"
        );
        assert_eq!(used_entries(&memory), [(0, 0)]);
    }

    /// A read fills device-writable data buffers, so a read whose data
    /// descriptor is device-readable is refused and touches neither the image
    /// nor the guest's buffer.
    #[test]
    fn a_read_into_a_device_readable_buffer_is_refused() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let contents: Vec<u8> = (0..2048).map(|index| (index % 251) as u8).collect();
        let path = directory.path().join("readable-data.img");
        std::fs::write(&path, &contents).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, true)).expect("the device opens");

        let memory = guest_memory();
        let (data_at, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Read,
                sector: 0,
            },
            512,
            false,
        );
        write_guest(&memory, data_at, &[0x5a_u8; 512]);
        assert_eq!(serve_once(&mut device, &memory).status, STATUS_IO_ERROR);
        assert_eq!(
            read_guest(&memory, data_at, 512),
            [0x5a_u8; 512],
            "the device-readable buffer is untouched"
        );
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_IO_ERROR]);
    }

    /// A readiness whose available index advanced past the queue's slots is
    /// refused before any chain runs: no used entry is published, the worker
    /// reports nothing, and the index it abandoned is served intact next time.
    #[test]
    fn a_readiness_that_advances_past_the_queue_size_is_refused() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("hop.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");
        device
            .start_queue(layout(), None)
            .expect("the worker starts");
        let queue = device.queue().expect("the queue");

        let memory = guest_memory();
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );
        publish_index(&memory, 9);
        queue.kick(memory.clone()).expect("the readiness is queued");
        let refused = queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0);
        assert!(
            refused.served.is_empty(),
            "no chain runs for a hop the ring cannot hold"
        );
        assert_eq!(queue.flush_count(), 0, "no chain is served");
        assert_eq!(
            read_guest(&memory, layout().device + 2, 2),
            [0, 0],
            "the device publishes no used entry"
        );

        publish_index(&memory, 1);
        queue.kick(memory.clone()).expect("the readiness is queued");
        let completion = queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0);
        assert_eq!(completion.served.len(), 1);
        assert_eq!(completion.served[0].status, STATUS_OK);
        assert_eq!(used_entries(&memory), [(0, 1)]);
        assert_eq!(
            queue.flush_count(),
            1,
            "the refused readiness left the ring where it was"
        );
    }

    /// When the used ring itself cannot be written, the job ends and leaves
    /// the available index where the batch began, so the same chains are
    /// served once the fault clears rather than being skipped.
    #[test]
    fn a_job_whose_used_ring_faults_leaves_the_available_index_where_it_began() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("used-fault.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");
        device
            .start_queue(layout(), None)
            .expect("the worker starts");
        let queue = device.queue().expect("the queue");

        // Guest memory that ends before the used ring, so publishing fails
        // while the descriptor and available rings stay reachable.
        let memory = GuestMemoryMmap::from_ranges(&[
            (GuestAddress(0), 0x3_0000),
            (GuestAddress(0x10_0000), 0x1000),
        ])
        .expect("guest memory");
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );
        publish_heads(&memory, &[0]);
        queue.kick(memory.clone()).expect("the readiness is queued");
        let failed = queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0);
        assert!(failed.served.is_empty(), "the job ends on a ring fault");
        assert_eq!(queue.flush_count(), 0, "no used entry was published");

        // The same readiness on memory that can hold the used ring: the chain
        // runs, which only happens when `last` never advanced.
        let memory = guest_memory();
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );
        publish_heads(&memory, &[0]);
        queue.kick(memory.clone()).expect("the readiness is queued");
        let completion = queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0);
        assert_eq!(completion.served.len(), 1);
        assert_eq!(completion.served[0].status, STATUS_OK);
        assert_eq!(used_entries(&memory), [(0, 1)]);
    }

    /// A GET_ID completion writes the image's serial number into a
    /// device-writable buffer and counts the header plus the name.
    #[test]
    fn a_get_id_request_writes_the_serial_number_and_completes() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("serial.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, true)).expect("the device opens");
        let serial = b"serial.img";

        let memory = guest_memory();
        let (data_at, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::GetId,
                sector: 0,
            },
            u32::try_from(serial.len()).expect("the name fits"),
            true,
        );
        write_guest(&memory, data_at, &[0xff_u8; 16]);
        let served = serve_once(&mut device, &memory);
        assert_eq!(served.status, STATUS_OK);
        assert_eq!(
            &read_guest(&memory, data_at, serial.len()),
            serial,
            "the serial number lands in the guest's buffer"
        );
        assert_eq!(
            used_entries(&memory),
            [(0, u32::try_from(serial.len() + 1).expect("the entry fits"))],
            "the completion counts the header and the name"
        );
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_OK]);
    }

    /// GET_ID writes the guest's buffer, so a chain that posts it as
    /// device-readable is refused and its bytes stay where they were.
    #[test]
    fn a_get_id_into_a_device_readable_buffer_is_refused() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("serial.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, true)).expect("the device opens");

        let memory = guest_memory();
        let (data_at, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::GetId,
                sector: 0,
            },
            16,
            false,
        );
        write_guest(&memory, data_at, &[0xff_u8; 16]);
        let served = serve_once(&mut device, &memory);
        assert_eq!(served.status, STATUS_IO_ERROR);
        assert_eq!(
            read_guest(&memory, data_at, 16),
            [0xff_u8; 16],
            "the device-readable buffer keeps its bytes"
        );
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_IO_ERROR]);
    }

    #[test]
    fn a_job_whose_available_ring_faults_leaves_the_available_index_where_it_began() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("available-fault.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(one_image(&path, false)).expect("the device opens");
        device
            .start_queue(layout(), None)
            .expect("the worker starts");
        let queue = device.queue().expect("the queue");

        // Guest memory that ends inside the available ring, so slot 0 is
        // readable and slot 1 is not. Its index claims two chains, so the
        // fault ends the job after the first one was already served.
        let memory = GuestMemoryMmap::from_ranges(&[
            (GuestAddress(0), 0x2_0006),
            (GuestAddress(0x10_0000), 0x1000),
        ])
        .expect("guest memory");
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );
        write_guest(&memory, layout().driver + 2, &2_u16.to_le_bytes());
        write_guest(&memory, layout().driver + 4, &0_u16.to_le_bytes());
        queue.kick(memory.clone()).expect("the readiness is queued");
        let failed = queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0);
        assert!(failed.served.is_empty(), "the job ends on a ring fault");
        assert_eq!(queue.flush_count(), 0, "no used entry was published");

        // The same readiness on memory that can hold the whole ring: the chain
        // runs, which only happens when `last` never advanced past it.
        let memory = guest_memory();
        place_chain(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            0,
            0x10_0000,
            status_of(0x10_0000),
        );
        publish_heads(&memory, &[0]);
        queue.kick(memory.clone()).expect("the readiness is queued");
        let completion = queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0);
        assert_eq!(completion.served.len(), 1);
        assert_eq!(completion.served[0].status, STATUS_OK);
        assert_eq!(used_entries(&memory), [(0, 1)]);
    }
}
