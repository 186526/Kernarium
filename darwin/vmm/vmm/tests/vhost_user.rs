// SPDX-License-Identifier: GPL-2.0-or-later
//! The check-hvf tests for the vhost-user front end.
//!
//! `tests/integration/hvf/run_vmm_test.py` runs one of these functions with
//! `--exact`. The peer is a plain Unix-socket server written against the wire
//! format, so a request is checked by the bytes that cross a socket rather
//! than by a mock of the front end's own types. No check here creates a VM, so
//! none of them depends on a hypervisor the host can offer.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use vmm::Error;
use vmm::vhost_user::frontend::{
    ConfigHeader, FLAG_NEED_REPLY, Frontend, HEADER_SIZE, Header, MemoryRegion, MemoryTableHeader,
    Request, SHARED_MEMORY_MAP_ALIGNMENT, VHOST_FEATURE_PROTOCOL, VIRTIO_FEATURE_INDIRECT_DESC,
    VIRTIO_FEATURE_VERSION_1, VringAddress, guest_features, protocol_features,
};
use vmm::vhost_user::{CALL_NOTIFICATION_SIZE, Connection};
use vmm_sys_util::sock_ctrl_msg::ScmSocket;

/// The bound on every wait in this file.
const PEER_TIMEOUT: Duration = Duration::from_secs(5);

/// The largest payload a request or reply may carry.
const MAXIMUM_PAYLOAD: usize = 1 << 20;

/// The guest address the memory-table tests publish RAM at.
const GUEST_RAM_BASE: u64 = 0x4000_0000;

/// One request as the peer received it.
struct Record {
    request: u32,
    flags: u32,
    payload: Vec<u8>,
    descriptors: Vec<File>,
}

/// The answers the peer gives, fixed when it starts.
#[derive(Clone)]
struct Answers {
    features: u64,
    protocol_features: u64,
    queue_num: u64,
    vring_base: u16,
    config: Vec<u8>,
}

impl Default for Answers {
    fn default() -> Self {
        Answers {
            features: VHOST_FEATURE_PROTOCOL
                | VIRTIO_FEATURE_VERSION_1
                | vmm::vhost_user::frontend::VIRTIO_FEATURE_EVENT_IDX
                | VIRTIO_FEATURE_INDIRECT_DESC,
            protocol_features: protocol_features(),
            queue_num: 1,
            vring_base: 5,
            config: vec![0x11, 0x22, 0x33, 0x44],
        }
    }
}

/// What the serving threads and the test thread share.
struct Shared {
    state: Mutex<State>,
    arrived: Condvar,
}

struct State {
    records: Vec<Record>,
    accepted: usize,
}

/// A device server listening on a socket in a temporary directory.
struct Peer {
    path: PathBuf,
    _directory: tempfile::TempDir,
    listener: UnixListener,
    answers: Answers,
    shared: Arc<Shared>,
}

impl Peer {
    fn start(answers: Answers) -> Self {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("device.sock");
        let listener = UnixListener::bind(&path).expect("a listening socket");
        listener
            .set_nonblocking(true)
            .expect("a non-blocking listener");
        Peer {
            path,
            _directory: directory,
            listener,
            answers,
            shared: Arc::new(Shared {
                state: Mutex::new(State {
                    records: Vec::new(),
                    accepted: 0,
                }),
                arrived: Condvar::new(),
            }),
        }
    }

    fn path(&self) -> &Path {
        &self.path
    }

    /// Connects a front end and serves its socket.
    ///
    /// The dial happens first and the peer accepts it before the front end
    /// reads the device's `GET_QUEUE_NUM`: one connection serves one device,
    /// and a server that answered nothing would send the handshake into a
    /// socket no one is reading. The queue count comes from the answers, so a
    /// caller names it through [`Answers`] rather than through a constructor.
    fn connect(&self) -> Frontend {
        let connection = Connection::connect(&self.path).expect("a front end connection");
        self.serve_next();
        let frontend = Frontend::adopt(connection).expect("a front end");
        self.drain_handshake();
        frontend
    }

    /// Drops the queue-count handshake from the transcript.
    ///
    /// `Frontend::adopt` reads the device's queue count before it returns, so
    /// the first request every served connection records is `GET_QUEUE_NUM`.
    /// The tests after the connect check their own request as the first
    /// record.
    fn drain_handshake(&self) {
        let mut state = self.wait_for(1);
        assert_eq!(state.records[0].request, Request::GetQueueNum.code());
        state.records.remove(0);
    }

