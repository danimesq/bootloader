//! ARMv7-specific validation for the shared boot handoff.
//!
//! This is a preflight check for the producer side. It does not create page
//! tables, enable the MMU, or prove that every range is mapped at handoff.

use core::mem::{align_of, size_of};

use crate::{KernelArgs, os::OsMemoryEntry};

#[cfg(target_arch = "arm")]
pub(crate) use crate::armv7::{kernel_physical_range, paging_create, paging_framebuffer};

/// ARMv7 LPAE output addresses are limited to a 40-bit physical address space.
pub const PHYSICAL_ADDRESS_BITS: u32 = 40;
pub const PHYSICAL_ADDRESS_LIMIT: u64 = 1u64 << PHYSICAL_ADDRESS_BITS;
const PAGE_SIZE: u64 = 4096;
const KERNEL_PHYS_OFFSET: u64 = 0x8000_0000;
const KERNEL_DIRECT_MAP_PHYSICAL_LIMIT: u64 = 0x8000_0000;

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
///
/// The FDT is mandatory on this path. The memory map is an array of
/// OsMemoryEntry records and therefore must have a whole-record byte length.

/// The high-half kernel slot declared by the paired kernel linker script.
const KERNEL_VIRTUAL_BASE: u64 = 0xF000_0000;
const AARCH32_VIRTUAL_LIMIT: u64 = 1u64 << 32;

/// Validate a kernel PT_LOAD span independently from its physical load address.
pub(crate) fn validate_kernel_virtual_span(
    span_start: u64,
    span_end: u64,
    entry: u64,
) -> Result<(), &'static str> {
    if span_start < KERNEL_VIRTUAL_BASE
        || span_end <= span_start
        || span_end > AARCH32_VIRTUAL_LIMIT
        || entry < span_start
        || entry >= span_end
    {
        return Err("kernel ELF PT_LOAD span is outside the linker high-half window");
    }
    Ok(())
}

/// Return the AArch32 virtual address used for the KernelArgs pointer in r0.
///
/// The producer stores KernelArgs at the beginning of the physical boot-stack
/// reservation. The kernel preserves that reservation in its PHYS_OFFSET
/// direct map, so the handoff pointer must be PA + 0x80000000, not the raw
/// physical pointer into the loader's identity-mapped image.
pub(crate) fn kernel_args_virtual_address(
    stack_base: u64,
    stack_size: u64,
) -> Result<u32, HandoffValidationError> {
    let args_size = size_of::<KernelArgs>() as u64;
    if stack_size < args_size {
        return Err(HandoffValidationError::MissingRange(
            "KernelArgs storage in boot stack",
        ));
    }
    validate_region(
        "KernelArgs storage",
        stack_base,
        args_size,
        align_of::<KernelArgs>() as u64,
    )?;

    let stack_end = stack_base.checked_add(stack_size).ok_or(
        HandoffValidationError::PhysicalRangeOutOfBounds("boot stack direct map"),
    )?;
    if stack_base >= KERNEL_DIRECT_MAP_PHYSICAL_LIMIT
        || stack_end > KERNEL_DIRECT_MAP_PHYSICAL_LIMIT
    {
        return Err(HandoffValidationError::PhysicalRangeOutOfBounds(
            "boot stack direct map",
        ));
    }

    let virtual_address = stack_base
        .checked_add(KERNEL_PHYS_OFFSET)
        .filter(|address| *address < (1u64 << 32))
        .ok_or(HandoffValidationError::PhysicalRangeOutOfBounds(
            "KernelArgs virtual pointer",
        ))?;
    u32::try_from(virtual_address)
        .map_err(|_| HandoffValidationError::PhysicalRangeOutOfBounds("KernelArgs virtual pointer"))
}

