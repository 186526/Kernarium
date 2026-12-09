// SPDX-License-Identifier: GPL-2.0-or-later
//! The one event queue every device notification and the stop request reach
//! the run loop through.
//!
//! One OS thread blocks in `kevent` on this queue. A descriptor becomes ready
//! there, the thread records the target vCPU's pending line, and then wakes
//! that vCPU the way its state calls for.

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

/// The event queue one OS thread blocks in.
#[derive(Debug)]
pub struct EventQueue {
    raw: i32,
}

impl EventQueue {
    /// Creates the queue.
    pub fn new() -> Result<Self, Error> {
        Err(Error::Unsupported { call: "kqueue" })
    }

    /// The queue's descriptor, as `kevent` takes it.
    pub fn raw(&self) -> i32 {
        self.raw
    }

    /// Registers a watch.
    pub fn add(&self, _watch: Watch) -> Result<(), Error> {
        Err(Error::Unsupported { call: "kevent" })
    }

    /// Removes a watch.
    pub fn remove(&self, _watch: Watch) -> Result<(), Error> {
        Err(Error::Unsupported { call: "kevent" })
    }

    /// Blocks until a watch is ready or `timeout` elapses.
    pub fn wait(&self, _ready: &mut [Ready], _timeout: Option<Duration>) -> Result<usize, Error> {
        Err(Error::Unsupported { call: "kevent" })
    }
}

impl Drop for EventQueue {
    fn drop(&mut self) {
        // SAFETY: the queue owns `raw` alone, and the descriptor is one this
        // process opened. On a host without `kqueue`, `new` returns before an
        // instance exists, so this is the single close of a queue that does.
        unsafe {
            libc::close(self.raw);
        }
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
}
