# 🌈 ARMv7 kernel hand-off ABI

This document freezes the memory contract shared by the Redox bootloader and
the AArch32 kernel. It is deliberately separate from the boot procedure:
matching these structures is necessary, but does not by itself configure the
ARMv7 LPAE translation regime or transfer control to the kernel.

## 🌈 KernelArgs

The bootloader's `KernelArgs` and the kernel's
`startup::KernelArgs` are both `#[repr(C, packed(8))]`. The structure is
96 bytes, aligned to 8 bytes, and consists of twelve consecutive `u64`
fields:

| Offset | Field | Meaning |
| ---: | --- | --- |
| 0 | `kernel_base` | Physical start of the loaded kernel image |
| 8 | `kernel_size` | Size of the loaded kernel image |
| 16 | `stack_base` | Physical start of the boot stack reservation |
| 24 | `stack_size` | Size of the boot stack reservation |
| 32 | `env_base` | Physical start of the boot environment |
| 40 | `env_size` | Size of the boot environment |
| 48 | `hwdesc_base` | Physical start of ACPI RSDP or device tree data |
| 56 | `hwdesc_size` | Size of the hardware-description data |
| 64 | `areas_base` | Physical start of the memory-area array |
| 72 | `areas_size` | Size in bytes of the memory-area array |
| 80 | `bootstrap_base` | Physical start of the contiguous bootstrap/initfs image |
| 88 | `bootstrap_size` | Byte size of the bootstrap/initfs image |

On AArch32, `hwdesc_base`/`hwdesc_size` identify the FDT. The field names
are architecture-neutral; they must not imply that ARM supplies an ACPI RSDP.

The address supplied to the kernel must refer to a retained copy whose
lifetime extends through the kernel's use of the hardware description. The
current QEMU entry-shim test validates the platform DTB and copies its complete
blob into page-aligned private storage. The later memory-map/loader integration
must reserve that retained region and place its destination address and exact
byte size in `hwdesc_base`/`hwdesc_size`. The test copy is not yet wired into
the production `KernelArgs` producer.

The bootloader passes a pointer to this structure in `r0` when entering the
AArch32 kernel's `kstart` symbol. The pointer itself must be valid under the
initial translation tables.

## 🌈 Memory-area entries

Each `OsMemoryEntry` is a 24-byte, 8-byte-aligned record:

| Offset | Field | Width |
| ---: | --- | ---: |
| 0 | `base` | 8 bytes |
| 8 | `size` | 8 bytes |
| 16 | `kind` | 8 bytes |

The shared discriminants are fixed:

| Value | Kind |
| ---: | --- |
| 0 | `Null` |
| 1 | `Free` |
| 2 | `Reclaim` |
| 3 | `Reserved` |

The kernel also defines local reservation kinds (`Kernel = 0x100`,
`Device = 0x101`, and `IdentityMap = 0x102`). Those are not emitted as
bootloader memory-map kinds.

The bootloader's LPAE attribute indices must match the kernel's
`src/arch/armv7/paging.rs` setup exactly: `MAIR0 = 0x004404FF`, with AttrIndx
0 = Normal WB/WA, 1 = Device-nGnRE and 2 = Normal non-cacheable. The initial
TTBR0 regime is LPAE with `TTBCR.EAE = 1` and `TTBCR.T0SZ = 0`. A mismatch
between descriptor AttrIndx values and MAIR0 would make the page tables mean
something different to the kernel than to the loader.

## 🌈 Enforced invariants

Compile-time assertions in the bootloader check the structure sizes,
alignment, every `KernelArgs` field offset, every memory-entry field offset,
and the shared enum values. The kernel has matching assertions in its M3
workstream.

These checks prevent silent ABI drift. They do not prove that the boot
producer has populated every range correctly or that the required LPAE tables,
translation-register state, cache state, SVC mode and MMIO mappings are valid.

## 🌈 Producer-side preflight validation

The ARMv7 preflight validator in `src/arch/armv7.rs` checks the six physical
address/size pairs before the common producer returns its final `KernelArgs`
when compiled for AArch32. It rejects missing ranges, misaligned bases,
arithmetic overflow or ranges extending beyond the 40-bit LPAE address
envelope. It also requires the memory-map byte length to contain whole
`OsMemoryEntry` records.

The production-facing `install_armv7_memory_map()` helper now writes the FDT
builder's sorted records directly into the same static `AREAS` array referenced
by `KernelArgs.areas_base`. On AArch32, `areas_size` is the number of
initialized 24-byte records. The helper requires the caller to retain and
reserve the FDT copy and every platform-owned range. No production ARMv7
backend calls it yet.

Host-side unit tests exercise valid and malformed examples without requiring
an ARM emulator. The 40-bit limit is the architectural LPAE ceiling, not a
claim that every ARMv7 CPU implements the full range. The new LPAE builder
still requires CPU feature/PA-width detection before its tables can be used.

The preflight does not validate overlap between the six KernelArgs ranges,
inspect each entry in the production memory map, or prove that the ranges
remain mapped during the final transition. The separate QEMU smoke continues
to exercise the FDT-to-map algorithm, but it does not prove that this
production-facing array reaches the kernel. LPAE programming and final
handoff remain outstanding.

## 🌈 Current implementation boundary

The generic bootloader already loads kernel/initfs on its existing
architectures, but its current architecture dispatch has no production
AArch32 backend. The ARMv7 work now includes reusable FDT memory-map
installation, VirtIO-MMIO block I/O plus a read-only RedoxFS adapter, an
ELF32 PT_LOAD parser/copier and a three-level LPAE table builder. These
interfaces are not yet called as one boot path. The AArch32 entry/FDT/map
QEMU test remains an isolated smoke executable; it does not load the real
kernel or initfs, establish the final MMU/CPU state, or reach `kstart`.
The branch does not claim a working AArch32 Redox boot.
