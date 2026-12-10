// SPDX-License-Identifier: GPL-2.0-or-later
//! Guest RAM as the hypervisor sees it.
//!
//! The mapping a vCPU reads and writes is established over one host
//! allocation, and the whole allocation must be one VM object: a chunk of
//! object-less memory that the host wires gets a private object of its own,
//! which the host never treats as reusable. The two calls that give a range
//! one object take Mach ports and raw addresses, so they live here.

use std::fmt;
use std::ptr;
use std::slice;

use vm_memory::{GuestAddress, GuestMemoryMmap, GuestRegionMmap, MmapRegion};

use crate::hv::Error;

/// The alignment `hv_vm_map` requires of a mapping: the host page size.
pub const HOST_PAGE_SIZE: usize = 16 * 1024;

/// The host page size of the two arm64 products.
///
/// The mapping uses the fixed constant [`HOST_PAGE_SIZE`], 16 KiB, which is
/// the page size of both arm64 products: macOS on Apple silicon and iOS. This
/// function reports the live value instead, which is that same 16 KiB on
/// those two products and 4 KiB on an Intel Mac. Every other host only builds
/// this crate for its lint and unit-test checks and maps nothing, so it
/// reports the 4 KiB page size of the one guest profile.
pub fn host_page_size() -> Result<usize, Error> {
    #[cfg(target_vendor = "apple")]
    {
        // SAFETY: `sysconf` reads no caller memory.
        let size = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        if size <= 0 {
            return Err(Error::Failed {
                call: "sysconf",
                code: size as u64,
            });
        }
        Ok(size as usize)
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        Ok(4096)
    }
}

/// `length` rounded up to a whole number of host pages.
pub fn page_aligned_length(length: usize) -> usize {
    length.div_ceil(HOST_PAGE_SIZE) * HOST_PAGE_SIZE
}

/// Whether `length` is a whole number of host pages.
pub fn is_page_aligned(length: usize) -> bool {
    length % HOST_PAGE_SIZE == 0
}

#[cfg(target_os = "macos")]
mod mach {
    use libc::{c_int, mach_port_t, vm_address_t, vm_inherit_t, vm_size_t};

    // Takes a host range and returns an alias to it.
    //
    // `libc` carries no binding for this call. `copy` is `boolean_t`, a
    // `c_uint` on x86-64 and a `c_int` on arm64; the only value passed here
    // is zero, which the two spell the same way.
    unsafe extern "C" {
        pub fn vm_remap(
            target_task: mach_port_t,
            target_address: *mut vm_address_t,
            size: vm_size_t,
            mask: vm_address_t,
            flags: c_int,
            src_task: mach_port_t,
            src_address: vm_address_t,
            copy: c_int,
            cur_protection: *mut c_int,
            max_protection: *mut c_int,
            inheritance: vm_inherit_t,
        ) -> c_int;
    }
}

