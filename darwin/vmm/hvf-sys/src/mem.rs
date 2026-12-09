// SPDX-License-Identifier: GPL-2.0-or-later
//! Guest RAM as the hypervisor sees it.
//!
//! The mapping a vCPU reads and writes is established over one host
//! allocation, and the whole allocation must be one VM object: a chunk of
//! object-less memory that the host wires gets a private object of its own,
//! which the host never treats as reusable. The two calls that give a range
//! one object take Mach ports and raw addresses, so they live here.

use std::fmt;

use crate::hv::Error;

/// The alignment `hv_vm_map` requires of a mapping: the host page size.
pub const HOST_PAGE_SIZE: usize = 16 * 1024;

/// The host page size this build maps at.
pub fn host_page_size() -> Result<usize, Error> {
    Err(Error::Unsupported {
        call: "host_page_size",
    })
}

/// `length` rounded up to a whole number of host pages.
pub fn page_aligned_length(length: usize) -> usize {
    length.div_ceil(HOST_PAGE_SIZE) * HOST_PAGE_SIZE
}

/// Whether `length` is a whole number of host pages.
pub fn is_page_aligned(length: usize) -> bool {
    length % HOST_PAGE_SIZE == 0
}

/// Gives a host range one VM object, then releases the alias that forced it.
///
/// The alias is a temporary: it is released before the range is handed on, so
/// no address derived from it outlives this call.
pub fn give_one_vm_object(_range: &mut [u8]) -> Result<(), Error> {
    Err(Error::Unsupported { call: "vm_remap" })
}

/// A guest RAM range and the host range that backs it.
#[derive(Clone, Copy)]
pub struct HostRange {
    /// The guest physical address the range starts at.
    pub guest_address: u64,
    /// The host address of the same range.
    pub host_address: *mut u8,
    /// The range's length, a whole number of host pages.
    pub length: usize,
}

impl fmt::Debug for HostRange {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("HostRange")
            .field("guest_address", &format_args!("{:#x}", self.guest_address))
            .field("host_address", &self.host_address)
            .field("length", &self.length)
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_length_rounds_up_to_whole_host_pages() {
        assert_eq!(page_aligned_length(1), HOST_PAGE_SIZE);
        assert_eq!(page_aligned_length(HOST_PAGE_SIZE), HOST_PAGE_SIZE);
        assert_eq!(page_aligned_length(HOST_PAGE_SIZE + 1), 2 * HOST_PAGE_SIZE);
        assert!(is_page_aligned(page_aligned_length(12345)));
    }
}
