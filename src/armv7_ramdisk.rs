//! Read-only RedoxFS disk backed by a contiguous RAM image loaded by U-Boot.
//!
//! The Allwinner H3 boot chain loads the raw RedoxFS partition into RAM before
//! entering the production loader. The loader reads filesystem blocks from
//! this immutable buffer without touching SD/MMC or reusing QEMU VirtIO.

use core::ptr;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum RamDiskError {
    ReadOutOfRange,
}

fn read_range(block: u64, length: usize, disk_size: u64) -> Result<(u64, u64), RamDiskError> {
    if length == 0 {
        return Ok((0, 0));
    }
    let offset = block
        .checked_mul(redoxfs::BLOCK_SIZE)
        .ok_or(RamDiskError::ReadOutOfRange)?;
    let end = offset
        .checked_add(length as u64)
        .filter(|end| *end <= disk_size)
        .ok_or(RamDiskError::ReadOutOfRange)?;
    Ok((offset, end))
}

/// A physical RAM region retained for the entire loader-to-kernel handoff.
#[derive(Clone, Copy)]
pub(crate) struct RamBackedDisk {
    base: usize,
    size: u64,
}

impl RamBackedDisk {
    pub(crate) fn new(base: u64, size: u64) -> Result<Self, &'static str> {
        if size == 0 {
            return Err("RAM-backed RedoxFS image is empty");
        }
        if base & 4095 != 0 {
            return Err("RAM-backed RedoxFS base is not page-aligned");
        }
        if size & 4095 != 0 {
            return Err("RAM-backed RedoxFS size is not page-aligned");
        }
        if base == 0
            || base
                .checked_add(size)
                .filter(|end| *end <= (u32::MAX as u64) + 1)
                .is_none()
            || base > usize::MAX as u64
            || size > usize::MAX as u64
        {
            return Err("RAM-backed RedoxFS range is outside the AArch32 address space");
        }
        Ok(Self {
            base: base as usize,
            size,
        })
    }

    pub(crate) fn physical_range(self) -> crate::fdt::PhysicalRange {
        crate::fdt::PhysicalRange {
            base: self.base as u64,
            size: self.size,
        }
    }
}

impl redoxfs::Disk for RamBackedDisk {
    unsafe fn read_at(&mut self, block: u64, buffer: &mut [u8]) -> syscall::Result<usize> {
        let (offset, _) = read_range(block, buffer.len(), self.size)
            .map_err(|_| syscall::Error::new(syscall::EIO))?;
        if buffer.is_empty() {
            return Ok(0);
        }
        let source = self
            .base
            .checked_add(offset as usize)
            .ok_or_else(|| syscall::Error::new(syscall::EIO))?;
        unsafe {
            ptr::copy_nonoverlapping(source as *const u8, buffer.as_mut_ptr(), buffer.len());
        }
        Ok(buffer.len())
    }

    unsafe fn write_at(&mut self, _block: u64, _buffer: &[u8]) -> syscall::Result<usize> {
        Err(syscall::Error::new(syscall::EIO))
    }

    fn size(&mut self) -> syscall::Result<u64> {
        Ok(self.size)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redoxfs_block_reads_become_byte_offsets() {
        assert_eq!(read_range(0, 4096, 128 * 1024 * 1024), Ok((0, 4096)));
        assert_eq!(read_range(2, 4096, 128 * 1024 * 1024), Ok((8192, 12288)));
    }

    #[test]
    fn rejects_reads_that_cross_the_ram_image_end() {
        assert_eq!(
            read_range(31, 8192, 128 * 1024),
            Err(RamDiskError::ReadOutOfRange)
        );
    }

    #[test]
    fn rejects_block_offset_overflow() {
        assert_eq!(
            read_range(u64::MAX, 4096, u64::MAX),
            Err(RamDiskError::ReadOutOfRange)
        );
    }

    #[test]
    fn rejects_a_ram_image_that_crosses_the_aarch32_address_limit() {
        assert!(RamBackedDisk::new(0xFFF0_0000, 0x0020_0000).is_err());
    }

    #[test]
    fn accepts_the_expected_orangepi_pc_ram_image_range() {
        let disk = RamBackedDisk::new(0x4400_0000, 0x0800_0000).unwrap();
        assert_eq!(disk.physical_range().base, 0x4400_0000);
        assert_eq!(disk.physical_range().size, 0x0800_0000);
    }
}
