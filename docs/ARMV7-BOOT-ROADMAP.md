# 🌈 ARMv7 bootloader roadmap

This roadmap deliberately splits the ARMv7/AArch32 work into reviewable increments.
The goal is to make each pull request build on a stable contract and prove one
new capability without pretending that a compile-only check is a successful boot.

## 🌈 Scope of the current PR

The current PR establishes the shared boot ABI, adds a producer-side
preflight validator, and includes an isolated AArch32 entry/FDT/memory-map
smoke executable.

Included:

- Freeze the 96-byte KernelArgs layout and 24-byte OsMemoryEntry layout.
- Keep the architecture-neutral hardware-description fields; ARM supplies an FDT.
- Validate that all six address/size pairs are present, aligned and contained
  in the 40-bit LPAE physical-address envelope.
- Validate that the memory-map byte length contains whole OsMemoryEntry records.
- Unit-test valid and malformed handoff examples.
- Build a dedicated armv7a-none-eabi ELF with its own linker script.
- Establish a real AArch32 entry symbol, SVC mode, a private stack and early
  PL011 serial output on QEMU Cortex-A7.
- Discover the QEMU virt test DTB in its reserved first-MiB RAM window.
- Validate FDT v17+ headers, section bounds/alignment, reservation-map termination
  and the structure token/property-name boundaries.
- Copy the complete FDT into page-aligned private storage, rejecting undersized,
  out-of-range and physically overlapping source/destination ranges.
- Extract RAM from root memory nodes and reservations from the FDT reservation
  map plus concrete /reserved-memory child reg ranges.
- Ignore unrelated cell-count properties such as /cpus #size-cells = 0 when
  interpreting root memory tuples; reject unsupported dynamic reservations.
- Build sorted, non-overlapping 24-byte memory entries from declared RAM only.
- Round RAM inward and reservations outward to 4 KiB pages; merge reservations,
  reject overlapping RAM banks, and keep MMIO/non-RAM addresses out of Free.
- Reserve the QEMU DTB/boot-data window and the complete linker-defined shim ELF.
- Require serial evidence for FDT validation/preservation and the resulting
  Free/Reserved memory-map entries in QEMU.
- Keep the entry/FDT/map probe separate from production UEFI dispatch and
  kernel loading.
- Preserve the existing x86, AArch64 and RISC-V boot paths.

This is still not an AArch32 production loader. The target builds an isolated
entry/FDT/memory-map smoke executable; its fixed QEMU DTB source address is a
fixture-specific discovery rule, not a universal firmware register ABI. The
memory map is held in the shim's own buffer and is not yet emitted by the real
bootloader's Os backend or passed through KernelArgs. Kernel/initfs storage,
stack, environment and future page tables are not allocated by this test.
Host unit tests exercise parsing and map construction without claiming a
complete ARM boot.

## 🌈 Proposed follow-up pull requests

The PR numbers below are sequencing labels, not GitHub issue or PR numbers.

## 🌈 Current entry-shim implementation

See [AArch32 entry-shim smoke test](ARMV7-AARCH32-ENTRY-SHIM.md) for the exact
entry-state contract, memory layout, QEMU invocation and serial acceptance
marker.

The existing asm/arm/start.s remains untouched because it is a kernel startup
path that calls kstart, not a proven bootloader/firmware entry.

### 🌈 FDT discovery, validation and preservation (current PR)

See [FDT discovery, validation and preservation](ARMV7-FDT-DISCOVERY.md) for
the input contract, FDT v17+ validation, bounded section parsing, copied blob
and extracted physical ranges.

For the current Generic Loader test, the QEMU virt board places its generated
DTB in the first MiB of RAM beginning at physical address 0x4000_0000. The
isolated shim validates that board-provided blob and copies exactly totalsize
bytes into page-aligned private storage. This remains a QEMU-specific input
rule; a production backend must obtain the FDT address and accessible bounds
from its selected boot protocol.

### 🌈 Physical memory map and reservations (current PR)

See [ARMv7 physical memory map and reservations](ARMV7-MEMORY-MAP.md) for the
record layout, page rules, supported reservation sources, host tests and QEMU
serial evidence.

The no-allocation builder consumes RAM ranges from root FDT memory nodes and
reservations from both the FDT reservation map and /reserved-memory child
nodes. It then adds the QEMU first-MiB DTB/boot-data window and the complete
linker-defined shim image as platform reservations.

