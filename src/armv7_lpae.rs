//! Allocation-free ARMv7 LPAE long-descriptor page-table construction.
//!
//! This builds tables only. The platform backend must allocate a physical
//! pool, check CPU LPAE capability and perform the architectural transition.

const PAGE_SIZE: u64 = 4096;
const PAGE_MASK: u64 = PAGE_SIZE - 1;
const PHYSICAL_ADDRESS_LIMIT: u64 = 1u64 << 40;
const VIRTUAL_ADDRESS_LIMIT: u64 = 1u64 << 32;
const TABLE_ENTRIES: usize = 512;
const DESCRIPTOR_VALID: u64 = 1;
const DESCRIPTOR_TABLE_OR_PAGE: u64 = 1 << 1;
const DESCRIPTOR_AF: u64 = 1 << 10;
const DESCRIPTOR_ATTR_INDEX_SHIFT: u32 = 2;
const DESCRIPTOR_AP_PRIVILEGED_READ_ONLY: u64 = 0b10 << 6;
const DESCRIPTOR_SH_INNER: u64 = 0b11 << 8;
const DESCRIPTOR_PXN: u64 = 1 << 53;
const DESCRIPTOR_UXN: u64 = 1 << 54;
const OUTPUT_ADDRESS_MASK: u64 = 0x0000_00FF_FFFF_F000;

/// Keep AttrIndx 0..2 identical to kernel/src/arch/armv7/paging.rs.
/// Attr0=Normal WB/WA, Attr1=Device-nGnRE, Attr2=Normal non-cacheable.
pub(crate) const MAIR0_VALUE: u32 = 0x0044_04FF;

/// One 4 KiB long-descriptor table page.
#[repr(C, align(4096))]
#[derive(Clone, Copy)]
pub(crate) struct LpaeTable {
    entries: [u64; TABLE_ENTRIES],
}

