//! ARMv7-A boot preparation and shared handoff validation.
//!
//! The initial production backend targets QEMU virt with a 32-bit TTBR0 LPAE
//! regime. It loads the ELF image into one contiguous physical range because
//! the kernel consumes KernelArgs.kernel_base/kernel_size as that image span.

use core::{
    mem::{align_of, size_of},
    ptr, slice,
};

use crate::{
    KernelArgs,
    arch::armv7::validate_kernel_virtual_span,
    armv7_elf::{Elf32Image, copy_load_segment},
    armv7_lpae::{self, LpaeTable, Mapping, MemoryAttribute},
    armv7_memory::MemoryEntry,
    fdt::{FdtError, PhysicalRange, ValidatedFdt},
    os::{Os, OsHwDesc, OsMemoryEntry},
};

/// ARMv7 LPAE output addresses are limited to a 40-bit physical address space.
pub const PHYSICAL_ADDRESS_BITS: u32 = 40;
pub const PHYSICAL_ADDRESS_LIMIT: u64 = 1u64 << PHYSICAL_ADDRESS_BITS;
const PAGE_SIZE: u64 = 4096;
const PAGE_MASK: u64 = PAGE_SIZE - 1;
const PHYS_OFFSET: u64 = 0x8000_0000;
const DIRECT_MAP_LIMIT: u64 = 0x8000_0000;
// Kernel linker layout: VA 0xE000_0000 begins the heap, so the
// PHYS_OFFSET=0x8000_0000 direct map can cover only 512 MiB from H3 PA 0x4000_0000.
const H3_DIRECT_MAP_PHYSICAL_END: u64 = 0x6000_0000;
// H3 low-speed peripheral aperture: CCU, PIO, UART, GICv2 and RTC-domain
// interrupt controllers all live in this physical MMIO window.
const H3_PERIPHERAL_MMIO_BASE: u64 = 0x01C0_0000;
const H3_PERIPHERAL_MMIO_END: u64 = 0x01F0_4000;
const VIRTUAL_ADDRESS_LIMIT: u64 = 1u64 << 32;
// The active platform backend supplies its UART MMIO range.
// Budget enough L3 tables for the H3 512 MiB kernel direct map, plus the
// loader, kernel image and MMIO mappings. QEMU virt uses a smaller subset.
const PAGE_TABLE_COUNT: usize = 1024;
const MAX_MAPPINGS: usize = 512;

unsafe extern "C" {
    static __image_start: u8;
    static __image_end: u8;
}