/// Gives a host range one VM object, then releases the alias that forced it.
///
/// The alias is a temporary: it is released before the range is handed on, so
/// no address derived from it outlives this call. The host then wires the
/// range into the VM object it already has, which makes the range's pages the
/// ones the VM reuses when it needs frames from its own pool.
///
/// A failed call reports its error and leaves the range usable: the mapping
/// the caller establishes over it is unaffected, and only the footprint is
/// larger than it could be.
pub fn give_one_vm_object(range: &mut [u8]) -> Result<(), Error> {
    #[cfg(target_os = "macos")]
    {
        let length = range.len() as libc::vm_size_t;
        let mut alias: libc::vm_address_t = 0;
        let mut cur_protection: libc::c_int = 0;
        let mut max_protection: libc::c_int = 0;
        // SAFETY: every pointer is to a local this call owns, the source
        // address comes from a live slice of `length` bytes, and both tasks
        // are this task.
        #[allow(deprecated)]
        let result = unsafe {
            mach::vm_remap(
                libc::mach_task_self(),
                &mut alias,
                length,
                0,
                libc::VM_FLAGS_ANYWHERE,
                libc::mach_task_self(),
                range.as_mut_ptr() as libc::vm_address_t,
                0,
                &mut cur_protection,
                &mut max_protection,
                libc::VM_INHERIT_NONE as libc::vm_inherit_t,
            )
        };
        if result != libc::KERN_SUCCESS {
            return Err(Error::Failed {
                call: "vm_remap",
                code: result as u64,
            });
        }
        // The alias the call above made belongs to this task until it is
        // released, so a failed release leaves a mapping behind: retry once,
        // then release it through `munmap`, which also goes to
        // `vm_deallocate` on Darwin.
        // SAFETY: the alias is the address `vm_remap` just returned for this
        // task and this length, and nothing else refers to it.
        #[allow(deprecated)]
        let released = unsafe { libc::vm_deallocate(libc::mach_task_self(), alias, length) };
        if released != libc::KERN_SUCCESS {
            // SAFETY: the alias is live, unmapped, and owned by this task.
            #[allow(deprecated)]
            let retried = unsafe { libc::vm_deallocate(libc::mach_task_self(), alias, length) };
            if retried != libc::KERN_SUCCESS {
                // SAFETY: the alias is still live and this is the last
                // handle on it.
                unsafe {
                    libc::munmap(alias as *mut libc::c_void, length);
                }
            }
            return Err(Error::Failed {
                call: "vm_deallocate",
                code: released as u64,
            });
        }
        Ok(())
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = range;
        Ok(())
    }
}

/// The host memory a guest's RAM is mapped over.
///
/// One allocation backs the whole of guest RAM, so the mapping the guest sees
/// is one VM object from its first byte to its last. The allocation is
/// aligned to [`HOST_PAGE_SIZE`], zeroed by the host, and released when the
/// value is dropped.
pub struct GuestRam {
    mapping: *mut u8,
    mapped_length: usize,
    address: *mut u8,
    length: usize,
}

impl GuestRam {
    /// Allocates `bytes` of guest RAM, rounded up to whole host pages.
    ///
    /// Every supported target has a 64-bit address space, so the request is
    /// the length.
    pub fn allocate(bytes: u64) -> Result<Self, Error> {
        let requested = usize::try_from(bytes).map_err(|_| Error::Failed {
            call: "mmap",
            code: libc::EINVAL as u64,
        })?;
        let length = requested
            .checked_next_multiple_of(HOST_PAGE_SIZE)
            .ok_or(Error::Failed {
                call: "mmap",
                code: libc::EINVAL as u64,
            })?;
        let mapped_length = length.checked_add(HOST_PAGE_SIZE).ok_or(Error::Failed {
            call: "mmap",
            code: libc::EINVAL as u64,
        })?;
        // The request carries one spare host page so the range can be aligned
        // even on a host whose pages are smaller than `HOST_PAGE_SIZE`.
        // SAFETY: the address is null because the mapping is not fixed, and
        // the length is a whole number of pages. An anonymous private mapping
        // at offset zero needs no file descriptor.
        let mapping = unsafe {
            libc::mmap(
                ptr::null_mut(),
                mapped_length,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_ANONYMOUS | libc::MAP_PRIVATE,
                -1,
                0,
            )
        };
        if mapping == libc::MAP_FAILED {
            return Err(Error::Failed {
                call: "mmap",
                code: std::io::Error::last_os_error().raw_os_error().unwrap_or(0) as u64,
            });
        }
        let mapping = mapping as *mut u8;
        let aligned = (mapping as usize).next_multiple_of(HOST_PAGE_SIZE) as *mut u8;
        let ram = GuestRam {
            mapping,
            mapped_length,
            address: aligned,
            length,
        };
        // SAFETY: the aligned range lies inside the mapping above and is
        // writable. `give_one_vm_object` remaps exactly this range as a second
        // alias and releases that alias without reading through it, so no
        // other live slice reads or writes these bytes while `range` is held.
        let range = unsafe { slice::from_raw_parts_mut(ram.address, ram.length) };
        give_one_vm_object(range)?;
        Ok(ram)
    }

