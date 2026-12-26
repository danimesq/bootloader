# 🌈 ARMv7 bootloader roadmap

This roadmap deliberately splits the ARMv7/AArch32 work into reviewable increments.
The goal is to make each pull request build on a stable contract and prove one
new capability without pretending that a compile-only check is a successful boot.

## 🌈 RedoxFS version policy and Orange Pi milestone

The current ARMv7 bring-up deliberately uses RedoxFS **0.8**. This dependency already compiles for ARMv7 without changing the RedoxFS repository, and the production loader has its matching synchronous disk adapter. Keep that known integration stable while completing the QEMU handoff and the first physical-board boot.

**Do not migrate the bootloader to RedoxFS 0.9.1 during the current ARMv7 handoff work.** The 0.9.1 asynchronous API integration is scheduled for a later phase, only after Redox is already booting and operating on the physical Orange Pi One (Allwinner H3). It will be a separate consumer-integration change, not a prerequisite for reaching `startup::kmain` or for the first Orange Pi bring-up.

No RedoxFS source change, crate-version bump, or replacement filesystem is required for the current milestone. The current dependency and lockfile stay on 0.8 until that later migration is deliberately opened.


## 🌈 Current verified status (2026-12-13)

**The production QEMU virt handoff is now verified through the first real userspace syscall.** [Bootloader CI run 49122407406, attempt 3](https://github.com/danimesq/bootloader/actions/runs/49122407406) passed on 2026-12-13 with the real kernel, the official initfs builder and RedoxFS 0.8. Its serial evidence includes `ARMV7: USERSPACE ENTRY SVC WRITE PASSED`. The paired kernel HEAD `53a38f2948e8b1d833a2e00e3909a196a3e563fa` passed [AArch32 build/ELF validation](https://github.com/danimesq/kernel/actions/runs/49125778435) and the [toolchain audit](https://github.com/danimesq/kernel/actions/runs/49125778439).

**The separate Allwinner H3 QEMU SD transport gate has also passed.** [Orange Pi PC QEMU CI run 49128287185](https://github.com/danimesq/bootloader/actions/runs/49128287185) built U-Boot SPL from `orangepi_pc_defconfig`, created the 256 MiB Redox SD image, and booted the H3 BootROM/U-Boot chain from the SD card. U-Boot loaded the real kernel ELF and initfs from FAT32 and read 256 sectors from the raw RedoxFS partition. The [SD image and serial log artifact](https://github.com/danimesq/bootloader/actions/runs/49128287185/artifacts/16681759627) records this result.

These are two distinct evidence boundaries. QEMU `virt` proves first User-mode execution plus one SVC write; QEMU `orangepi-pc` proves the BootROM/SPL/U-Boot/SD media path. **Neither proves a native Redox H3 kernel boot or a native Redox sunxi-mmc driver.** Orange Pi One physical hardware and SMP remain unvalidated.

The paired kernel branch now contains the IRQ return fix at `53a38f2948e8b1d833a2e00e3909a196a3e563fa`. User-mode IRQ returns branch through the saved user PC; the privileged return trampoline is kept for same-privilege SVC returns.

The paired kernel's generic-timer interrupt resolver was also updated to decode raw FDT properties, reject duplicate phandles and fail closed on unsupported interrupt formats. The kernel's broader IRQ-controller graph parser still has a separate panic-mode hardening task; this does not change the proven QEMU handoff boundary.

The detailed staged descriptions below preserve the history and design rationale of the implementation. Where their old "still required", "pending", or "not yet" wording conflicts with this status snapshot, this verified status takes precedence. The next bootloader phase is to separate QEMU-specific assumptions from reusable ARMv7 logic and add a distinct H3/Orange Pi path without regressing the approved QEMU path.

The current branch establishes the shared boot ABI and preflight validator,
keeps the isolated AArch32 entry/FDT/memory-map smoke executable, and wires an
experimental QEMU-virt production backend around the FDT allocator, VirtIO-
MMIO/RedoxFS, ELF32 loading, LPAE tables and the final AArch32 handoff. The
production image now has a dedicated entry/linker/build path. It remains an
integration candidate: a real kernel boot and the kernel-side marker are still
required before calling the path complete.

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
- Expose an adapter that writes the FDT-derived map directly into the shared
  production AREAS array used by KernelArgs.
- Extract FDT nodes compatible with virtio,mmio and their reg ranges.
- Validate ELF32 little-endian ARM executables and every PT_LOAD segment,
  including executable entry coverage, overlap, alignment and BSS zeroing.
- Build ARMv7 LPAE L1/L2/L3 long-descriptor tables from a caller-owned pool,
  with memory attributes and access permissions.
- Provide a bounded VirtIO-MMIO v2 block reader and a read-only RedoxFS Disk
  adapter with an explicit DMA-buffer physical-address translator.
- Round RAM inward and reservations outward to 4 KiB pages; merge reservations,
  reject overlapping RAM banks, and keep MMIO/non-RAM addresses out of Free.
- Reserve the QEMU DTB/boot-data window and the complete linker-defined shim ELF.
- Require serial evidence for FDT validation/preservation and the resulting
  Free/Reserved memory-map entries in QEMU.
- Keep the entry/FDT/map probe separate from production UEFI dispatch and
  kernel loading.
- Preserve the existing x86, AArch64 and RISC-V boot paths.

The production AArch32 backend described here remains specifically
targeted at QEMU `virt`; it assumes the selected entry protocol supplies the
FDT physical address in r2 (zero selects the fixture-specific QEMU fallback)
and requires SCTLR.M, SCTLR.C and SCTLR.I clear at entry. Its heap allocator
uses an FDT-derived Free range and reserves its high-water prefix through
handoff. The retained FDT copy and AREAS table remain inside the linker-defined
loader-image reservation. The backend wires VirtIO-MMIO/RedoxFS, ELF32 PT_LOAD
copying, LPAE mapping construction and the assembly transition. This path now
has successful first-userspace/SVC evidence; the entry-shim smoke remains a
separate component test.

The H3 QEMU track is documented separately in
[ARMV7-ORANGEPI-PC-QEMU.md](ARMV7-ORANGEPI-PC-QEMU.md). It currently validates
the Allwinner BootROM/U-Boot SD boot chain and storage reads. It does not reuse
this QEMU-virt PL011/VirtIO adapter, and it does not yet boot the Redox kernel
on H3.


## 🌈 Scope of the current PR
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

The FDT builder is now also available through
install_armv7_memory_map(), which writes directly into the production static
AREAS array. On target_arch=arm, KernelArgs.areas_base points at that same
array and areas_size covers exactly the initialized records. The caller must
pass a retained FDT copy and reserve every loader-owned allocation, including
the loader image that contains AREAS. This helper is not called by a
production ARMv7 backend yet; adding that backend and proving the resulting
KernelArgs at handoff remains required.

### 🌈 Storage and RedoxFS access

The first block-I/O building block is now present:

- FDT parsing collects reg ranges from enabled nodes compatible with
  virtio,mmio. The current probe accepts only ranges whose parent-bus address
  is already directly accessible; non-identity ranges still need translation.
- The VirtIO-MMIO v2 reader negotiates VERSION_1, configures a bounded queue,
  polls synchronously with a timeout, and reads 512-byte sectors.
- The RedoxFS Disk adapter converts RedoxFS block numbers to VirtIO sectors.
  It is read-only and requires the backend to supply a DMA translation
  callback that validates physical contiguity.

Still required: an ARMv7 Os backend must map the discovered MMIO region as
Device memory, allocate and reserve DMA queue memory, attach the device,
provide a contiguous-buffer translator, and open the RedoxFS volume. The
transport and adapter are not yet invoked by the common boot path.

Acceptance: the production loader reads kernel and initfs files from a known
RedoxFS image, with deterministic diagnostics when the device or volume is
absent.

### 🌈 ELF32 kernel and initfs loading

The allocation-free ELF32 parser and PT_LOAD copier are now implemented
in src/armv7_elf.rs:

- Require ELF32, little-endian, ET_EXEC and EM_ARM.
- Bound the program-header table and every file-backed segment.
- Reject p_filesz greater than p_memsz, invalid alignment, 32-bit range
  overflow, overlapping load ranges and an entry outside executable PT_LOAD.
- Expose validated segment metadata; copy_load_segment copies file bytes and
  zeros the remaining p_memsz tail.

The production allocator still has to reserve each destination range, populate
all segments, choose the kernel mapping policy and load the bootstrap/initfs,
environment and boot stack. Tests cover parsing, entry validation and BSS
zeroing; they do not execute a kernel image.

### 🌈 ARMv7 LPAE page tables

The separate ARMv7 LPAE table builder is implemented in src/armv7_lpae.rs.
It produces a three-level, 4 KiB-granule table from caller-supplied physically
contiguous table storage, supports 40-bit output addresses, and encodes the
kernel's exact MAIR0 attributes: Normal WB/WA, Device-nGnRE and Normal
non-cacheable, plus privileged read-only permissions, AF and paired PXN/UXN
execute-never bits. The MAIR0 constant is 0x004404FF and matches the kernel's
src/arch/armv7/paging.rs.

Still required: detect LPAE and the CPU's implemented PA width, reserve and
populate the table pool, map every live loader/kernel/FDT/AREAS/stack/initfs
range plus required MMIO, then program the ARMv7 translation registers with
the architecture-required barriers and TLB maintenance. The builder is not a
MMU-enable routine and does not prove that the mappings are sufficient.

### 🌈 CPU state and kernel handoff

The assembly boundary now exists in src/armv7_handoff.rs. It selects SVC,
masks IRQ/FIQ, programs the kernel-compatible TTBCR/MAIR0/TTBR0 values,
invalidates translation and instruction-fetch state, enables the MMU and
instruction cache, and branches with the virtual KernelArgs pointer in r0.
It deliberately requires the caller to enter with MMU/data cache/instruction
cache disabled, to have CPU LPAE support, and to provide an identity-mapped
transition stub plus complete mappings. It is compiled by the AArch32 smoke
target, but no production backend calls it yet.

Still required: wire the real allocator, memory map, storage, ELF/initfs
loading and mapping plan into this boundary. The kernel's kstart contract
requires SVC mode, LPAE EAE=1, T0SZ=0 and the MAIR0 layout described in
ARMV7-KERNEL-HANDOFF.md. The loader must pass the virtual KernelArgs pointer
in r0.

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

1. Shared ABI, preflight, isolated entry shim, FDT validation, smoke map and
   the production AREAS adapter (adapter exists; backend invocation pending).
2. FDT-based VirtIO-MMIO discovery and the block/RedoxFS adapter (driver exists;
   real device attach and filesystem open pending).
3. ELF32 PT_LOAD parsing/copying (parser exists; allocator and kernel/initfs
   loading integration pending).
4. LPAE table construction (builder exists; CPU detection, full mapping plan
   and MMU transition pending).
5. ARMv7 CPU state, assembly handoff and kstart entry.
6. Full QEMU boot and CI acceptance through ARMV7: KMAIN ENTERED.

Some implementation details may be developed in parallel after their interfaces
are agreed, but the integration PR must consume the real outputs of every stage.

## 🌈 Non-goals for the current PR

- No fake armv7-unknown-uefi target.
- No ARMv7 code that reuses AArch64 system-register sequences.
- No placeholder handoff producer populated with test addresses.
- No claim of a working AArch32 boot.
- No changes to the paired kernel PR merely to make this bootloader PR appear complete.

## 🌈 Allwinner H3 production-loader implementation

The H3 production-loader build has its own U-Boot `bootelf -p` AArch32
`argc/argv` entry and linker script. U-Boot loads the complete 128 MiB raw
RedoxFS partition into RAM and passes its physical base and byte length
alongside the control-FDT address. The loader opens the filesystem through a
read-only RAM-backed disk adapter; the existing QEMU-virt PL011/VirtIO path
remains separate.

The H3 entry has a dedicated startup assembly shim and UART0 console. The
console preserves U-Boot's configured clock, pinmux and baud settings. The
RAM-backed image is reserved in the initial allocator map and the final
kernel memory map. The H3 QEMU workflow now requires the real kernel's
`ARMV7: KMAIN ENTERED` marker. This implementation is not accepted until
the end-to-end workflow passes; the earlier U-Boot-only SD sector-read result
remains a narrower historical transport milestone.