/// Why an ARMv7 handoff cannot safely be consumed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum HandoffValidationError {
    MissingRange(&'static str),
    MisalignedBase(&'static str),
    PhysicalRangeOutOfBounds(&'static str),
    InvalidMemoryMapLength,
}

fn validate_region(
    name: &'static str,
    base: u64,
    size: u64,
    alignment: u64,
) -> Result<(), HandoffValidationError> {
    if size == 0 {
        return Err(HandoffValidationError::MissingRange(name));
    }

    if base % alignment != 0 {
        return Err(HandoffValidationError::MisalignedBase(name));
    }

    match base.checked_add(size) {
        Some(end) if end <= PHYSICAL_ADDRESS_LIMIT => Ok(()),
        _ => Err(HandoffValidationError::PhysicalRangeOutOfBounds(name)),
    }
}

/// Validate the physical ranges consumed by the ARMv7 entry path.
pub(crate) fn validate_kernel_args(args: &KernelArgs) -> Result<(), HandoffValidationError> {
    validate_region(
        "kernel image",
        args.kernel_base,
        args.kernel_size,
        PAGE_SIZE,
    )?;
    validate_region("boot stack", args.stack_base, args.stack_size, PAGE_SIZE)?;
    validate_region("environment", args.env_base, args.env_size, PAGE_SIZE)?;
    validate_region("device tree", args.hwdesc_base, args.hwdesc_size, PAGE_SIZE)?;
    validate_region(
        "memory map",
        args.areas_base,
        args.areas_size,
        align_of::<OsMemoryEntry>() as u64,
    )?;
    validate_region(
        "bootstrap image",
        args.bootstrap_base,
        args.bootstrap_size,
        PAGE_SIZE,
    )?;

    if args.areas_size % size_of::<OsMemoryEntry>() as u64 != 0 {
        return Err(HandoffValidationError::InvalidMemoryMapLength);
    }

    Ok(())
}

fn align_down(value: u64) -> u64 {
    value & !PAGE_MASK
}

fn align_up(value: u64) -> Option<u64> {
    value.checked_add(PAGE_MASK).map(align_down)
}

/// Return the page envelope for a non-empty ELF virtual memory range.
///
/// ELF PT_LOAD addresses need not be page-aligned. The segment's exact byte
/// offset is preserved by the caller when copying it into the contiguous image;
/// only the page-table envelope is rounded outward.
fn segment_virtual_page_range(
    virtual_address: u64,
    memory_size: u64,
) -> Result<(u64, u64), &'static str> {
    let end = virtual_address
        .checked_add(memory_size)
        .filter(|end| *end <= VIRTUAL_ADDRESS_LIMIT)
        .ok_or("kernel PT_LOAD virtual range overflow")?;
    let page_base = align_down(virtual_address);
    let page_end = align_up(end).ok_or("kernel PT_LOAD page rounding overflow")?;
    if page_end <= page_base {
        return Err("kernel PT_LOAD has an empty page envelope");
    }
    Ok((page_base, page_end))
}

fn add_mapping(
    mappings: &mut [Mapping; MAX_MAPPINGS],
    count: &mut usize,
    mapping: Mapping,
) -> Result<(), &'static str> {
    if mapping.size == 0
        || (mapping.virtual_base | mapping.physical_base | mapping.size) & PAGE_MASK != 0
    {
        return Err("page-table mapping is empty or unaligned");
    }

    let virtual_end = mapping
        .virtual_base
        .checked_add(mapping.size)
        .filter(|end| *end <= VIRTUAL_ADDRESS_LIMIT)
        .ok_or("virtual mapping range exceeds AArch32")?;
    let physical_end = mapping
        .physical_base
        .checked_add(mapping.size)
        .filter(|end| *end <= PHYSICAL_ADDRESS_LIMIT)
        .ok_or("physical mapping range exceeds LPAE")?;

    // Check all existing intervals before coalescing. Returning early after
    // the first adjacent range could hide an overlap with a later mapping.
    let mut exact_duplicate = false;
    for existing in &mappings[..*count] {
        let existing_virtual_end = existing.virtual_base + existing.size;
        let overlaps =
            mapping.virtual_base < existing_virtual_end && existing.virtual_base < virtual_end;
        let exact = existing.virtual_base == mapping.virtual_base
            && existing.physical_base == mapping.physical_base
            && existing.size == mapping.size
            && existing.attribute == mapping.attribute
            && existing.writable == mapping.writable
            && existing.executable == mapping.executable;
        if overlaps && !exact {
            return Err("overlapping virtual mappings in ARMv7 mapping plan");
        }
        exact_duplicate |= exact;
    }
    if exact_duplicate {
        return Ok(());
    }

    for existing in &mut mappings[..*count] {
        let same_policy = existing.attribute == mapping.attribute
            && existing.writable == mapping.writable
            && existing.executable == mapping.executable;
        let existing_virtual_end = existing.virtual_base + existing.size;
        let existing_physical_end = existing.physical_base + existing.size;

        if same_policy
            && existing_virtual_end == mapping.virtual_base
            && existing_physical_end == mapping.physical_base
        {
            existing.size = existing
                .size
                .checked_add(mapping.size)
                .ok_or("coalesced mapping size overflow")?;
            return Ok(());
        }

        if same_policy
            && virtual_end == existing.virtual_base
            && physical_end == existing.physical_base
        {
            existing.virtual_base = mapping.virtual_base;
            existing.physical_base = mapping.physical_base;
            existing.size = existing
                .size
                .checked_add(mapping.size)
                .ok_or("coalesced mapping size overflow")?;
            return Ok(());
        }
    }

    let slot = mappings
        .get_mut(*count)
        .ok_or("ARMv7 mapping plan capacity exceeded")?;
    *slot = mapping;
    *count += 1;
    Ok(())
}

