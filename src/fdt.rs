//! Bounds-checked validation and preservation of Flattened Device Tree blobs.
//!
//! This module deliberately validates the FDT header, block layout, reservation
//! map and structure tokens before any higher-level parser is allowed to walk
//! the blob. It does not interpret memory nodes or create an OS memory map.

use core::ops::Range;

const FDT_MAGIC: u32 = 0xD00D_FEED;
const HEADER_SIZE: usize = 40;
const MAX_COMPATIBLE_VERSION: u32 = 17;
const PHYSICAL_ADDRESS_LIMIT: u64 = 1u64 << 40;

const FDT_BEGIN_NODE: u32 = 1;
const FDT_END_NODE: u32 = 2;
const FDT_PROP: u32 = 3;
const FDT_NOP: u32 = 4;
const FDT_END: u32 = 9;

/// A validation or preservation failure for a device-tree blob.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum FdtError {
    HeaderTooShort,
    BadMagic,
    UnalignedSource,
    InvalidTotalSize,
    TruncatedBlob,
    SourceOutOfRange,
    UnsupportedVersion,
    InvalidCompatibleVersion,
    SectionOutOfBounds,
    MisalignedSection,
    OverlappingSections,
    MissingReservationTerminator,
    MalformedStructure,
    InvalidPropertyName,
    DestinationTooSmall,
    UnalignedDestination,
    DestinationOutOfRange,
    OverlappingRegions,
    UnsupportedCellCount,
    InvalidCellProperty,
    InvalidRegLength,
    InvalidPhysicalRange,
    TooManyMemoryRanges,
    TooManyReservedRanges,
    MissingMemoryNodes,
    MissingMemoryReg,
    UnsupportedDynamicReservation,
    InvalidReservedMemoryRanges,
    TooManyVirtioMmioDevices,
}

impl FdtError {
    /// Stable, allocation-free diagnostic text for early boot serial output.
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::HeaderTooShort => "header-too-short",
            Self::BadMagic => "bad-magic",
            Self::UnalignedSource => "unaligned-source",
            Self::InvalidTotalSize => "invalid-total-size",
            Self::TruncatedBlob => "truncated-blob",
            Self::SourceOutOfRange => "source-out-of-range",
            Self::UnsupportedVersion => "unsupported-version",
            Self::InvalidCompatibleVersion => "invalid-compatible-version",
            Self::SectionOutOfBounds => "section-out-of-bounds",
            Self::MisalignedSection => "misaligned-section",
            Self::OverlappingSections => "overlapping-sections",
            Self::MissingReservationTerminator => "missing-reservation-terminator",
            Self::MalformedStructure => "malformed-structure",
            Self::InvalidPropertyName => "invalid-property-name",
            Self::DestinationTooSmall => "destination-too-small",
            Self::UnalignedDestination => "unaligned-destination",
            Self::DestinationOutOfRange => "destination-out-of-range",
            Self::OverlappingRegions => "overlapping-regions",
            Self::UnsupportedCellCount => "unsupported-cell-count",
            Self::InvalidCellProperty => "invalid-cell-property",
            Self::InvalidRegLength => "invalid-reg-length",
            Self::InvalidPhysicalRange => "invalid-physical-range",
            Self::TooManyMemoryRanges => "too-many-memory-ranges",
            Self::TooManyReservedRanges => "too-many-reserved-ranges",
            Self::MissingMemoryNodes => "missing-memory-nodes",
            Self::MissingMemoryReg => "missing-memory-reg",
            Self::UnsupportedDynamicReservation => "unsupported-dynamic-reservation",
            Self::InvalidReservedMemoryRanges => "invalid-reserved-memory-ranges",
            Self::TooManyVirtioMmioDevices => "too-many-virtio-mmio-devices",
        }
    }
}

/// Validated metadata from the fixed-size FDT header.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct FdtInfo {
    pub(crate) total_size: usize,
    pub(crate) version: u32,
    pub(crate) last_compatible_version: u32,
}

/// Physical ranges describing a DTB copy that has been completed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct PreservedFdt {
    pub(crate) source_base: u64,
    pub(crate) destination_base: u64,
    pub(crate) size: usize,
    pub(crate) version: u32,
}

/// A physical address/size pair extracted from a device tree.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct PhysicalRange {
    pub(crate) base: u64,
    pub(crate) size: u64,
}

impl PhysicalRange {
    pub(crate) const EMPTY: Self = Self { base: 0, size: 0 };
}

/// Fixed-capacity physical memory description extracted from an FDT.
pub(crate) struct FdtMemoryDescription {
    ram: [PhysicalRange; 32],
    ram_len: usize,
    reserved: [PhysicalRange; 64],
    reserved_len: usize,
    virtio_mmio: [PhysicalRange; 64],
    virtio_mmio_len: usize,
}

impl FdtMemoryDescription {
    const fn new() -> Self {
        Self {
            ram: [PhysicalRange::EMPTY; 32],
            ram_len: 0,
            reserved: [PhysicalRange::EMPTY; 64],
            reserved_len: 0,
            virtio_mmio: [PhysicalRange::EMPTY; 64],
            virtio_mmio_len: 0,
        }
    }

    pub(crate) fn ram(&self) -> &[PhysicalRange] {
        &self.ram[..self.ram_len]
    }

    pub(crate) fn reserved(&self) -> &[PhysicalRange] {
        &self.reserved[..self.reserved_len]
    }

    /// Physical MMIO register ranges for nodes declaring compatible
    /// "virtio,mmio". Child bus translations must be identity-mapped.
    pub(crate) fn virtio_mmio(&self) -> &[PhysicalRange] {
        &self.virtio_mmio[..self.virtio_mmio_len]
    }

