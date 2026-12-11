# 🌈 ARMv7 production adapter contracts

This note records the reusable pieces added after the initial AArch32 smoke
test. It deliberately separates implemented primitives from the platform
backend that must compose them.

## 🌈 FDT and the production memory map

`ValidatedFdt::memory_description()` returns root RAM and static reservations,
and now also exposes enabled `virtio,mmio` nodes with their `reg` ranges.
VirtIO ranges remain outside the RAM map. The current MMIO probe requires the
range to be directly accessible at the address supplied by the parent bus;
non-identity FDT `ranges` translation is not implemented.

`install_armv7_memory_map(fdt_bytes, fdt_physical_base, reservations)` calls
the bounded FDT-to-memory-map builder directly into the shared `AREAS` array.
The ARMv7 `KernelArgs` producer then reports the initialized record prefix in
`areas_size`. The backend must pass a retained FDT copy and include all
loader-owned objects in the reservation list. In particular, the linked
loader image must cover the static `AREAS` array itself.

The helper is ready for the backend, but there is no production ARMv7 `Os`
implementation in this branch to call it yet.

## 🌈 VirtIO-MMIO and RedoxFS

`src/armv7_virtio.rs` implements a small synchronous VirtIO-MMIO v2 block
reader. It requires the mandatory `VERSION_1` feature, a queue of at least
four entries, a 4 KiB-aligned physically contiguous queue allocation, and
bounded polling. Requests use a three-descriptor chain and operate on 512-byte
sectors. Reads are supported; writes return `EIO` through the RedoxFS adapter.

The backend must:
- Map the selected FDT-declared MMIO range with Device memory attributes.
- Use `probe_block_device()` only after translating the FDT bus address and
  mapping the range.
- Allocate and reserve a DMA-visible `VirtioQueueMemory` page.
- Supply a buffer-translation callback that proves the complete read buffer
  is physically contiguous and DMA-accessible.
- Attach the device and pass `RedoxFsVirtioDisk` into RedoxFS.

No disk has been attached by the smoke test, and no RedoxFS volume has yet
been opened through this transport.

## 🌈 ELF32 PT_LOAD loading

`Elf32Image::new()` validates ELF32 little-endian `ET_EXEC` for `EM_ARM`,
bounds the program-header table and each file range, checks alignment and
32-bit address overflow, rejects overlapping load ranges, and requires the
entry point to belong to an executable `PT_LOAD` segment.

`load_segments()` exposes the validated segment records.
`copy_load_segment()` copies the file-backed bytes and zeroes the remaining
`p_memsz` tail. The caller still owns segment allocation, placement,
reservation, mapping and entry transfer. Initfs remains a separate raw image
that the backend must allocate and preserve in the bootstrap contract.

## 🌈 ARMv7 LPAE table construction

`src/armv7_lpae.rs` builds L1/L2/L3 long-descriptor tables with 4 KiB pages
from a caller-owned, contiguous, 4 KiB-aligned physical pool. It validates
32-bit virtual and 40-bit physical ranges and emits the exact attributes configured by the
ARMv7 kernel: AttrIndx 0 Normal WB/WA, AttrIndx 1 Device-nGnRE, and AttrIndx 2
Normal non-cacheable (`MAIR0 = 0x004404FF`). It also encodes AF, privileged
read-only permissions, and paired PXN/UXN execute-never bits.

This is not an MMU transition. The backend must first detect LPAE support and
the implemented physical-address width, reserve the table pool, create a full
mapping plan for code/data/stack/KernelArgs/FDT/AREAS/initfs/MMIO, and only
then configure the ARMv7 translation registers and perform required barriers
and TLB maintenance.

## 🌈 CPU state and handoff

The assembly boundary in src/armv7_handoff.rs is compiled by the ARMv7 shim.
It enters SVC mode, masks IRQ/FIQ, sets TTBCR to select a 32-bit TTBR0 LPAE
regime with TTBR1 disabled, writes MAIR0=0x004404FF to match the kernel, writes
TTBR0 from the supplied 64-bit physical root, invalidates TLB/I-cache/branch
predictor state, enables the MMU and I-cache, and branches to kstart with the
virtual KernelArgs pointer in r0.

The helper intentionally does not allocate tables or perform cache cleaning.
Its caller must verify LPAE support, start with MMU/data cache/I-cache disabled,
provide an identity mapping for the transition code, preserve all loaded
contents, and map both the kernel entry and KernelArgs pointer. It keeps the
data cache disabled. No production backend invokes this helper yet.

## 🌈 Remaining production path

The next integrated backend must define a real AArch32 entry protocol and FDT
source, allocate and reserve all physical objects, install the memory map,
attach VirtIO and open RedoxFS, allocate/copy every ELF32 PT_LOAD segment,
load initfs and environment, build all required LPAE mappings, and perform a
small assembly handoff with an explicit register contract. The kernel must
receive the KernelArgs pointer in r0 and enter its real `kstart` path.

The acceptance test is an end-to-end QEMU boot of the actual bootloader and
actual ARMv7 kernel, ending with the kernel-side serial marker
`ARMV7: KMAIN ENTERED`. The existing smoke test's serial output is not a
substitute for that marker.