    /// Accepts the connection a successful connect has already queued and
    /// serves it on its own thread.
    fn serve_next(&self) {
        let deadline = Instant::now() + PEER_TIMEOUT;
        loop {
            match self.listener.accept() {
                Ok((stream, _)) => {
                    self.shared.state.lock().expect("the peer state").accepted += 1;
                    let answers = self.answers.clone();
                    let shared = Arc::clone(&self.shared);
                    std::thread::spawn(move || serve(stream, &answers, &shared));
                    return;
                }
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(
                        Instant::now() < deadline,
                        "no connection reached the peer within {PEER_TIMEOUT:?}"
                    );
                    std::thread::sleep(Duration::from_millis(1));
                }
                Err(error) => panic!("the peer cannot accept a connection: {error}"),
            }
        }
    }

    fn accepted(&self) -> usize {
        self.shared.state.lock().expect("the peer state").accepted
    }

    /// Waits until `count` requests have arrived, then hands out their records.
    fn wait_for(&self, count: usize) -> MutexGuard<'_, State> {
        let deadline = Instant::now() + PEER_TIMEOUT;
        let mut state = self.shared.state.lock().expect("the peer state");
        while state.records.len() < count {
            let remaining = deadline.saturating_duration_since(Instant::now());
            assert!(
                !remaining.is_zero(),
                "{} of {count} requests reached the peer",
                state.records.len()
            );
            let (guard, _) = self
                .shared
                .arrived
                .wait_timeout(state, remaining)
                .expect("the peer state");
            state = guard;
        }
        state
    }

    fn transcript(&self) -> Transcript<'_> {
        Transcript {
            peer: self,
            count: 0,
        }
    }
}

/// The requests one test observed, in the order they arrived.
struct Transcript<'a> {
    peer: &'a Peer,
    count: usize,
}

impl Transcript<'_> {
    /// Waits for the next request, which must be `request`, and answers with
    /// its payload and descriptor count.
    fn expect(&mut self, request: Request) -> (Vec<u8>, usize) {
        self.count += 1;
        let state = self.peer.wait_for(self.count);
        let record = &state.records[self.count - 1];
        assert_eq!(record.request, request.code(), "expected {request:?}");
        assert_ne!(
            record.flags & FLAG_NEED_REPLY,
            0,
            "{request:?} must ask for a reply"
        );
        (record.payload.clone(), record.descriptors.len())
    }
}

/// Serves one connection until the front end closes it.
fn serve(mut stream: UnixStream, answers: &Answers, shared: &Shared) {
    while let Some((header, descriptor)) = read_header(&mut stream) {
        assert!(
            header.size as usize <= MAXIMUM_PAYLOAD,
            "a payload of {} bytes is too large",
            header.size
        );
        let mut payload = vec![0_u8; header.size as usize];
        stream
            .read_exact(&mut payload)
            .expect("the payload of a request");
        {
            let mut state = shared.state.lock().expect("the peer state");
            state.records.push(Record {
                request: header.request,
                flags: header.flags,
                payload: payload.clone(),
                descriptors: descriptor.into_iter().collect(),
            });
            shared.arrived.notify_all();
        }
        let body = answers.body_for(&header, &payload);
        let mut frame = Vec::with_capacity(HEADER_SIZE + body.len());
        frame.extend_from_slice(&Header::reply(header.request(), body.len()).encode());
        frame.extend_from_slice(&body);
        (&stream).write_all(&frame).expect("the reply");
    }
}

/// Reads the twelve-byte header and the descriptor that travels with it.
fn read_header(stream: &mut UnixStream) -> Option<(Header, Option<File>)> {
    let mut bytes = [0_u8; HEADER_SIZE];
    let (read, descriptor) = stream.recv_with_fd(&mut bytes).ok()?;
    if read == 0 {
        return None;
    }
    let mut filled = read;
    while filled < HEADER_SIZE {
        let count = stream.read(&mut bytes[filled..]).ok()?;
        if count == 0 {
            return None;
        }
        filled += count;
    }
    Some((Header::decode(&bytes)?, descriptor))
}