    fn add_ram(&mut self, range: PhysicalRange) -> Result<(), FdtError> {
        validate_physical_range(range)?;
        let slot = self
            .ram
            .get_mut(self.ram_len)
            .ok_or(FdtError::TooManyMemoryRanges)?;
        *slot = range;
        self.ram_len += 1;
        Ok(())
    }

    fn add_reserved(&mut self, range: PhysicalRange) -> Result<(), FdtError> {
        validate_physical_range(range)?;
        let slot = self
            .reserved
            .get_mut(self.reserved_len)
            .ok_or(FdtError::TooManyReservedRanges)?;
        *slot = range;
        self.reserved_len += 1;
        Ok(())
    }

    fn add_virtio_mmio(&mut self, range: PhysicalRange) -> Result<(), FdtError> {
        validate_physical_range(range)?;
        let slot = self
            .virtio_mmio
            .get_mut(self.virtio_mmio_len)
            .ok_or(FdtError::TooManyVirtioMmioDevices)?;
        *slot = range;
        self.virtio_mmio_len += 1;
        Ok(())
    }
}

fn validate_physical_range(range: PhysicalRange) -> Result<(), FdtError> {
    if range.size == 0
        || range
            .base
            .checked_add(range.size)
            .is_none_or(|end| end > PHYSICAL_ADDRESS_LIMIT)
    {
        return Err(FdtError::InvalidPhysicalRange);
    }
    Ok(())
}

/// A borrowed FDT whose header and all three data blocks have been validated.
pub(crate) struct ValidatedFdt<'a> {
    bytes: &'a [u8],
    source_base: u64,
    info: FdtInfo,
    struct_range: Range<usize>,
    strings_range: Range<usize>,
    reservations_range: Range<usize>,
}

impl<'a> ValidatedFdt<'a> {
    /// Validate a complete accessible memory window containing an FDT.
    ///
    /// source_base is the physical address corresponding to bytes[0]. The
    /// caller must already have established that the entire supplied slice
    /// is readable memory. The function then validates the FDT's declared
    /// length and all addresses within the 40-bit ARMv7 LPAE envelope.
    pub(crate) fn new(bytes: &'a [u8], source_base: u64) -> Result<Self, FdtError> {
        if source_base % 8 != 0 {
            return Err(FdtError::UnalignedSource);
        }

        let source_end = source_base
            .checked_add(bytes.len() as u64)
            .ok_or(FdtError::SourceOutOfRange)?;
        if source_end > PHYSICAL_ADDRESS_LIMIT {
            return Err(FdtError::SourceOutOfRange);
        }

        if bytes.len() < HEADER_SIZE {
            return Err(FdtError::HeaderTooShort);
        }

        if read_u32(bytes, 0)? != FDT_MAGIC {
            return Err(FdtError::BadMagic);
        }

        let total_size = read_u32(bytes, 4)? as usize;
        let off_struct = read_u32(bytes, 8)? as usize;
        let off_strings = read_u32(bytes, 12)? as usize;
        let off_reservations = read_u32(bytes, 16)? as usize;
        let version = read_u32(bytes, 20)?;
        let last_compatible_version = read_u32(bytes, 24)?;
        let size_strings = read_u32(bytes, 32)? as usize;
        let size_struct = read_u32(bytes, 36)? as usize;

        if total_size < HEADER_SIZE {
            return Err(FdtError::InvalidTotalSize);
        }
        if total_size > bytes.len() {
            return Err(FdtError::TruncatedBlob);
        }
        if version < 17 {
            return Err(FdtError::UnsupportedVersion);
        }
        if last_compatible_version > version || last_compatible_version > MAX_COMPATIBLE_VERSION {
            return Err(FdtError::InvalidCompatibleVersion);
        }

        if off_struct % 4 != 0 || off_reservations % 8 != 0 {
            return Err(FdtError::MisalignedSection);
        }

        let struct_range = checked_range(off_struct, size_struct, total_size)?;
        let strings_range = checked_range(off_strings, size_strings, total_size)?;
        let reservations_range = reservation_map_range(bytes, off_reservations, total_size)?;

        if struct_range.len() < 4 {
            return Err(FdtError::MalformedStructure);
        }

        if overlaps(&struct_range, &strings_range)
            || overlaps(&struct_range, &reservations_range)
            || overlaps(&strings_range, &reservations_range)
        {
            return Err(FdtError::OverlappingSections);
        }

        let strings = &bytes[strings_range.clone()];
        let structure = &bytes[struct_range.clone()];
        validate_structure(structure, strings)?;

        Ok(Self {
            bytes: &bytes[..total_size],
            source_base,
            info: FdtInfo {
                total_size,
                version,
                last_compatible_version,
            },
            struct_range,
            strings_range,
            reservations_range,
        })
    }

    pub(crate) const fn info(&self) -> FdtInfo {
        self.info
    }

    /// Extract RAM and static reservations without allocating.
    ///
    /// Memory ranges come from root-level memory nodes. Reservations are
    /// collected from both the FDT reservation map and /reserved-memory
    /// children that provide concrete reg ranges. Dynamic size-only
    /// reservations are rejected because they need an allocator decision.
    pub(crate) fn memory_description(&self) -> Result<FdtMemoryDescription, FdtError> {
        let mut description = FdtMemoryDescription::new();
        self.parse_reservation_map(&mut description)?;
        self.parse_memory_nodes(&mut description)?;

        if description.ram_len == 0 {
            return Err(FdtError::MissingMemoryNodes);
        }

        Ok(description)
    }