fn push_direct_ram_mappings(
    mappings: &mut [Mapping; MAX_MAPPINGS],
    count: &mut usize,
    ram: &[PhysicalRange],
    physical_limit: u64,
) -> Result<(), &'static str> {
    for range in ram {
        let end = range
            .base
            .checked_add(range.size)
            .ok_or("FDT RAM range overflow")?;
        let start = align_up(range.base).ok_or("FDT RAM alignment overflow")?;
        let aligned_end = align_down(end);
        if start >= aligned_end {
            continue;
        }
        let mapped_end = aligned_end.min(physical_limit);
        if start >= mapped_end {
            continue;
        }

        add_mapping(
            mappings,
            count,
            Mapping {
                virtual_base: start + PHYS_OFFSET,
                physical_base: start,
                size: mapped_end - start,
                attribute: MemoryAttribute::NormalWriteBack,
                writable: true,
                executable: false,
            },
        )?;
    }
    Ok(())
}

fn push_mmio_mapping(
    mappings: &mut [Mapping; MAX_MAPPINGS],
    count: &mut usize,
    base: u64,
    size: u64,
) -> Result<(), &'static str> {
    let end = base.checked_add(size).ok_or("MMIO range overflow")?;
    let start = align_down(base);
    let aligned_end = align_up(end).ok_or("MMIO page rounding overflow")?;
    if aligned_end > DIRECT_MAP_LIMIT || aligned_end <= start {
        return Err("MMIO range is outside the ARMv7 kernel direct-map window");
    }

    add_mapping(
        mappings,
        count,
        Mapping {
            virtual_base: start + PHYS_OFFSET,
            physical_base: start,
            size: aligned_end - start,
            attribute: MemoryAttribute::Device,
            writable: true,
            executable: false,
        },
    )
}

fn push_virtio_aperture(
    mappings: &mut [Mapping; MAX_MAPPINGS],
    count: &mut usize,
    ranges: &[PhysicalRange],
) -> Result<(), &'static str> {
    let mut aperture_start = u64::MAX;
    let mut aperture_end = 0u64;

    for range in ranges {
        let end = range
            .base
            .checked_add(range.size)
            .ok_or("VirtIO-MMIO range overflow")?;
        aperture_start = aperture_start.min(align_down(range.base));
        aperture_end = aperture_end.max(align_up(end).ok_or("VirtIO-MMIO rounding overflow")?);
    }

    if aperture_start == u64::MAX || aperture_end <= aperture_start {
        return Err("FDT did not describe a usable VirtIO-MMIO aperture");
    }
    if aperture_end - aperture_start > 16 * 1024 * 1024 {
        return Err("VirtIO-MMIO aperture is unexpectedly larger than 16 MiB");
    }

    push_mmio_mapping(
        mappings,
        count,
        aperture_start,
        aperture_end - aperture_start,
    )
}

/// Return the physical kernel image span after the ELF PT_LOAD segments were
/// copied into one contiguous allocation.
pub(crate) fn kernel_physical_range() -> Option<(u64, u64)> {
    unsafe {
        if KERNEL_PHYSICAL_SIZE == 0 {
            None
        } else {
            Some((KERNEL_PHYSICAL_BASE, KERNEL_PHYSICAL_SIZE))
        }
    }
}

static mut KERNEL_PHYSICAL_BASE: u64 = 0;
static mut KERNEL_PHYSICAL_SIZE: u64 = 0;

