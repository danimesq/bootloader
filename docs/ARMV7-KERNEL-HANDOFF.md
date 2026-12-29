# 🌈 ARMv7 kernel hand-off ABI

This document describes the binary and address-translation contract shared by
`redox-os/bootloader` and `redox-os/kernel`. Matching structure layouts is
necessary, but it is not sufficient: the producer must also place each object
where the consumer can address it before and after the kernel installs its own
LPAE page tables.

## 🌈 KernelArgs

The bootloader's `KernelArgs` and the kernel's `startup::KernelArgs` are
both `#[repr(C, packed(8))]`. The structure is 96 bytes, aligned to 8 bytes,
and consists of twelve consecutive `u64` fields:

| Offset | Field | Meaning |
| ---: | --- | --- |
| 0 | `kernel_base` | Physical start of the loaded, contiguous kernel image |
| 8 | `kernel_size` | Size of the loaded kernel image |
| 16 | `stack_base` | Physical start of the retained boot-stack reservation |
| 24 | `stack_size` | Size of the boot-stack reservation |
| 32 | `env_base` | Physical start of the boot environment |
| 40 | `env_size` | Size of the boot environment |
| 48 | `hwdesc_base` | Physical start of the FDT on ARMv7 |
| 56 | `hwdesc_size` | Exact FDT byte size |
| 64 | `areas_base` | Physical start of the memory-area array |
| 72 | `areas_size` | Initialized memory-area array byte length |
| 80 | `bootstrap_base` | Physical start of the contiguous bootstrap/initfs image |
| 88 | `bootstrap_size` | Byte size of the page-padded bootstrap/initfs image |

The address/size fields describe physical ranges. The pointer passed in `r0`
is different: it is a **32-bit kernel virtual address** and must already be
mapped by the initial LPAE tables.

### The KernelArgs pointer itself

