// SPDX-License-Identifier: GPL-2.0-or-later
//! The vhost-user front end: one Unix socket per device.
//!
//! The protocol layer is [`frontend`]. This module owns the socket: the
//! connect, the reconnect, and the descriptor it passes to the device server.
//! The device side owns only the accepted connection.

use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::{Error, Result};

pub mod frontend;

/// How long one connect attempt waits before it is reported.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

/// One device's connected socket.
#[derive(Debug)]
pub struct Connection {
    path: PathBuf,
    stream: UnixStream,
}

impl Connection {
    /// Connects to the device server listening on `path`.
    pub fn connect(path: &Path) -> Result<Self> {
        let stream = UnixStream::connect(path).map_err(|source| Error::Device {
            device: path.display().to_string(),
            source: Box::new(Error::Io(source)),
        })?;
        stream
            .set_read_timeout(Some(CONNECT_TIMEOUT))
            .map_err(Error::Io)?;
        Ok(Connection {
            path: path.to_path_buf(),
            stream,
        })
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

#[cfg(test)]
mod tests {
    use std::os::unix::net::UnixListener;

    use super::*;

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
}
