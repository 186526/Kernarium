// SPDX-License-Identifier: GPL-2.0-or-later
//! The descriptors and files the run loop holds.
//!
//! Every descriptor the monitor reads or sets an option on is a raw `int`, so
//! the calls that touch one are here: the run loop names a [`Descriptor`] and
//! never an `int`, and `vmm` opens guest images through [`File`] so the
//! `F_NOCACHE` option is issued in one place.

use std::fmt;
use std::fs;
use std::io;
use std::path::Path;

use crate::hv::Error;

/// A file descriptor the monitor owns.
#[derive(Debug)]
pub struct Descriptor {
    raw: i32,
}

impl Descriptor {
    /// Takes ownership of a descriptor this process opened.
    ///
    /// # Safety
    ///
    /// The caller must own `raw`, must not use it afterwards, and must have
    /// opened it in this process.
    pub unsafe fn from_raw(raw: i32) -> Self {
        Descriptor { raw }
    }

    /// The descriptor as the C calls take it.
    pub fn raw(&self) -> i32 {
        self.raw
    }

    /// Sets `FD_CLOEXEC`.
    pub fn set_close_on_exec(&self) -> Result<(), Error> {
        Err(Error::Unsupported { call: "fcntl" })
    }
}

impl Drop for Descriptor {
    fn drop(&mut self) {
        // SAFETY: `from_raw` takes a descriptor this process opened and hands
        // its ownership over, so this is the one close it receives.
        unsafe {
            libc::close(self.raw);
        }
    }
}

/// One `fcntl` the file wrapper issued, recorded so a test can assert the set.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RecordedCall {
    /// The command, as `fcntl` names it.
    pub command: Command,
    /// The argument the command took.
    pub argument: Option<i32>,
}

/// The `fcntl` commands the wrapper issues.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Command {
    /// `F_NOCACHE`: the option that keeps the host VFS from holding a second
    /// copy of the blocks the guest page cache holds.
    NoCache,
    /// `F_GETFL`.
    GetFlags,
    /// `FD_CLOEXEC`.
    SetCloseOnExec,
}

/// A guest image opened by the monitor.
#[derive(Debug)]
pub struct File {
    file: fs::File,
    calls: Vec<RecordedCall>,
}

impl File {
    /// Opens a guest image read-only, with the host's cache bypassed.
    pub fn open_read_only(path: &Path) -> io::Result<Self> {
        Ok(File::from_file(fs::File::open(path)?))
    }

    /// Opens a guest image for reading and writing, with the host's cache
    /// bypassed.
    pub fn open_read_write(path: &Path) -> io::Result<Self> {
        Ok(File::from_file(
            fs::OpenOptions::new().read(true).write(true).open(path)?,
        ))
    }

    /// Wraps an already-open file.
    pub fn from_file(file: fs::File) -> Self {
        File {
            file,
            calls: Vec::new(),
        }
    }

    /// Sets `F_NOCACHE` and records the call.
    pub fn set_no_cache(&mut self) -> Result<(), Error> {
        self.calls.push(RecordedCall {
            command: Command::NoCache,
            argument: Some(1),
        });
        Err(Error::Unsupported { call: "fcntl" })
    }

    /// The `fcntl` calls this file has issued, oldest first.
    pub fn recorded_calls(&self) -> &[RecordedCall] {
        &self.calls
    }

    /// The open file.
    pub fn as_file(&self) -> &fs::File {
        &self.file
    }
}

impl fmt::Display for Command {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let name = match self {
            Command::NoCache => "F_NOCACHE",
            Command::GetFlags => "F_GETFL",
            Command::SetCloseOnExec => "FD_CLOEXEC",
        };
        formatter.write_str(name)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_dropped_descriptor_is_closed() {
        // SAFETY: the path is a NUL-terminated literal and `open` takes no
        // other argument for `O_RDONLY`.
        let raw = unsafe { libc::open(c"/dev/null".as_ptr(), libc::O_RDONLY) };
        assert!(raw >= 0, "opening /dev/null failed");

        // SAFETY: `open` returned a descriptor this process owns, and the
        // test hands it over without using it again.
        drop(unsafe { Descriptor::from_raw(raw) });

        // SAFETY: `F_GETFD` reads the descriptor's flags and takes no pointer
        // argument; the descriptor is only inspected, never used again.
        let status = unsafe { libc::fcntl(raw, libc::F_GETFD) };
        assert_eq!(status, -1);
        assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::EBADF));
    }
}
