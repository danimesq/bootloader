# 🌈 ARMv7 production backend (experimental)

This document describes the first wired AArch32 production-loader path for
QEMU virt. It is an implementation checkpoint, not a claim that the real
Redox kernel has booted successfully.

## Entry contract

The assembly entry runs in privileged AArch32 ARM state, masks asynchronous
abort/IRQ/FIQ, selects SVC, saves the incoming FDT pointer from r2, installs a
16 KiB loader stack, clears .bss and calls Rust with the FDT address in r0.
The Rust backend refuses to proceed unless SCTLR.M, SCTLR.C and SCTLR.I are
clear and the CPU advertises LPAE. A zero FDT argument selects the QEMU virt
fixture fallback at physical 0x40000000; it is not a generic firmware ABI.

## Physical memory and allocation

The backend validates and copies the complete declared FDT into page-aligned
storage inside the loader image. Its source range is kept reserved as well.
The allocator is a monotonic bump allocator initialized from an FDT-derived
Free RAM range below the 2 GiB kernel direct-map limit. The allocator never
frees before handoff. The final AREAS map reserves the loader image, original
FDT source and allocator high-water prefix, which accounts for allocations
made for the kernel image, stack, environment, bootstrap/initfs, VirtIO queue
and LPAE page-table pool.

This policy deliberately rejects memory layouts outside the current QEMU-virt
addressing assumptions instead of silently treating arbitrary physical memory
as identity mapped. DMA pointer conversion is permitted only while the MMU is
disabled and only for buffers inside the checked address window.

## Kernel image and mappings

The ELF32/ARM loader validates PT_LOAD spans against the kernel's high-half
linker window beginning at 0xF0000000, copies each segment into one contiguous
physical allocation and builds mappings with the segment's writable and
executable permissions. It also constructs the kernel direct-map view for
RAM, identity maps the loader image for the transition stub/active stack, and
maps discovered VirtIO-MMIO and the QEMU PL011 window as Device memory.

The LPAE builder creates the table hierarchy in separately allocated,
page-aligned memory. The transition assembly installs the kernel-compatible
TTBR0/MAIR0 configuration, invalidates translation/fetch state, enables the
MMU and I-cache, then branches with the KernelArgs pointer in r0. The data
cache intentionally remains disabled at this stage.

## Build and evidence

Build the isolated entry/FDT/map fixture with:

~~~sh
make TARGET=armv7a-none-eabi all
make TARGET=armv7a-none-eabi qemu-smoke
~~~

Build the production ARMv7 loader ELF with:

~~~sh
make TARGET=armv7a-none-eabi production-loader
~~~

GitHub Actions builds both images separately. The smoke marker
ARMV7: ENTRY SHIM ENTERED proves only the standalone fixture. The required
end-to-end acceptance remains ARMV7: KMAIN ENTERED emitted by the pinned
real kernel in QEMU. No full boot should be declared until that marker is
observed and the logs are retained.
