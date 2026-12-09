// SPDX-License-Identifier: GPL-2.0-or-later
//! Where the kernel image and its device tree are placed, and what the first
//! vCPU starts with.
//!
//! The accepted artifact is an `ET_DYN` aarch64 ELF, so the kernel is placed by
//! walking its `PT_LOAD` segments rather than by copying a flat `Image`. The
//! kernel links at a high virtual base, so each segment's offset within the
//! image is its `p_paddr` less the lowest `p_paddr` among the segments, and the
//! guest physical base is chosen by this module.

use std::fmt;

use crate::{Error, Result};

/// The alignment `Documentation/arch/arm64/booting.rst` requires of the guest
/// physical base, and the granularity the image's own size rounds up to.
pub const IMAGE_ALIGNMENT: u64 = 2 << 20;

/// `PT_LOAD`, the only segment type the loader copies.
pub const PT_LOAD: u32 = 1;

/// The alignment the device tree blob's start satisfies.
pub const FDT_ALIGNMENT: u64 = 8;

/// The largest device tree the boot protocol admits, which is the 2 MiB region
/// whose attributes the kernel fixes.
pub const MAX_FDT_SIZE: u64 = 2 << 20;

/// One `PT_LOAD` segment of the kernel image.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Segment {
    /// `p_offset`: the segment's start in the file.
    pub offset: u64,
    /// `p_paddr`: the link-time physical address.
    pub physical_address: u64,
    /// `p_vaddr`: the link-time virtual address.
    pub virtual_address: u64,
    /// `p_filesz`: the bytes the file image carries.
    pub file_size: u64,
    /// `p_memsz`: the bytes the segment occupies once loaded.
    pub memory_size: u64,
}

impl Segment {
    /// Whether the segment is one the loader copies.
    pub fn is_loadable(&self) -> bool {
        self.memory_size > 0
    }

    /// The segment's end in the link-time physical space.
    pub fn physical_end(&self) -> u64 {
        self.physical_address.saturating_add(self.memory_size)
    }

    /// The bytes from `file_size` to `memory_size`, which the loader zeroes
    /// rather than reading from the image.
    pub fn zeroed_size(&self) -> u64 {
        self.memory_size.saturating_sub(self.file_size)
    }
}

/// The kernel image as the loader reads it.
#[derive(Clone, Debug)]
pub struct Image {
    segments: Vec<Segment>,
    entry: u64,
}

impl Image {
    /// The image the segments describe.
    ///
    /// The entry point and every segment address are in the same link-time
    /// space, which is why one base covers both.
    pub fn new(segments: Vec<Segment>, entry: u64) -> Result<Self> {
        let loadable: Vec<&Segment> = segments.iter().filter(|s| s.is_loadable()).collect();
        if loadable.is_empty() {
            return Err(Error::Load(
                "the image carries no loadable segment".to_owned(),
            ));
        }
        for segment in &loadable {
            if segment.physical_address != segment.virtual_address {
                return Err(Error::Load(format!(
                    "segment at {:#x} has a physical address differing from its virtual one",
                    segment.virtual_address
                )));
            }
            if segment.file_size > segment.memory_size {
                return Err(Error::Load(format!(
                    "segment at {:#x} has a file size larger than its memory size",
                    segment.virtual_address
                )));
            }
        }
        Ok(Image {
            segments: loadable.into_iter().copied().collect(),
            entry,
        })
    }

    /// The segments the loader copies, in image order.
    pub fn segments(&self) -> &[Segment] {
        &self.segments
    }

    /// The link-time entry point.
    pub fn entry(&self) -> u64 {
        self.entry
    }

    /// The lowest link-time physical address among the segments.
    pub fn lowest_physical_address(&self) -> u64 {
        self.segments
            .iter()
            .map(|segment| segment.physical_address)
            .min()
            .unwrap_or(0)
    }