    fn parse_reservation_map(
        &self,
        description: &mut FdtMemoryDescription,
    ) -> Result<(), FdtError> {
        let reservations = &self.bytes[self.reservations_range.clone()];
        let mut cursor = 0usize;

        while cursor < reservations.len() {
            let address = read_u64(reservations, cursor)?;
            let size = read_u64(reservations, cursor + 8)?;
            cursor += 16;

            if address == 0 && size == 0 {
                return Ok(());
            }

            description.add_reserved(PhysicalRange {
                base: address,
                size,
            })?;
        }

        Err(FdtError::MissingReservationTerminator)
    }

    fn parse_memory_nodes(&self, description: &mut FdtMemoryDescription) -> Result<(), FdtError> {
        let structure = &self.bytes[self.struct_range.clone()];
        let strings = &self.bytes[self.strings_range.clone()];
        let mut stack = [NodeFrame::EMPTY; 32];
        let mut depth = 0usize;
        let mut cursor = 0usize;

        while cursor < structure.len() {
            let token = read_u32(structure, cursor).map_err(|_| FdtError::MalformedStructure)?;
            cursor += 4;

            match token {
                FDT_BEGIN_NODE => {
                    if depth >= stack.len() {
                        return Err(FdtError::MalformedStructure);
                    }

                    let name_start = cursor;
                    let name_end = structure
                        .get(name_start..)
                        .and_then(|remaining| remaining.iter().position(|byte| *byte == 0))
                        .and_then(|length| name_start.checked_add(length))
                        .ok_or(FdtError::MalformedStructure)?;
                    let name = &structure[name_start..name_end];
                    cursor = align_to_4(
                        name_end
                            .checked_add(1)
                            .ok_or(FdtError::MalformedStructure)?,
                    )?;

                    let (parent_address_cells, parent_size_cells, parent_is_reserved_root) =
                        if depth == 0 {
                            (2, 1, false)
                        } else {
                            let parent = stack[depth - 1];
                            (
                                parent.address_cells,
                                parent.size_cells,
                                parent.is_reserved_root,
                            )
                        };

                    stack[depth] = NodeFrame {
                        address_cells: parent_address_cells,
                        size_cells: parent_size_cells,
                        parent_address_cells,
                        parent_size_cells,
                        is_root: depth == 0,
                        is_reserved_root: depth == 1 && name == b"reserved-memory",
                        is_reserved_child: depth == 2 && parent_is_reserved_root,
                        is_memory_name: depth == 1
                            && (name == b"memory" || name.starts_with(b"memory@")),
                        device_type_memory: false,
                        is_virtio_mmio: false,
                        enabled: true,
                        reg: None,
                        has_dynamic_size: false,
                        nonempty_ranges: false,
                    };
                    depth += 1;
                }
                FDT_END_NODE => {
                    if depth == 0 {
                        return Err(FdtError::MalformedStructure);
                    }
                    depth -= 1;
                    let node = stack[depth];

                    if node.is_reserved_root && node.nonempty_ranges {
                        return Err(FdtError::InvalidReservedMemoryRanges);
                    }

                    if node.enabled && (node.is_memory_name || node.device_type_memory) {
                        let reg = node.reg.ok_or(FdtError::MissingMemoryReg)?;
                        append_reg_ranges(
                            reg,
                            node.parent_address_cells,
                            node.parent_size_cells,
                            description,
                            true,
                        )?;
                    } else if node.enabled && node.is_reserved_child {
                        if let Some(reg) = node.reg {
                            append_reg_ranges(
                                reg,
                                node.parent_address_cells,
                                node.parent_size_cells,
                                description,
                                false,
                            )?;
                        } else if node.has_dynamic_size {
                            return Err(FdtError::UnsupportedDynamicReservation);
                        }
                    }

                    if node.enabled && node.is_virtio_mmio {
                        if let Some(reg) = node.reg {
                            append_virtio_mmio_ranges(
                                reg,
                                node.parent_address_cells,
                                node.parent_size_cells,
                                description,
                            )?;
                        }
                    }
                }
                FDT_PROP => {
                    if depth == 0 {
                        return Err(FdtError::MalformedStructure);
                    }

                    let property_size = read_u32(structure, cursor)
                        .map_err(|_| FdtError::MalformedStructure)?
                        as usize;
                    let name_offset = read_u32(structure, cursor + 4)
                        .map_err(|_| FdtError::MalformedStructure)?
                        as usize;
                    cursor = cursor.checked_add(8).ok_or(FdtError::MalformedStructure)?;

                    let property_name = strings
                        .get(name_offset..)
                        .and_then(|remaining| {
                            remaining
                                .iter()
                                .position(|byte| *byte == 0)
                                .map(|length| &remaining[..length])
                        })
                        .ok_or(FdtError::InvalidPropertyName)?;

                    let value_end = cursor
                        .checked_add(property_size)
                        .ok_or(FdtError::MalformedStructure)?;
                    let value = structure
                        .get(cursor..value_end)
                        .ok_or(FdtError::MalformedStructure)?;
                    cursor = align_to_4(value_end)?;
                    if cursor > structure.len() {
                        return Err(FdtError::MalformedStructure);
                    }

                    let node = &mut stack[depth - 1];
                    match property_name {
                        b"#address-cells" if node.is_root || node.is_reserved_root => {
                            node.address_cells = parse_cell_count(value)?;
                        }
                        b"#size-cells" if node.is_root || node.is_reserved_root => {
                            node.size_cells = parse_cell_count(value)?;
                        }
                        b"device_type" => {
                            node.device_type_memory = depth == 1 && value == b"memory\0";
                        }
                        b"compatible" => {
                            node.is_virtio_mmio = value
                                .split(|byte| *byte == 0)
                                .any(|compatible| compatible == b"virtio,mmio");
                        }
                        b"reg" => node.reg = Some(value),
                        b"size" => node.has_dynamic_size = true,
                        b"ranges" => {
                            node.nonempty_ranges = !value.is_empty();
                        }
                        b"status" => {
                            node.enabled = value == b"okay\0" || value == b"ok\0";
                        }
                        _ => {}
                    }
                }
                FDT_NOP => {}
                FDT_END => return Ok(()),
                _ => return Err(FdtError::MalformedStructure),
            }
        }

        Err(FdtError::MalformedStructure)
    }

