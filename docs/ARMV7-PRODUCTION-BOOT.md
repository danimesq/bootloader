# 🌈 ARMv7 production backend (experimental)

This document describes the AArch32 production-loader path targeting QEMU
`virt`. The binary contract and producer are implemented; end-to-end boot
evidence is enforced by a separate QEMU integration job. A successful build
alone is not considered boot evidence.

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
FDT source and allocator high-water prefix, including the kernel image,
bootstrap/initfs, environment, boot-stack reservation, VirtIO queue and LPAE
page-table pool.

## Kernel image and mappings

The ELF32/ARM loader validates PT_LOAD spans against the kernel's high-half
linker window beginning at 0xF0000000, copies the segments into one contiguous
physical allocation, and preserves writable/executable segment permissions.
It constructs the kernel's physical direct-map aliases, maps the loader image
for the transition, and maps FDT-discovered VirtIO-MMIO plus QEMU PL011 as
Device memory.

The handoff structure is written at the beginning of the allocated
`KernelArgs.stack_base` reservation. The pointer in r0 is the direct-map
virtual alias `stack_base + 0x80000000`, not a raw physical pointer into the
loader's own stack. This matters because the kernel switches to its own TTBR
during early startup.

The transition assembly selects SVC mode, masks IRQ/FIQ, installs the
kernel-compatible TTBR0/MAIR0 configuration, invalidates translation/fetch
state, enables the MMU and I-cache, and branches to `kstart`. The data cache
intentionally remains disabled in this first experimental path.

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

The end-to-end test additionally builds the paired kernel branch, creates a
minimal RedoxFS test image, and runs both binaries together:

~~~sh
cargo install redoxfs --version 0.8.0 --locked --no-default-features --features std,log --bin redoxfs-ar
KERNEL_ELF=/path/to/kernel.elf \
BOOTLOADER_ELF=/path/to/armv7-production-loader.elf \
bash scripts/test-armv7-kernel-qemu.sh
~~~

The integration test requires the real kernel markers
`ARMV7: KMAIN ENTERED` and `ARMV7: PAGE TABLE ACTIVE`, then requires the
test ELF to enter User mode and complete a real SVC SYS_WRITE through the
kernel debug capability:

`ARMV7: USERSPACE ENTRY SVC WRITE PASSED`

The standalone marker `ARMV7: ENTRY SHIM ENTERED` remains a separate smoke
result and cannot satisfy either full-kernel or first-syscall gates.

The verified acceptance boundary is single-core QEMU `virt`, including the
first userspace instruction stream and one successful syscall. This does not
claim a complete Redox userspace, SMP, Allwinner H3 support, or physical-board
operation. Orange Pi PC QEMU is tracked separately in
[ARMV7-ORANGEPI-PC-QEMU.md](ARMV7-ORANGEPI-PC-QEMU.md).


## RedoxFS version policy

The current ARMv7 production boot path intentionally remains on RedoxFS **0.8**. It already builds for ARMv7 without changing the RedoxFS repository and is sufficient for the QEMU kernel-handoff milestone and the first Orange Pi bring-up.

The RedoxFS 0.9.1 asynchronous API migration is deferred until Redox is already booting and operating on the physical Orange Pi One (Allwinner H3). Do not upgrade this bootloader's dependency, lockfile or CI tooling before that hardware milestone. No RedoxFS source change or version bump is required for the current work.


## QEMU acceptance result

On 2026-12-13, [bootloader CI run 49122407406, attempt 3](https://github.com/danimesq/bootloader/actions/runs/49122407406) completed successfully. The production ARMv7 loader, RedoxFS 0.8 image, real kernel and official initfs builder passed the integrated QEMU `virt` test. The trace shows the test ELF entering User mode and completing the required SVC SYS_WRITE. The serial log contains `ARMV7: USERSPACE ENTRY SVC WRITE PASSED`.

The paired kernel's ARMv7 build/ELF check and toolchain audit also passed on kernel commit `53a38f2948e8b1d833a2e00e3909a196a3e563fa`. This is a first-userspace-syscall milestone, not a complete Redox userspace or H3/Orange Pi board-support claim.