    /// The image's span, `max(p_paddr + p_memsz) - min_paddr`, rounded up to
    /// the 2 MiB alignment the boot protocol gives the image.
    pub fn image_size(&self) -> u64 {
        let lowest = self.lowest_physical_address();
        let highest = self
            .segments
            .iter()
            .map(Segment::physical_end)
            .max()
            .unwrap_or(lowest);
        round_up(highest.saturating_sub(lowest), IMAGE_ALIGNMENT)
    }
}

/// Where one segment lands in guest physical memory.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Placement {
    /// The segment's offset within the image.
    pub image_offset: u64,
    /// The guest physical address it lands at.
    pub guest_address: u64,
    /// The bytes copied from the file image.
    pub copy_size: u64,
    /// The bytes zeroed after them.
    pub zero_size: u64,
}

/// The layout the loader asks the machine for.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Layout {
    /// The guest physical base the image is placed at.
    pub base: u64,
    /// The segments and where each lands.
    pub placements: Vec<Placement>,
    /// The guest physical address of the device tree.
    pub fdt_address: u64,
    /// The guest physical address the first vCPU starts at.
    pub entry: u64,
}

impl Layout {
    /// Places the image at `base` and the tree past the image.
    ///
    /// The tree follows the later of the image's last segment and the end of
    /// the image's own reservation, so it neither overlaps `.bss` nor lands in
    /// the 2 MiB region the kernel reserves for itself.
    pub fn plan(image: &Image, base: u64, fdt_size: u64) -> Result<Self> {
        if base % IMAGE_ALIGNMENT != 0 {
            return Err(Error::Load(format!(
                "the guest physical base {base:#x} is not 2 MiB aligned"
            )));
        }
        if fdt_size == 0 || fdt_size > MAX_FDT_SIZE {
            return Err(Error::Load(format!(
                "a device tree of {fdt_size} bytes is outside the boot protocol's bound"
            )));
        }
        let lowest = image.lowest_physical_address();
        let image_size = image.image_size();
        let placements: Vec<Placement> = image
            .segments()
            .iter()
            .map(|segment| {
                let image_offset = segment.physical_address.saturating_sub(lowest);
                Placement {
                    image_offset,
                    guest_address: base.saturating_add(image_offset),
                    copy_size: segment.file_size,
                    zero_size: segment.zeroed_size(),
                }
            })
            .collect();
        let segments_end = placements
            .iter()
            .map(|placement| {
                placement
                    .guest_address
                    .saturating_add(placement.copy_size)
                    .saturating_add(placement.zero_size)
            })
            .max()
            .unwrap_or(base);
        let reservation_end = base.saturating_add(image_size);
        let fdt_address = round_up(segments_end.max(reservation_end), FDT_ALIGNMENT);
        Ok(Layout {
            base,
            placements,
            fdt_address,
            entry: base.saturating_add(image.entry().saturating_sub(lowest)),
        })
    }

    /// The guest physical range the image covers.
    pub fn image_end(&self, image: &Image) -> u64 {
        self.base.saturating_add(image.image_size())
    }
}

/// `value` rounded up to the next multiple of `alignment`.
pub fn round_up(value: u64, alignment: u64) -> u64 {
    if alignment == 0 {
        return value;
    }
    value.div_ceil(alignment).saturating_mul(alignment)
}

/// The registers the first vCPU starts with, as the boot protocol sets them.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct EntryRegisters {
    /// `PC`: the image entry point.
    pub pc: u64,
    /// `X0`: the device tree's guest physical address.
    pub x0: u64,
    /// `PSTATE`: `EL1h` with `DAIF` masked.
    pub pstate: u64,
}

/// `PSTATE` at `EL1h` with every interrupt masked: `M = 0b0101` (`EL1h`),
/// `DAIF = 0xf` in bits 9:6.
pub const PSTATE_EL1H_MASKED: u64 = 0b0101 | (0xf << 6);

impl EntryRegisters {
    /// The registers the boot protocol names for this layout.
    pub fn for_layout(layout: &Layout) -> Self {
        EntryRegisters {
            pc: layout.entry,
            x0: layout.fdt_address,
            pstate: PSTATE_EL1H_MASKED,
        }
    }
}

