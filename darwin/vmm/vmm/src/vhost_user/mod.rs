// SPDX-License-Identifier: GPL-2.0-or-later
//! The vhost-user front end: one Unix socket per device.
//!
//! The protocol layer is [`frontend`]. This module owns the sockets: the
//! connect, the reconnect, the frames those sockets carry, and the
//! notification pair each queue hands the device server in place of an
//! `eventfd`, which Darwin does not have.

use std::io::{self, Read, Write};
use std::os::fd::RawFd;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use vmm_sys_util::sock_ctrl_msg::ScmSocket;

use crate::{Error, Result};

pub mod frontend;

use frontend::{Header, MAXIMUM_PAYLOAD, VERSION, VERSION_MASK};

/// How long one read from a connected device server waits before it is
/// reported as timed out.
///
/// The constant bounds the reads that follow a connect, not the connect
/// itself: `UnixStream::connect` on a Unix socket has no deadline to set, and
/// the kernel answers it as soon as the listener's backlog accepts the
/// connection or the path has no listener.
pub const READ_TIMEOUT: Duration = Duration::from_secs(5);

/// The bytes the device server writes for one used-ring notification.
///
/// The server writes one `u64` per call, so the front end counts a
/// notification only when it has read that many bytes.
pub const CALL_NOTIFICATION_SIZE: usize = 8;

/// One device's connected socket.
#[derive(Debug)]
pub struct Connection {
    path: PathBuf,
    stream: UnixStream,
}

fn open(path: &Path) -> Result<UnixStream> {
    let stream = UnixStream::connect(path).map_err(|source| Error::Device {
        device: path.display().to_string(),
        source: Box::new(Error::Io(source)),
    })?;
    stream
        .set_read_timeout(Some(READ_TIMEOUT))
        .map_err(Error::Io)?;
    Ok(stream)
}

impl Connection {
    /// Connects to the device server listening on `path`.
    pub fn connect(path: &Path) -> Result<Self> {
        Ok(Connection {
            path: path.to_path_buf(),
            stream: open(path)?,
        })
    }

    /// Replaces the socket with a fresh connection to the same path, which is
    /// what a restarted device server needs. This makes one attempt and
    /// reports its error; the caller replays the requests that describe the
    /// device's state afterwards, because the front end does not keep them.
    pub fn reconnect(&mut self) -> Result<()> {
        self.stream = open(&self.path)?;
        Ok(())
    }

    /// The path the connection was made to.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The connected socket, which the device server serves.
    pub fn stream(&self) -> &UnixStream {
        &self.stream
    }

    /// The connected socket, handed to whoever takes ownership of it.
    pub fn into_stream(self) -> UnixStream {
        self.stream
    }
}

/// One queue's notification descriptors.
///
/// Darwin has no `eventfd(2)`, so each direction is one end of a socketpair:
/// the front end writes a kick the device server drains until `EAGAIN`, and
/// reads the eight-byte notification the server writes. Both ends the front
/// end keeps are non-blocking, so a queue cannot stall the run loop; a kick
/// the pair cannot take is dropped, because the server rescans the ring after
/// its last successful read.
#[derive(Debug)]
pub struct Queue {
    index: u32,
    kick: UnixStream,
    call: UnixStream,
    kick_descriptor: Option<UnixStream>,
    call_descriptor: Option<UnixStream>,
    calls: [u8; CALL_NOTIFICATION_SIZE],
    calls_read: usize,
}

impl Queue {
    /// Creates the pair a queue that is not yet configured needs.
    pub fn new(index: u32) -> Result<Self> {
        let (kick_descriptor, kick) = UnixStream::pair().map_err(Error::Io)?;
        let (call, call_descriptor) = UnixStream::pair().map_err(Error::Io)?;
        kick.set_nonblocking(true).map_err(Error::Io)?;
        call.set_nonblocking(true).map_err(Error::Io)?;
        Ok(Queue {
            index,
            kick,
            call,
            kick_descriptor: Some(kick_descriptor),
            call_descriptor: Some(call_descriptor),
            calls: [0; CALL_NOTIFICATION_SIZE],
            calls_read: 0,
        })
    }

    /// The queue index the device server knows this queue by.
    pub fn index(&self) -> u32 {
        self.index
    }