impl Answers {
    /// The reply body the device would answer `header` with.
    fn body_for(&self, header: &Header, request: &[u8]) -> Vec<u8> {
        match header.request() {
            Request::GetFeatures => self.features.to_le_bytes().to_vec(),
            Request::GetProtocolFeatures => self.protocol_features.to_le_bytes().to_vec(),
            Request::GetQueueNum => self.queue_num.to_le_bytes().to_vec(),
            Request::GetVringBase => {
                let index = little_endian_u32(request, 0).unwrap_or(0);
                let mut body = index.to_le_bytes().to_vec();
                body.extend_from_slice(&u32::from(self.vring_base).to_le_bytes());
                body
            }
            Request::GetConfig => {
                let offset = little_endian_u32(request, 0).unwrap_or(0) as usize;
                let size = little_endian_u32(request, 4).unwrap_or(0) as usize;
                let data = &self.config[offset..(offset + size).min(self.config.len())];
                let mut body = (offset as u32).to_le_bytes().to_vec();
                body.extend_from_slice(&(data.len() as u32).to_le_bytes());
                body.extend_from_slice(&ConfigHeader::CONFIG_FLAG_WRITABLE.to_le_bytes());
                body.extend_from_slice(data);
                body
            }
            _ => 0_u64.to_le_bytes().to_vec(),
        }
    }
}

fn little_endian_u32(bytes: &[u8], offset: usize) -> Option<u32> {
    let bytes: [u8; 4] = bytes.get(offset..offset + 4)?.try_into().ok()?;
    Some(u32::from_le_bytes(bytes))
}

fn little_endian_u64(bytes: &[u8], offset: usize) -> Option<u64> {
    let bytes: [u8; 8] = bytes.get(offset..offset + 8)?.try_into().ok()?;
    Some(u64::from_le_bytes(bytes))
}

fn write_at(file: &File, offset: u64, bytes: &[u8]) {
    let mut view = file;
    view.seek(SeekFrom::Start(offset)).expect("the offset");
    view.write_all(bytes).expect("the write");
}

fn read_at(file: &File, offset: u64, bytes: &mut [u8]) {
    let mut view = file;
    view.seek(SeekFrom::Start(offset)).expect("the offset");
    view.read_exact(bytes).expect("the read");
}

/// Writes `bytes` to a socket descriptor, which keeps no offset.
fn write_socket(file: &File, bytes: &[u8]) {
    let mut view = file;
    view.write_all(bytes).expect("the write");
}

/// Reads the bytes a socket descriptor carries, under `PEER_TIMEOUT`.
///
/// The duplicate shares the socket's timeout, which nothing else on it sets:
/// the peer only writes this descriptor.
fn read_socket(file: &File, bytes: &mut [u8]) {
    let duplicate = file.try_clone().expect("a duplicate descriptor");
    let stream = UnixStream::from(std::os::fd::OwnedFd::from(duplicate));
    stream
        .set_read_timeout(Some(PEER_TIMEOUT))
        .expect("a read timeout");
    (&stream).read_exact(bytes).expect("the read");
}

fn temp_memory_file() -> File {
    let file = tempfile::tempfile().expect("a temporary memory file");
    file.set_len(SHARED_MEMORY_MAP_ALIGNMENT)
        .expect("one host page of guest RAM");
    file
}

#[test]
fn vmm_vhost_user_connect() {
    let peer = Peer::start(Answers::default());
    let frontend = peer.connect();
    assert_eq!(frontend.connection().path(), peer.path());
    assert_eq!(frontend.queues().len(), 1);
    assert_eq!(peer.accepted(), 1);

    let mut connection = Connection::connect(peer.path()).expect("a second connection");
    peer.serve_next();
    connection.reconnect().expect("a fresh connection");
    peer.serve_next();
    assert_eq!(peer.accepted(), 3);

    let directory = tempfile::tempdir().expect("a temporary directory");
    let absent = directory.path().join("absent.sock");
    let error = Connection::connect(&absent).expect_err("no listener");
    assert!(matches!(error, Error::Device { .. }));
}