    /// Copy the whole validated blob into separate, suitably aligned storage.
    ///
    /// destination_base must be the physical address corresponding to
    /// destination[0]. The source and destination physical ranges must not
    /// overlap; this keeps the lifetime of the preserved blob independent of
    /// the firmware/QEMU-owned source region.
    pub(crate) fn preserve_into(
        &self,
        destination_base: u64,
        destination: &mut [u8],
    ) -> Result<PreservedFdt, FdtError> {
        if destination_base % 8 != 0 {
            return Err(FdtError::UnalignedDestination);
        }
        if destination.len() < self.info.total_size {
            return Err(FdtError::DestinationTooSmall);
        }

        let size = self.info.total_size as u64;
        let source_end = self
            .source_base
            .checked_add(size)
            .ok_or(FdtError::SourceOutOfRange)?;
        let destination_end = destination_base
            .checked_add(size)
            .ok_or(FdtError::DestinationOutOfRange)?;

        if destination_end > PHYSICAL_ADDRESS_LIMIT {
            return Err(FdtError::DestinationOutOfRange);
        }

        if self.source_base < destination_end && destination_base < source_end {
            return Err(FdtError::OverlappingRegions);
        }

        destination[..self.info.total_size].copy_from_slice(self.bytes);

        Ok(PreservedFdt {
            source_base: self.source_base,
            destination_base,
            size: self.info.total_size,
            version: self.info.version,
        })
    }
}

#[derive(Clone, Copy)]
struct NodeFrame<'a> {
    address_cells: u32,
    size_cells: u32,
    parent_address_cells: u32,
    parent_size_cells: u32,
    is_root: bool,
    is_reserved_root: bool,
    is_reserved_child: bool,
    is_memory_name: bool,
    device_type_memory: bool,
    is_virtio_mmio: bool,
    enabled: bool,
    reg: Option<&'a [u8]>,
    has_dynamic_size: bool,
    nonempty_ranges: bool,
}

impl NodeFrame<'_> {
    const EMPTY: Self = Self {
        address_cells: 2,
        size_cells: 1,
        parent_address_cells: 2,
        parent_size_cells: 1,
        is_root: false,
        is_reserved_root: false,
        is_reserved_child: false,
        is_memory_name: false,
        device_type_memory: false,
        is_virtio_mmio: false,
        enabled: true,
        reg: None,
        has_dynamic_size: false,
        nonempty_ranges: false,
    };
}

fn parse_cell_count(bytes: &[u8]) -> Result<u32, FdtError> {
    if bytes.len() != 4 {
        return Err(FdtError::InvalidCellProperty);
    }
    let count = read_u32(bytes, 0)?;
    if !(1..=2).contains(&count) {
        return Err(FdtError::UnsupportedCellCount);
    }
    Ok(count)
}

fn read_cells(bytes: &[u8], cell_count: u32) -> Result<u64, FdtError> {
    match cell_count {
        1 => Ok(u64::from(read_u32(bytes, 0)?)),
        2 => {
            let high = u64::from(read_u32(bytes, 0)?);
            let low = u64::from(read_u32(bytes, 4)?);
            Ok((high << 32) | low)
        }
        _ => Err(FdtError::UnsupportedCellCount),
    }
}

fn append_reg_ranges(
    reg: &[u8],
    address_cells: u32,
    size_cells: u32,
    description: &mut FdtMemoryDescription,
    is_ram: bool,
) -> Result<(), FdtError> {
    if !(1..=2).contains(&address_cells) || !(1..=2).contains(&size_cells) {
        return Err(FdtError::UnsupportedCellCount);
    }

    let tuple_size = (address_cells as usize + size_cells as usize) * 4;
    if reg.is_empty() || reg.len() % tuple_size != 0 {
        return Err(FdtError::InvalidRegLength);
    }

    for tuple in reg.chunks_exact(tuple_size) {
        let address_size = address_cells as usize * 4;
        let base = read_cells(&tuple[..address_size], address_cells)?;
        let size = read_cells(&tuple[address_size..], size_cells)?;
        let range = PhysicalRange { base, size };

        if is_ram {
            description.add_ram(range)?;
        } else {
            description.add_reserved(range)?;
        }
    }

    Ok(())
}

fn append_virtio_mmio_ranges(
    reg: &[u8],
    address_cells: u32,
    size_cells: u32,
    description: &mut FdtMemoryDescription,
) -> Result<(), FdtError> {
    if !(1..=2).contains(&address_cells) || !(1..=2).contains(&size_cells) {
        return Err(FdtError::UnsupportedCellCount);
    }
    let tuple_size = (address_cells as usize + size_cells as usize) * 4;
    if reg.is_empty() || reg.len() % tuple_size != 0 {
        return Err(FdtError::InvalidRegLength);
    }

    for tuple in reg.chunks_exact(tuple_size) {
        let address_size = address_cells as usize * 4;
        let base = read_cells(&tuple[..address_size], address_cells)?;
        let size = read_cells(&tuple[address_size..], size_cells)?;
        description.add_virtio_mmio(PhysicalRange { base, size })?;
    }
    Ok(())
}

fn read_u32(bytes: &[u8], offset: usize) -> Result<u32, FdtError> {
    let end = offset.checked_add(4).ok_or(FdtError::SectionOutOfBounds)?;
    let raw: [u8; 4] = bytes
        .get(offset..end)
        .ok_or(FdtError::SectionOutOfBounds)?
        .try_into()
        .map_err(|_| FdtError::SectionOutOfBounds)?;
    Ok(u32::from_be_bytes(raw))
}