The ARMv7 producer stores the 96-byte `KernelArgs` object at the beginning
of the physical range described by `stack_base`. That range is allocated
before handoff, remains reserved, and is registered by the kernel as an
`IdentityMap` region (the kernel's name for a retained direct-map range).

The pointer passed in `r0` is therefore:

```text
KernelArgs* = stack_base + PHYS_OFFSET
            = stack_base + 0x80000000
```

It is **not** the raw physical pointer and must not point to a local variable
on the bootloader's own linker/assembly stack. The loader image is retained
for the transition, but the kernel's final page tables do not promise to map
that loader image. Passing a raw pointer into it can therefore fault when the
kernel dereferences `r0`.

The bootloader validates that the complete boot-stack reservation fits in the
kernel's 2 GiB physical direct-map window, that it is large enough for
`KernelArgs`, and that the resulting virtual pointer fits in AArch32. It
writes the structure into that reservation before entering the assembly
transition. The kernel reads it at `kstart` while the direct map is active,
then retains a local copy for the remainder of startup.

## 🌈 Memory-area entries

Each `OsMemoryEntry` is a 24-byte, 8-byte-aligned record:

| Offset | Field | Width |
| ---: | --- | ---: |
| 0 | `base` | 8 bytes |
| 8 | `size` | 8 bytes |
| 16 | `kind` | 8 bytes |

Shared discriminants:

| Value | Kind |
| ---: | --- |
| 0 | `Null` |
| 1 | `Free` |
| 2 | `Reclaim` |
| 3 | `Reserved` |

The kernel also defines local reservation kinds (`Kernel = 0x100`,
`Device = 0x101`, and `IdentityMap = 0x102`). These are created by the
kernel and are not emitted by the bootloader.

On AArch32 the bootloader's `areas_size` is the number of initialized records
multiplied by 24, not the full static array capacity. The array itself lives
inside the reserved loader image and is read before the kernel switches away
from the loader's transition mappings.

## 🌈 Translation regime and mappings

The kernel uses:

- 32-bit virtual addresses with LPAE long descriptors;
- `TTBCR.EAE = 1` and `TTBCR.T0SZ = 0`;
- `PHYS_OFFSET = 0x80000000`;
- kernel image window beginning at `0xF0000000`;
- `MAIR0 = 0x004404FF`, with Attr0 Normal WB/WA, Attr1 Device-nGnRE and Attr2 Normal non-cacheable.

The production loader uses the same MAIR and TTBR0 regime. Its initial tables
map the loader image for the transition, the kernel's high-half PT_LOAD
segments, the physical RAM direct-map aliases, and the VirtIO-MMIO and QEMU
PL011 device ranges. The kernel's own memory bootstrap then constructs its
page tables and preserves the stack, FDT, environment and bootstrap ranges in
the direct map.

## 🌈 Enforced invariants and evidence

Compile-time assertions on both sides check the 96-byte `KernelArgs` layout,
all twelve field offsets, the 24-byte memory entry layout and shared enum
values. ARMv7 preflight tests also cover the direct-map address of the
`KernelArgs` storage, too-small stacks and stacks outside the direct-map
window.

The bootloader CI has two separate QEMU checks:

1. The standalone entry/FDT/memory-map smoke fixture.
2. The production integration test: it builds the real kernel ELF, puts it
   and a minimal initfs fixture into a RedoxFS image, launches the production
   loader on QEMU `virt`, and requires the kernel-emitted
   `ARMV7: KMAIN ENTERED` marker. It also requires the kernel's
   `PAGE TABLE ACTIVE` marker, so reaching `kmain` cannot be confused with
   merely printing from the bootloader.

This is a single-core QEMU-virt milestone. It does not claim first userspace
execution, SMP startup, H3 hardware support or Orange Pi One support.


## RedoxFS dependency policy for the ARMv7 bring-up

The current ARMv7 production-loader milestone intentionally remains on RedoxFS **0.8**. This version already builds for ARMv7 without modifications to the RedoxFS repository, and its synchronous disk contract is the one implemented by the current bootloader adapter.

Do not upgrade the bootloader dependency, lockfile or CI tooling to RedoxFS 0.9.1 as part of the QEMU handoff or initial Orange Pi bring-up. The asynchronous 0.9.1 API integration is explicitly deferred until Redox is already booting and operating on the physical Orange Pi One (Allwinner H3).

After that hardware milestone, plan the 0.9.1 migration as a separate, reviewable change covering every affected bootloader and userspace consumer. This deferral is intentional sequencing, not a claim that RedoxFS 0.8 is the final long-term baseline. No RedoxFS source change or version bump is required for the current ARMv7 work.


## ELF high-half mapping contract

`KernelArgs.kernel_base` and `kernel_size` describe the contiguous physical buffer for the page-rounded ELF `PT_LOAD` span. The physical base corresponds to the first page-rounded `PT_LOAD` virtual address, not automatically to `KERNEL_OFFSET`.

For the current ARMv7 kernel, `KERNEL_OFFSET` is the high-half window base (`0xF0000000`), but the ELF header page is not a `PT_LOAD`; the first loadable page is `__text_start = 0xF0001000`. The new kernel page table must therefore map `kernel_base` at `__text_start`, preserving the ELF PT_LOAD VA-to-PA offset. Mapping the physical span at `KERNEL_OFFSET` shifts every segment by one page and can leave the kernel's bootstrap stack outside the new table.


The paired kernel validates the inactive LPAE table before replacing TTBR0: the current instruction address, SVC stack, VBAR, KernelArgs, FDT, bootstrap image, LPAE root and discovered UART must all translate to their expected physical addresses. This is specifically intended to catch an ELF high-half offset error before the old TLB entries are invalidated. A failed preflight halts with a direct serial marker before per-CPU state or the normal panic handler is available.


## QEMU production handoff result (2026-12-13)

The paired production bootloader/kernel test passed in [bootloader CI run 49061162966, attempt 6](https://github.com/danimesq/bootloader/actions/runs/49061162966); all seven workflow jobs completed successfully. The serial trace verifies the inactive kernel mappings, the TTBR0 write, every stage of TLBIALL (DSB ISHST, the MCR, DSB ISH, ISB), TLBI-COMPLETE, the active page table, memory and per-CPU initialization, device initialization, and ARMV7: KMAIN ENTERED. The kernel then entered its scheduler path.

The test intentionally creates an 8-byte RedoxFtw initfs fixture. It is sufficient for the kernel's early initfs magic check and the kmain handoff, but it does not contain a valid bootstrap executable. Consequently, the fixture reaches the bootstrap_entry != 0 assertion in src/syscall/process.rs after the accepted kmain marker. This is a known post-kmain fixture boundary, not a handoff or TLBIALL failure. First userspace execution remains a separate acceptance gate.

This result is single-core QEMU virt evidence. It does not claim Orange Pi One / Allwinner H3 hardware support or a complete ARMv7 Redox system.


## ARM ELF ABI metadata retention

The production QEMU-virt and Allwinner H3 loader linker scripts retain the
non-allocatable `.ARM.attributes` section in the final ELF. It is deliberately
kept outside the loadable PT_LOAD image: it records the toolchain's CPU and
AAPCS attributes for static inspection, but is not copied into RAM by the
loader. CI should capture `readelf -A` for both loader artifacts and compare
the reported attributes with the selected `armv7a-none-eabi` compiler
configuration. Do not infer hard-float userspace ABI from these bare-metal
loader attributes; the separate Redox userspace target remains
`armv7-unknown-redox` / EABI hard-float.