    /// The host address the allocation starts at.
    pub fn host_address(&self) -> *mut u8 {
        self.address
    }

    /// The allocation's length, a whole number of host pages.
    pub fn length(&self) -> usize {
        self.length
    }

    /// The allocation as a shared slice.
    pub fn as_slice(&self) -> &[u8] {
        // SAFETY: the allocation is live for as long as `self`, covers
        // `length` bytes, and is not written through this borrow.
        unsafe { slice::from_raw_parts(self.address, self.length) }
    }

    /// The allocation as a mutable slice.
    pub fn as_mut_slice(&mut self) -> &mut [u8] {
        // SAFETY: as above, and `&mut self` keeps any other borrow out.
        unsafe { slice::from_raw_parts_mut(self.address, self.length) }
    }

    /// The allocation as a guest memory map based at `guest_base`.
    ///
    /// A device that serves a queue reads and writes the rings the guest
    /// placed in this RAM, so it needs the addresses the guest wrote, which
    /// start at the guest-physical base the machine mapped the RAM at. The map
    /// borrows the allocation: it releases nothing when dropped, and the
    /// allocation must outlive every clone of it.
    ///
    /// The range is the live allocation, so the only refusal left is the
    /// wrapper treating the range as an invalid mapping.
    pub fn guest_memory(&self, guest_base: u64) -> Result<GuestMemoryMmap<()>, Error> {
        fn refused<E>(_: E) -> Error {
            Error::Failed {
                call: "mmap",
                code: libc::EINVAL as u64,
            }
        }
        // SAFETY: the range is the allocation this value holds, aligned to
        // `HOST_PAGE_SIZE` and therefore to the live host page size, and it is
        // backed by the anonymous private mapping `allocate` made with these
        // protections and flags. `MmapRegion` records the range without owning
        // it, so dropping the map leaves the allocation to `GuestRam`.
        let region = unsafe {
            MmapRegion::build_raw(
                self.address,
                self.length,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_ANONYMOUS | libc::MAP_PRIVATE,
            )
        }
        .map_err(refused)?;
        let region =
            GuestRegionMmap::new(region, GuestAddress(guest_base)).ok_or_else(|| refused(()))?;
        GuestMemoryMmap::from_regions(vec![region]).map_err(refused)
    }
}

impl fmt::Debug for GuestRam {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("GuestRam")
            .field("address", &self.address)
            .field("length", &self.length)
            .finish()
    }
}

// SAFETY: `GuestRam` owns one anonymous mapping and holds no other address.
// The value itself carries no mapping state a thread can observe: `munmap`
// runs once, in `Drop`, on the thread that drops it.
//
// The mapping is also aliased elsewhere, on purpose. `guest_memory` answers a
// `GuestMemoryMmap` that is `Send` and does not own the range it describes, so
// a machine sends one view to the block device's worker thread while the vCPU
// threads reach the same bytes through the hypervisor's mapping of the same
// allocation. Every view is a set of raw, volatile accesses to memory the
// guest itself shares, so the aliasing is the guest's own memory model rather
// than two Rust references to one value: no view hands out a `&mut` to a byte
// the guest owns, and the loader's writes through `GuestRam::as_mut_slice`
// finish before a vCPU runs or a queue notify can reach the worker. `Sync`
// stays unimplemented, so a shared reference to the `GuestRam` value does not
// cross a thread boundary.
unsafe impl Send for GuestRam {}

impl Drop for GuestRam {
    fn drop(&mut self) {
        // SAFETY: the mapping was made by `mmap` for exactly this address and
        // length, and nothing has unmapped it since.
        unsafe {
            libc::munmap(self.mapping as *mut libc::c_void, self.mapped_length);
        }
    }
}

