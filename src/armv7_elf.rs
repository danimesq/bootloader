//! Bounded ELF32/AArch32 executable validation and PT_LOAD copying.
//!
//! Allocation and virtual-memory policy belong to the platform backend. This
//! module validates the image and exposes exact load ranges without allocating.

const ELF_HEADER_SIZE: usize = 52;
const PROGRAM_HEADER_SIZE: usize = 32;
const MAX_PROGRAM_HEADERS: u16 = 256;
const PT_LOAD: u32 = 1;
const ET_EXEC: u16 = 2;
const EM_ARM: u16 = 40;
const EV_CURRENT: u32 = 1;
const PF_X: u32 = 1;
const ADDRESS_SPACE_END: u64 = 1u64 << 32;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Elf32Error {
    TruncatedHeader,
    InvalidMagic,
    UnsupportedClassOrEndian,
    UnsupportedType,
    UnsupportedMachine,
    UnsupportedVersion,
    InvalidHeaderSize,
    InvalidProgramHeaderSize,
    MissingProgramHeaders,
    TooManyProgramHeaders,
    ProgramHeaderTableOutOfBounds,
    SegmentFileRangeOutOfBounds,
    SegmentFileSizeExceedsMemorySize,
    InvalidSegmentAlignment,
    InvalidSegmentRange,
    OverlappingLoadSegments,
    EntryOutsideExecutableSegment,
    DestinationTooSmall,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct LoadSegment {
    pub(crate) file_offset: u32,
    pub(crate) file_size: u32,
    pub(crate) memory_size: u32,
    pub(crate) virtual_address: u32,
    pub(crate) physical_address: u32,
    pub(crate) flags: u32,
    pub(crate) alignment: u32,
}

impl LoadSegment {
    pub(crate) const fn load_address(self) -> u64 {
        if self.physical_address == 0 {
            self.virtual_address as u64
        } else {
            self.physical_address as u64
        }
    }

    pub(crate) const fn is_executable(self) -> bool {
        self.flags & PF_X != 0
    }

    pub(crate) const fn is_writable(self) -> bool {
        self.flags & 2 != 0
    }
}

pub(crate) struct Elf32Image<'a> {
    bytes: &'a [u8],
    entry: u32,
    program_header_offset: usize,
    program_header_size: usize,
    program_header_count: u16,
}