/// Build the contiguous kernel image, the initial LPAE translation tables,
/// and the final production AREAS map.
///
/// The common bootloader has already loaded the ELF file, initfs, stack and
/// environment into the platform allocator before this function is called.
pub unsafe fn paging_create(
    os: &impl Os,
    kernel_elf_base: u64,
    kernel_elf_size: u64,
) -> Option<usize> {
    let result = unsafe { paging_create_inner(os, kernel_elf_base, kernel_elf_size) };
    match result {
        Ok(root) => Some(root as usize),
        Err(error) => {
            println!("ARMV7: PAGING SETUP FAILED: {}", error);
            None
        }
    }
}

unsafe fn paging_create_inner(
    os: &impl Os,
    kernel_elf_base: u64,
    kernel_elf_size: u64,
) -> Result<u64, &'static str> {
    if kernel_elf_size < 52 || kernel_elf_size > usize::MAX as u64 {
        return Err("kernel ELF length is invalid");
    }

    let kernel_elf =
        unsafe { slice::from_raw_parts(kernel_elf_base as *const u8, kernel_elf_size as usize) };
    let image = Elf32Image::new(kernel_elf).map_err(|_| "kernel ELF32/ARM validation failed")?;
    let entry = image.entry() as u64;

    let mut virtual_base = u64::MAX;
    let mut virtual_end = 0u64;
    let mut segment_count = 0usize;
    for segment in image.load_segments() {
        let (segment_page_base, segment_page_end) = segment_virtual_page_range(
            u64::from(segment.virtual_address),
            u64::from(segment.memory_size),
        )?;
        virtual_base = virtual_base.min(segment_page_base);
        virtual_end = virtual_end.max(segment_page_end);
        segment_count += 1;
    }

    if segment_count == 0 {
        return Err("kernel ELF has no PT_LOAD segments");
    }
    validate_kernel_virtual_span(virtual_base, virtual_end, entry)?;

    let kernel_size = virtual_end - virtual_base;
    if kernel_size > usize::MAX as u64 {
        return Err("kernel image does not fit the AArch32 allocator");
    }

    let kernel_memory = os.alloc_zeroed_page_aligned(kernel_size as usize);
    if kernel_memory.is_null() {
        return Err("physical allocator could not reserve the kernel image");
    }
    let kernel_physical_base = kernel_memory as u64;
    if kernel_physical_base
        .checked_add(kernel_size)
        .filter(|end| *end <= DIRECT_MAP_LIMIT)
        .is_none()
    {
        return Err("kernel image allocation is outside the 2 GiB direct-map window");
    }

    for segment in image.load_segments() {
        let offset = u64::from(segment.virtual_address)
            .checked_sub(virtual_base)
            .ok_or("kernel PT_LOAD precedes the image base")?;
        let destination_end = offset
            .checked_add(u64::from(segment.memory_size))
            .filter(|end| *end <= kernel_size)
            .ok_or("kernel PT_LOAD exceeds its contiguous destination")?;
        let destination = unsafe {
            slice::from_raw_parts_mut(
                kernel_memory.add(offset as usize),
                (destination_end - offset) as usize,
            )
        };
        copy_load_segment(&image, segment, destination)
            .map_err(|_| "copying a kernel PT_LOAD segment failed")?;
    }

    let (fdt_base, fdt_size) = crate::os::armv7::fdt_region();
    if fdt_base == 0 || fdt_size == 0 {
        return Err("retained FDT is not available");
    }
    let fdt_bytes = unsafe { slice::from_raw_parts(fdt_base as *const u8, fdt_size) };
    let validated = ValidatedFdt::new(fdt_bytes, fdt_base).map_err(FdtError::as_str)?;
    let description = validated.memory_description().map_err(FdtError::as_str)?;

    let mut mappings = [Mapping {
        virtual_base: 0,
        physical_base: 0,
        size: 0,
        attribute: MemoryAttribute::NormalWriteBack,
        writable: false,
        executable: false,
    }; MAX_MAPPINGS];
    let mut mapping_count = 0usize;

    let direct_map_physical_limit = if crate::os::armv7::is_h3_platform() {
        H3_DIRECT_MAP_PHYSICAL_END
    } else {
        DIRECT_MAP_LIMIT
    };
    push_direct_ram_mappings(
        &mut mappings,
        &mut mapping_count,
        description.ram(),
        direct_map_physical_limit,
    )?;
    if crate::os::armv7::is_h3_platform() {
        println!(
            "ARMV7: H3 DIRECT MAP PA=0x40000000..{:#010X} VA=0xC0000000..0xE0000000",
            H3_DIRECT_MAP_PHYSICAL_END
        );
    }

    let image_start = unsafe { ptr::addr_of!(__image_start) as u64 };
    let image_end = unsafe { ptr::addr_of!(__image_end) as u64 };
    let loader_start = align_down(image_start);
    let loader_end = align_up(image_end).ok_or("loader image range overflow")?;
    if loader_start >= loader_end {
        return Err("loader image range is empty");
    }

    add_mapping(
        &mut mappings,
        &mut mapping_count,
        Mapping {
            virtual_base: loader_start,
            physical_base: loader_start,
            size: loader_end - loader_start,
            attribute: MemoryAttribute::NormalWriteBack,
            writable: true,
            executable: true,
        },
    )?;

    // Preserve ELF PT_LOAD permissions instead of making the complete
    // kernel image writable and executable. Gaps between segments stay unmapped.
    for segment in image.load_segments() {
        let (segment_virtual_base, segment_virtual_end) = segment_virtual_page_range(
            u64::from(segment.virtual_address),
            u64::from(segment.memory_size),
        )?;
        let physical_offset = segment_virtual_base
            .checked_sub(virtual_base)
            .ok_or("kernel PT_LOAD precedes the physical image base")?;
        let segment_physical_base = kernel_physical_base
            .checked_add(physical_offset)
            .ok_or("kernel PT_LOAD physical address overflow")?;

        add_mapping(
            &mut mappings,
            &mut mapping_count,
            Mapping {
                virtual_base: segment_virtual_base,
                physical_base: segment_physical_base,
                size: segment_virtual_end - segment_virtual_base,
                attribute: MemoryAttribute::NormalWriteBack,
                writable: segment.is_writable(),
                executable: segment.is_executable(),
            },
        )?;
    }

    if crate::os::armv7::is_h3_platform() {
        // The kernel's MMU is installed from this explicit mapping plan.
        // Mapping only the UART is insufficient: GICv2, main PIO and the
        // RTC-domain R_INTC/R_PIO are separate MMIO blocks and would fault
        // before the kernel can receive an H3 external interrupt.
        push_mmio_mapping(
            &mut mappings,
            &mut mapping_count,
            H3_PERIPHERAL_MMIO_BASE,
            H3_PERIPHERAL_MMIO_END - H3_PERIPHERAL_MMIO_BASE,
        )?;
    } else {
        push_virtio_aperture(&mut mappings, &mut mapping_count, description.virtio_mmio())?;
        let uart = crate::os::armv7::uart_region();
        push_mmio_mapping(&mut mappings, &mut mapping_count, uart.base, uart.size)?;
    }

    let table_pool_bytes = size_of::<LpaeTable>()
        .checked_mul(PAGE_TABLE_COUNT)
        .ok_or("LPAE table-pool size overflow")?;
    let table_pool_pointer = os.alloc_zeroed_page_aligned(table_pool_bytes);
    if table_pool_pointer.is_null() || (table_pool_pointer as usize) & (PAGE_SIZE as usize - 1) != 0
    {
        return Err("could not allocate a page-aligned LPAE table pool");
    }
    let table_pool = unsafe {
        slice::from_raw_parts_mut(table_pool_pointer.cast::<LpaeTable>(), PAGE_TABLE_COUNT)
    };
    let page_tables = armv7_lpae::build(
        table_pool,
        table_pool_pointer as u64,
        &mappings[..mapping_count],
    )
    .map_err(|_| "LPAE table construction failed or exhausted its table pool")?;

    // The final map is emitted only after all physical allocations have been
    // made. The allocator's high-water prefix includes kernel segments,
    // bootstrap/initfs, environment, boot stack and the initial page tables.
    let heap = crate::os::armv7::heap_used_range();
    let mut reservations = [PhysicalRange { base: 0, size: 0 }; 6];
    let mut reservation_count = 0usize;
    reservations[reservation_count] = PhysicalRange {
        base: image_start,
        size: image_end - image_start,
    };
    reservation_count += 1;
    if heap.size != 0 {
        reservations[reservation_count] = heap;
        reservation_count += 1;
    }
    // Preserve the original source DTB too; the retained copy is already
    // covered by the linker-defined loader image reservation.
    reservations[reservation_count] = crate::os::armv7::fdt_source_region();
    reservation_count += 1;
    if let Some(ramdisk) = crate::os::armv7::ramdisk_region() {
        reservations[reservation_count] = ramdisk;
        reservation_count += 1;
    }
    if crate::os::armv7::qemu_dtb_fallback() {
        reservations[reservation_count] = PhysicalRange {
            base: 0x4000_0000,
            size: 0x0010_0000,
        };
        reservation_count += 1;
    }
    // The kernel receives only RAM represented by the direct-map window.
    // Preserve the remaining physical DRAM instead of advertising it Free.
    if crate::os::armv7::is_h3_platform() {
        reservations[reservation_count] = PhysicalRange {
            base: H3_DIRECT_MAP_PHYSICAL_END,
            size: DIRECT_MAP_LIMIT - H3_DIRECT_MAP_PHYSICAL_END,
        };
        reservation_count += 1;
    }

    let map_summary =
        crate::install_armv7_memory_map(fdt_bytes, fdt_base, &reservations[..reservation_count])
            .map_err(|_| "could not install the final production AREAS memory map")?;

    unsafe {
        KERNEL_PHYSICAL_BASE = kernel_physical_base;
        KERNEL_PHYSICAL_SIZE = kernel_size;
    }

    println!("ARMV7: KERNEL PT_LOAD SEGMENTS={}", segment_count);
    println!(
        "ARMV7: KERNEL PHYSICAL={:#010X} SIZE={:#X}",
        kernel_physical_base, kernel_size
    );
    println!(
        "ARMV7: LPAE TABLES={} ROOT={:#010X}",
        page_tables.tables_used, page_tables.root_physical
    );
    println!(
        "ARMV7: AREAS ENTRIES={} FREE={:#X} RESERVED={:#X}",
        map_summary.entries, map_summary.free_bytes, map_summary.reserved_bytes
    );

    Ok(page_tables.root_physical)
}

