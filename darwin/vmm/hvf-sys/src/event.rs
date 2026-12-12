// SPDX-License-Identifier: GPL-2.0-or-later
//! The event queue the device notifications reach the run loop through.
//!
//! One OS thread blocks in `kevent` on this queue. A descriptor becomes ready
//! there, the thread records the target vCPU's pending line, and then wakes
//! that vCPU the way its state calls for.
//!
//! This module supplies the queue and its calls only. The thread that blocks in
//! [`EventQueue::wait`] is the call watcher in `vmm/src/run.rs`, which
//! `Machine::run` starts for the vhost-user front end's call descriptors; the
//! network receiver runs its own queue thread beside it. Nothing here starts a
//! thread.
//!
//! `kqueue(2)` and `kevent(2)` are Darwin calls. A host that does not carry
//! them answers [`Error::Unsupported`] the way the stub hypervisor backend
//! does, so the workspace's own checks build and run on such a host.

#![deny(clippy::undocumented_unsafe_blocks)]

use std::fmt;

use crate::hv::Error;

/// Whether a watched descriptor is read for events or written to.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Filter {
    /// `EVFILT_READ`: the descriptor has data to read.
    Read,
    /// `EVFILT_WRITE`: the descriptor accepts data.
    Write,
}

impl Filter {
    /// The filter's name, as `kqueue` spells it.
    pub fn name(self) -> &'static str {
        match self {
            Filter::Read => "EVFILT_READ",
            Filter::Write => "EVFILT_WRITE",
        }
    }

    /// The `EVFILT_*` value `sys/event.h` declares.
    #[cfg(target_vendor = "apple")]
    fn to_raw(self) -> i16 {
        match self {
            Filter::Read => ffi::EVFILT_READ,
            Filter::Write => ffi::EVFILT_WRITE,
        }
    }

    /// The filter an `EVFILT_*` value names, or `None` for a filter this
    /// queue does not watch.
    #[cfg(target_vendor = "apple")]
    fn from_raw(raw: i16) -> Option<Self> {
        match raw {
            ffi::EVFILT_READ => Some(Filter::Read),
            ffi::EVFILT_WRITE => Some(Filter::Write),
            _ => None,
        }
    }
}

/// One watch a descriptor is registered with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Watch {
    /// The descriptor to watch.
    pub fd: i32,
    /// What readiness means for it.
    pub filter: Filter,
}

/// A descriptor the queue reported ready.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Ready {
    /// The descriptor that became ready.
    pub fd: i32,
    /// The watch that reported it.
    pub filter: Filter,
}

/// The `kqueue` calls and the record `kevent` reads and writes.
///
/// `libc` carries both calls, but the record's layout is what the kernel
/// reads, so it is declared here beside the calls that take it. The test
/// below holds the layout and the flag values to `libc`'s declaration on the
/// host that runs it.
#[cfg(target_vendor = "apple")]
mod ffi {
    use std::ffi::c_void;

    /// `EVFILT_READ`: the descriptor has data to read.
    pub const EVFILT_READ: i16 = -1;
    /// `EVFILT_WRITE`: the descriptor accepts data.
    pub const EVFILT_WRITE: i16 = -2;
    /// `EV_ADD`: adds the watch and enables it.
    pub const EV_ADD: u16 = 0x1;
    /// `EV_DELETE`: removes the watch.
    pub const EV_DELETE: u16 = 0x2;

    /// `struct kevent` as `sys/event.h` lays it out.
    ///
    /// Darwin declares the record packed to four bytes. The fields before
    /// `data` total 16 bytes and the last two are 8-byte aligned, so a plain
    /// `repr(C)` record puts every field at the same offset with at least the
    /// alignment the header asks for.
    #[repr(C)]
    #[derive(Clone, Copy, Debug)]
    pub struct Kevent {
        pub ident: usize,
        pub filter: i16,
        pub flags: u16,
        pub fflags: u32,
        pub data: isize,
        pub udata: *mut c_void,
    }

    impl Kevent {
        /// A record with every field zero, which is where a change and a
        /// collected event start.
        pub const ZERO: Kevent = Kevent {
            ident: 0,
            filter: 0,
            flags: 0,
            fflags: 0,
            data: 0,
            udata: std::ptr::null_mut(),
        };
    }

    unsafe extern "C" {
        pub fn kqueue() -> libc::c_int;
        pub fn kevent(
            queue: libc::c_int,
            changes: *const Kevent,
            change_count: libc::c_int,
            events: *mut Kevent,
            event_count: libc::c_int,
            timeout: *const libc::timespec,
        ) -> libc::c_int;
    }
}

/// The event queue one OS thread blocks in.
#[derive(Debug)]
pub struct EventQueue {
    raw: i32,
}

impl EventQueue {
    /// Creates the queue.
    pub fn new() -> Result<Self, Error> {
        #[cfg(target_vendor = "apple")]
        {
            // SAFETY: the call takes no argument and creates a descriptor this
            // process owns; a negative answer is the only failure it reports.
            let raw = unsafe { ffi::kqueue() };
            if raw < 0 {
                return Err(failed("kqueue", std::io::Error::last_os_error()));
            }
            Ok(EventQueue { raw })
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            Err(Error::Unsupported { call: "kqueue" })
        }
    }