impl<'a> Elf32Image<'a> {
    /// Validate an ELF32 little-endian ARM executable and all PT_LOAD entries.
    /// Load ranges must fit AArch32 and must not overlap.
    pub(crate) fn new(bytes: &'a [u8]) -> Result<Self, Elf32Error> {
        if bytes.len() < ELF_HEADER_SIZE {
            return Err(Elf32Error::TruncatedHeader);
        }
        if bytes.get(0..4) != Some(&b"\x7FELF"[..]) {
            return Err(Elf32Error::InvalidMagic);
        }
        if bytes[4] != 1 || bytes[5] != 1 || bytes[6] != 1 {
            return Err(Elf32Error::UnsupportedClassOrEndian);
        }
        if read_u16(bytes, 16)? != ET_EXEC {
            return Err(Elf32Error::UnsupportedType);
        }
        if read_u16(bytes, 18)? != EM_ARM {
            return Err(Elf32Error::UnsupportedMachine);
        }
        if read_u32(bytes, 20)? != EV_CURRENT {
            return Err(Elf32Error::UnsupportedVersion);
        }
        if read_u16(bytes, 40)? as usize != ELF_HEADER_SIZE {
            return Err(Elf32Error::InvalidHeaderSize);
        }

        let entry = read_u32(bytes, 24)?;
        let program_header_offset = read_u32(bytes, 28)? as usize;
        if program_header_offset < ELF_HEADER_SIZE {
            return Err(Elf32Error::ProgramHeaderTableOutOfBounds);
        }
        let program_header_size = read_u16(bytes, 42)? as usize;
        let program_header_count = read_u16(bytes, 44)?;

        if program_header_count == 0 {
            return Err(Elf32Error::MissingProgramHeaders);
        }
        if program_header_count > MAX_PROGRAM_HEADERS {
            return Err(Elf32Error::TooManyProgramHeaders);
        }
        if program_header_size < PROGRAM_HEADER_SIZE {
            return Err(Elf32Error::InvalidProgramHeaderSize);
        }

        let table_size = program_header_size
            .checked_mul(program_header_count as usize)
            .ok_or(Elf32Error::ProgramHeaderTableOutOfBounds)?;
        program_header_offset
            .checked_add(table_size)
            .filter(|end| *end <= bytes.len())
            .ok_or(Elf32Error::ProgramHeaderTableOutOfBounds)?;

        let image = Self {
            bytes,
            entry,
            program_header_offset,
            program_header_size,
            program_header_count,
        };

        let mut load_count = 0usize;
        let mut entry_is_executable = false;
        for index in 0..program_header_count {
            let Some(segment) = image.program_header(index)? else {
                continue;
            };
            load_count += 1;

            if segment.file_size > segment.memory_size {
                return Err(Elf32Error::SegmentFileSizeExceedsMemorySize);
            }
            if segment.alignment > 1
                && (!segment.alignment.is_power_of_two()
                    || segment.virtual_address % segment.alignment
                        != segment.file_offset % segment.alignment)
            {
                return Err(Elf32Error::InvalidSegmentAlignment);
            }

            (segment.file_offset as usize)
                .checked_add(segment.file_size as usize)
                .filter(|end| *end <= bytes.len())
                .ok_or(Elf32Error::SegmentFileRangeOutOfBounds)?;

            let virtual_end = (segment.virtual_address as u64)
                .checked_add(segment.memory_size as u64)
                .filter(|end| *end <= ADDRESS_SPACE_END)
                .ok_or(Elf32Error::InvalidSegmentRange)?;
            let load_end = segment
                .load_address()
                .checked_add(segment.memory_size as u64)
                .filter(|end| *end <= ADDRESS_SPACE_END)
                .ok_or(Elf32Error::InvalidSegmentRange)?;

            if segment.memory_size == 0
                || virtual_end <= segment.virtual_address as u64
                || load_end <= segment.load_address()
            {
                return Err(Elf32Error::InvalidSegmentRange);
            }

            if segment.is_executable()
                && (entry as u64) >= segment.virtual_address as u64
                && (entry as u64) < virtual_end
            {
                entry_is_executable = true;
            }

            // A bounded O(n^2) pass avoids allocation and detects PT_LOAD overlap.
            for previous_index in 0..index {
                let Some(previous) = image.program_header(previous_index)? else {
                    continue;
                };
                let previous_start = previous.load_address();
                let previous_end = previous_start + previous.memory_size as u64;
                let current_start = segment.load_address();
                let previous_virtual_start = previous.virtual_address as u64;
                let previous_virtual_end = previous_virtual_start + previous.memory_size as u64;
                let current_virtual_start = segment.virtual_address as u64;
                if (current_start < previous_end && previous_start < load_end)
                    || (current_virtual_start < previous_virtual_end
                        && previous_virtual_start < virtual_end)
                {
                    return Err(Elf32Error::OverlappingLoadSegments);
                }
            }
        }

        if load_count == 0 {
            return Err(Elf32Error::MissingProgramHeaders);
        }
        if !entry_is_executable {
            return Err(Elf32Error::EntryOutsideExecutableSegment);
        }
        Ok(image)
    }

    pub(crate) const fn entry(&self) -> u32 {
        self.entry
    }

    pub(crate) fn load_segments(&self) -> LoadSegments<'_, 'a> {
        LoadSegments {
            image: self,
            next_index: 0,
        }
    }

    fn program_header(&self, index: u16) -> Result<Option<LoadSegment>, Elf32Error> {
        if index >= self.program_header_count {
            return Ok(None);
        }
        let offset = self
            .program_header_offset
            .checked_add(index as usize * self.program_header_size)
            .ok_or(Elf32Error::ProgramHeaderTableOutOfBounds)?;
        let header = self
            .bytes
            .get(offset..offset + PROGRAM_HEADER_SIZE)
            .ok_or(Elf32Error::ProgramHeaderTableOutOfBounds)?;
        if read_u32(header, 0)? != PT_LOAD {
            return Ok(None);
        }

        Ok(Some(LoadSegment {
            file_offset: read_u32(header, 4)?,
            virtual_address: read_u32(header, 8)?,
            physical_address: read_u32(header, 12)?,
            file_size: read_u32(header, 16)?,
            memory_size: read_u32(header, 20)?,
            flags: read_u32(header, 24)?,
            alignment: read_u32(header, 28)?,
        }))
    }
}

pub(crate) struct LoadSegments<'image, 'bytes> {
    image: &'image Elf32Image<'bytes>,
    next_index: u16,
}

impl Iterator for LoadSegments<'_, '_> {
    type Item = LoadSegment;