#[test]
fn vmm_vhost_user_kick() {
    let peer = Peer::start(Answers::default());
    let mut frontend = peer.connect();

    frontend.set_vring_kick(0).expect("the kick descriptor");
    {
        let state = peer.wait_for(1);
        let record = &state.records[0];
        assert_eq!(record.request, Request::SetVringKick.code());
        assert_eq!(record.payload, 0_u64.to_le_bytes());
        assert_eq!(record.descriptors.len(), 1);
    }

    assert!(frontend.kick(0).expect("a kick"));
    assert!(frontend.kick(0).expect("a second kick"));

    let state = peer.wait_for(1);
    let mut bytes = [0_u8; 16];
    read_socket(&state.records[0].descriptors[0], &mut bytes);
    assert_eq!(bytes[..8], 1_u64.to_le_bytes());
    assert_eq!(bytes[8..], 1_u64.to_le_bytes());
    drop(state);

    assert!(matches!(
        frontend.set_vring_kick(0),
        Err(Error::InvalidConfiguration(_))
    ));
    assert_eq!(peer.wait_for(1).records.len(), 1);

    /* A pair that cannot take another kick reports the drop instead of
     * blocking or retrying: the server drains the burst to `EAGAIN` and
     * rescans the ring, which already holds the request the kick named. */
    let mut accepted = 0_usize;
    let mut dropped = false;
    for _ in 0..1_000_000 {
        if frontend.kick(0).expect("a kick") {
            accepted += 1;
        } else {
            dropped = true;
            break;
        }
    }
    assert!(dropped, "a full kick pair reports the drop");
    assert!(accepted > 0, "the pair takes kicks before it fills");

    /* The burst is readable in one pass, which is what makes the server's
     * loop to `EAGAIN` turn it into one `processQueue` rather than one per
     * notification. */
    let state = peer.wait_for(1);
    let mut burst = vec![0_u8; accepted * CALL_NOTIFICATION_SIZE];
    read_socket(&state.records[0].descriptors[0], &mut burst);
    let one = 1_u64.to_le_bytes();
    assert!(
        burst.chunks(CALL_NOTIFICATION_SIZE).all(|kick| kick == one),
        "every kick the pair took carries its one"
    );
}

#[test]
fn vmm_vhost_user_call() {
    let peer = Peer::start(Answers::default());
    let mut frontend = peer.connect();

    frontend.set_vring_call(0).expect("the call descriptor");
    let state = peer.wait_for(1);
    assert_eq!(state.records[0].request, Request::SetVringCall.code());
    assert_eq!(state.records[0].payload, 0_u64.to_le_bytes());
    assert_eq!(state.records[0].descriptors.len(), 1);
    let descriptor = &state.records[0].descriptors[0];

    /* A notification that arrives in two pieces still counts once. */
    write_socket(descriptor, &7_u64.to_le_bytes()[..4]);
    assert_eq!(frontend.drain_calls(0).expect("the drain"), 0);
    write_socket(descriptor, &7_u64.to_le_bytes()[4..]);
    assert_eq!(frontend.drain_calls(0).expect("the drain"), 1);

    /* The reader the watch thread holds is the queue's own reading end, so a
     * notification the watcher takes is gone from the front end's drain: one
     * readiness counts one call, and the drain that follows counts only what
     * the watcher left behind. */
    write_socket(descriptor, &10_u64.to_le_bytes());
    let mut watched = frontend.queues()[0]
        .call_reader()
        .expect("the reading end the watch thread holds");
    let mut one = [0_u8; CALL_NOTIFICATION_SIZE];
    watched
        .read_exact(&mut one)
        .expect("the watcher's one notification");
    assert_eq!(one, 10_u64.to_le_bytes());
    drop(watched);

    write_socket(descriptor, &8_u64.to_le_bytes());
    write_socket(descriptor, &9_u64.to_le_bytes());
    drop(state);
    assert_eq!(frontend.drain_calls(0).expect("the drain"), 2);
    assert_eq!(frontend.drain_calls(0).expect("nothing left"), 0);
}