impl LpaeTable {
    pub(crate) const ZERO: Self = Self {
        entries: [0; TABLE_ENTRIES],
    };
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum MemoryAttribute {
    NormalWriteBack,
    Device,
    NormalNonCacheable,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct Mapping {
    pub(crate) virtual_base: u64,
    pub(crate) physical_base: u64,
    pub(crate) size: u64,
    pub(crate) attribute: MemoryAttribute,
    pub(crate) writable: bool,
    pub(crate) executable: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum LpaeError {
    EmptyTablePool,
    MisalignedTablePool,
    TablePoolOutOfRange,
    InvalidMappingSize,
    MisalignedMapping,
    VirtualRangeOutOfBounds,
    PhysicalRangeOutOfBounds,
    TablePoolExhausted,
    OverlappingMappings,
    InvalidTableDescriptor,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct PageTableSummary {
    pub(crate) root_physical: u64,
    pub(crate) tables_used: usize,
}

/// Build a three-level ARMv7 LPAE translation tree.
///
/// The table pool must be physically contiguous and identity-accessible to the
/// builder. Its physical base is the first 4 KiB-aligned table page. Keep the
/// pool allocated for the complete lifetime of the page tables.
pub(crate) fn build(
    table_pool: &mut [LpaeTable],
    table_pool_physical_base: u64,
    mappings: &[Mapping],
) -> Result<PageTableSummary, LpaeError> {
    if table_pool.is_empty() {
        return Err(LpaeError::EmptyTablePool);
    }
    if table_pool_physical_base & PAGE_MASK != 0 {
        return Err(LpaeError::MisalignedTablePool);
    }

    let pool_bytes = (table_pool.len() as u64)
        .checked_mul(PAGE_SIZE)
        .ok_or(LpaeError::TablePoolOutOfRange)?;
    let pool_end = table_pool_physical_base
        .checked_add(pool_bytes)
        .filter(|end| *end <= PHYSICAL_ADDRESS_LIMIT)
        .ok_or(LpaeError::TablePoolOutOfRange)?;

    for table in table_pool.iter_mut() {
        table.entries.fill(0);
    }

    let mut tables_used = 1usize;
    for mapping in mappings {
        validate_mapping(*mapping)?;
        let virtual_end = mapping.virtual_base + mapping.size;
        let mut virtual_address = mapping.virtual_base;
        let mut physical_address = mapping.physical_base;

        while virtual_address < virtual_end {
            let l1_index = ((virtual_address >> 30) & 0x3) as usize;
            let l2_index = ((virtual_address >> 21) & 0x1FF) as usize;
            let l3_index = ((virtual_address >> 12) & 0x1FF) as usize;

            let l2_table_index = child_table(
                table_pool,
                0,
                l1_index,
                table_pool_physical_base,
                &mut tables_used,
                pool_end,
            )?;
            let l3_table_index = child_table(
                table_pool,
                l2_table_index,
                l2_index,
                table_pool_physical_base,
                &mut tables_used,
                pool_end,
            )?;

            let slot = &mut table_pool[l3_table_index].entries[l3_index];
            if *slot != 0 {
                return Err(LpaeError::OverlappingMappings);
            }
            *slot = page_descriptor(
                physical_address,
                mapping.attribute,
                mapping.writable,
                mapping.executable,
            );

            virtual_address += PAGE_SIZE;
            physical_address += PAGE_SIZE;
        }
    }

    Ok(PageTableSummary {
        root_physical: table_pool_physical_base,
        tables_used,
    })
}

fn validate_mapping(mapping: Mapping) -> Result<(), LpaeError> {
    if mapping.size == 0 {
        return Err(LpaeError::InvalidMappingSize);
    }
    if (mapping.virtual_base | mapping.physical_base | mapping.size) & PAGE_MASK != 0 {
        return Err(LpaeError::MisalignedMapping);
    }
    let virtual_end = mapping
        .virtual_base
        .checked_add(mapping.size)
        .filter(|end| *end <= VIRTUAL_ADDRESS_LIMIT)
        .ok_or(LpaeError::VirtualRangeOutOfBounds)?;
    let physical_end = mapping
        .physical_base
        .checked_add(mapping.size)
        .filter(|end| *end <= PHYSICAL_ADDRESS_LIMIT)
        .ok_or(LpaeError::PhysicalRangeOutOfBounds)?;
    if virtual_end <= mapping.virtual_base || physical_end <= mapping.physical_base {
        return Err(LpaeError::InvalidMappingSize);
    }
    Ok(())
}

fn child_table(
    pool: &mut [LpaeTable],
    parent_index: usize,
    entry_index: usize,
    pool_base: u64,
    tables_used: &mut usize,
    pool_end: u64,
) -> Result<usize, LpaeError> {
    let existing = pool[parent_index].entries[entry_index];
    if existing != 0 {
        let address = existing & OUTPUT_ADDRESS_MASK;
        let offset = address
            .checked_sub(pool_base)
            .filter(|offset| offset % PAGE_SIZE == 0 && address < pool_end)
            .ok_or(LpaeError::InvalidTableDescriptor)?;
        let index = (offset / PAGE_SIZE) as usize;
        if index >= *tables_used {
            return Err(LpaeError::InvalidTableDescriptor);
        }
        return Ok(index);
    }

    if *tables_used >= pool.len() {
        return Err(LpaeError::TablePoolExhausted);
    }
    let child_index = *tables_used;
    *tables_used += 1;
    let child_address = pool_base + child_index as u64 * PAGE_SIZE;
    pool[parent_index].entries[entry_index] =
        (child_address & OUTPUT_ADDRESS_MASK) | DESCRIPTOR_VALID | DESCRIPTOR_TABLE_OR_PAGE;
    Ok(child_index)
}

fn page_descriptor(
    physical_address: u64,
    attribute: MemoryAttribute,
    writable: bool,
    executable: bool,
) -> u64 {
    let (attribute_index, shareability) = match attribute {
        MemoryAttribute::NormalWriteBack => (0, DESCRIPTOR_SH_INNER),
        MemoryAttribute::Device => (1, DESCRIPTOR_SH_INNER),
        MemoryAttribute::NormalNonCacheable => (2, DESCRIPTOR_SH_INNER),
    };
    let mut descriptor = (physical_address & OUTPUT_ADDRESS_MASK)
        | DESCRIPTOR_VALID
        | DESCRIPTOR_TABLE_OR_PAGE
        | DESCRIPTOR_AF
        | shareability
        | ((attribute_index as u64) << DESCRIPTOR_ATTR_INDEX_SHIFT);
    if !writable {
        descriptor |= DESCRIPTOR_AP_PRIVILEGED_READ_ONLY;
    }
    // Match the kernel RMM convention: executable mappings clear both XN
    // bits; non-executable mappings set UXN and PXN.
    if !executable {
        descriptor |= DESCRIPTOR_PXN | DESCRIPTOR_UXN;
    }
    descriptor
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mapping(attribute: MemoryAttribute) -> Mapping {
        Mapping {
            virtual_base: 0x8000_0000,
            physical_base: 0x4000_0000,
            size: PAGE_SIZE,
            attribute,
            writable: false,
            executable: true,
        }
    }

    fn child_index(entry: u64, base: u64) -> usize {
        (((entry & OUTPUT_ADDRESS_MASK) - base) / PAGE_SIZE) as usize
    }

    #[test]
    fn builds_three_level_page_mapping_and_reports_mair() {
        let mut pool = [LpaeTable::ZERO; 4];
        let summary = build(
            &mut pool,
            0x0000_8000,
            &[mapping(MemoryAttribute::NormalWriteBack)],
        )
        .unwrap();

        assert_eq!(summary.root_physical, 0x8000);
        assert_eq!(summary.tables_used, 3);
        let l2 = child_index(pool[0].entries[2], 0x8000);
        let l3 = child_index(pool[l2].entries[0], 0x8000);
        let page = pool[l3].entries[0];

        assert_eq!(page & OUTPUT_ADDRESS_MASK, 0x4000_0000);
        assert_eq!(page & 0b11, 0b11);
        assert_ne!(page & DESCRIPTOR_AF, 0);
        assert_ne!(page & DESCRIPTOR_AP_PRIVILEGED_READ_ONLY, 0);
        assert_eq!(page & DESCRIPTOR_PXN, 0);
        assert_eq!(page & DESCRIPTOR_UXN, 0);
        assert_eq!(MAIR0_VALUE, 0x0044_04FF);
        assert_eq!(core::mem::size_of::<LpaeTable>(), 4096);
    }

    #[test]
    fn device_and_non_executable_mappings_use_kernel_mair_and_xn_flags() {
        let mut pool = [LpaeTable::ZERO; 4];
        let mut map = mapping(MemoryAttribute::Device);
        map.executable = false;
        let _summary = build(&mut pool, 0x8000, &[map]).unwrap();

        let l2 = child_index(pool[0].entries[2], 0x8000);
        let l3 = child_index(pool[l2].entries[0], 0x8000);
        let page = pool[l3].entries[0];
        assert_eq!((page >> DESCRIPTOR_ATTR_INDEX_SHIFT) & 0b111, 1);
        assert_ne!(page & DESCRIPTOR_PXN, 0);
        assert_ne!(page & DESCRIPTOR_UXN, 0);
        assert_eq!(MAIR0_VALUE, 0x0044_04FF);
    }

    #[test]
    fn rejects_overlapping_virtual_mappings() {
        let mut pool = [LpaeTable::ZERO; 4];
        let map = mapping(MemoryAttribute::Device);
        assert_eq!(
            build(&mut pool, 0x8000, &[map, map]),
            Err(LpaeError::OverlappingMappings)
        );
    }

    #[test]
    fn rejects_physical_ranges_above_lpae_limit() {
        let mut pool = [LpaeTable::ZERO; 4];
        let mut map = mapping(MemoryAttribute::Device);
        map.physical_base = PHYSICAL_ADDRESS_LIMIT - PAGE_SIZE;
        map.size = PAGE_SIZE * 2;
        assert_eq!(
            build(&mut pool, 0x8000, &[map]),
            Err(LpaeError::PhysicalRangeOutOfBounds)
        );
    }

    #[test]
    fn requires_aligned_mappings() {
        let mut pool = [LpaeTable::ZERO; 4];
        let mut map = mapping(MemoryAttribute::Device);
        map.virtual_base += 1;
        assert_eq!(
            build(&mut pool, 0x8000, &[map]),
            Err(LpaeError::MisalignedMapping)
        );
    }
}