    fn next(&mut self) -> Option<Self::Item> {
        while self.next_index < self.image.program_header_count {
            let index = self.next_index;
            self.next_index += 1;
            if let Ok(Some(segment)) = self.image.program_header(index) {
                return Some(segment);
            }
        }
        None
    }
}

/// Copy a validated PT_LOAD segment into its allocated p_memsz destination.
/// The file-backed prefix is copied and the BSS tail is zeroed.
pub(crate) fn copy_load_segment(
    image: &Elf32Image<'_>,
    segment: LoadSegment,
    destination: &mut [u8],
) -> Result<(), Elf32Error> {
    if destination.len() < segment.memory_size as usize {
        return Err(Elf32Error::DestinationTooSmall);
    }

    let file_start = segment.file_offset as usize;
    let file_end = file_start
        .checked_add(segment.file_size as usize)
        .filter(|end| *end <= image.bytes.len())
        .ok_or(Elf32Error::SegmentFileRangeOutOfBounds)?;

    destination[..segment.file_size as usize].copy_from_slice(&image.bytes[file_start..file_end]);
    destination[segment.file_size as usize..segment.memory_size as usize].fill(0);
    Ok(())
}

fn read_u16(bytes: &[u8], offset: usize) -> Result<u16, Elf32Error> {
    let raw = bytes
        .get(offset..offset + 2)
        .ok_or(Elf32Error::TruncatedHeader)?;
    Ok(u16::from_le_bytes([raw[0], raw[1]]))
}

fn read_u32(bytes: &[u8], offset: usize) -> Result<u32, Elf32Error> {
    let raw = bytes
        .get(offset..offset + 4)
        .ok_or(Elf32Error::TruncatedHeader)?;
    Ok(u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn put_u16(bytes: &mut [u8], offset: usize, value: u16) {
        bytes[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
    }

    fn put_u32(bytes: &mut [u8], offset: usize, value: u32) {
        bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
    }

    fn executable() -> std::vec::Vec<u8> {
        let mut bytes = std::vec![0u8; 0x104];
        bytes[..7].copy_from_slice(b"\x7FELF\x01\x01\x01");
        put_u16(&mut bytes, 16, ET_EXEC);
        put_u16(&mut bytes, 18, EM_ARM);
        put_u32(&mut bytes, 20, EV_CURRENT);
        put_u32(&mut bytes, 24, 0x8000_0004);
        put_u32(&mut bytes, 28, 52);
        put_u16(&mut bytes, 40, 52);
        put_u16(&mut bytes, 42, 32);
        put_u16(&mut bytes, 44, 1);
        put_u32(&mut bytes, 52, PT_LOAD);
        put_u32(&mut bytes, 56, 0x100);
        put_u32(&mut bytes, 60, 0x8000_0000);
        put_u32(&mut bytes, 64, 0x8000_0000);
        put_u32(&mut bytes, 68, 4);
        put_u32(&mut bytes, 72, 16);
        put_u32(&mut bytes, 76, PF_X | 4);
        put_u32(&mut bytes, 80, 0x100);
        bytes[0x100..0x104].copy_from_slice(b"ELF!");
        bytes
    }

    #[test]
    fn validates_arm_pt_load_and_zeros_bss_tail() {
        let bytes = executable();
        let image = Elf32Image::new(&bytes).unwrap();
        assert_eq!(image.entry(), 0x8000_0004);
        let segment = image.load_segments().next().unwrap();
        assert_eq!(segment.load_address(), 0x8000_0000);
        let mut destination = [0xCC; 16];
        copy_load_segment(&image, segment, &mut destination).unwrap();
        assert_eq!(&destination[..4], b"ELF!");
        assert_eq!(&destination[4..], &[0; 12]);
    }

    #[test]
    fn rejects_entry_outside_executable_segment() {
        let mut bytes = executable();
        put_u32(&mut bytes, 24, 0x9000_0000);
        assert_eq!(
            Elf32Image::new(&bytes).err(),
            Some(Elf32Error::EntryOutsideExecutableSegment)
        );
    }

    #[test]
    fn rejects_file_size_larger_than_memory_size() {
        let mut bytes = executable();
        put_u32(&mut bytes, 68, 17);
        assert_eq!(
            Elf32Image::new(&bytes).err(),
            Some(Elf32Error::SegmentFileSizeExceedsMemorySize)
        );
    }

    #[test]
    fn rejects_non_arm_machine() {
        let mut bytes = executable();
        put_u16(&mut bytes, 18, 3);
        assert_eq!(
            Elf32Image::new(&bytes).err(),
            Some(Elf32Error::UnsupportedMachine)
        );
    }
}