    /// Writes one kick, or reports that the pair is full for now.
    ///
    /// A full pair is not an error: the server drains what is already there
    /// and rescans the ring, which now holds the request the kick announced.
    /// A call the host interrupted wrote nothing, so it is retried rather
    /// than reported as a drop.
    pub fn kick(&self) -> io::Result<bool> {
        loop {
            match (&self.kick).write(&1_u64.to_le_bytes()) {
                Ok(written) => return Ok(written == CALL_NOTIFICATION_SIZE),
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(false),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error),
            }
        }
    }

    /// Reads the used-ring notifications the server has written, and reports
    /// how many it found.
    ///
    /// A read may end between two notifications, so the bytes of one are kept
    /// until its last byte arrives rather than counted from a partial read.
    /// A pair whose server closed also answers 0, because there is nothing
    /// left to read; the closure is reported to the watcher through
    /// [`Drained::closed`], and this answer keeps its count.
    pub fn drain_calls(&mut self) -> io::Result<usize> {
        Ok(drain_notifications(&self.call, &mut self.calls, &mut self.calls_read)?.notifications)
    }

    /// The reading end of the call pair, handed to the thread that watches it.
    ///
    /// The thread owns the clone and blocks on it in its event queue; this
    /// queue keeps its own end, so [`drain_calls`](Self::drain_calls) still
    /// answers a server that wrote before the thread was started. The clone
    /// shares the pair's non-blocking state.
    pub fn call_reader(&self) -> io::Result<UnixStream> {
        self.call.try_clone()
    }

    /// The descriptor `SET_VRING_KICK` hands over, which is available once.
    pub(crate) fn take_kick_descriptor(&mut self) -> Option<UnixStream> {
        self.kick_descriptor.take()
    }

    /// The descriptor `SET_VRING_CALL` hands over, which is available once.
    pub(crate) fn take_call_descriptor(&mut self) -> Option<UnixStream> {
        self.call_descriptor.take()
    }
}

/// What one drain of a call descriptor found.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct Drained {
    /// How many whole notifications the drain counted.
    pub(crate) notifications: usize,
    /// Whether the peer had closed, so no further notification can arrive.
    pub(crate) closed: bool,
}

