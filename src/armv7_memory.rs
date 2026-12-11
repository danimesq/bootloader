//! ARMv7 physical memory-map construction from FDT-described RAM and ranges.
//!
//! Only RAM nodes become candidates for Free memory. Reservations are rounded
//! outward to pages and subtracted from RAM. MMIO and other non-RAM addresses
//! never enter the output map.

use crate::fdt::{FdtError, PhysicalRange, ValidatedFdt};
pub(crate) use crate::memory_abi::{OsMemoryEntry as MemoryEntry, OsMemoryKind as MemoryKind};

const PAGE_SIZE: u64 = 4096;
const PAGE_MASK: u64 = PAGE_SIZE - 1;
const PHYSICAL_ADDRESS_LIMIT: u64 = 1u64 << 40;
const MAX_WORK_RANGES: usize = 128;

/// Errors that prevent producing a safe, non-overlapping physical memory map.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum MemoryMapError {
    NoRamRanges,
    InvalidRange,
    TooManyRanges,
    OverlappingRamRanges,
    OutputCapacityExceeded,
}

impl MemoryMapError {
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::NoRamRanges => "no-ram-ranges",
            Self::InvalidRange => "invalid-range",
            Self::TooManyRanges => "too-many-ranges",
            Self::OverlappingRamRanges => "overlapping-ram-ranges",
            Self::OutputCapacityExceeded => "output-capacity-exceeded",
        }
    }
}

/// Summary of the emitted map, suitable for early serial diagnostics.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct MemoryMapSummary {
    pub(crate) entries: usize,
    pub(crate) free_entries: usize,
    pub(crate) reserved_entries: usize,
    pub(crate) free_bytes: u64,
    pub(crate) reserved_bytes: u64,
}

/// FDT validation or physical memory-map construction failed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum FdtMemoryMapError {
    Fdt(FdtError),
    MemoryMap(MemoryMapError),
}

impl FdtMemoryMapError {
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::Fdt(error) => error.as_str(),
            Self::MemoryMap(error) => error.as_str(),
        }
    }
}

impl From<MemoryMapError> for FdtMemoryMapError {
    fn from(error: MemoryMapError) -> Self {
        Self::MemoryMap(error)
    }
}

/// Validate an FDT, extract its RAM/reservations, and emit the shared kernel ABI.
///
/// This is the common FDT-to-OsMemoryEntry pipeline for both the isolated
/// QEMU probe and the future production ARMv7 loader. Platform reservations
/// must include every loader-owned region that is not already described by
/// the FDT (image, retained FDT copy, allocations, stack and page tables).
pub(crate) fn build_from_fdt(
    bytes: &[u8],
    source_base: u64,
    platform_reservations: &[PhysicalRange],
    output: &mut [MemoryEntry],
) -> Result<MemoryMapSummary, FdtMemoryMapError> {
    let fdt = ValidatedFdt::new(bytes, source_base).map_err(FdtMemoryMapError::Fdt)?;
    let description = fdt.memory_description().map_err(FdtMemoryMapError::Fdt)?;

    build(
        description.ram(),
        description.reserved(),
        platform_reservations,
        output,
    )
    .map_err(FdtMemoryMapError::MemoryMap)
}