/// Validate the physical ranges consumed by the ARMv7 entry path. The stack
/// reservation must also be large enough to hold KernelArgs and stay inside
/// the kernel's 2 GiB physical direct-map window.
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

    kernel_args_virtual_address(args.stack_base, args.stack_size)?;

    if args.areas_size % size_of::<OsMemoryEntry>() as u64 != 0 {
        return Err(HandoffValidationError::InvalidMemoryMapLength);
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_args() -> KernelArgs {
        KernelArgs {
            kernel_base: 0x0010_0000,
            kernel_size: 0x0008_0000,
            stack_base: 0x0020_0000,
            stack_size: 0x0001_0000,
            env_base: 0x0030_0000,
            env_size: 0x0000_1000,
            hwdesc_base: 0x0040_0000,
            hwdesc_size: 0x0000_1000,
            areas_base: 0x0050_0000,
            areas_size: (size_of::<OsMemoryEntry>() * 4) as u64,
            bootstrap_base: 0x0060_0000,
            bootstrap_size: 0x0004_0000,
        }
    }

    #[test]
    fn accepts_a_well_formed_handoff() {
        assert_eq!(validate_kernel_args(&valid_args()), Ok(()));
    }

    #[test]
    fn rejects_a_region_outside_the_lpae_address_width() {
        let mut args = valid_args();
        args.hwdesc_base = PHYSICAL_ADDRESS_LIMIT - PAGE_SIZE;
        args.hwdesc_size = PAGE_SIZE + 8;

        assert_eq!(
            validate_kernel_args(&args),
            Err(HandoffValidationError::PhysicalRangeOutOfBounds(
                "device tree"
            ))
        );
    }

    #[test]
    fn rejects_a_missing_device_tree() {
        let mut args = valid_args();
        args.hwdesc_base = 0;
        args.hwdesc_size = 0;

        assert_eq!(
            validate_kernel_args(&args),
            Err(HandoffValidationError::MissingRange("device tree"))
        );
    }

    #[test]
    fn rejects_a_misaligned_memory_map() {
        let mut args = valid_args();
        args.areas_base += 1;

        assert_eq!(
            validate_kernel_args(&args),
            Err(HandoffValidationError::MisalignedBase("memory map"))
        );
    }

    #[test]
    fn accepts_kernel_linker_high_half_span_after_physical_relocation() {
        assert_eq!(
            validate_kernel_virtual_span(0xF000_0000, 0xF012_0000, 0xF000_1000),
            Ok(())
        );
    }

    #[test]
    fn rejects_kernel_elf_still_linked_into_user_or_low_memory() {
        assert!(validate_kernel_virtual_span(0x4000_0000, 0x4010_0000, 0x4000_0000).is_err());
    }

    #[test]
    fn rejects_a_kernel_entry_outside_the_loaded_span() {
        assert!(validate_kernel_virtual_span(0xF000_0000, 0xF010_0000, 0xF020_0000).is_err());
    }

    #[test]
    fn places_kernel_args_in_the_boot_stack_direct_map_alias() {
        assert_eq!(
            kernel_args_virtual_address(0x4200_0000, 0x2_0000),
            Ok(0xC200_0000)
        );
    }

    #[test]
    fn rejects_a_boot_stack_too_small_for_kernel_args() {
        assert_eq!(
            kernel_args_virtual_address(0x4200_0000, 64),
            Err(HandoffValidationError::MissingRange(
                "KernelArgs storage in boot stack"
            ))
        );
    }

    #[test]
    fn rejects_a_boot_stack_outside_the_kernel_direct_map() {
        assert_eq!(
            kernel_args_virtual_address(0x7FFF_0000, 0x2_0000),
            Err(HandoffValidationError::PhysicalRangeOutOfBounds(
                "boot stack direct map"
            ))
        );
    }

    #[test]
    fn rejects_a_partial_memory_map_entry() {
        let mut args = valid_args();
        args.areas_size += 1;

        assert_eq!(
            validate_kernel_args(&args),
            Err(HandoffValidationError::InvalidMemoryMapLength)
        );
    }
}
