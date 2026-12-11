# 🌈 ARMv7 physical memory map and reservations

**Status:** the builder is exercised by the isolated QEMU virt AArch32 smoke
path, and a production-facing adapter now writes directly into the shared
`AREAS` array. The adapter is not yet called by a production ARMv7 backend.

## 🌈 Input sources

The builder consumes three sources of physical ranges:

1. Usable RAM from root-level FDT memory nodes. A node is recognized by a
   `memory` / `memory@...` name or a `device_type = "memory"` property.
   Its `reg` tuples use the root node's `#address-cells` and `#size-cells`.
2. Static reservations from both the FDT reservation map and concrete
   `reg` ranges in children of `/reserved-memory`. The reserved-memory node's
   own cell counts define those child `reg` tuples.
3. Platform-owned ranges supplied by the selected entry backend. The QEMU
   smoke fixture reserves the first 1 MiB containing its generated DTB/boot
   data, plus the complete linker-defined image interval from
   `__image_start` through `__image_end`.

The validated FDT memory description also records enabled nodes compatible
with `virtio,mmio` and their `reg` ranges in a separate list. Those MMIO
ranges are never emitted as Free RAM. The current parser exposes the parent
bus addresses and the probe requires identity translation; a backend must
translate non-identity `ranges` before touching the device.

Cell counts are read only from the root and `/reserved-memory` contexts.
Unrelated subtrees such as `/cpus` may validly use `#size-cells = 0`; those
values do not change how root memory or reserved-memory `reg` tuples are
interpreted.

Dynamic `/reserved-memory` children that specify `size` without a concrete
`reg` range are rejected. They need a physical allocation decision before a
static map can safely represent them. They are not silently treated as free
memory.

## 🌈 Map construction rules

The no-allocation builder in **src/armv7_memory.rs** produces 24-byte records
with the same C layout and discriminants as the shared bootloader/kernel
memory-entry ABI:

| Discriminant | Kind | Builder use |
| ---: | --- | --- |
| 0 | Null | Unused output slots |
| 1 | Free | Complete RAM pages not covered by any reservation |
| 2 | Reclaim | Reserved for later stages; not emitted by this builder |
| 3 | Reserved | RAM pages covered by FDT or platform reservations |

The output is sorted and non-overlapping. Before emission:

- RAM ranges are rounded inward to complete 4 KiB pages.
- Reservations are rounded outward to cover every touched 4 KiB page.
- Adjacent RAM banks are coalesced.
- Overlapping RAM banks are rejected instead of double-advertising memory.
- Overlapping or adjacent reservations are merged.
- Reservations are intersected with declared RAM. Addresses outside RAM,
  including MMIO, never become Free entries and are not emitted as RAM.
- Arithmetic is checked against the 40-bit ARMv7 LPAE physical-address
  envelope, work arrays have fixed capacities, and output-capacity exhaustion
  is an error.

Only RAM nodes create candidate Free ranges. A device's MMIO address does not
become RAM merely because it appears elsewhere in the FDT.

## 🌈 QEMU virt evidence

The QEMU Cortex-A7 smoke test uses 128 MiB of RAM. The generated FDT describes
the RAM beginning at **0x4000_0000**. The shim adds the initial 1 MiB DTB/boot
window and the complete ELF image to the reservation set.

The observed map contains two records:

~~~text
ARMV7: MEMORY ENTRIES=0x0000000000000002
FREE_BYTES=0x0000000007DF0000
RESERVED_BYTES=0x0000000000210000
ARMV7: MEMORY RANGE BASE=0x0000000040000000 SIZE=0x0000000000210000 KIND=RESERVED
ARMV7: MEMORY RANGE BASE=0x0000000040210000 SIZE=0x0000000007DF0000 KIND=FREE
~~~

The reserved total consists of the DTB/boot-data window and the linked shim
image, including its private DTB copy and the map buffer itself. The totals
cover the declared 128 MiB RAM without gaps or overlaps.

GitHub Actions requires the following serial evidence in addition to the
entry and FDT markers:

~~~text
ARMV7: MEMORY MAP BUILT
ARMV7: MEMORY ENTRIES=
KIND=RESERVED
KIND=FREE
~~~

The host suite separately tests page rounding, reservation subtraction,
coalescing, overlapping RAM rejection, MMIO exclusion, address overflow and
output-capacity failures.

The table builder's MAIR attribute indices must remain aligned with the
kernel's ARMv7 paging contract: AttrIndx 0 is Normal WB/WA, 1 is Device-nGnRE,
and 2 is Normal non-cacheable (`MAIR0 = 0x004404FF`).

## 🌈 Explicit boundaries

The builder is available through `install_armv7_memory_map()` in
`src/main.rs`. It clears and fills the real static `AREAS` table from a
retained FDT copy and caller-supplied platform reservations. On AArch32,
`KernelArgs.areas_base` points at that same array and `areas_size` reports
the initialized entry prefix, not the full 1,024-entry capacity.

The helper is not yet invoked by a production ARMv7 `Os` backend. That
backend must pass the retained FDT, reserve every loader-owned allocation
(kernel segments, stack, environment, initfs, page tables, DMA queue and the
AREAS storage itself), and preserve all referenced objects through handoff.
The isolated smoke executable still uses its own private output buffer and
does not prove that the production `KernelArgs` reaches the kernel.

The current builder deliberately emits only Free and Reserved. Reclaimable
initfs or other loader allocations can be classified in a later producer
integration once the kernel consumer's lifetime rules are connected.
