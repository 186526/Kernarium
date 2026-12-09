// SPDX-License-Identifier: GPL-2.0-or-later
//! The four C entry points the guest network rides on, behind safe functions.
//!
//! `darwin/device/network/device.cpp` defines them and
//! `darwin/include/uml_darwin_network.h` declares them; this crate is the only
//! Rust code that names one. Each call answers a length, zero when nothing is
//! pending, and a negative `errno` on failure, so a caller never reads `errno`
//! itself.
//!
//! Whether the imports are linked is a `cfg` that `build.rs` selects. A shipped
//! slice sets `NET_SYS_PROVIDER=linked` and reaches the device layer's
//! definitions; anything else compiles the stub, which answers the same
//! `ENOTSUP` a host without a provider reports, so the workspace's own
//! `cargo test` links without a device layer.

use std::fmt;

/// The largest Ethernet frame the bridge carries, which also sizes each slot
/// of the provider's receive and transmit rings.
pub const FRAME_SIZE: usize = 2048;

/// The value the stub answers: `ENOTSUP` as a negative code.
pub const NOT_SUPPORTED: i32 = -45;

/// A call that did not succeed, with the negative code the provider answered.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Error {
    call: &'static str,
    code: i32,
}

impl Error {
    /// The code, which is a negative `errno`.
    pub fn code(self) -> i32 {
        self.code
    }

    /// Whether no provider is linked, so the guest has no network here.
    pub fn is_not_supported(self) -> bool {
        self.code == NOT_SUPPORTED
    }
}

impl fmt::Display for Error {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "{} failed with {}",
            self.call,
            std::io::Error::from_raw_os_error(-self.code)
        )
    }
}

impl std::error::Error for Error {}

/// The MAC address the provider answers `open` with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MacAddress([u8; 6]);

impl MacAddress {
    /// The six octets.
    pub fn octets(&self) -> [u8; 6] {
        self.0
    }

    /// Builds an address from six octets.
    pub fn new(octets: [u8; 6]) -> Self {
        MacAddress(octets)
    }
}

/// The provider's four calls.
///
/// The value holds nothing: the provider is one process-wide instance the
/// device layer owns, and this is the handle to its entry points.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Provider;

impl Provider {
    /// Opens the provider and answers its MAC address and MTU.
    pub fn open(&self) -> Result<(MacAddress, u32), Error> {
        backend::open()
    }

    /// The descriptor that becomes readable when the provider has frames.
    pub fn irq_fd(&self) -> Result<i32, Error> {
        backend::irq_fd()
    }

    /// Reads one whole Ethernet frame, answering its length, zero when no
    /// frame is pending, and a negative `errno` on failure. A frame longer
    /// than `buffer` answers `-EMSGSIZE`, which ends a drain rather than
    /// retrying the same frame.
    pub fn read(&self, buffer: &mut [u8]) -> Result<usize, Error> {
        backend::read(buffer)
    }

    /// Writes one whole Ethernet frame.
    pub fn write(&self, frame: &[u8]) -> Result<(), Error> {
        backend::write(frame)
    }
}

#[cfg(net_provider = "linked")]
mod backend {
    use libc::{c_int, c_uint, c_ulong};

    use super::{Error, FRAME_SIZE, MacAddress};

    unsafe extern "C" {
        fn darwin_uml_net_open(mac: *mut u8, mtu: *mut c_uint) -> c_int;
        fn darwin_uml_net_irq_fd() -> c_int;
        fn darwin_uml_net_read(buffer: *mut u8, capacity: c_ulong) -> c_int;
        fn darwin_uml_net_write(buffer: *const u8, length: c_ulong) -> c_int;
    }

    fn check(call: &'static str, answer: c_int) -> Result<c_int, Error> {
        if answer < 0 {
            Err(Error { call, code: answer })
        } else {
            Ok(answer)
        }
    }

    pub(super) fn open() -> Result<(MacAddress, u32), Error> {
        let mut mac = [0_u8; 6];
        let mut mtu: c_uint = 0;
        // SAFETY: both pointers name live local storage this call owns, and
        // the entry point writes at most six octets and one `unsigned int`.
        let answer = unsafe { darwin_uml_net_open(mac.as_mut_ptr(), &mut mtu) };
        check("darwin_uml_net_open", answer)?;
        Ok((MacAddress::new(mac), mtu))
    }

    pub(super) fn irq_fd() -> Result<i32, Error> {
        // SAFETY: the entry point takes no argument and answers a descriptor.
        let answer = unsafe { darwin_uml_net_irq_fd() };
        if answer < 0 {
            return Err(Error {
                call: "darwin_uml_net_irq_fd",
                code: answer,
            });
        }
        Ok(answer)
    }

    pub(super) fn read(buffer: &mut [u8]) -> Result<usize, Error> {
        let capacity = buffer.len().min(FRAME_SIZE) as c_ulong;
        // SAFETY: the pointer and the length describe the same live slice, and
        // the entry point writes no more than `capacity` octets.
        let answer = unsafe { darwin_uml_net_read(buffer.as_mut_ptr(), capacity) };
        let answer = check("darwin_uml_net_read", answer)?;
        Ok(usize::try_from(answer).unwrap_or(0))
    }

    pub(super) fn write(frame: &[u8]) -> Result<(), Error> {
        let length = frame.len() as c_ulong;
        // SAFETY: the pointer and the length describe the same live slice,
        // which the entry point only reads.
        let answer = unsafe { darwin_uml_net_write(frame.as_ptr(), length) };
        check("darwin_uml_net_write", answer)?;
        Ok(())
    }
}

#[cfg(net_provider = "stub")]
mod backend {
    use super::{Error, MacAddress, NOT_SUPPORTED};

    const fn unsupported(call: &'static str) -> Error {
        Error {
            call,
            code: NOT_SUPPORTED,
        }
    }

    pub(super) fn open() -> Result<(MacAddress, u32), Error> {
        Err(unsupported("darwin_uml_net_open"))
    }

    pub(super) fn irq_fd() -> Result<i32, Error> {
        Err(unsupported("darwin_uml_net_irq_fd"))
    }

    pub(super) fn read(_buffer: &mut [u8]) -> Result<usize, Error> {
        Err(unsupported("darwin_uml_net_read"))
    }

    pub(super) fn write(_frame: &[u8]) -> Result<(), Error> {
        Err(unsupported("darwin_uml_net_write"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stub_provider_answers_the_code_a_host_without_one_answers() {
        let error = Provider.open().expect_err("a stub provider has no network");
        assert_eq!(error.code(), NOT_SUPPORTED);
        assert!(error.is_not_supported());
        assert!(error.to_string().contains("darwin_uml_net_open"));
    }

    #[test]
    fn every_call_answers_its_own_name() {
        let provider = Provider;
        assert!(
            provider
                .irq_fd()
                .unwrap_err()
                .to_string()
                .contains("darwin_uml_net_irq_fd")
        );
        assert!(
            provider
                .read(&mut [0_u8; FRAME_SIZE])
                .unwrap_err()
                .to_string()
                .contains("darwin_uml_net_read")
        );
        assert!(
            provider
                .write(&[0_u8; 64])
                .unwrap_err()
                .to_string()
                .contains("darwin_uml_net_write")
        );
    }
}