#[test]
fn vmm_mem_table_translate() {
    let peer = Peer::start(Answers::default());
    let mut frontend = peer.connect();
    let backing = temp_memory_file();

    assert!(matches!(
        frontend.publish_memory(GUEST_RAM_BASE, &backing, SHARED_MEMORY_MAP_ALIGNMENT / 4),
        Err(Error::InvalidConfiguration(_))
    ));
    frontend
        .publish_memory(GUEST_RAM_BASE, &backing, SHARED_MEMORY_MAP_ALIGNMENT)
        .expect("the memory table");

    let state = peer.wait_for(1);
    assert_eq!(state.records.len(), 1);
    let record = &state.records[0];
    assert_eq!(record.request, Request::SetMemTable.code());
    assert_eq!(
        record.payload.len(),
        MemoryTableHeader::SIZE + MemoryRegion::SIZE
    );
    assert_eq!(record.descriptors.len(), 1);

    assert_eq!(little_endian_u32(&record.payload, 0), Some(1));
    assert_eq!(little_endian_u32(&record.payload, 4), Some(0));
    let region = MemoryTableHeader::SIZE;
    let guest_address = little_endian_u64(&record.payload, region).expect("a guest address");
    let size = little_endian_u64(&record.payload, region + 8).expect("a size");
    let user_address = little_endian_u64(&record.payload, region + 16).expect("a user address");
    let mmap_offset = little_endian_u64(&record.payload, region + 24).expect("an offset");
    assert_eq!(guest_address, GUEST_RAM_BASE);
    assert_eq!(size, SHARED_MEMORY_MAP_ALIGNMENT);
    assert_eq!(size % SHARED_MEMORY_MAP_ALIGNMENT, 0);
    assert_eq!(
        user_address, guest_address,
        "the server resolves the rings through the user base and buffers through the guest base"
    );
    assert_eq!(mmap_offset, 0);

    /* The descriptor names the same bytes: the server resolves a guest
     * address through the mapping's guest base plus its own offset, so a byte
     * the device writes at guest address `guest_base + n` is the byte this
     * process holds at offset `n`. The descriptor covers the whole published
     * range, which is what makes `VhostUserServer::translate` resolve every
     * guest address without the guest page tables. */
    let metadata = record.descriptors[0].metadata().expect("the descriptor");
    assert_eq!(
        metadata.len(),
        size,
        "the descriptor covers the whole published region"
    );
    for offset in [0x1000_u64, size - 8] {
        let pattern = [0xa5_u8; 8];
        write_at(&record.descriptors[0], offset, &pattern);
        let mut observed = [0_u8; 8];
        read_at(&backing, offset, &mut observed);
        assert_eq!(observed, pattern, "guest byte {offset} maps to itself");
        assert_eq!(
            guest_address + offset,
            GUEST_RAM_BASE + offset,
            "the mapping base is the guest base"
        );
    }
}

