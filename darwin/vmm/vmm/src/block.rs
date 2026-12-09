// SPDX-License-Identifier: GPL-2.0-or-later
//! The virtio-blk front end: one raw image per device.
//!
//! The guest reads its own partition table, so the device serves the image
//! byte for byte and parses nothing. A request's I/O and its `fsync` run on the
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
    GuestAddress, GuestMemoryBackend, GuestMemoryMmap, ReadVolatile, VolatileSlice, WriteVolatile,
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

/// One device's backing image.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Image {
    /// The path the image was configured with.
    pub path: PathBuf,
    /// Whether the guest may write it.
    pub read_only: bool,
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
    fn available_index(self) -> u64 {
        self.driver + 2
    }

    fn available_ring(self) -> u64 {
        self.driver + 4
    }

    fn used_index(self) -> u64 {
        self.device + 2
    }

    fn used_ring(self) -> u64 {
        self.device + 4
    }

    fn descriptor_address(self, index: u16) -> u64 {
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

/// One image opened for serving.
#[derive(Debug)]
struct Backing {
    file: File,
    read_only: bool,
}

impl Backing {
    fn open(image: &Image) -> Result<Self> {
        let file = if image.read_only {
            File::open_read_only(&image.path)?
        } else {
            File::open_read_write(&image.path)?
        };
        Ok(Backing {
            file,
            read_only: image.read_only,
        })
    }

    /// Fills `slice` from `offset`.
    fn read_into(&mut self, offset: u64, slice: &mut VolatileSlice<'_>) -> Result<()> {
        let file = self.file.as_file_mut();
        file.seek(SeekFrom::Start(offset))?;
        file.read_exact_volatile(slice).map_err(volatile_error)
    }

    /// Writes `slice` at `offset`.
    fn write_from(&mut self, offset: u64, slice: &VolatileSlice<'_>) -> Result<()> {
        if self.read_only {
            return Err(Error::InvalidConfiguration(
                "the image is configured read-only".to_string(),
            ));
        }
        let file = self.file.as_file_mut();
        file.seek(SeekFrom::Start(offset))?;
        file.write_all_volatile(slice).map_err(volatile_error)
    }

    /// Flushes the image to the medium.
    fn flush(&mut self) -> Result<()> {
        Ok(self.file.as_file().sync_all()?)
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
fn serve_job(
    backing: &mut Backing,
    serial: &[u8],
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    last: &mut u16,
) -> Result<ServedJob> {
    if layout.size == 0 {
        return Err(guest("the queue has no descriptors"));
    }
    let published = read_u16(memory, layout.available_index())?;
    let mut served = Vec::new();
    let mut flushed = false;
    while *last != published {
        let address = layout.available_ring() + u64::from(*last % layout.size) * 2;
        let head = read_u16(memory, address)?;
        let entry = serve_chain(backing, serial, memory, layout, head)?;
        flushed |= entry.flushed;
        served.push(entry.served);
        *last = last.wrapping_add(1);
    }
    let entries: Vec<Used> = served.iter().map(Served::used).collect();
    publish_used(memory, layout, &entries)?;
    Ok(ServedJob { served, flushed })
}

/// Serves one descriptor chain.
fn serve_chain(
    backing: &mut Backing,
    serial: &[u8],
    memory: &GuestMemoryMmap<()>,
    layout: QueueLayout,
    head: u16,
) -> Result<ChainEntry> {
    let descriptors = chain(memory, layout, head)?;
    let header = header_of(memory, descriptors[0])?;
    let data = descriptors
        .get(1..descriptors.len().saturating_sub(1))
        .ok_or_else(|| guest("the chain carries no data descriptor"))?;
    let status = buffer(
        memory,
        descriptors
            .last()
            .ok_or_else(|| guest("the chain is empty"))?,
    )?;

    let answer = answer(backing, serial, memory, header, data);
    let (written, status_byte, flushed) = match answer {
        Ok(answer) => (answer.written, STATUS_OK, answer.flushed),
        Err(Failure::Unsupported) => (0, STATUS_UNSUPPORTED, false),
        Err(Failure::Io) => (0, STATUS_IO_ERROR, false),
        Err(Failure::Guest) => return Err(guest("the chain does not describe a request")),
    };
    status.copy_from(&[status_byte]);
    Ok(ChainEntry {
        served: Served {
            head,
            written: written.saturating_add(1),
            status: status_byte,
        },
        flushed,
    })
}

/// Answers one request in the chain's data descriptors.
fn answer(
    backing: &mut Backing,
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
    backing: &mut Backing,
    memory: &GuestMemoryMmap<()>,
    data: &[Descriptor],
    mut offset: u64,
) -> std::result::Result<Answer, Failure> {
    let mut written = 0_u32;
    for descriptor in data {
        let mut slice = buffer(memory, descriptor).map_err(|_| Failure::Guest)?;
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
    backing: &mut Backing,
    memory: &GuestMemoryMmap<()>,
    data: &[Descriptor],
    mut offset: u64,
) -> std::result::Result<Answer, Failure> {
    for descriptor in data {
        if descriptor.flags & DESCRIPTOR_WRITE != 0 {
            return Err(Failure::Guest);
        }
        let slice = buffer(memory, descriptor).map_err(|_| Failure::Guest)?;
        if backing.read_only {
            return Err(Failure::Io);
        }
        let length = u32::try_from(slice.len()).map_err(|_| Failure::Guest)?;
        backing.write_from(offset, &slice).map_err(Failure::from)?;
        offset = offset.saturating_add(u64::from(length));
    }
    Ok(Answer::writing(0))
}

fn flush_image(backing: &mut Backing) -> std::result::Result<Answer, Failure> {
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
        let slice = buffer(memory, descriptor).map_err(|_| Failure::Guest)?;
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
fn chain(memory: &GuestMemoryMmap<()>, layout: QueueLayout, head: u16) -> Result<Vec<Descriptor>> {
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

/// Appends the entries to the used ring and advances its index once.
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
    let mut used = read_u16(memory, layout.used_index())?;
    for entry in entries {
        let address = layout.used_ring() + u64::from(used % layout.size) * 8;
        let mut slot = [0_u8; 8];
        slot[0..4].copy_from_slice(&u32::from(entry.head).to_le_bytes());
        slot[4..8].copy_from_slice(&entry.written.to_le_bytes());
        write_bytes(memory, address, &slot)?;
        used = used.wrapping_add(1);
    }
    write_bytes(memory, layout.used_index(), &used.to_le_bytes())
}

fn read_u16(memory: &GuestMemoryMmap<()>, address: u64) -> Result<u16> {
    let mut bytes = [0_u8; 2];
    read_bytes(memory, address, &mut bytes)?;
    Ok(u16::from_le_bytes(bytes))
}

fn read_bytes(memory: &GuestMemoryMmap<()>, address: u64, bytes: &mut [u8]) -> Result<()> {
    let slice = memory
        .get_slice(GuestAddress(address), bytes.len())
        .map_err(|error| guest(&format!("the ring: {error}")))?;
    slice.copy_to(bytes);
    Ok(())
}

fn write_bytes(memory: &GuestMemoryMmap<()>, address: u64, bytes: &[u8]) -> Result<()> {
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

/// One virtio-blk device: one queue over one image.
#[derive(Debug)]
pub struct BlockDevice {
    image: Image,
    serial: Vec<u8>,
    backing: Option<Backing>,
    queue: Option<BlockQueue>,
}

impl BlockDevice {
    /// A device over the configured image, opened with `F_NOCACHE`.
    pub fn new(image: Image) -> Result<Self> {
        Ok(BlockDevice {
            serial: serial_of(&image.path),
            backing: Some(Backing::open(&image)?),
            image,
            queue: None,
        })
    }

    /// The image this device serves.
    pub fn image(&self) -> &Image {
        &self.image
    }

    /// The feature bits this device offers.
    pub fn features(&self) -> u64 {
        features(std::slice::from_ref(&self.image))
    }

    /// The `fcntl` calls the wrapper issued for the image, oldest first, or
    /// `None` once the queue's worker owns it.
    pub fn recorded_calls(&self) -> Option<&[RecordedCall]> {
        self.backing
            .as_ref()
            .map(|backing| backing.file.recorded_calls())
    }

    /// Starts the queue's worker, which takes the image over. The worker
    /// serves the readinesses the vCPU thread posts and leaves the ring
    /// addresses fixed at `layout`.
    pub fn start_queue(&mut self, layout: QueueLayout) -> Result<()> {
        if self.queue.is_some() {
            return Ok(());
        }
        let backing = self
            .backing
            .take()
            .ok_or_else(|| guest("the queue's worker already owns the image"))?;
        self.queue = Some(BlockQueue::start(backing, self.serial.clone(), layout)?);
        Ok(())
    }

    /// The queue's handle, once [`BlockDevice::start_queue`] has run.
    pub fn queue(&self) -> Option<&BlockQueue> {
        self.queue.as_ref()
    }
}

/// The queue's worker thread: it owns the image and serves one readiness per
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
    fn start(backing: Backing, serial: Vec<u8>, layout: QueueLayout) -> Result<Self> {
        let (job_sender, job_receiver) = mpsc::channel::<GuestMemoryMmap<()>>();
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
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;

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

    /// One chain's header, data buffer and status byte, published at `index`.
    fn publish_request(
        memory: &GuestMemoryMmap<()>,
        header: RequestHeader,
        data_length: u32,
        device_writes_data: bool,
        index: u16,
    ) -> (Vec<Descriptor>, u64, u64) {
        let layout = layout();
        let header_at = 0x10_0000_u64;
        let data_at = header_at + 0x1000;
        let status_at = data_at + 0x1000;
        write_guest(memory, header_at, &header.encode());
        let chain = [
            Descriptor {
                address: header_at,
                length: RequestHeader::SIZE as u32,
                flags: DESCRIPTOR_NEXT,
                next: 1,
            },
            Descriptor {
                address: data_at,
                length: data_length,
                flags: if device_writes_data {
                    DESCRIPTOR_NEXT | DESCRIPTOR_WRITE
                } else {
                    DESCRIPTOR_NEXT
                },
                next: 2,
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
                layout.descriptor + position as u64 * Descriptor::SIZE as u64,
                &descriptor.encode(),
            );
        }
        let mut available = [0_u8; 6];
        available[2..4].copy_from_slice(&index.to_le_bytes());
        available[4..6].copy_from_slice(&0_u16.to_le_bytes());
        write_guest(memory, layout.driver, &available);
        (chain.to_vec(), data_at, status_at)
    }

    /// The used ring's index and the entries below it.
    fn used_entries(memory: &GuestMemoryMmap<()>) -> Vec<(u16, u32)> {
        let layout = layout();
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
        device.start_queue(layout()).expect("the worker starts");
        let queue = device.queue().expect("the queue");
        queue.kick(memory.clone()).expect("the readiness is queued");
        queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0)
            .served
            .remove(0)
    }

    #[test]
    fn a_read_request_fills_the_guests_buffers_through_the_used_ring() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let contents: Vec<u8> = (0..SECTOR_SIZE as usize * 4)
            .map(|index| (index % 251) as u8)
            .collect();
        let path = directory.path().join("root.img");
        std::fs::write(&path, &contents).expect("the image");
        let mut device = BlockDevice::new(Image {
            path: path.clone(),
            read_only: true,
        })
        .expect("the device opens");
        assert_eq!(
            device.recorded_calls().expect("the image").first(),
            Some(&RecordedCall {
                command: hvf_sys::file::Command::NoCache,
                argument: Some(1),
            }),
            "the image is opened with the host cache bypassed"
        );

        let memory = guest_memory();
        let (_, data_at, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Read,
                sector: 2,
            },
            512,
            true,
            1,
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
        let mut device = BlockDevice::new(Image {
            path: path.clone(),
            read_only: false,
        })
        .expect("the device opens");
        let payload: Vec<u8> = (0..512).map(|index| (index % 240) as u8).collect();

        let memory = guest_memory();
        let (_, data_at, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 1,
            },
            512,
            false,
            1,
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
        let mut device = BlockDevice::new(Image {
            path: path.clone(),
            read_only: true,
        })
        .expect("the device opens");

        let memory = guest_memory();
        let (_, _, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Write,
                sector: 0,
            },
            512,
            false,
            1,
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
        let mut device = BlockDevice::new(Image {
            path: path.clone(),
            read_only: false,
        })
        .expect("the device opens");

        let memory = guest_memory();
        let (_, _, status_at) = publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            1,
        );
        let served = serve_once(&mut device, &memory);
        assert_eq!(served.status, STATUS_OK);
        assert_eq!(read_guest(&memory, status_at, 1), [STATUS_OK]);
        assert_eq!(device.queue().expect("the queue").flush_count(), 1);
    }

    #[test]
    fn a_readiness_is_served_on_the_workers_thread_and_returns_before_it() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("async.img");
        std::fs::write(&path, [0_u8; 4096]).expect("the image");
        let mut device = BlockDevice::new(Image {
            path,
            read_only: false,
        })
        .expect("the device opens");
        device.start_queue(layout()).expect("the worker starts");
        let queue = device.queue().expect("the queue");
        assert_ne!(queue.thread(), std::thread::current().id());

        let memory = guest_memory();
        publish_request(
            &memory,
            RequestHeader {
                request_type: RequestType::Flush,
                sector: 0,
            },
            0,
            false,
            1,
        );
        let queued = std::time::Instant::now();
        queue.kick(memory).expect("the readiness is queued");
        let latency = queued.elapsed();

        let completion = queue
            .wait_for(1, Duration::from_secs(10))
            .expect("the worker reports")
            .remove(0);
        assert!(completion.flushed);
        assert_eq!(
            completion.thread,
            queue.thread(),
            "the I/O and the fsync run on the queue's worker"
        );
        assert_eq!(queue.flush_count(), 1);
        assert!(
            latency < queued.elapsed(),
            "queueing the readiness took {latency:?}, the whole service longer"
        );
    }
}