fn read_u64(bytes: &[u8], offset: usize) -> Result<u64, FdtError> {
    let end = offset.checked_add(8).ok_or(FdtError::SectionOutOfBounds)?;
    let raw: [u8; 8] = bytes
        .get(offset..end)
        .ok_or(FdtError::SectionOutOfBounds)?
        .try_into()
        .map_err(|_| FdtError::SectionOutOfBounds)?;
    Ok(u64::from_be_bytes(raw))
}

fn checked_range(start: usize, size: usize, total_size: usize) -> Result<Range<usize>, FdtError> {
    let end = start
        .checked_add(size)
        .ok_or(FdtError::SectionOutOfBounds)?;

    if start < HEADER_SIZE || end > total_size {
        return Err(FdtError::SectionOutOfBounds);
    }

    Ok(start..end)
}

fn overlaps(left: &Range<usize>, right: &Range<usize>) -> bool {
    left.start < left.end
        && right.start < right.end
        && left.start < right.end
        && right.start < left.end
}

fn reservation_map_range(
    bytes: &[u8],
    offset: usize,
    total_size: usize,
) -> Result<Range<usize>, FdtError> {
    if offset < HEADER_SIZE || offset % 8 != 0 {
        return Err(FdtError::MisalignedSection);
    }

    let mut cursor = offset;

    loop {
        let next = cursor.checked_add(16).ok_or(FdtError::SectionOutOfBounds)?;
        if next > total_size {
            return Err(FdtError::MissingReservationTerminator);
        }

        let address = read_u64(bytes, cursor)?;
        let size = read_u64(bytes, cursor + 8)?;
        cursor = next;

        if address == 0 && size == 0 {
            return Ok(offset..cursor);
        }
    }
}

fn align_to_4(value: usize) -> Result<usize, FdtError> {
    value
        .checked_add(3)
        .map(|aligned| aligned & !3)
        .ok_or(FdtError::SectionOutOfBounds)
}

