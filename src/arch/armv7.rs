//! ARMv7-specific validation for the shared boot handoff.
//!
//! This is a preflight check for the producer side. It does not create page
//! tables, enable the MMU, or prove that every range is mapped at handoff.

use core::mem::{align_of, size_of};

use crate::{KernelArgs, os::OsMemoryEntry};

/// ARMv7 LPAE output addresses are limited to a 40-bit physical address space.
pub const PHYSICAL_ADDRESS_BITS: u32 = 40;
pub const PHYSICAL_ADDRESS_LIMIT: u64 = 1u64 << PHYSICAL_ADDRESS_BITS;
const PAGE_SIZE: u64 = 4096;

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
    fn rejects_a_partial_memory_map_entry() {
        let mut args = valid_args();
        args.areas_size += 1;

        assert_eq!(
            validate_kernel_args(&args),
            Err(HandoffValidationError::InvalidMemoryMapLength)
        );
    }
}