/// Build sorted, non-overlapping Free and Reserved entries.
///
/// RAM is rounded inward to complete 4 KiB pages. FDT and platform
/// reservations are rounded outward so no partially covered page is exposed
/// as Free. Reservations outside declared RAM (including MMIO) are ignored
/// rather than being advertised as memory.
pub(crate) fn build(
    ram_ranges: &[PhysicalRange],
    fdt_reservations: &[PhysicalRange],
    platform_reservations: &[PhysicalRange],
    output: &mut [MemoryEntry],
) -> Result<MemoryMapSummary, MemoryMapError> {
    if ram_ranges.is_empty() {
        return Err(MemoryMapError::NoRamRanges);
    }

    let mut ram = [PhysicalRange::EMPTY; MAX_WORK_RANGES];
    let mut ram_len = 0usize;
    for &range in ram_ranges {
        let Some(normalized) = normalize_ram(range)? else {
            continue;
        };
        push_range(&mut ram, &mut ram_len, normalized)?;
    }
    if ram_len == 0 {
        return Err(MemoryMapError::NoRamRanges);
    }
    sort_ranges(&mut ram[..ram_len]);
    ram_len = merge_ram(&mut ram[..ram_len])?;

    let mut reserved = [PhysicalRange::EMPTY; MAX_WORK_RANGES];
    let mut reserved_len = 0usize;
    for &range in fdt_reservations.iter().chain(platform_reservations.iter()) {
        let normalized = normalize_reservation(range)?;
        push_range(&mut reserved, &mut reserved_len, normalized)?;
    }
    sort_ranges(&mut reserved[..reserved_len]);
    reserved_len = merge_reservations(&mut reserved[..reserved_len]);

    output.fill(MemoryEntry {
        base: 0,
        size: 0,
        kind: MemoryKind::Null,
    });

    let mut summary = MemoryMapSummary::default();
    for ram_range in &ram[..ram_len] {
        let ram_end = ram_range.base + ram_range.size;
        let mut cursor = ram_range.base;

        for reserved_range in &reserved[..reserved_len] {
            let reserved_end = reserved_range.base + reserved_range.size;
            if reserved_end <= cursor {
                continue;
            }
            if reserved_range.base >= ram_end {
                break;
            }

            let reserved_start = reserved_range.base.max(ram_range.base);
            let reserved_stop = reserved_end.min(ram_end);
            if reserved_start > cursor {
                emit(
                    output,
                    &mut summary,
                    cursor,
                    reserved_start - cursor,
                    MemoryKind::Free,
                )?;
            }

            if reserved_stop > cursor {
                let start = cursor.max(reserved_start);
                emit(
                    output,
                    &mut summary,
                    start,
                    reserved_stop - start,
                    MemoryKind::Reserved,
                )?;
                cursor = reserved_stop;
            }
        }

        if cursor < ram_end {
            emit(
                output,
                &mut summary,
                cursor,
                ram_end - cursor,
                MemoryKind::Free,
            )?;
        }
    }

    Ok(summary)
}

fn validate_range(range: PhysicalRange) -> Result<u64, MemoryMapError> {
    if range.size == 0 {
        return Err(MemoryMapError::InvalidRange);
    }
    let end = range
        .base
        .checked_add(range.size)
        .filter(|end| *end <= PHYSICAL_ADDRESS_LIMIT)
        .ok_or(MemoryMapError::InvalidRange)?;
    Ok(end)
}

fn normalize_ram(range: PhysicalRange) -> Result<Option<PhysicalRange>, MemoryMapError> {
    let end = validate_range(range)?;
    let start = range
        .base
        .checked_add(PAGE_MASK)
        .map(|value| value & !PAGE_MASK)
        .ok_or(MemoryMapError::InvalidRange)?;
    let aligned_end = end & !PAGE_MASK;

    if start >= aligned_end {
        return Ok(None);
    }

    Ok(Some(PhysicalRange {
        base: start,
        size: aligned_end - start,
    }))
}

fn normalize_reservation(range: PhysicalRange) -> Result<PhysicalRange, MemoryMapError> {
    let end = validate_range(range)?;
    let start = range.base & !PAGE_MASK;
    let aligned_end = end
        .checked_add(PAGE_MASK)
        .map(|value| value & !PAGE_MASK)
        .ok_or(MemoryMapError::InvalidRange)?;

    if aligned_end > PHYSICAL_ADDRESS_LIMIT || aligned_end <= start {
        return Err(MemoryMapError::InvalidRange);
    }

    Ok(PhysicalRange {
        base: start,
        size: aligned_end - start,
    })
}

fn push_range(
    ranges: &mut [PhysicalRange; MAX_WORK_RANGES],
    len: &mut usize,
    range: PhysicalRange,
) -> Result<(), MemoryMapError> {
    let slot = ranges.get_mut(*len).ok_or(MemoryMapError::TooManyRanges)?;
    *slot = range;
    *len += 1;
    Ok(())
}

fn sort_ranges(ranges: &mut [PhysicalRange]) {
    for index in 1..ranges.len() {
        let value = ranges[index];
        let mut insert_at = index;
        while insert_at > 0 && ranges[insert_at - 1].base > value.base {
            ranges[insert_at] = ranges[insert_at - 1];
            insert_at -= 1;
        }
        ranges[insert_at] = value;
    }
}

