# 🌈 ARMv7 ELF loading and pre-boot validation contract

## 🌈 Scope

This document describes the bootloader side of the ARMv7 kernel ELF contract
and the additional static evidence recommended before QEMU or H3 execution.

The current loader implementation already performs bounded ELF32/AArch32
validation and preserves PT_LOAD permissions in its LPAE mapping plan. The
remaining recommendation is to make the produced loader ELFs, the kernel
program headers and the exact mapping plan visible as CI evidence before
starting the guest.

This is a verification improvement, not a report of a confirmed loader/kernel
layout contradiction.

## 🌈 ELF parser guarantees already implemented

The ARMv7 ELF parser accepts an ELF32 little-endian ARM executable with the
expected ELF version and header sizes. It validates the program header table
before iterating it and bounds the number of entries.

For every PT_LOAD, the parser checks:

- the segment's file-backed range remains inside the ELF bytes;
- p_filesz is no greater than p_memsz;
- p_align is valid and power-of-two when greater than one;
- file-offset and virtual-address alignment congruence;
- virtual and physical/load ranges remain in the AArch32 address space;
- non-empty memory ranges;
- no overlapping load ranges, in either the physical/load or virtual view.

The entry point must fall inside a PT_LOAD segment marked executable. The
copy routine copies the file-backed portion and zeroes the remaining
p_memsz - p_filesz tail.

The loader's contiguous kernel allocation is derived from the page-rounded
span of the kernel PT_LOAD virtual ranges. Each segment is copied at its
offset from that image base.

## 🌈 LPAE mapping preserves segment permissions

The production backend builds a distinct page mapping for each page-rounded
kernel PT_LOAD segment. It preserves the segment's writable and executable
flags when creating the LPAE mapping. Gaps between PT_LOAD segments remain
unmapped.

This is important: the kernel image is not intentionally mapped as one
globally writable and executable range. The static and runtime evidence
should retain that distinction.

The bootloader and kernel share the following regime:

- AArch32 with LPAE long descriptors;
- TTBCR.EAE = 1, TTBCR.T0SZ = 0;
- MAIR0 = 0x004404FF;
- PHYS_OFFSET = 0x80000000 for direct-map aliases;
- kernel high-half window beginning at 0xF0000000.

The current kernel linker script has its ELF header page outside PT_LOAD.
The first page-rounded PT_LOAD currently begins at 0xF0001000. The
physical base of the contiguous kernel buffer must therefore map at that
first page-rounded PT_LOAD virtual address, preserving each segment's
relative VMA-to-physical offset. It must not be inferred as KERNEL_OFFSET
without reading the program headers.

The bootloader's handoff documentation already records this one-page detail.
The CI should now prove it from the actual linked kernel ELF, not only from a
human-maintained comment.

## 🌈 Validate all central executable artifacts before QEMU

Run the same independent ELF inspection for:

1. the kernel ELF supplied to the loader;
2. the production QEMU loader ELF itself;
3. the production H3 loader ELF itself.

At minimum, retain:

~~~sh
readelf -h ARTIFACT
readelf -lW ARTIFACT
readelf -A ARTIFACT
~~~

For the kernel, validate ELF32/LE/ARM, expected executable type, the
kstart entry, the first page-rounded PT_LOAD address, every segment's
physical/load range, alignment and PF_R/PF_W/PF_X flags.

For each loader ELF, independently validate ELF32/LE/ARM, its entry inside an
executable PT_LOAD, segment file/memory ranges, alignment, bounds, overlap
and permissions. A loader building successfully does not validate the
loader's own ELF layout.

Capture ARM attributes such as CPU architecture/profile, instruction-state
requirements, VFP/NEON usage and Tag_ABI_VFP_args. The expected attributes
for the bare-metal loader, kernel and userspace are not automatically
identical. Define the expectation for each artifact class and record the
raw readelf -A report. Do not apply the userspace hard-float requirement
blindly to the bare-metal loader or kernel.

## 🌈 Compare ELF program headers with the mapping plan

The recommended next static test is a host-side mapping-plan validator that
consumes the kernel ELF and the loader's declared mapping output, or a
structured report emitted by the production preflight.

For every PT_LOAD, compare:

| ELF field | Mapping evidence |
|---|---|
| p_vaddr and p_memsz | Page-rounded virtual interval |
| p_paddr / selected load address | Physical destination interval |
| p_filesz and p_memsz | Copy length and zero-filled BSS tail |
| p_align | Validated alignment and page envelope |
| p_flags | Effective writable/executable leaf permissions |
| ELF entry | Must resolve inside an executable mapped segment |

The comparison should reject:

- a one-page high-half offset;
- a physical range outside the selected board RAM window;
- a VMA or PA overflow;
- overlapping physical or virtual PT_LOAD intervals;
- a writable+executable segment unless explicitly reviewed;
- executable permissions on gaps or data-only regions;
- a mapping that broadens a segment's permissions;
- a non-executable or unmapped entry point.

The loader's existing bounded parser and permission-preserving mapping code
should remain the implementation under test. This proposed validator is
additional regression evidence, not a request to replace the production
parser with a second independent loader.

## 🌈 QEMU and H3 build evidence

Before launching QEMU virt, upload the kernel and QEMU loader header,
program-header and attribute reports. Before the H3 packaging/runtime lane,
upload the corresponding H3 loader reports as well.

The H3 report must use the H3-specific linker configuration and physical
memory window. QEMU virt loader evidence cannot substitute for it.

Keep these preflight checks separate from the runtime acceptance:

- QEMU virt proves only the QEMU platform, devices and boot path actually
  exercised by that test.
- QEMU orangepi-pc proves only the H3-family devices and memory model
  actually emulated by QEMU.
- Physical Orange Pi One acceptance remains necessary for board wiring,
  clocks, regulators, DRAM/FDT, HDMI PHY, USB host controllers and electrical
  behavior.

## 🌈 Linker diagnostics follow-up

A separate linker/hardening audit remains required for warnings such as
objects lacking .note.GNU-stack metadata and linker options reported as
ignored. Capture the complete link command, affected object and output ELF;
then determine whether the warning changes the effective stack policy or
other output behavior. These diagnostics are not currently classified as
ARMv7 boot blockers without a demonstrated affected artifact or runtime
failure.

Do not suppress such warnings globally before their source and impact have
been established.

## 🌈 Related contracts

- [Kernel handoff ABI and translation regime](ARMV7-KERNEL-HANDOFF.md)
- [Production ARMv7 boot](ARMV7-PRODUCTION-BOOT.md)
- [Kernel LPAE static load contract](https://github.com/danimesq/kernel/blob/main/docs/ARMV7-ELF-LPAE-STATIC-CONTRACT.md)
- [Redox ARMv7 CI validation register](https://github.com/danimesq/redox/blob/main/docs/ARMV7-CI-VALIDATION-FOLLOWUPS.md)

This page defines the desired evidence. It does not claim that the
recommended mapping-plan report or the physical Orange Pi One acceptance
already exists.