Acceptance for this stage: QEMU builds a sorted, non-overlapping map using
only declared RAM. Its serial output reports one Reserved interval covering
the DTB window and shim image and a separate Free interval covering the
remaining RAM. Host tests cover page rounding, reservation subtraction,
merging, overlapping RAM rejection, MMIO exclusion, range overflow and
capacity failures.

This output is still private to the standalone shim. It is not the production
OsMemoryEntry array and is not yet wired to KernelArgs. The production loader
integration must include every real loader-owned allocation, preserve the FDT
copy through handoff and supply the resulting table through areas_base/areas_size.

### 🌈 Storage and RedoxFS access

Add only the storage path required by the first supported platform.

- Choose the first supported boot medium and its device interface.
- For QEMU virt, evaluate the platform's available virtio transport and use a
  small block-device implementation rather than importing unrelated UEFI code.
- Read and validate the RedoxFS volume.
- Keep device discovery and block I/O separate from the common filesystem flow.

Acceptance: the loader can read the kernel and initfs files from a known test
image, with deterministic failure diagnostics when the device or volume is absent.

### 🌈 ELF32 kernel and initfs loading

Implement the AArch32 image-loading path as a separately testable unit.

- Validate ELF32, little-endian headers and ARM machine type.
- Validate program-header bounds and each PT_LOAD segment.
- Allocate and populate the required load segments, honoring file size,
  memory size, alignment and zero-filled tails.
- Validate the entry point and ensure it lies in an executable loaded segment.
- Allocate the bootstrap/initfs, environment and boot stack.
- Reject address overflow, overlap and unsupported ELF features explicitly.

Acceptance: tests prove segment placement and rejection behavior; a test image
can be loaded without transferring control to it.

### 🌈 ARMv7 LPAE page tables

Implement AArch32 LPAE separately from the existing AArch64 page-table builder.

- Define ARMv7 long-descriptor table and block/page formats.
- Check CPU support and the implemented physical-address width.
- Map the loader transition code, kernel, stack, KernelArgs, FDT, memory map,
  initfs and required MMIO regions.
- Apply correct normal-memory and device-memory attributes.
- Keep the mappings needed across the MMU transition valid.
- Test descriptor encoding and address-boundary behavior on the host.

Acceptance: the table builder produces validated descriptors and a documented
mapping plan. A successful table build alone is not a successful MMU transition.

### 🌈 CPU state and kernel handoff

Perform the final architecture-specific transition only after the earlier
contracts are stable.

- Establish the required ARMv7 exception mode, stack and interrupt state.
- Configure LPAE translation registers and required control bits in the
  architecture-defined order.
- Use barriers and TLB maintenance where required by the transition.
- Ensure the entry address and every pointer passed to the kernel are mapped.
- Pass the KernelArgs pointer in r0, matching the shared ABI.
- Keep the transition in a small assembly boundary with an explicit register
  contract; do not hide the transition inside generic Rust code.

Acceptance: the real loader transfers control to the expected kernel entry
without returning, and serial evidence distinguishes loader entry, handoff
ready, and kernel entry.

### 🌈 End-to-end QEMU integration

Make the complete path reproducible and enforce it in CI.

- Build the real AArch32 loader and the real ARMv7 kernel.
- Boot the selected Cortex-A7 machine and firmware/chainloader combination.
- Exercise the real FDT, memory map, storage, ELF loader, LPAE tables and handoff.
- Assert a kernel-side marker such as ARMV7: KMAIN ENTERED.
- Preserve serial logs and useful failure output as CI artifacts.
- Keep smoke tests clearly separate from the full boot acceptance test.

Acceptance: CI fails unless the real loader reaches the real kernel's kmain
marker. A standalone binary printing to serial is not sufficient evidence.

## 🌈 Dependency order

The intended dependency chain is:

1. Shared ABI, preflight validation, isolated AArch32 entry shim, QEMU FDT validation/preservation and smoke memory-map construction (current PR).
2. Production memory-map integration with the real loader's OsMemoryEntry array and KernelArgs.
3. Storage and RedoxFS access.
4. ELF32 kernel and initfs loading.
5. ARMv7 LPAE page tables.
6. CPU state and final kernel handoff.
7. End-to-end QEMU boot and CI acceptance.

Some implementation details may be developed in parallel after their interfaces
are agreed, but the integration PR must consume the real outputs of every stage.

## 🌈 Non-goals for the current PR

- No fake armv7-unknown-uefi target.
- No ARMv7 code that reuses AArch64 system-register sequences.
- No placeholder handoff producer populated with test addresses.
- No claim of a working AArch32 boot.
- No changes to the paired kernel PR merely to make this bootloader PR appear complete.