fn validate_structure(structure: &[u8], strings: &[u8]) -> Result<(), FdtError> {
    let mut cursor = 0usize;
    let mut depth = 0usize;
    let mut root_seen = false;

    while cursor < structure.len() {
        let token = read_u32(structure, cursor).map_err(|_| FdtError::MalformedStructure)?;
        cursor += 4;

        match token {
            FDT_BEGIN_NODE => {
                let name_start = cursor;
                let name_end = structure
                    .get(name_start..)
                    .and_then(|remaining| remaining.iter().position(|byte| *byte == 0))
                    .and_then(|length| name_start.checked_add(length))
                    .ok_or(FdtError::MalformedStructure)?;
                let name = &structure[name_start..name_end];

                if depth == 0 {
                    if root_seen || !name.is_empty() {
                        return Err(FdtError::MalformedStructure);
                    }
                    root_seen = true;
                } else if name.is_empty() {
                    return Err(FdtError::MalformedStructure);
                }

                let after_name = name_end
                    .checked_add(1)
                    .ok_or(FdtError::MalformedStructure)?;
                let aligned = align_to_4(after_name)?;
                if aligned > structure.len()
                    || structure[after_name..aligned].iter().any(|byte| *byte != 0)
                {
                    return Err(FdtError::MalformedStructure);
                }

                cursor = aligned;
                depth = depth.checked_add(1).ok_or(FdtError::MalformedStructure)?;
            }
            FDT_END_NODE => {
                if depth == 0 {
                    return Err(FdtError::MalformedStructure);
                }
                depth -= 1;
            }
            FDT_PROP => {
                if depth == 0 {
                    return Err(FdtError::MalformedStructure);
                }

                let property_size =
                    read_u32(structure, cursor).map_err(|_| FdtError::MalformedStructure)? as usize;
                let name_offset = read_u32(structure, cursor + 4)
                    .map_err(|_| FdtError::MalformedStructure)?
                    as usize;
                cursor = cursor.checked_add(8).ok_or(FdtError::MalformedStructure)?;

                let name = strings
                    .get(name_offset..)
                    .ok_or(FdtError::InvalidPropertyName)?;
                let name_length = name
                    .iter()
                    .position(|byte| *byte == 0)
                    .ok_or(FdtError::InvalidPropertyName)?;
                if name_length == 0 {
                    return Err(FdtError::InvalidPropertyName);
                }

                let value_end = cursor
                    .checked_add(property_size)
                    .ok_or(FdtError::MalformedStructure)?;
                let aligned = align_to_4(value_end)?;
                if aligned > structure.len() {
                    return Err(FdtError::MalformedStructure);
                }
                cursor = aligned;
            }
            FDT_NOP => {}
            FDT_END => {
                if !root_seen || depth != 0 || cursor != structure.len() {
                    return Err(FdtError::MalformedStructure);
                }
                return Ok(());
            }
            _ => return Err(FdtError::MalformedStructure),
        }
    }

    Err(FdtError::MalformedStructure)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::vec::Vec;

    const TEST_SOURCE: u64 = 0x4000_0000;

    fn push_u32(bytes: &mut Vec<u8>, value: u32) {
        bytes.extend_from_slice(&value.to_be_bytes());
    }

    fn minimal_fdt() -> Vec<u8> {
        let structure = [
            0,
            0,
            0,
            FDT_BEGIN_NODE as u8, // FDT_BEGIN_NODE
            0,
            0,
            0,
            0, // Empty root name and alignment padding
            0,
            0,
            0,
            FDT_END_NODE as u8, // FDT_END_NODE
            0,
            0,
            0,
            FDT_END as u8, // FDT_END
        ];

        let total_size = HEADER_SIZE + 16 + structure.len();
        let mut bytes = vec![0u8; total_size];

        bytes[0..4].copy_from_slice(&FDT_MAGIC.to_be_bytes());
        bytes[4..8].copy_from_slice(&(total_size as u32).to_be_bytes());
        bytes[8..12].copy_from_slice(&((HEADER_SIZE + 16) as u32).to_be_bytes());
        bytes[12..16].copy_from_slice(&(total_size as u32).to_be_bytes());
        bytes[16..20].copy_from_slice(&(HEADER_SIZE as u32).to_be_bytes());
        bytes[20..24].copy_from_slice(&17u32.to_be_bytes());
        bytes[24..28].copy_from_slice(&16u32.to_be_bytes());
        bytes[32..36].copy_from_slice(&0u32.to_be_bytes());
        bytes[36..40].copy_from_slice(&(structure.len() as u32).to_be_bytes());

        // The zero-filled 16-byte reservation map is its terminator.
        bytes[HEADER_SIZE + 16..].copy_from_slice(&structure);
        bytes
    }

    fn string_table_offset(strings: &[u8], name: &[u8]) -> u32 {
        let mut needle = name.to_vec();
        needle.push(0);
        strings
            .windows(needle.len())
            .position(|window| window == needle.as_slice())
            .unwrap() as u32
    }

    fn push_node(structure: &mut Vec<u8>, name: &[u8]) {
        push_u32(structure, FDT_BEGIN_NODE);
        structure.extend_from_slice(name);
        structure.push(0);
        while structure.len() % 4 != 0 {
            structure.push(0);
        }
    }

    fn push_property(structure: &mut Vec<u8>, strings: &[u8], name: &[u8], value: &[u8]) {
        push_u32(structure, FDT_PROP);
        push_u32(structure, value.len() as u32);
        push_u32(structure, string_table_offset(strings, name));
        structure.extend_from_slice(value);
        while structure.len() % 4 != 0 {
            structure.push(0);
        }
    }

    fn memory_fdt() -> Vec<u8> {
        let strings = b"#address-cells\0#size-cells\0device_type\0reg\0ranges\0compatible\0";
        let mut structure = Vec::new();

        push_node(&mut structure, b"");
        push_property(
            &mut structure,
            strings,
            b"#address-cells",
            &2u32.to_be_bytes(),
        );
        push_property(&mut structure, strings, b"#size-cells", &2u32.to_be_bytes());

        // CPU nodes legitimately use #size-cells = 0. They do not define the
        // parent cell layout used by memory and reserved-memory reg properties.
        push_node(&mut structure, b"cpus");
        push_property(
            &mut structure,
            strings,
            b"#address-cells",
            &1u32.to_be_bytes(),
        );
        push_property(&mut structure, strings, b"#size-cells", &0u32.to_be_bytes());
        push_node(&mut structure, b"cpu@0");
        push_u32(&mut structure, FDT_END_NODE);
        push_u32(&mut structure, FDT_END_NODE);

        push_node(&mut structure, b"memory@40000000");
        push_property(&mut structure, strings, b"device_type", b"memory\0");
        let mut memory_reg = Vec::new();
        push_u32(&mut memory_reg, 0);
        push_u32(&mut memory_reg, 0x4000_0000);
        push_u32(&mut memory_reg, 0);
        push_u32(&mut memory_reg, 0x0800_0000);
        push_property(&mut structure, strings, b"reg", &memory_reg);
        push_u32(&mut structure, FDT_END_NODE);

        // A nested memory-tagged node must not create a second root RAM bank.
        push_node(&mut structure, b"soc");
        push_node(&mut structure, b"memory@50000000");
        push_property(&mut structure, strings, b"device_type", b"memory\0");
        let mut nested_reg = Vec::new();
        push_u32(&mut nested_reg, 0);
        push_u32(&mut nested_reg, 0x5000_0000);
        push_u32(&mut nested_reg, 0);
        push_u32(&mut nested_reg, 0x0010_0000);
        push_property(&mut structure, strings, b"reg", &nested_reg);
        push_u32(&mut structure, FDT_END_NODE);

        // The VirtIO-MMIO node is discovered by its compatible string and reg.
        push_node(&mut structure, b"virtio_mmio@a000000");
        push_property(
            &mut structure,
            strings,
            b"compatible",
            b"virtio,mmio\0",
        );
        let mut virtio_reg = Vec::new();
        push_u32(&mut virtio_reg, 0);
        push_u32(&mut virtio_reg, 0x0A00_0000);
        push_u32(&mut virtio_reg, 0);
        push_u32(&mut virtio_reg, 0x200);
        push_property(&mut structure, strings, b"reg", &virtio_reg);
        push_u32(&mut structure, FDT_END_NODE);
        push_u32(&mut structure, FDT_END_NODE);

        push_node(&mut structure, b"reserved-memory");
        push_property(
            &mut structure,
            strings,
            b"#address-cells",
            &2u32.to_be_bytes(),
        );
        push_property(&mut structure, strings, b"#size-cells", &2u32.to_be_bytes());
        push_property(&mut structure, strings, b"ranges", &[]);
        push_node(&mut structure, b"boot-reserved@40001000");
        let mut reserved_reg = Vec::new();
        push_u32(&mut reserved_reg, 0);
        push_u32(&mut reserved_reg, 0x4000_1000);
        push_u32(&mut reserved_reg, 0);
        push_u32(&mut reserved_reg, 0x2000);
        push_property(&mut structure, strings, b"reg", &reserved_reg);
        push_u32(&mut structure, FDT_END_NODE);
        push_u32(&mut structure, FDT_END_NODE);

        push_u32(&mut structure, FDT_END_NODE);
        push_u32(&mut structure, FDT_END);

        let reservation_offset = HEADER_SIZE;
        let structure_offset = reservation_offset + 32;
        let strings_offset = structure_offset + structure.len();
        let total_size = strings_offset + strings.len();
        let mut bytes = vec![0u8; total_size];

        bytes[0..4].copy_from_slice(&FDT_MAGIC.to_be_bytes());
        bytes[4..8].copy_from_slice(&(total_size as u32).to_be_bytes());
        bytes[8..12].copy_from_slice(&(structure_offset as u32).to_be_bytes());
        bytes[12..16].copy_from_slice(&(strings_offset as u32).to_be_bytes());
        bytes[16..20].copy_from_slice(&(reservation_offset as u32).to_be_bytes());
        bytes[20..24].copy_from_slice(&17u32.to_be_bytes());
        bytes[24..28].copy_from_slice(&16u32.to_be_bytes());
        bytes[32..36].copy_from_slice(&(strings.len() as u32).to_be_bytes());
        bytes[36..40].copy_from_slice(&(structure.len() as u32).to_be_bytes());

        // One FDT reservation-map entry followed by the all-zero terminator.
        bytes[reservation_offset..reservation_offset + 8]
            .copy_from_slice(&0x4000_2000u64.to_be_bytes());
        bytes[reservation_offset + 8..reservation_offset + 16]
            .copy_from_slice(&0x1000u64.to_be_bytes());
        bytes[structure_offset..strings_offset].copy_from_slice(&structure);
        bytes[strings_offset..].copy_from_slice(strings);
        bytes
    }

    fn property_fdt() -> Vec<u8> {
        let mut structure = Vec::new();
        push_u32(&mut structure, FDT_BEGIN_NODE);
        structure.extend_from_slice(&[0, 0, 0, 0]); // Empty root name.
        push_u32(&mut structure, FDT_PROP);
        push_u32(&mut structure, 0); // Empty property value.
        push_u32(&mut structure, 0); // "model" in the strings block.
        push_u32(&mut structure, FDT_END_NODE);
        push_u32(&mut structure, FDT_END);

        let strings = b"model\0";
        let off_struct = HEADER_SIZE + 16;
        let off_strings = off_struct + structure.len();
        let total_size = off_strings + strings.len();

        let mut bytes = vec![0u8; total_size];
        bytes[0..4].copy_from_slice(&FDT_MAGIC.to_be_bytes());
        bytes[4..8].copy_from_slice(&(total_size as u32).to_be_bytes());
        bytes[8..12].copy_from_slice(&(off_struct as u32).to_be_bytes());
        bytes[12..16].copy_from_slice(&(off_strings as u32).to_be_bytes());
        bytes[16..20].copy_from_slice(&(HEADER_SIZE as u32).to_be_bytes());
        bytes[20..24].copy_from_slice(&17u32.to_be_bytes());
        bytes[24..28].copy_from_slice(&16u32.to_be_bytes());
        bytes[32..36].copy_from_slice(&(strings.len() as u32).to_be_bytes());
        bytes[36..40].copy_from_slice(&(structure.len() as u32).to_be_bytes());
        bytes[off_struct..off_strings].copy_from_slice(&structure);
        bytes[off_strings..].copy_from_slice(strings);
        bytes
    }

    #[test]
    fn extracts_memory_nodes_reserved_memory_and_memreserve_entries() {
        let bytes = memory_fdt();
        let fdt = ValidatedFdt::new(&bytes, TEST_SOURCE).unwrap();
        let description = fdt.memory_description().unwrap();

        assert_eq!(description.ram().len(), 1);
        assert_eq!(
            description.ram()[0],
            PhysicalRange {
                base: 0x4000_0000,
                size: 0x0800_0000,
            }
        );
        assert_eq!(description.reserved().len(), 2);
        assert!(description.reserved().contains(&PhysicalRange {
            base: 0x4000_1000,
            size: 0x2000,
        }));
        assert!(description.reserved().contains(&PhysicalRange {
            base: 0x4000_2000,
            size: 0x1000,
        }));
    }

    #[test]
    fn rejects_fdt_without_a_memory_node() {
        let bytes = minimal_fdt();
        let fdt = ValidatedFdt::new(&bytes, TEST_SOURCE).unwrap();

        assert_eq!(
            fdt.memory_description().err(),
            Some(FdtError::MissingMemoryNodes)
        );
    }

    #[test]
    fn accepts_a_well_formed_minimal_blob() {
        let bytes = minimal_fdt();
        let fdt = ValidatedFdt::new(&bytes, TEST_SOURCE).unwrap();

        assert_eq!(
            fdt.info(),
            FdtInfo {
                total_size: bytes.len(),
                version: 17,
                last_compatible_version: 16,
            }
        );
    }

    #[test]
    fn validates_property_name_offsets_and_structure_tokens() {
        let bytes = property_fdt();
        assert!(ValidatedFdt::new(&bytes, TEST_SOURCE).is_ok());
    }

    #[test]
    fn rejects_a_bad_magic_value() {
        let mut bytes = minimal_fdt();
        bytes[0] = 0;

        assert_eq!(
            ValidatedFdt::new(&bytes, TEST_SOURCE).err(),
            Some(FdtError::BadMagic)
        );
    }

    #[test]
    fn rejects_a_truncated_blob() {
        let mut bytes = minimal_fdt();
        bytes.truncate(bytes.len() - 1);

        assert_eq!(
            ValidatedFdt::new(&bytes, TEST_SOURCE).err(),
            Some(FdtError::TruncatedBlob)
        );
    }

    #[test]
    fn rejects_an_invalid_total_size() {
        let mut bytes = minimal_fdt();
        bytes[4..8].copy_from_slice(&((HEADER_SIZE - 1) as u32).to_be_bytes());

        assert_eq!(
            ValidatedFdt::new(&bytes, TEST_SOURCE).err(),
            Some(FdtError::InvalidTotalSize)
        );
    }

    #[test]
    fn rejects_unsupported_or_incompatible_versions() {
        let mut old = minimal_fdt();
        old[20..24].copy_from_slice(&16u32.to_be_bytes());
        assert_eq!(
            ValidatedFdt::new(&old, TEST_SOURCE).err(),
            Some(FdtError::UnsupportedVersion)
        );

        let mut incompatible = minimal_fdt();
        incompatible[24..28].copy_from_slice(&18u32.to_be_bytes());
        assert_eq!(
            ValidatedFdt::new(&incompatible, TEST_SOURCE).err(),
            Some(FdtError::InvalidCompatibleVersion)
        );
    }

    #[test]
    fn rejects_misaligned_and_out_of_bounds_sections() {
        let mut unaligned = minimal_fdt();
        unaligned[8..12].copy_from_slice(&57u32.to_be_bytes());
        assert_eq!(
            ValidatedFdt::new(&unaligned, TEST_SOURCE).err(),
            Some(FdtError::MisalignedSection)
        );

        let mut out_of_bounds = minimal_fdt();
        out_of_bounds[8..12].copy_from_slice(&0xFFFF_FFF0u32.to_be_bytes());
        assert_eq!(
            ValidatedFdt::new(&out_of_bounds, TEST_SOURCE).err(),
            Some(FdtError::SectionOutOfBounds)
        );
    }

    #[test]
    fn rejects_overlapping_sections() {
        let mut bytes = property_fdt();
        let struct_offset = read_u32(&bytes, 8).unwrap();
        bytes[12..16].copy_from_slice(&struct_offset.to_be_bytes());

        assert_eq!(
            ValidatedFdt::new(&bytes, TEST_SOURCE).err(),
            Some(FdtError::OverlappingSections)
        );
    }

    #[test]
    fn rejects_a_reservation_map_without_its_terminator() {
        let mut bytes = minimal_fdt();
        bytes[HEADER_SIZE + 7] = 1;

        assert_eq!(
            ValidatedFdt::new(&bytes, TEST_SOURCE).err(),
            Some(FdtError::MissingReservationTerminator)
        );
    }

    #[test]
    fn rejects_malformed_structure_and_property_name_offsets() {
        let mut malformed = minimal_fdt();
        let end_node = HEADER_SIZE + 16 + 8;
        malformed[end_node..end_node + 4].copy_from_slice(&FDT_END.to_be_bytes());
        assert_eq!(
            ValidatedFdt::new(&malformed, TEST_SOURCE).err(),
            Some(FdtError::MalformedStructure)
        );

        let mut invalid_name = property_fdt();
        let name_offset = HEADER_SIZE + 16 + 8 + 8;
        invalid_name[name_offset..name_offset + 4].copy_from_slice(&u32::MAX.to_be_bytes());
        assert_eq!(
            ValidatedFdt::new(&invalid_name, TEST_SOURCE).err(),
            Some(FdtError::InvalidPropertyName)
        );
    }

    #[test]
    fn rejects_unaligned_or_out_of_range_source_addresses() {
        let bytes = minimal_fdt();
        assert_eq!(
            ValidatedFdt::new(&bytes, TEST_SOURCE + 1).err(),
            Some(FdtError::UnalignedSource)
        );
        assert_eq!(
            ValidatedFdt::new(&bytes, PHYSICAL_ADDRESS_LIMIT - 8).err(),
            Some(FdtError::SourceOutOfRange)
        );
    }

    #[test]
    fn preserves_the_complete_blob_and_reports_its_physical_range() {
        let bytes = minimal_fdt();
        let fdt = ValidatedFdt::new(&bytes, TEST_SOURCE).unwrap();
        let mut destination = [0u8; 128];

        let copied = fdt.preserve_into(0x5000_0000, &mut destination).unwrap();

        assert_eq!(copied.source_base, TEST_SOURCE);
        assert_eq!(copied.destination_base, 0x5000_0000);
        assert_eq!(copied.size, bytes.len());
        assert_eq!(copied.version, 17);
        assert_eq!(&destination[..bytes.len()], bytes.as_slice());
    }

    #[test]
    fn rejects_small_unaligned_out_of_range_and_overlapping_destinations() {
        let bytes = minimal_fdt();
        let fdt = ValidatedFdt::new(&bytes, TEST_SOURCE).unwrap();

        assert_eq!(
            fdt.preserve_into(0x5000_0000, &mut [0u8; 8]).err(),
            Some(FdtError::DestinationTooSmall)
        );
        assert_eq!(
            fdt.preserve_into(0x5000_0001, &mut [0u8; 128]).err(),
            Some(FdtError::UnalignedDestination)
        );
        assert_eq!(
            fdt.preserve_into(PHYSICAL_ADDRESS_LIMIT - 8, &mut [0u8; 128])
                .err(),
            Some(FdtError::DestinationOutOfRange)
        );
        assert_eq!(
            fdt.preserve_into(TEST_SOURCE + 8, &mut [0u8; 128]).err(),
            Some(FdtError::OverlappingRegions)
        );
    }
    #[test]
    fn discovers_virtio_mmio_ranges_from_compatible_nodes() {
        let bytes = memory_fdt();
        let fdt = ValidatedFdt::new(&bytes, TEST_SOURCE).unwrap();
        let description = fdt.memory_description().unwrap();

        assert_eq!(
            description.virtio_mmio(),
            &[PhysicalRange {
                base: 0x0A00_0000,
                size: 0x200,
            }]
        );
    }

}