fn merge_ram(ranges: &mut [PhysicalRange]) -> Result<usize, MemoryMapError> {
    let mut output_len = 0usize;
    for index in 0..ranges.len() {
        let current = ranges[index];
        if output_len == 0 {
            ranges[0] = current;
            output_len = 1;
            continue;
        }

        let previous = &mut ranges[output_len - 1];
        let previous_end = previous.base + previous.size;
        if current.base < previous_end {
            return Err(MemoryMapError::OverlappingRamRanges);
        }
        if current.base == previous_end {
            previous.size = current
                .base
                .checked_add(current.size)
                .ok_or(MemoryMapError::InvalidRange)?
                - previous.base;
        } else {
            ranges[output_len] = current;
            output_len += 1;
        }
    }
    Ok(output_len)
}

fn merge_reservations(ranges: &mut [PhysicalRange]) -> usize {
    let mut output_len = 0usize;
    for index in 0..ranges.len() {
        let current = ranges[index];
        if output_len == 0 {
            ranges[0] = current;
            output_len = 1;
            continue;
        }

        let previous = &mut ranges[output_len - 1];
        let previous_end = previous.base + previous.size;
        let current_end = current.base + current.size;
        if current.base <= previous_end {
            previous.size = previous_end.max(current_end) - previous.base;
        } else {
            ranges[output_len] = current;
            output_len += 1;
        }
    }
    output_len
}

