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

## 🌈 Enforced invariants

Compile-time assertions in the bootloader check the structure sizes,
alignment, every `KernelArgs` field offset, every memory-entry field offset,
and the shared enum values. The kernel has matching assertions in its M3
workstream.

These checks prevent silent ABI drift. They do not yet prove that a boot
producer has populated every range correctly or that the required LPAE tables,
TTBR state, cache state, SVC mode and MMIO mappings are valid.

## 🌈 Current implementation boundary

The generic bootloader already loads the kernel/initfs and constructs
`KernelArgs`, but its current architecture dispatch has no AArch32 backend.
This change establishes the exact ABI that the upcoming ARMv7 path must use;
it does not claim a working AArch32 boot.
