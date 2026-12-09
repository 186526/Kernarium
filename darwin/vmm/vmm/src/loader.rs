// SPDX-License-Identifier: GPL-2.0-or-later
//! Where the kernel image and its device tree are placed, and what the first
//! vCPU starts with.
//!
//! The accepted artifact is an `ET_DYN` aarch64 ELF, so the kernel is placed by
//! walking its `PT_LOAD` segments rather than by copying a flat `Image`. The
//! kernel links at a high address, so each segment's offset within the image is
//! its `p_paddr` less the lowest `p_paddr` among the segments, and the guest
//! physical base is chosen by the caller.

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

/// The guest physical address of the RAM the machine maps, and the base the
/// image is placed at.
pub const GUEST_RAM_BASE: u64 = 0x4000_0000;

/// `e_type` of the position-independent executable the artifact is.
pub const ET_DYN: u16 = 3;

/// `e_machine` of a 64-bit Arm executable.
pub const EM_AARCH64: u16 = 183;

const ELF_MAGIC: [u8; 4] = *b"\x7fELF";
const ELF_CLASS_64: u8 = 2;
const ELF_DATA_LSB: u8 = 1;
const ELF64_HEADER_SIZE: usize = 64;
const ELF64_PROGRAM_HEADER_SIZE: u16 = 56;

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

    /// The image an `ET_DYN` aarch64 ELF carries.
    ///
    /// Only the program headers matter: the segments are the `PT_LOAD` entries,
    /// and `e_entry` is in the same address space as their `p_paddr`.
    pub fn from_elf(file: &[u8]) -> Result<Self> {
        if file.len() < ELF64_HEADER_SIZE {
            return Err(Error::Load(format!(
                "the image is {} bytes, shorter than an ELF64 header",
                file.len()
            )));
        }
        if file[..4] != ELF_MAGIC {
            return Err(Error::Load("the image is not an ELF file".to_owned()));
        }
        if file[4] != ELF_CLASS_64 {
            return Err(Error::Load("the image is not a 64-bit ELF file".to_owned()));
        }
        if file[5] != ELF_DATA_LSB {
            return Err(Error::Load(
                "the image is not a little-endian ELF file".to_owned(),
            ));
        }
        let kind = read_u16(file, 0x10)?;
        if kind != ET_DYN {
            return Err(Error::Load(format!(
                "the image is ELF type {kind}, not ET_DYN"
            )));
        }
        let machine = read_u16(file, 0x12)?;
        if machine != EM_AARCH64 {
            return Err(Error::Load(format!(
                "the image is built for machine {machine}, not AArch64"
            )));
        }
        let entry = read_u64(file, 0x18)?;
        let header_offset = read_u64(file, 0x20)?;
        let header_size = read_u16(file, 0x36)?;
        let header_count = read_u16(file, 0x38)?;
        if header_count == 0 {
            return Err(Error::Load(
                "the image carries no program header".to_owned(),
            ));
        }
        if header_size != ELF64_PROGRAM_HEADER_SIZE {
            return Err(Error::Load(format!(
                "a program header is {header_size} bytes, not {ELF64_PROGRAM_HEADER_SIZE}"
            )));
        }
        usize::try_from(header_offset)
            .ok()
            .and_then(|offset| {
                usize::from(header_size)
                    .checked_mul(usize::from(header_count))
                    .and_then(|span| offset.checked_add(span))
            })
            .filter(|end| *end <= file.len())
            .ok_or_else(|| Error::Load("the program header table runs past the file".to_owned()))?;

        let mut segments = Vec::new();
        for index in 0..usize::from(header_count) {
            let base = usize::try_from(header_offset)
                .ok()
                .and_then(|offset| offset.checked_add(index * usize::from(header_size)))
                .ok_or_else(|| Error::Load("a program header overflows".to_owned()))?;
            if read_u32(file, base)? != PT_LOAD {
                continue;
            }
            let offset = read_u64(file, base + 0x08)?;
            let virtual_address = read_u64(file, base + 0x10)?;
            let physical_address = read_u64(file, base + 0x18)?;
            let file_size = read_u64(file, base + 0x20)?;
            let memory_size = read_u64(file, base + 0x28)?;
            if offset.saturating_add(file_size) > file.len() as u64 {
                return Err(Error::Load(format!(
                    "the segment at {offset:#x} runs past the file"
                )));
            }
            segments.push(Segment {
                offset,
                physical_address,
                virtual_address,
                file_size,
                memory_size,
            });
        }
        Image::new(segments, entry)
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

/// Copies the image into guest memory, and zeroes each segment's tail.
///
/// `guest_memory` starts at [`Layout::base`], so a placement's `image_offset`
/// is also its index into the slice. The destination covers `p_memsz` and the
/// bytes from `p_filesz` to `p_memsz` are written as zero rather than read from
/// the file.
pub fn copy_into(
    image: &Image,
    file: &[u8],
    layout: &Layout,
    guest_memory: &mut [u8],
) -> Result<()> {
    if image.segments().len() != layout.placements.len() {
        return Err(Error::Load(
            "the layout does not describe this image".to_owned(),
        ));
    }
    for (segment, placement) in image.segments().iter().zip(&layout.placements) {
        let start = offset_of(placement.image_offset, "a segment's guest offset")?;
        let copy_size = offset_of(placement.copy_size, "a segment's file size")?;
        let end = start
            .checked_add(copy_size)
            .and_then(|value| {
                value.checked_add(offset_of(placement.zero_size, "a segment's tail").ok()?)
            })
            .filter(|end| *end <= guest_memory.len())
            .ok_or_else(|| {
                Error::Load(format!(
                    "the guest memory ends inside the segment at {:#x}",
                    placement.guest_address
                ))
            })?;
        let source = offset_of(segment.offset, "a segment's file offset")?;
        let source_end = source
            .checked_add(copy_size)
            .filter(|end| *end <= file.len())
            .ok_or_else(|| {
                Error::Load(format!(
                    "the image ends inside the segment at {:#x}",
                    placement.guest_address
                ))
            })?;
        guest_memory[start..start + copy_size].copy_from_slice(&file[source..source_end]);
        guest_memory[start + copy_size..end].fill(0);
    }
    Ok(())
}

/// Copies the device tree into guest memory at [`Layout::fdt_address`].
pub fn write_tree(tree: &[u8], layout: &Layout, guest_memory: &mut [u8]) -> Result<()> {
    if tree.is_empty() || tree.len() as u64 > MAX_FDT_SIZE {
        return Err(Error::Load(format!(
            "a device tree of {} bytes is outside the boot protocol's bound",
            tree.len()
        )));
    }
    let start = offset_of(
        layout.fdt_address.saturating_sub(layout.base),
        "the tree's offset",
    )?;
    let end = start
        .checked_add(tree.len())
        .filter(|end| *end <= guest_memory.len())
        .ok_or_else(|| {
            Error::Load(format!(
                "the guest memory ends inside the device tree at {:#x}",
                layout.fdt_address
            ))
        })?;
    guest_memory[start..end].copy_from_slice(tree);
    Ok(())
}

fn offset_of(value: u64, what: &str) -> Result<usize> {
    usize::try_from(value)
        .map_err(|_| Error::Load(format!("{what} of {value:#x} does not fit the host")))
}

fn read_u16(bytes: &[u8], offset: usize) -> Result<u16> {
    let slice = bytes
        .get(offset..offset + 2)
        .ok_or_else(|| Error::Load(format!("the image ends inside its header at {offset:#x}")))?;
    Ok(u16::from_le_bytes([slice[0], slice[1]]))
}

fn read_u32(bytes: &[u8], offset: usize) -> Result<u32> {
    let slice = bytes
        .get(offset..offset + 4)
        .ok_or_else(|| Error::Load(format!("the image ends inside its header at {offset:#x}")))?;
    Ok(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn read_u64(bytes: &[u8], offset: usize) -> Result<u64> {
    let slice = bytes
        .get(offset..offset + 8)
        .ok_or_else(|| Error::Load(format!("the image ends inside its header at {offset:#x}")))?;
    Ok(u64::from_le_bytes([
        slice[0], slice[1], slice[2], slice[3], slice[4], slice[5], slice[6], slice[7],
    ]))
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
    /// `X1`: zero, as the boot protocol requires.
    pub x1: u64,
    /// `X2`: zero, as the boot protocol requires.
    pub x2: u64,
    /// `X3`: zero, as the boot protocol requires.
    pub x3: u64,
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
            x1: 0,
            x2: 0,
            x3: 0,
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

    /// One `(p_offset, p_paddr, p_filesz, p_memsz)` per `PT_LOAD` segment.
    type ElfSegment = (u64, u64, u64, u64);

    /// A synthetic `ET_DYN` aarch64 ELF whose segments link high.
    fn synthetic_elf(entry: u64, segments: &[ElfSegment]) -> Vec<u8> {
        let header_end =
            ELF64_HEADER_SIZE + segments.len() * usize::from(ELF64_PROGRAM_HEADER_SIZE);
        let file_end = segments
            .iter()
            .map(|(offset, _, file_size, _)| offset + file_size)
            .max()
            .unwrap_or(0) as usize;
        let mut file = vec![0u8; header_end.max(file_end)];

        file[..4].copy_from_slice(&ELF_MAGIC);
        file[4] = ELF_CLASS_64;
        file[5] = ELF_DATA_LSB;
        file[6] = 1;
        file[0x10..0x12].copy_from_slice(&ET_DYN.to_le_bytes());
        file[0x12..0x14].copy_from_slice(&EM_AARCH64.to_le_bytes());
        file[0x14..0x18].copy_from_slice(&1u32.to_le_bytes());
        file[0x18..0x20].copy_from_slice(&entry.to_le_bytes());
        file[0x20..0x28].copy_from_slice(&(ELF64_HEADER_SIZE as u64).to_le_bytes());
        file[0x34..0x36].copy_from_slice(&(ELF64_HEADER_SIZE as u16).to_le_bytes());
        file[0x36..0x38].copy_from_slice(&ELF64_PROGRAM_HEADER_SIZE.to_le_bytes());
        file[0x38..0x3a].copy_from_slice(&(segments.len() as u16).to_le_bytes());

        for (index, (offset, address, file_size, memory_size)) in segments.iter().enumerate() {
            let base = ELF64_HEADER_SIZE + index * usize::from(ELF64_PROGRAM_HEADER_SIZE);
            file[base..base + 4].copy_from_slice(&PT_LOAD.to_le_bytes());
            file[base + 0x08..base + 0x10].copy_from_slice(&offset.to_le_bytes());
            file[base + 0x10..base + 0x18].copy_from_slice(&address.to_le_bytes());
            file[base + 0x18..base + 0x20].copy_from_slice(&address.to_le_bytes());
            file[base + 0x20..base + 0x28].copy_from_slice(&file_size.to_le_bytes());
            file[base + 0x28..base + 0x30].copy_from_slice(&memory_size.to_le_bytes());
            for byte in &mut file[*offset as usize..(*offset + *file_size) as usize] {
                *byte = 0xa5;
            }
        }
        file
    }

    const HIGH_BASE: u64 = 0xffff_8000_0800_0000;

    fn high_image() -> (Vec<u8>, Image) {
        let file = synthetic_elf(
            HIGH_BASE + 0x10_0000,
            &[
                (0x1000, HIGH_BASE, 0x1000, 0x3000),
                (0x2000, HIGH_BASE + 0x10_0000, 0x800, 0x1000),
            ],
        );
        let image = Image::from_elf(&file).expect("a synthetic ET_DYN image");
        (file, image)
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
        assert_eq!((registers.x1, registers.x2, registers.x3), (0, 0, 0));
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

    #[test]
    fn a_high_linked_et_dyn_places_each_segment_by_its_offset_from_min_paddr() {
        let (file, image) = high_image();
        assert_eq!(image.segments().len(), 2);
        assert_eq!(image.lowest_physical_address(), HIGH_BASE);
        assert_eq!(image.entry(), HIGH_BASE + 0x10_0000);

        let layout = Layout::plan(&image, GUEST_RAM_BASE, 0x1000).expect("a placeable image");
        assert_eq!(layout.base % IMAGE_ALIGNMENT, 0);
        assert_eq!(layout.placements[0].guest_address, GUEST_RAM_BASE);
        assert_eq!(
            layout.placements[1].guest_address,
            GUEST_RAM_BASE + 0x10_0000
        );
        assert_eq!(layout.entry, GUEST_RAM_BASE + 0x10_0000);
        assert_eq!(layout.fdt_address, GUEST_RAM_BASE + 0x20_0000);
        assert_eq!(layout.fdt_address % FDT_ALIGNMENT, 0);
        assert_eq!(layout.fdt_address, layout.image_end(&image));
        assert!(layout.fdt_address >= GUEST_RAM_BASE + image.image_size());

        let mut memory = vec![0xffu8; 0x40_0000];
        copy_into(&image, &file, &layout, &mut memory).expect("a loadable image");
        assert!(memory[..0x1000].iter().all(|byte| *byte == 0xa5));
        assert!(
            memory[0x1000..0x3000].iter().all(|byte| *byte == 0),
            "the .bss tail reads zero"
        );
        assert!(
            memory[0x10_0000..0x10_0800]
                .iter()
                .all(|byte| *byte == 0xa5)
        );
        assert!(
            memory[0x10_0800..0x10_1000].iter().all(|byte| *byte == 0),
            "the second segment's .bss tail reads zero"
        );
    }

    #[test]
    fn the_tree_is_written_where_the_layout_places_it() {
        let (file, image) = high_image();
        let layout = Layout::plan(&image, GUEST_RAM_BASE, 0x1000).expect("a placeable image");
        let mut memory = vec![0u8; 0x40_0000];
        copy_into(&image, &file, &layout, &mut memory).expect("a loadable image");
        let tree = vec![0xd0u8; 0x100];
        write_tree(&tree, &layout, &mut memory).expect("a whole tree");
        let start = (layout.fdt_address - GUEST_RAM_BASE) as usize;
        assert_eq!(&memory[start..start + 0x100], &tree[..]);
        assert_eq!(
            memory[start - 1],
            0,
            "the tree starts where the layout says"
        );
    }

    #[test]
    fn an_elf_of_another_kind_is_refused() {
        let mut executable = synthetic_elf(0, &[(0x1000, 0x1000, 0x10, 0x10)]);
        executable[0x10..0x12].copy_from_slice(&2u16.to_le_bytes());
        assert!(Image::from_elf(&executable).is_err());

        let mut foreign = synthetic_elf(0, &[(0x1000, 0x1000, 0x10, 0x10)]);
        foreign[0x12..0x14].copy_from_slice(&0x3eu16.to_le_bytes());
        assert!(Image::from_elf(&foreign).is_err());

        assert!(Image::from_elf(b"not an elf").is_err());
    }

    #[test]
    fn a_segment_the_file_does_not_carry_is_refused() {
        let file = synthetic_elf(HIGH_BASE, &[(0x1000, HIGH_BASE, 0x1000, 0x1000)]);
        let mut truncated = file[..0x1000].to_vec();
        truncated[0x20..0x28].copy_from_slice(&(ELF64_HEADER_SIZE as u64).to_le_bytes());
        assert!(Image::from_elf(&truncated).is_err());
    }
}