/// ARMv7 QEMU virt has no bootloader-managed framebuffer in this backend.
pub unsafe fn paging_framebuffer(
    _os: &impl Os,
    _page_phys: usize,
    _framebuffer_phys: u64,
    _framebuffer_size: u64,
) -> Option<u64> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mapping(virtual_base: u64, physical_base: u64, size: u64) -> Mapping {
        Mapping {
            virtual_base,
            physical_base,
            size,
            attribute: MemoryAttribute::NormalWriteBack,
            writable: true,
            executable: false,
        }
    }

    #[test]
    fn accepts_unaligned_kernel_pt_load_and_rounds_mapping_outward() {
        let image_virtual_base = 0xF000_0000;
        let (page_base, page_end) = segment_virtual_page_range(0xF000_0034, 0x180).unwrap();

        assert_eq!(page_base, 0xF000_0000);
        assert_eq!(page_end, 0xF000_1000);
        assert_eq!(page_base - image_virtual_base, 0);
    }

    #[test]
    fn preserves_physical_offset_for_later_unaligned_kernel_pt_load() {
        let image_virtual_base = 0xF000_0000;
        let (page_base, page_end) = segment_virtual_page_range(0xF000_1034, 0x900).unwrap();

        assert_eq!(page_base, 0xF000_1000);
        assert_eq!(page_end, 0xF000_2000);
        assert_eq!(page_base - image_virtual_base, 0x1000);
    }

    #[test]
    fn coalesces_adjacent_mappings_with_matching_attributes() {
        let mut mappings = [mapping(0, 0, 0); 4];
        let mut count = 0;
        add_mapping(
            &mut mappings,
            &mut count,
            mapping(0xC000_0000, 0x4000_0000, 0x1000),
        )
        .unwrap();
        add_mapping(
            &mut mappings,
            &mut count,
            mapping(0xC000_1000, 0x4000_1000, 0x1000),
        )
        .unwrap();

        assert_eq!(count, 1);
        assert_eq!(mappings[0].size, 0x2000);
    }

    #[test]
    fn rejects_virtual_alias_overlaps_with_different_physical_targets() {
        let mut mappings = [mapping(0, 0, 0); 4];
        let mut count = 0;
        add_mapping(
            &mut mappings,
            &mut count,
            mapping(0xC000_0000, 0x4000_0000, 0x2000),
        )
        .unwrap();
        assert!(
            add_mapping(
                &mut mappings,
                &mut count,
                mapping(0xC000_1000, 0x5000_1000, 0x1000)
            )
            .is_err()
        );
    }

    #[test]
    fn maps_the_h3_gic_and_both_pio_domains_as_device_memory() {
        let mut mappings = [mapping(0, 0, 0); 4];
        let mut count = 0;

        push_mmio_mapping(
            &mut mappings,
            &mut count,
            H3_PERIPHERAL_MMIO_BASE,
            H3_PERIPHERAL_MMIO_END - H3_PERIPHERAL_MMIO_BASE,
        )
        .unwrap();

        assert_eq!(count, 1);
        let peripheral = mappings[0];
        assert_eq!(peripheral.physical_base, H3_PERIPHERAL_MMIO_BASE);
        assert_eq!(
            peripheral.virtual_base,
            H3_PERIPHERAL_MMIO_BASE + PHYS_OFFSET
        );
        assert_eq!(
            peripheral.size,
            H3_PERIPHERAL_MMIO_END - H3_PERIPHERAL_MMIO_BASE
        );
        assert_eq!(peripheral.attribute, MemoryAttribute::Device);
        assert!(peripheral.writable);
        assert!(!peripheral.executable);

        // Keep the exact H3 IRQ/timer register blocks inside the installed
        // peripheral aperture, using the addresses consumed by the kernel.
        for address in [
            0x01C2_0800, // main PIO
            0x01C8_1000, // GIC distributor
            0x01C8_2000, // GIC CPU interface
            0x01F0_0C00, // R_INTC
            0x01F0_2C00, // R_PIO
        ] {
            assert!(
                address >= peripheral.physical_base
                    && address + 0x1000 <= peripheral.physical_base + peripheral.size,
                "H3 MMIO block {address:#010x} must be mapped"
            );
        }
    }

    #[test]
    fn clips_one_gib_h3_ram_to_the_kernel_512_mib_direct_map() {
        let mut mappings = [mapping(0, 0, 0); 4];
        let mut count = 0;
        let ram = [PhysicalRange {
            base: 0x4000_0000,
            size: 0x4000_0000,
        }];

        push_direct_ram_mappings(&mut mappings, &mut count, &ram, H3_DIRECT_MAP_PHYSICAL_END)
            .unwrap();

        assert_eq!(count, 1);
        assert_eq!(mappings[0].physical_base, 0x4000_0000);
        assert_eq!(mappings[0].virtual_base, 0xC000_0000);
        assert_eq!(mappings[0].size, 0x2000_0000);
        assert_eq!(mappings[0].virtual_base + mappings[0].size, 0xE000_0000);
    }

    #[test]
    fn rejects_direct_map_ranges_outside_the_kernel_window() {
        let mut mappings = [mapping(0, 0, 0); 4];
        let mut count = 0;
        let ram = [PhysicalRange {
            base: 0x8000_0000,
            size: 0x1000,
        }];
        push_direct_ram_mappings(&mut mappings, &mut count, &ram, DIRECT_MAP_LIMIT).unwrap();
        assert_eq!(
            count, 0,
            "RAM above the direct-map limit must remain unmapped"
        );
    }
}