    /// The queue's descriptor, as `kevent` takes it.
    pub fn raw(&self) -> i32 {
        self.raw
    }

    /// Registers a watch.
    ///
    /// Registering a watch that is already present replaces it, which is what
    /// `EV_ADD` does.
    pub fn add(&self, watch: Watch) -> Result<(), Error> {
        #[cfg(target_vendor = "apple")]
        {
            self.change(watch, ffi::EV_ADD)
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            let _ = watch;
            Err(Error::Unsupported { call: "kevent" })
        }
    }

    /// Removes a watch.
    pub fn remove(&self, watch: Watch) -> Result<(), Error> {
        #[cfg(target_vendor = "apple")]
        {
            self.change(watch, ffi::EV_DELETE)
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            let _ = watch;
            Err(Error::Unsupported { call: "kevent" })
        }
    }

    /// Blocks until a watch is ready or `timeout` elapses.
    ///
    /// The ready watches are written to `ready` and the number written is
    /// answered. A zero answers that the timeout elapsed first; `None` waits
    /// without one.
    pub fn wait(&self, ready: &mut [Ready], timeout: Option<Duration>) -> Result<usize, Error> {
        #[cfg(target_vendor = "apple")]
        {
            self.collect(ready, timeout)
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            let _ = (ready, timeout);
            Err(Error::Unsupported { call: "kevent" })
        }
    }
}

#[cfg(target_vendor = "apple")]
impl EventQueue {
    /// Applies one change, without collecting an event the change could
    /// report.
    fn change(&self, watch: Watch, flags: u16) -> Result<(), Error> {
        let change = ffi::Kevent {
            ident: watch.fd as usize,
            filter: watch.filter.to_raw(),
            flags,
            ..ffi::Kevent::ZERO
        };
        loop {
            // SAFETY: the queue and the one change are live for the call, no
            // event list is passed, and a call without one does not block.
            let answer = unsafe {
                ffi::kevent(
                    self.raw,
                    &change,
                    1,
                    std::ptr::null_mut(),
                    0,
                    std::ptr::null(),
                )
            };
            if answer >= 0 {
                return Ok(());
            }
            let error = std::io::Error::last_os_error();
            if error.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return Err(failed("kevent", error));
        }
    }

    /// Blocks in `kevent` and writes what it reports into `ready`.
    fn collect(&self, ready: &mut [Ready], timeout: Option<Duration>) -> Result<usize, Error> {
        if ready.is_empty() {
            return Ok(0);
        }
        let capacity = libc::c_int::try_from(ready.len()).unwrap_or(libc::c_int::MAX);
        let mut events = vec![ffi::Kevent::ZERO; ready.len()];
        let deadline = timeout.map(|timeout| std::time::Instant::now() + timeout);
        loop {
            let remaining = deadline.map(|deadline| {
                timespec(deadline.saturating_duration_since(std::time::Instant::now()))
            });
            let remaining = remaining.as_ref();
            // SAFETY: the queue and the event buffer are live for the call,
            // the buffer holds the `capacity` records the count names, the
            // change list is absent, and the timeout pointer names a live
            // local whenever there is a deadline.
            let answer = unsafe {
                ffi::kevent(
                    self.raw,
                    std::ptr::null(),
                    0,
                    events.as_mut_ptr(),
                    capacity,
                    remaining.map_or(std::ptr::null(), |remaining| {
                        remaining as *const libc::timespec
                    }),
                )
            };
            if answer >= 0 {
                return Ok(report(&events[..answer as usize], ready));
            }
            // A signal that interrupts the wait is not an answer: the deadline
            // is recomputed and the wait resumes.
            let error = std::io::Error::last_os_error();
            if error.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return Err(failed("kevent", error));
        }
    }
}

impl Drop for EventQueue {
    fn drop(&mut self) {
        #[cfg(target_vendor = "apple")]
        {
            // SAFETY: the queue owns `raw` alone, and the descriptor is the one
            // this process's `kqueue` call returned for it.
            unsafe {
                libc::close(self.raw);
            }
        }
    }
}

/// Writes the ready events into `ready` and answers how many were written.
#[cfg(target_vendor = "apple")]
fn report(events: &[ffi::Kevent], ready: &mut [Ready]) -> usize {
    let mut written = 0;
    for event in events {
        let Some(filter) = Filter::from_raw(event.filter) else {
            continue;
        };
        ready[written] = Ready {
            fd: event.ident as i32,
            filter,
        };
        written += 1;
    }
    written
}

/// The timeout `kevent` waits for.
#[cfg(target_vendor = "apple")]
fn timespec(duration: Duration) -> libc::timespec {
    libc::timespec {
        tv_sec: libc::time_t::try_from(duration.as_secs()).unwrap_or(libc::time_t::MAX),
        tv_nsec: i64::from(duration.subsec_nanos()),
    }
}