fn emit(
    output: &mut [MemoryEntry],
    summary: &mut MemoryMapSummary,
    base: u64,
    size: u64,
    kind: MemoryKind,
) -> Result<(), MemoryMapError> {
    if size == 0 {
        return Ok(());
    }

    if summary.entries > 0 {
        let previous = &mut output[summary.entries - 1];
        if previous.kind == kind && previous.base + previous.size == base {
            previous.size += size;
            match kind {
                MemoryKind::Free => summary.free_bytes += size,
                MemoryKind::Reserved => summary.reserved_bytes += size,
                MemoryKind::Null | MemoryKind::Reclaim => {}
            }
            return Ok(());
        }
    }

    let slot = output
        .get_mut(summary.entries)
        .ok_or(MemoryMapError::OutputCapacityExceeded)?;
    *slot = MemoryEntry { base, size, kind };
    summary.entries += 1;

    match kind {
        MemoryKind::Free => {
            summary.free_entries += 1;
            summary.free_bytes += size;
        }
        MemoryKind::Reserved => {
            summary.reserved_entries += 1;
            summary.reserved_bytes += size;
        }
        MemoryKind::Null | MemoryKind::Reclaim => {}
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn range(base: u64, size: u64) -> PhysicalRange {
        PhysicalRange { base, size }
    }

    fn empty_output() -> [MemoryEntry; 16] {
        [MemoryEntry {
            base: 0,
            size: 0,
            kind: MemoryKind::Null,
        }; 16]
    }

    #[test]
    fn subtracts_page_rounded_reservations_from_ram() {
        let ram = [range(0x4000_0000, 0x0400_0000)];
        let reservations = [range(0x4000_0000, 0x0010_0000)];
        let platform = [range(0x4100_1234, 0x0000_2000)];
        let mut output = empty_output();

        let summary = build(&ram, &reservations, &platform, &mut output).unwrap();

        assert_eq!(summary.entries, 4);
        assert_eq!(summary.reserved_entries, 2);
        assert_eq!(summary.free_entries, 2);
        assert_eq!(output[0].base, 0x4000_0000);
        assert_eq!(output[0].size, 0x0010_0000);
        assert_eq!(output[0].kind, MemoryKind::Reserved);
        assert_eq!(output[1].base, 0x4010_0000);
        assert_eq!(output[1].size, 0x00F0_1000);
        assert_eq!(output[1].kind, MemoryKind::Free);
        assert_eq!(output[2].base, 0x4100_1000);
        assert_eq!(output[2].size, 0x0000_3000);
        assert_eq!(output[2].kind, MemoryKind::Reserved);
        assert_eq!(output[3].base, 0x4100_4000);
        assert_eq!(output[3].kind, MemoryKind::Free);
        assert_eq!(summary.free_bytes + summary.reserved_bytes, 0x0400_0000);
    }

    #[test]
    fn merges_overlapping_reservations_and_adjacent_ram_banks() {
        let ram = [
            range(0x4000_0000, 0x0010_0000),
            range(0x4010_0000, 0x0010_0000),
        ];
        let reservations = [range(0x4000_1000, 0x3000), range(0x4000_2000, 0x3000)];
        let mut output = empty_output();

        let summary = build(&ram, &reservations, &[], &mut output).unwrap();

        assert_eq!(summary.entries, 3);
        assert_eq!(output[0].kind, MemoryKind::Free);
        assert_eq!(output[0].size, 0x1000);
        assert_eq!(output[1].kind, MemoryKind::Reserved);
        assert_eq!(output[1].base, 0x4000_1000);
        assert_eq!(output[1].size, 0x4000);
        assert_eq!(output[2].kind, MemoryKind::Free);
    }

    #[test]
    fn ignores_reservations_outside_ram_so_mmio_never_becomes_free() {
        let ram = [range(0x4000_0000, 0x0100_0000)];
        let mmio = [range(0x0900_0000, 0x1000)];
        let mut output = empty_output();

        let summary = build(&ram, &[], &mmio, &mut output).unwrap();

        assert_eq!(summary.entries, 1);
        assert_eq!(output[0].kind, MemoryKind::Free);
        assert_eq!(output[0].base, 0x4000_0000);
        assert_eq!(output[0].size, 0x0100_0000);
        assert!(summary.free_bytes < PHYSICAL_ADDRESS_LIMIT);
    }

    #[test]
    fn rejects_overlapping_ram_ranges_instead_of_double_advertising_them() {
        let ram = [range(0x4000_0000, 0x20_0000), range(0x4000_1000, 0x20_0000)];
        let mut output = empty_output();

        assert_eq!(
            build(&ram, &[], &[], &mut output).err(),
            Some(MemoryMapError::OverlappingRamRanges)
        );
    }

    #[test]
    fn rounds_ram_inward_and_reservations_outward() {
        let ram = [range(0x4000_0001, 0x0000_4FFF)];
        let reservation = [range(0x4000_2001, 0x1000)];
        let mut output = empty_output();

        let summary = build(&ram, &[], &reservation, &mut output).unwrap();

        assert_eq!(summary.entries, 3);
        assert_eq!(output[0].base, 0x4000_1000);
        assert_eq!(output[0].kind, MemoryKind::Free);
        assert_eq!(output[1].base, 0x4000_2000);
        assert_eq!(output[1].size, 0x2000);
        assert_eq!(output[1].kind, MemoryKind::Reserved);
    }

    #[test]
    fn rejects_invalid_ranges_and_insufficient_output_capacity() {
        let zero = [range(0x4000_0000, 0)];
        let mut output = empty_output();
        assert_eq!(
            build(&zero, &[], &[], &mut output).err(),
            Some(MemoryMapError::InvalidRange)
        );

        let ram = [range(0x4000_0000, 0x0100_0000)];
        let many_reservations = [
            range(0x4000_0000, 0x1000),
            range(0x4000_2000, 0x1000),
            range(0x4000_4000, 0x1000),
            range(0x4000_6000, 0x1000),
            range(0x4000_8000, 0x1000),
            range(0x4000_A000, 0x1000),
            range(0x4000_C000, 0x1000),
            range(0x4000_E000, 0x1000),
        ];
        let mut tiny = [MemoryEntry {
            base: 0,
            size: 0,
            kind: MemoryKind::Null,
        }; 1];

        assert_eq!(
            build(&ram, &[], &many_reservations, &mut tiny).err(),
            Some(MemoryMapError::OutputCapacityExceeded)
        );
    }

    #[test]
    fn rejects_physical_ranges_beyond_the_lpae_envelope() {
        let ram = [range(PHYSICAL_ADDRESS_LIMIT - 0x1000, 0x2000)];
        let mut output = empty_output();

        assert_eq!(
            build(&ram, &[], &[], &mut output).err(),
            Some(MemoryMapError::InvalidRange)
        );
    }
}