#[test]
fn every_front_end_request_reaches_a_peer() {
    let answers = Answers {
        queue_num: 2,
        ..Answers::default()
    };
    let peer = Peer::start(answers.clone());
    let mut frontend = peer.connect();
    let backing = temp_memory_file();
    let mut transcript = peer.transcript();

    let offered = frontend.get_features().expect("the device features");
    let (payload, descriptors) = transcript.expect(Request::GetFeatures);
    assert!(payload.is_empty());
    assert_eq!(descriptors, 0);
    assert_eq!(offered, answers.features);
    assert_eq!(guest_features(offered) & VHOST_FEATURE_PROTOCOL, 0);
    assert_ne!(
        guest_features(offered) & VIRTIO_FEATURE_VERSION_1,
        0,
        "the guest must see VIRTIO_F_VERSION_1"
    );
    assert_ne!(
        guest_features(offered) & VIRTIO_FEATURE_INDIRECT_DESC,
        0,
        "the guest must see VIRTIO_F_INDIRECT_DESC"
    );

    let guest = VIRTIO_FEATURE_VERSION_1;
    frontend.set_features(guest).expect("the guest features");
    let (payload, descriptors) = transcript.expect(Request::SetFeatures);
    assert_eq!(
        payload,
        Frontend::features_to_negotiate(guest).to_le_bytes()
    );
    assert_eq!(descriptors, 0);
    assert_eq!(frontend.features(), guest | VHOST_FEATURE_PROTOCOL);

    frontend.set_owner().expect("the owner");
    assert!(transcript.expect(Request::SetOwner).0.is_empty());
    frontend.reset_owner().expect("the owner reset");
    assert!(transcript.expect(Request::ResetOwner).0.is_empty());

    frontend
        .publish_memory(GUEST_RAM_BASE, &backing, SHARED_MEMORY_MAP_ALIGNMENT)
        .expect("the memory table");
    let (payload, descriptors) = transcript.expect(Request::SetMemTable);
    assert_eq!(payload.len(), MemoryTableHeader::SIZE + MemoryRegion::SIZE);
    assert_eq!(descriptors, 1);

    frontend.set_vring_num(0, 8).expect("the ring size");
    let (payload, descriptors) = transcript.expect(Request::SetVringNum);
    assert_eq!(payload, [0_u32.to_le_bytes(), 8_u32.to_le_bytes()].concat());
    assert_eq!(descriptors, 0);

    frontend
        .set_vring_addr(0, 0x1000, 0x3000, 0x2000)
        .expect("the ring addresses");
    let (payload, descriptors) = transcript.expect(Request::SetVringAddr);
    assert_eq!(payload.len(), VringAddress::SIZE);
    assert_eq!(little_endian_u32(&payload, 0), Some(0));
    assert_eq!(little_endian_u32(&payload, 4), Some(0));
    assert_eq!(little_endian_u64(&payload, 8), Some(0x1000));
    assert_eq!(little_endian_u64(&payload, 16), Some(0x3000));
    assert_eq!(little_endian_u64(&payload, 24), Some(0x2000));
    assert_eq!(little_endian_u64(&payload, 32), Some(0));
    assert_eq!(descriptors, 0);

    frontend.set_vring_base(0, 3).expect("the available index");
    let (payload, descriptors) = transcript.expect(Request::SetVringBase);
    assert_eq!(payload, [0_u32.to_le_bytes(), 3_u32.to_le_bytes()].concat());
    assert_eq!(descriptors, 0);

    assert_eq!(frontend.get_vring_base(0).expect("the base"), 5);
    let (payload, _) = transcript.expect(Request::GetVringBase);
    assert_eq!(payload, [0_u32.to_le_bytes(), 0_u32.to_le_bytes()].concat());

    frontend.set_vring_kick(0).expect("the kick descriptor");
    let (payload, descriptors) = transcript.expect(Request::SetVringKick);
    assert_eq!(payload, 0_u64.to_le_bytes());
    assert_eq!(descriptors, 1);

    frontend.set_vring_call(0).expect("the call descriptor");
    let (payload, descriptors) = transcript.expect(Request::SetVringCall);
    assert_eq!(payload, 0_u64.to_le_bytes());
    assert_eq!(descriptors, 1);

    let protocol = frontend
        .get_protocol_features()
        .expect("the protocol features");
    let (payload, _) = transcript.expect(Request::GetProtocolFeatures);
    assert!(payload.is_empty());
    assert_eq!(protocol, answers.protocol_features);

    let negotiated = protocol_features();
    frontend
        .set_protocol_features(negotiated)
        .expect("the protocol features");
    let (payload, descriptors) = transcript.expect(Request::SetProtocolFeatures);
    assert_eq!(payload, negotiated.to_le_bytes());
    assert_eq!(descriptors, 0);

    let queue_num = frontend.get_queue_num().expect("the queue count");
    assert!(transcript.expect(Request::GetQueueNum).0.is_empty());
    assert_eq!(queue_num, answers.queue_num);

    frontend
        .set_vring_enable(0, true)
        .expect("the queue enable");
    let (payload, descriptors) = transcript.expect(Request::SetVringEnable);
    assert_eq!(payload, [0_u32.to_le_bytes(), 1_u32.to_le_bytes()].concat());
    assert_eq!(descriptors, 0);

    let config = frontend.get_config(1, 2).expect("the configuration");
    let (payload, _) = transcript.expect(Request::GetConfig);
    assert_eq!(config, answers.config[1..3].to_vec());
    assert_eq!(payload.len(), ConfigHeader::SIZE);
    assert_eq!(little_endian_u32(&payload, 0), Some(1));
    assert_eq!(little_endian_u32(&payload, 4), Some(2));
    assert_eq!(
        little_endian_u32(&payload, 8),
        Some(ConfigHeader::CONFIG_FLAG_WRITABLE)
    );

    frontend
        .set_config(1, ConfigHeader::CONFIG_FLAG_WRITABLE, &[9, 8])
        .expect("the configuration write");
    let (payload, descriptors) = transcript.expect(Request::SetConfig);
    assert_eq!(payload.len(), ConfigHeader::SIZE + 2);
    assert_eq!(little_endian_u32(&payload, 0), Some(1));
    assert_eq!(little_endian_u32(&payload, 4), Some(2));
    assert_eq!(
        little_endian_u32(&payload, 8),
        Some(ConfigHeader::CONFIG_FLAG_WRITABLE)
    );
    assert_eq!(&payload[ConfigHeader::SIZE..], &[9_u8, 8][..]);
    assert_eq!(descriptors, 0);

    frontend.vring_kick(0).expect("the in-band kick");
    let (payload, descriptors) = transcript.expect(Request::VringKick);
    assert_eq!(payload, [0_u32.to_le_bytes(), 0_u32.to_le_bytes()].concat());
    assert_eq!(descriptors, 0);

    assert_eq!(transcript.count, 18);
}
