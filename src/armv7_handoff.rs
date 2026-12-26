//! Final AArch32 transition into the ARMv7 kernel's kstart entry.
//!
//! This is the last assembly boundary, not a complete platform backend. The
//! caller is responsible for CPU feature detection, page-table allocation,
//! cache maintenance, mapping construction and kernel argument preparation.

/// Enter the ARMv7 kernel after installing its LPAE translation regime.
///
/// # Safety
/// The caller must establish all of the following before calling:
///
/// - The CPU implements ARMv7 LPAE and supports the output addresses used by
///   the table pool and mappings.
/// - This code is executing from a physical identity mapping, with the MMU,
///   data cache and instruction cache disabled. The transition code's
///   identity-mapped instructions must remain mapped until the final branch.
/// - ttbr0_base is a 32-byte-aligned physical address of a valid four-entry
///   L1 table. The table tree covers this routine, kernel_entry, and
///   kernel_args; the latter two are virtual addresses.
/// - The initial tables use the kernel's 32-bit TTBR0 regime and MAIR indices:
///   Attr0 Normal WB/WA, Attr1 Device-nGnRE and Attr2 Normal non-cacheable.
/// - All page-table writes and executable kernel bytes have reached memory.
///   The caller has performed any platform-specific outer-cache maintenance.
/// - The primary CPU is the only active CPU using this translation regime.
///
/// TTBCR_LPAE_TTBR0 sets EPD1=1 so TTBR1 walks are disabled. The routine
/// enters SVC mode, masks IRQ/FIQ, installs TTBCR/MAIR0/TTBR0,
/// invalidates TLB/instruction-cache/branch-predictor state, enables the MMU
/// and instruction cache, then branches with kernel_args in r0. The data
/// cache intentionally remains disabled until a separate cache policy exists.
pub(crate) const TTBCR_LPAE_TTBR0: u32 = 0x8080_3500;

#[unsafe(naked)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn armv7_lpae_enter(
    kernel_entry: u32,
    kernel_args: u32,
    ttbr0_base: u64,
) -> ! {
    core::arch::naked_asm!(
        ".arm",
        // Preserve the two virtual handoff arguments before using scratch regs.
        "mov r4, r0",
        "mov r5, r1",

        // Select privileged SVC mode and mask both interrupt classes.
        "mrs r12, cpsr",
        "orr r12, r12, #0xC0",
        "bic r12, r12, #0x1F",
        "orr r12, r12, #0x13",
        "msr cpsr_c, r12",

        // 32-bit TTBR0, LPAE enabled, inner-shareable WB table walks.
        "ldr r12, ={ttbcr}",
        "mcr p15, 0, r12, c2, c0, 2",

        // Match kernel/src/arch/armv7/paging.rs exactly.
        "ldr r12, ={mair0}",
        "mcr p15, 0, r12, c10, c2, 0",

        // The u64 third argument is passed in r2:r3 by the AArch32 ABI.
        "mcrr p15, 0, r2, r3, c2",

        // Invalidate translations and fetched instructions before enabling.
        "mov r12, #0",
        "dsb sy",
        "mcr p15, 0, r12, c8, c7, 0",
        "mcr p15, 0, r12, c7, c5, 0",
        "mcr p15, 0, r12, c7, c5, 6",
        "dsb sy",
        "isb",

        // Enable the MMU and I-cache, clear high vectors so the kernel's VBAR
        // setup takes effect, and leave the data cache disabled.
        "mrc p15, 0, r12, c1, c0, 0",
        "bic r12, r12, #0x2000",
        "ldr r6, ={sctlr_set}",
        "orr r12, r12, r6",
        "mcr p15, 0, r12, c1, c0, 0",
        "dsb sy",
        "isb",

        // kstart expects the virtual KernelArgs pointer in r0.
        "mov r0, r5",
        "bx r4",

        ttbcr = const TTBCR_LPAE_TTBR0,
        mair0 = const crate::armv7_lpae::MAIR0_VALUE,
        sctlr_set = const 0x0000_1001u32,
    );
}