/// The resident size of this process, in bytes.
///
/// A guest's RAM counts towards this figure once the host has touched it, so
/// the figures a caller reads before and after building a machine show what
/// the machine's RAM costs the host. Only a Darwin host can answer it.
pub fn resident_footprint() -> Result<u64, Error> {
    #[cfg(target_os = "macos")]
    {
        // SAFETY: every field of `mach_task_basic_info` is an integer, for
        // which an all-zero bit pattern is a valid value.
        let mut info: libc::mach_task_basic_info = unsafe { std::mem::zeroed() };
        let mut count = libc::MACH_TASK_BASIC_INFO_COUNT;
        // SAFETY: the flavour names the structure above, the count matches
        // it, and the out-pointer is to a local of exactly that type.
        #[allow(deprecated)]
        let result = unsafe {
            libc::task_info(
                libc::mach_task_self(),
                libc::MACH_TASK_BASIC_INFO as libc::task_flavor_t,
                ptr::addr_of_mut!(info) as libc::task_info_t,
                &mut count,
            )
        };
        if result != libc::KERN_SUCCESS {
            return Err(Error::Failed {
                call: "task_info",
                code: result as u64,
            });
        }
        // SAFETY: `mach_task_basic_info` is `repr(packed(4))`, so the field is
        // read by copy instead of by reference.
        let resident_size = unsafe { ptr::addr_of!(info.resident_size).read_unaligned() };
        Ok(resident_size)
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err(Error::Unsupported { call: "task_info" })
    }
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
    use vm_memory::{GuestMemoryBackend, GuestMemoryRegion};

    #[test]
    fn a_length_rounds_up_to_whole_host_pages() {
        assert_eq!(page_aligned_length(1), HOST_PAGE_SIZE);
        assert_eq!(page_aligned_length(HOST_PAGE_SIZE), HOST_PAGE_SIZE);
        assert_eq!(page_aligned_length(HOST_PAGE_SIZE + 1), 2 * HOST_PAGE_SIZE);
        assert!(is_page_aligned(page_aligned_length(12345)));
    }

    #[test]
    fn the_host_page_size_divides_the_alignment_the_mapping_uses() {
        let page_size = host_page_size().expect("every host this crate builds on has a page size");
        assert_eq!(
            page_size % 4096,
            0,
            "a host page is a whole number of 4 KiB pages"
        );
        assert_eq!(HOST_PAGE_SIZE % page_size, 0);
    }

    #[test]
    fn an_allocation_is_page_aligned_zeroed_and_released_on_drop() {
        let mut ram =
            GuestRam::allocate(3 * HOST_PAGE_SIZE as u64 + 1).expect("RAM is allocatable");
        assert_eq!(ram.length(), 4 * HOST_PAGE_SIZE);
        assert_eq!(ram.host_address() as usize % HOST_PAGE_SIZE, 0);
        assert!(ram.as_slice().iter().all(|byte| *byte == 0));
        ram.as_mut_slice()[0] = 0x5a;
        assert_eq!(ram.as_slice()[0], 0x5a);
    }

    #[test]
    fn a_guest_memory_view_sees_the_allocation_it_wraps() {
        let mut ram = GuestRam::allocate(2 * HOST_PAGE_SIZE as u64).expect("RAM is allocatable");
        let memory = ram
            .guest_memory(0x4000_0000)
            .expect("the allocation is a guest memory map");
        assert_eq!(
            memory.iter().map(|region| region.len()).sum::<u64>(),
            ram.length() as u64
        );
        vm_memory::Bytes::write(&memory, &[0x5a], vm_memory::GuestAddress(0x4000_0000))
            .expect("the first byte is inside the mapping");
        assert_eq!(ram.as_slice()[0], 0x5a);
        ram.as_mut_slice()[1] = 0x7b;
        let mut byte = [0_u8];
        vm_memory::Bytes::read(&memory, &mut byte, vm_memory::GuestAddress(0x4000_0001))
            .expect("the second byte is inside the mapping");
        assert_eq!(byte[0], 0x7b);
    }

    #[test]
    fn a_footprint_is_only_readable_on_a_darwin_host() {
        let footprint = resident_footprint();
        if cfg!(target_os = "macos") {
            assert!(footprint.expect("a Darwin host reports its footprint") > 0);
        } else {
            assert!(matches!(
                footprint,
                Err(Error::Unsupported { call: "task_info" })
            ));
        }
    }
}