/// Reads the used-ring notifications on `stream`, and reports how many it
/// found and whether the peer had closed.
///
/// This is the body both readers run: the queue's own
/// [`drain_calls`](Queue::drain_calls) and the thread that watches the call
/// descriptor, which owns a clone of the same socket.
///
/// A closed peer must not pass for an idle one. The call pair has exactly one
/// writer, the device server, so end-of-file means no notification can ever
/// arrive on it again. A socket in that state stays readable under
/// `EVFILT_READ`, so a caller that waits on it again wakes at once and spins;
/// the watcher therefore ends the run instead of treating the readiness as
/// nothing to serve.
pub(crate) fn drain_notifications(
    stream: &UnixStream,
    calls: &mut [u8; CALL_NOTIFICATION_SIZE],
    calls_read: &mut usize,
) -> io::Result<Drained> {
    let mut stream = stream;
    let mut scratch = [0_u8; 64];
    let mut notifications = 0;
    loop {
        match stream.read(&mut scratch) {
            Ok(0) => {
                return Ok(Drained {
                    notifications,
                    closed: true,
                });
            }
            Ok(count) => {
                let mut copied = 0;
                while copied < count {
                    let wanted = CALL_NOTIFICATION_SIZE - *calls_read;
                    let taken = wanted.min(count - copied);
                    calls[*calls_read..*calls_read + taken]
                        .copy_from_slice(&scratch[copied..copied + taken]);
                    *calls_read += taken;
                    copied += taken;
                    if *calls_read == CALL_NOTIFICATION_SIZE {
                        notifications += 1;
                        *calls_read = 0;
                    }
                }
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                return Ok(Drained {
                    notifications,
                    closed: false,
                });
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
}

/// Writes every byte, retrying only a call the host interrupted.
fn write_all(mut stream: &UnixStream, bytes: &[u8]) -> io::Result<()> {
    let mut written = 0;
    while written < bytes.len() {
        match stream.write(&bytes[written..]) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(count) => written += count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

/// Sends one message, with the descriptors the request carries.
///
/// The header and payload travel as one frame, so a descriptor reaches the
/// server with the first byte of the message that names it. A frame that the
/// first call writes only in part is finished by plain writes; its
/// descriptors were already delivered.
pub(crate) fn send_frame(
    stream: &UnixStream,
    header: &Header,
    payload: &[u8],
    descriptors: &[RawFd],
) -> Result<()> {
    let mut frame = Vec::with_capacity(frontend::HEADER_SIZE + payload.len());
    frame.extend_from_slice(&header.encode());
    frame.extend_from_slice(payload);
    if descriptors.is_empty() {
        write_all(stream, &frame).map_err(Error::Io)?;
        return Ok(());
    }
    let sent = loop {
        match stream.send_with_fds(&[frame.as_slice()], descriptors) {
            Ok(sent) => break sent,
            Err(error) if io::Error::from(error).kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(Error::Io(io::Error::from(error))),
        }
    };
    write_all(stream, &frame[sent..]).map_err(Error::Io)
}

/// Reads one message the device server sends, which carries no descriptor.
pub(crate) fn receive_frame(stream: &UnixStream) -> Result<(Header, Vec<u8>)> {
    let mut reader = stream;
    let mut header_bytes = [0_u8; frontend::HEADER_SIZE];
    reader.read_exact(&mut header_bytes).map_err(Error::Io)?;
    let header = Header::decode(&header_bytes).ok_or_else(|| {
        Error::InvalidConfiguration("vhost-user header cannot be decoded".to_string())
    })?;
    if header.flags & VERSION_MASK != VERSION {
        return Err(Error::InvalidConfiguration(format!(
            "vhost-user reply names version {}",
            header.flags & VERSION_MASK
        )));
    }
    if header.size as usize > MAXIMUM_PAYLOAD {
        return Err(Error::InvalidConfiguration(format!(
            "vhost-user reply carries {} bytes",
            header.size
        )));
    }
    let mut payload = vec![0_u8; header.size as usize];
    reader.read_exact(&mut payload).map_err(Error::Io)?;
    Ok((header, payload))
}

#[cfg(test)]
mod tests {
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixListener;

    use super::*;
    use crate::vhost_user::frontend::{FLAG_NEED_REPLY, FLAG_REPLY, Request};

    #[test]
    fn a_connection_reaches_a_listening_socket() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("device.sock");
        let listener = UnixListener::bind(&path).expect("a listening socket");

        let connection = Connection::connect(&path).expect("a connection");
        let (accepted, _) = listener.accept().expect("one connection");
        assert_eq!(
            accepted
                .local_addr()
                .expect("a local address")
                .as_pathname(),
            Some(path.as_path())
        );
        assert_eq!(connection.path(), path.as_path());
    }

    #[test]
    fn a_path_with_no_listener_is_reported_against_its_device() {
        let directory = tempfile::tempdir().expect("a temporary directory");
        let path = directory.path().join("absent.sock");
        let error = Connection::connect(&path).expect_err("no listener");
        assert!(matches!(error, Error::Device { .. }));
    }

    #[test]
    fn a_frame_round_trips_over_a_socketpair() {
        let (front_end, server) = UnixStream::pair().expect("a socketpair");
        let header = Header {
            request: Request::SetVringNum.code(),
            flags: VERSION | FLAG_NEED_REPLY,
            size: 8,
        };
        send_frame(&front_end, &header, &7_u64.to_le_bytes(), &[]).expect("one frame");

        let (received, payload) = receive_frame(&server).expect("the frame");
        assert_eq!(received, header);
        assert_eq!(payload, 7_u64.to_le_bytes());
        assert_eq!(received.request(), Request::SetVringNum);
    }

    #[test]
    fn a_frame_carries_one_descriptor() {
        let (front_end, server) = UnixStream::pair().expect("a socketpair");
        let (descriptor, peer) = UnixStream::pair().expect("a descriptor");
        let header = Header {
            request: Request::SetVringKick.code(),
            flags: VERSION | FLAG_NEED_REPLY,
            size: 8,
        };
        send_frame(
            &front_end,
            &header,
            &0_u64.to_le_bytes(),
            &[descriptor.as_raw_fd()],
        )
        .expect("one frame with a descriptor");

        let mut header_bytes = [0_u8; frontend::HEADER_SIZE];
        let (read, received) = server
            .recv_with_fd(&mut header_bytes)
            .expect("the header and its descriptor");
        assert_eq!(read, frontend::HEADER_SIZE);
        let received = received.expect("one descriptor");
        drop(received);
        let mut payload = [0_u8; 8];
        (&server).read_exact(&mut payload).expect("the payload");
        assert_eq!(payload, 0_u64.to_le_bytes());
        assert_eq!(Header::decode(&header_bytes), Some(header));
        drop(peer);
    }

    #[test]
    fn a_reply_names_the_version_in_its_flags() {
        let (front_end, server) = UnixStream::pair().expect("a socketpair");
        let header = Header {
            request: Request::GetFeatures.code(),
            flags: VERSION | FLAG_REPLY,
            size: 8,
        };
        send_frame(&server, &header, &0_u64.to_le_bytes(), &[]).expect("one reply");
        let (received, _) = receive_frame(&front_end).expect("the reply");
        assert!(received.is_reply());
        assert_eq!(received.flags & VERSION_MASK, VERSION);
    }
}