/// The error a failed call reports, with the `errno` it left.
#[cfg(target_vendor = "apple")]
fn failed(call: &'static str, error: std::io::Error) -> Error {
    Error::Failed {
        call,
        code: error
            .raw_os_error()
            .and_then(|code| u64::try_from(code).ok())
            .unwrap_or(0),
    }
}

/// A duration the wait is bounded by.
pub type Duration = std::time::Duration;

impl fmt::Display for Ready {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "{} became ready on {}",
            self.fd,
            self.filter.name()
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_ready_event_names_the_descriptor_and_the_filter_that_reported_it() {
        let ready = Ready {
            fd: 7,
            filter: Filter::Read,
        };
        assert_eq!(ready.to_string(), "7 became ready on EVFILT_READ");
    }

    /// A host without `kqueue` answers the same `Unsupported` a caller decides
    /// on for a stub hypervisor call, and names the call it did not make.
    #[cfg(not(target_vendor = "apple"))]
    #[test]
    fn a_host_without_kqueue_names_the_call_it_does_not_carry() {
        assert!(matches!(
            EventQueue::new(),
            Err(Error::Unsupported { call: "kqueue" })
        ));
        // `new` is the only constructor and it never returns a queue here, so
        // a value built directly is what pins the three calls it does not
        // reach.
        let queue = EventQueue { raw: -1 };
        let watch = Watch {
            fd: 0,
            filter: Filter::Read,
        };
        assert!(matches!(
            queue.add(watch),
            Err(Error::Unsupported { call: "kevent" })
        ));
        assert!(matches!(
            queue.remove(watch),
            Err(Error::Unsupported { call: "kevent" })
        ));
        assert!(matches!(
            queue.wait(&mut [], None),
            Err(Error::Unsupported { call: "kevent" })
        ));
    }

    /// The record this crate passes to `kevent` has the layout and the filter
    /// and flag values `sys/event.h` declares.
    #[cfg(target_vendor = "apple")]
    #[test]
    fn the_event_record_matches_the_platform_declaration() {
        use std::mem::{offset_of, size_of};

        assert_eq!(size_of::<ffi::Kevent>(), size_of::<libc::kevent>());
        assert_eq!(
            offset_of!(ffi::Kevent, ident),
            offset_of!(libc::kevent, ident)
        );
        assert_eq!(
            offset_of!(ffi::Kevent, filter),
            offset_of!(libc::kevent, filter)
        );
        assert_eq!(
            offset_of!(ffi::Kevent, flags),
            offset_of!(libc::kevent, flags)
        );
        assert_eq!(
            offset_of!(ffi::Kevent, fflags),
            offset_of!(libc::kevent, fflags)
        );
        assert_eq!(
            offset_of!(ffi::Kevent, data),
            offset_of!(libc::kevent, data)
        );
        assert_eq!(
            offset_of!(ffi::Kevent, udata),
            offset_of!(libc::kevent, udata)
        );
        assert_eq!(ffi::EVFILT_READ, libc::EVFILT_READ);
        assert_eq!(ffi::EVFILT_WRITE, libc::EVFILT_WRITE);
        assert_eq!(ffi::EV_ADD, libc::EV_ADD);
        assert_eq!(ffi::EV_DELETE, libc::EV_DELETE);
    }

    /// Two watched socketpair ends, one written, and exactly that one is
    /// reported; a removed watch stops being reported and the next wait ends
    /// on its timeout with nothing ready.
    ///
    /// It runs on an Apple host and is compiled out on the host that checks
    /// this workspace's Linux build.
    #[cfg(target_vendor = "apple")]
    #[test]
    fn a_ready_socketpair_end_is_reported_and_the_other_is_not() {
        use std::io::{Read, Write};
        use std::os::fd::AsRawFd;
        use std::os::unix::net::UnixStream;

        let queue = EventQueue::new().expect("the host carries kqueue");
        let (mut watched, mut watched_peer) = UnixStream::pair().expect("the first socketpair");
        let (other, _other_peer) = UnixStream::pair().expect("the second socketpair");
        let watched_watch = Watch {
            fd: watched.as_raw_fd(),
            filter: Filter::Read,
        };
        let other_watch = Watch {
            fd: other.as_raw_fd(),
            filter: Filter::Read,
        };
        queue
            .add(watched_watch)
            .expect("the first end is watchable");
        queue.add(other_watch).expect("the second end is watchable");

        watched_peer.write_all(b"kick").expect("the peer writes");
        let mut ready = [Ready {
            fd: -1,
            filter: Filter::Write,
        }; 4];
        let count = queue
            .wait(&mut ready, Some(Duration::from_secs(5)))
            .expect("the wait is made");
        assert_eq!(count, 1, "only the written end is ready");
        assert_eq!(ready[0].fd, watched_watch.fd);
        assert_eq!(ready[0].filter, watched_watch.filter);

        let mut drained = [0_u8; 4];
        watched
            .read_exact(&mut drained)
            .expect("the kick is drained");
        queue.remove(other_watch).expect("the watch is removable");
        let count = queue
            .wait(&mut ready, Some(Duration::from_millis(20)))
            .expect("the wait is made");
        assert_eq!(count, 0, "nothing is ready after the drain and the removal");
    }
}
