# 🌈 ARMv7 production adapter contracts

This note distinguishes the shared implementation primitives from the
current QEMU-virt production backend that composes them.

## 🌈 FDT and physical memory map

The production backend validates and preserves the FDT, extracts RAM and
reservations, discovers the enabled VirtIO-MMIO block device, and creates the
shared 24-byte `OsMemoryEntry` array. The complete loader image, original FDT
source, FDT copy and allocator high-water range are reserved before handoff.
Only FDT-declared RAM below the kernel's 2 GiB direct-map limit is used by the
initial allocator.

The current platform implementation intentionally rejects unsupported
address layouts instead of silently assuming that arbitrary MMIO or RAM is
identity mapped. Non-identity bus `ranges` translation for the VirtIO probe
is not implemented yet.

## 🌈 VirtIO-MMIO and RedoxFS

`src/armv7_virtio.rs` implements a bounded synchronous VirtIO-MMIO v2 block
reader with the mandatory VERSION_1 feature, a page-aligned physically
contiguous queue and three-descriptor requests. Reads are supported; writes
return EIO through the RedoxFS adapter.

The QEMU-virt backend translates the FDT-provided MMIO aperture, maps it with
Device attributes, allocates and reserves the DMA queue, and attaches the
read-only `RedoxFsVirtioDisk` adapter. The production path opens RedoxFS and
loads `usr/lib/boot/kernel` and `usr/lib/boot/initfs` from it.

## 🌈 ELF32 PT_LOAD loading

`Elf32Image::new()` validates ELF32 little-endian ET_EXEC for EM_ARM,
bounds the program-header table and each file range, checks alignment and
32-bit address overflow, rejects overlapping load ranges, and requires the
entry point to belong to an executable PT_LOAD segment.

The platform backend copies all validated PT_LOAD segments into one
contiguous page-aligned physical allocation, zeroes memory tails and maps the
segments into the kernel's high-half window beginning at 0xF0000000. Writable
and executable permissions are preserved per segment.

## 🌈 ARMv7 LPAE table construction

`src/armv7_lpae.rs` builds L1/L2/L3 long-descriptor tables with 4 KiB pages
from a caller-owned, contiguous, 4 KiB-aligned physical pool. It validates
32-bit virtual and 40-bit physical ranges and emits the exact attributes
configured by the kernel: AttrIndx 0 Normal WB/WA, AttrIndx 1 Device-nGnRE,
and AttrIndx 2 Normal non-cacheable (`MAIR0 = 0x004404FF`).

The QEMU-virt backend checks LPAE support and the disabled MMU/cache entry
state, creates the complete initial mapping plan for the loader, kernel,
direct-mapped RAM, VirtIO-MMIO and PL011, then performs the assembly
translation-register transition.

## 🌈 CPU state and handoff

The assembly boundary in `src/armv7_handoff.rs` enters SVC mode, masks
IRQ/FIQ, selects 32-bit TTBR0 LPAE with TTBR1 walks disabled, writes
MAIR0=0x004404FF, installs TTBR0, invalidates TLB/I-cache/branch-predictor
state, enables the MMU and I-cache, and branches to `kstart`.

The producer writes the 96-byte `KernelArgs` object at physical
`stack_base`, in a range the kernel preserves through its direct map. It
passes `stack_base + 0x80000000` in r0. All address/size fields inside the
structure remain physical values, matching the kernel's `KernelArgs`
helpers. The data cache remains disabled until a later cache-policy milestone.

## 🌈 End-to-end evidence boundary

The bootloader CI now includes an integration job that builds the paired
ARMv7 kernel branch and production loader, creates a RedoxFS image containing
the actual `kernel.elf` plus a minimal magic-valid initfs fixture, then boots
both on QEMU `virt`. It requires `ARMV7: PAGE TABLE ACTIVE` and the real
kernel's `ARMV7: KMAIN ENTERED` marker.

This verifies the producer/consumer path through the kernel's page-table
switch and into `startup::kmain`. It does not claim first userspace execution,
SMP, QEMU H3 or Orange Pi One hardware. The standalone entry/FDT/map smoke
fixture remains a separate and weaker test.