impl fmt::Display for Layout {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "image at {:#x}, tree at {:#x}, entry {:#x}",
            self.base, self.fdt_address, self.entry
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn segment(physical_address: u64, file_size: u64, memory_size: u64) -> Segment {
        Segment {
            offset: 0,
            physical_address,
            virtual_address: physical_address,
            file_size,
            memory_size,
        }
    }

    fn image() -> Image {
        Image::new(
            vec![
                segment(0xffff_8000_0000_0000, 0x1000, 0x2000),
                segment(0xffff_8000_0000_2000, 0x800, 0x1800),
            ],
            0xffff_8000_0000_0000,
        )
        .expect("two loadable segments")
    }

    #[test]
    fn every_segment_lands_at_the_base_plus_its_offset_from_the_lowest_address() {
        let layout = Layout::plan(&image(), 0x4000_0000, 0x2000).expect("a placeable image");
        assert_eq!(layout.base, 0x4000_0000);
        assert_eq!(layout.placements.len(), 2);
        assert_eq!(layout.placements[0].guest_address, 0x4000_0000);
        assert_eq!(layout.placements[1].guest_address, 0x4000_2000);
        assert_eq!(layout.placements[1].image_offset, 0x2000);
        assert_eq!(layout.entry, 0x4000_0000);
    }

    #[test]
    fn a_segment_zeroes_the_range_its_file_image_does_not_cover() {
        let layout = Layout::plan(&image(), 0x4000_0000, 0x2000).expect("a placeable image");
        assert_eq!(layout.placements[0].copy_size, 0x1000);
        assert_eq!(layout.placements[0].zero_size, 0x1000);
        assert_eq!(layout.placements[1].copy_size, 0x800);
        assert_eq!(layout.placements[1].zero_size, 0x1000);
    }

    #[test]
    fn the_tree_lands_outside_the_images_own_reservation() {
        let image = image();
        let layout = Layout::plan(&image, 0x4000_0000, 0x2000).expect("a placeable image");
        assert_eq!(layout.fdt_address, 0x4020_0000);
        assert_eq!(layout.image_end(&image), 0x4020_0000);
        assert_eq!(layout.fdt_address % FDT_ALIGNMENT, 0);
    }

    #[test]
    fn a_base_the_boot_protocol_does_not_accept_is_refused() {
        let error = Layout::plan(&image(), 0x4000_1000, 0x2000).expect_err("a misaligned base");
        assert!(matches!(error, Error::Load(_)));
    }

    #[test]
    fn an_image_with_no_loadable_segment_is_refused() {
        assert!(Image::new(Vec::new(), 0).is_err());
        assert!(Image::new(vec![segment(0, 0, 0)], 0).is_err());
    }

    #[test]
    fn an_image_whose_physical_and_virtual_addresses_disagree_is_refused() {
        let mut mismatched = segment(0x1000, 16, 16);
        mismatched.virtual_address = 0x2000;
        assert!(Image::new(vec![mismatched], 0x1000).is_err());
    }

    #[test]
    fn the_first_vcpu_starts_at_the_entry_with_the_tree_in_x0() {
        let layout = Layout::plan(&image(), 0x4000_0000, 0x2000).expect("a placeable image");
        let registers = EntryRegisters::for_layout(&layout);
        assert_eq!(registers.pc, 0x4000_0000);
        assert_eq!(registers.x0, 0x4020_0000);
        assert_eq!(registers.pstate, 0x3c5);
        assert_eq!(registers.pstate & 0xf, 0b0101, "the mode is EL1h");
        assert_eq!(
            (registers.pstate >> 6) & 0xf,
            0xf,
            "every interrupt is masked"
        );
    }

    #[test]
    fn rounding_up_leaves_a_multiple_alone() {
        assert_eq!(round_up(0x20_0000, IMAGE_ALIGNMENT), 0x20_0000);
        assert_eq!(round_up(0x20_0001, IMAGE_ALIGNMENT), 0x40_0000);
        assert_eq!(round_up(9, FDT_ALIGNMENT), 16);
    }
}
