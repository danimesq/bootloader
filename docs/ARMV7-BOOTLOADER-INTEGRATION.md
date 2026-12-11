# 🌈 ARMv7-A bootloader integration contract

> **Status:** integration contract established; this repository does not yet contain a bootable ARMv7 target.
>
> **Kernel counterpart:** [danimesq/kernel](https://github.com/danimesq/kernel), especially [startup::KernelArgs](https://github.com/danimesq/kernel/blob/main/src/startup/mod.rs), [ARMv7 kstart](https://github.com/danimesq/kernel/blob/main/src/arch/armv7/start.rs), and [ARMv7 LPAE initialization](https://github.com/danimesq/kernel/blob/main/src/arch/armv7/paging.rs).

## 🌈 1. Existing loader capabilities

The common boot path in `src/main.rs` already:

- Finds and opens RedoxFS through the platform's `Os::filesystem` implementation.
- Loads `usr/lib/boot/kernel` and `usr/lib/boot/initfs` into page-aligned allocations.
- Recognizes ELF32 and ELF64 headers when reading the entry address.
- Builds the boot environment and the `KernelArgs` structure.
- Collects physical-memory entries into the static `AREAS` table and passes that table's address and size to the kernel.

These are useful shared components, but they do not amount to an ARMv7 boot path. The current architecture dispatch contains x86, AArch64, and RISC-V implementations only. There is no ARMv7 `Os` adapter, no ARMv7 page-table backend in this repository, and no ARMv7 build target in `mk/` or `targets/`.

The existing `asm/arm/start.s` is not a complete entry path. It establishes a stack and branches to `kstart`; it does not initialize the ARMv7 LPAE translation regime, construct mappings, establish the required CPU state, or supply the kernel's argument pointer.

## 🌈 2. KernelArgs is a binary ABI

The bootloader structure must remain byte-for-byte compatible with `startup::KernelArgs` in the kernel. Both sides use `#[repr(C, packed(8))]` and twelve consecutive `u64` fields:

| Offset | Field | Meaning |
| ---: | --- | --- |
| 0 | `kernel_base` | Physical base of the loaded kernel image |
| 8 | `kernel_size` | Size of the loaded kernel image |
| 16 | `stack_base` | Physical base of the boot stack allocation |
| 24 | `stack_size` | Size of the boot stack allocation |
| 32 | `env_base` | Physical base of the boot environment |
| 40 | `env_size` | Size of the boot environment |
| 48 | `hwdesc_base` | Physical base of the saved ACPI RSDP or DTB |
| 56 | `hwdesc_size` | Size of the hardware descriptor |
| 64 | `areas_base` | Physical base of the bootloader memory-area table |
| 72 | `areas_size` | Byte size of that table |
| 80 | `bootstrap_base` | Physical base of contiguous bootstrap/initfs data |
| 88 | `bootstrap_size` | Size of bootstrap/initfs data |

The complete structure is **96 bytes**. The bootloader now checks its size and every field offset at compile time. Do not insert fields, reorder fields, or change widths without making the corresponding kernel change in the same ABI revision.

### 🌈 2.1 The register hand-off

For the current ARMv7 kernel entry, **r0 contains a pointer to `KernelArgs`**. It does not contain the DTB pointer.

The DTB is passed through `KernelArgs.hwdesc_base` and `KernelArgs.hwdesc_size`. The kernel reads the structure from r0, then resolves the hardware descriptor through those fields. This distinction matters: passing the raw FDT in r0 would make the kernel interpret its FDT header as the first fields of `KernelArgs`.

The `areas_base`, `env_base`, `hwdesc_base`, `bootstrap_base`, and kernel-image regions must remain accessible under the initial address mappings. The memory-area records must preserve the Free/Reserved distinction and must not advertise loader allocations, page tables, or device regions as free RAM.

## 🌈 3. ARMv7-A LPAE entry contract

The current kernel's ARMv7 startup expects the bootloader to establish the initial MMU regime before jumping to `kstart`.

The selected LPAE geometry is:

| Level | Entries | Virtual-address bits | Mapping |
| --- | ---: | --- | --- |
| L1 | 4 | VA[31:30] | 1 GiB block or L2 table |
| L2 | 512 | VA[29:21] | 2 MiB block or L3 table |
| L3 | 512 | VA[20:12] | 4 KiB page |

The kernel requires:

- `TTBCR.EAE = 1` (long-descriptor/LPAE regime).
- `TTBCR.T0SZ = 0` (the complete 32-bit virtual-address range through TTBR0).
- A valid TTBR0 root table, aligned to the selected four-entry L1 requirement.
- An enabled MMU and valid translations when `kstart` begins executing.
- The initial page tables to map the executing kernel image and all boot hand-off data.
- The kernel's initial direct-map convention, `VA = PA + 0x80000000`, for physical addresses in the supported below-2-GiB window.

The kernel's `paging::init()` validates EAE/T0SZ and programs MAIR0. It does not build the bootloader's initial tables, select TTBR0, or enable the MMU. Those responsibilities belong to this repository's ARMv7 entry path.

The initial map must distinguish normal RAM from device memory. The QEMU `virt` UART and VirtIO-MMIO regions must be mapped with device attributes, not normal write-back cacheability. DTB `/reserved-memory` ranges and all bootloader allocations must remain reserved.

## 🌈 4. CPU state at the jump

The ARMv7 hand-off must be deliberate and documented, not inherited accidentally from QEMU or a board firmware:

- AArch32 in ARM instruction state.
- Privileged Supervisor mode.
- Little-endian data accesses.
- IRQ and FIQ masked until the kernel owns interrupt initialization.
- LPAE configured and the MMU enabled with the mappings described above.
- r0 set to the physical address of the 96-byte `KernelArgs` structure, identity-mapped at entry.
- r1-r3 left unspecified unless a future ABI revision assigns them.

The kernel's `kstart` then establishes its own SVC stack, installs its exception vector base, enables the VFP/NEON access path used by its architecture code, and enters the Rust startup routine. The bootloader must not assume these kernel-side operations compensate for a missing MMU or invalid mapping.

## 🌈 5. Implementation sequence

### 🌈 M0: ABI and boundaries

- [x] Rename the hardware-descriptor fields to `hwdesc_base` and `hwdesc_size`, matching the kernel source.
- [x] Add compile-time checks for the 96-byte structure and all twelve field offsets.
- [x] Document that ARMv7 is not yet a supported boot target.
- [x] Record the register, memory-map, and LPAE contract.

### 🌈 M1: Bare-metal platform adapter

- [ ] Add an explicit `armv7a-none-eabi` build path using Rust's built-in target (`target_arch = "arm"`).
- [ ] Add a reset/entry shim that preserves the incoming DTB pointer, establishes a safe stack, clears BSS, and enters Rust.
- [ ] Validate and preserve the FDT before any allocations can overwrite it.
- [ ] Discover RAM, `/reserved-memory`, UART, and VirtIO-MMIO devices from the FDT.
- [ ] Implement early PL011 serial output for deterministic boot diagnostics.
- [ ] Implement the block-device path and `redoxfs::Disk` adapter for QEMU `virt`.

### 🌈 M2: Kernel image and memory preparation

- [ ] Define and test ELF32 ARM program-header handling, including the relationship between `p_paddr`, `p_vaddr`, the kernel linker address, and the physical load destination.
- [ ] Ensure the entry address points to the bytes actually loaded, rather than merely recognizing `e_entry` in an ELF header.
- [ ] Allocate and reserve the kernel, stack, environment, initfs, DTB copy, and all page-table pages.
- [ ] Build LPAE tables with identity mappings required during hand-off and the kernel direct-map aliases.
- [ ] Set MAIR0, TTBCR, TTBR0, barriers, TLB state, and SCTLR in a documented order.

### 🌈 M3: Real kernel hand-off

- [ ] Populate all twelve `KernelArgs` fields and verify that the pointed-to memory remains mapped.
- [ ] Enter `kstart` in the specified AArch32 state with r0 pointing to `KernelArgs`.
- [ ] Run a full QEMU Cortex-A7 boot using a RedoxFS image containing the real kernel and initfs.
- [ ] Require a kernel-originated serial marker (the intended milestone is `ARMV7: KMAIN ENTERED`) before claiming end-to-end boot success.

## 🌈 6. Acceptance rule

A successful standalone kernel smoke test proves only the entry stub and the facilities explicitly tested by that smoke image. It does not prove the bootloader can discover storage, open RedoxFS, load the production kernel/initfs, build LPAE tables, preserve the FDT, or satisfy the `KernelArgs` ABI.

ARMv7 support must remain labelled **in progress** until the production bootloader path reaches the real kernel and emits the kernel-originated `KMAIN ENTERED` marker on QEMU Cortex-A7. A compile-only result, a link-only ELF, or a standalone serial probe is not an end-to-end boot.
