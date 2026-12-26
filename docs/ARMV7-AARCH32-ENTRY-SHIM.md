# 🌈 AArch32 entry-shim smoke test

**Status:** implementation added; the branch's GitHub Actions result is the
source of truth for whether the build and QEMU execution have passed.

## 🌈 Purpose and boundary

This stage adds a real AArch32 ELF entry point with an explicit stack and
observable serial output. It is a deliberately isolated executable named
**armv7-entry-shim**; it is not wired into the production bootloader's UEFI
dispatch or the common Redox kernel-loading path.

The shim proves that an AArch32 image can be linked and entered, establish its
private stack, validate and preserve the QEMU virt FDT, and construct a
page-normalized RAM/reservation map from that FDT. It does **not** prove that
the production bootloader can discover devices, read RedoxFS, load the Redox
kernel, construct LPAE page tables or transfer control to **kstart**.

The existing **asm/arm/start.s** remains untouched. It is part of the kernel
startup path and calls **kstart**; it is not reused as a bootloader entry shim.

## 🌈 Target and reference platform

- Rust target: **armv7a-none-eabi**, the existing bare-metal Armv7-A/AArch32
  target. The project does not add a custom or fictional UEFI target.
- CPU: QEMU **cortex-a7**, AArch32.
- Machine: QEMU **virt**, with Secure and Virtualization extensions disabled.
- Loader: QEMU Generic Loader, loading the ELF program segments and setting
  CPU 0's PC to the ELF entry point.
- RAM: 128 MiB. QEMU **virt** RAM starts at **0x4000_0000**. QEMU reserves
  **0x4000_0000–0x4010_0000** (the first 1 MiB) for its DTB/boot-data region;
  the smoke ELF is linked at **0x4010_0000**, immediately after that reservation.
- Serial: the QEMU **virt** board's PL011 UART0 at **0x0900_0000**, connected to
  the host through QEMU's first serial backend.

This is a direct bare-metal Generic Loader launch, not UEFI, EDK2, U-Boot or a
Linux boot-protocol launch. In this QEMU mode the board places its DTB at the
start of RAM. The shim reads the fixture-specific first-MiB window, validates
the blob, copies its declared totalsize into private page-aligned storage and
parses its RAM/reservation ranges.

The linker leaves the first MiB untouched and exports the complete image bounds
through __image_start/__image_end. The memory-map test reserves both the first
MiB and the entire image. The UART address and baud configuration are also
test-fixture details for this QEMU board. Production discovery must use the
selected boot protocol and FDT instead of promoting these constants into a
portable ARM ABI.

## 🌈 Build isolation

The normal loader continues to enable the **bootloader** Cargo feature by
default. Its runtime dependencies, including RedoxFS and the Redox syscall
interface, are grouped under that feature.

The standalone shim is built with **--no-default-features**. It therefore does
not compile or link the production loader's runtime dependencies merely to
exercise its assembly entry and PL011 output. This is a dependency boundary,
not a workaround in the Rust compiler or a claim that the full loader already
supports AArch32.

## 🌈 Entry-state contract

The Generic Loader sets the CPU program counter from the ELF entry point; it
does not supply a firmware handoff ABI for this test. The shim therefore does
not consume incoming values in **r0-r12** and does not assume that an incoming
stack is usable.

The assembly boundary performs the following work before calling Rust:

1. Masks asynchronous abort, IRQ and FIQ exceptions.
2. Explicitly selects AArch32 SVC mode.
3. Loads a 16 KiB, 16-byte-aligned stack owned by the shim.
4. Clears the shim's **.bss** range.
5. Executes data and instruction synchronization barriers.
6. Calls **armv7_entry_rust** using the AAPCS32 call boundary.

The smoke configuration starts from the QEMU Cortex-A7 virtual CPU reset
context, with the MMU and caches in their reset-disabled state. This is not a
claim that the same entry sequence is valid after an arbitrary firmware or
chainloader handoff. A future firmware/chainload protocol must define its own
incoming CPU mode, MMU/cache state, exception masks and register contract.

## 🌈 Serial evidence and acceptance

The Rust side initializes PL011 UART0 and must emit the entry, FDT and map
markers:

~~~text
ARMV7: ENTRY SHIM ENTERED
ARMV7: SVC STACK READY
ARMV7: FDT VALIDATED
ARMV7: FDT PRESERVED
ARMV7: MEMORY MAP BUILT
ARMV7: MEMORY ENTRIES=
ARMV7: MEMORY RANGE BASE=... SIZE=... KIND=RESERVED
ARMV7: MEMORY RANGE BASE=... SIZE=... KIND=FREE
~~~

The shim reads the QEMU virt DTB from the board-specific source window at
**0x4000_0000**, validates the FDT header, block bounds, reservation terminator
and structure tokens, then copies exactly the declared totalsize into its own
page-aligned static storage. It extracts RAM from root memory nodes and
reservations from the FDT reservation map and concrete /reserved-memory child
reg ranges. It then adds the QEMU boot-data window and complete linked shim
image as platform reservations, and emits a sorted Free/Reserved map.

The QEMU smoke test currently reports two intervals for the 128 MiB virt RAM
profile: a Reserved prefix ending at **0x4021_0000** and Free RAM from
**0x4021_0000** through **0x4800_0000**. This excludes both the first MiB
DTB/boot-data window and the shim's complete linked image. Host tests exercise
page rounding, reservation subtraction, merging, overflow, overlapping RAM
rejection, MMIO exclusion and map-capacity failures.

See [FDT discovery, validation and preservation](ARMV7-FDT-DISCOVERY.md) and
[ARMv7 physical memory map and reservations](ARMV7-MEMORY-MAP.md) for the
parser and builder contracts. The Make target **qemu-smoke** runs QEMU under a
timeout, captures serial output in **build/armv7-entry-shim.log**, and fails
unless the entry, stack, FDT and Free/Reserved map evidence appears. A timeout
after the markers is expected because the smoke image intentionally does not
return.

Run locally with:

~~~sh
make TARGET=armv7a-none-eabi all
make TARGET=armv7a-none-eabi qemu-smoke
~~~

GitHub Actions keeps this AArch32 runtime test separate from the host-side
parser/map tests and the x86_64/AArch64 UEFI builds.

## 🌈 Follow-up work

- Replace the QEMU-only DTB source address with the address/bounds supplied by
  the selected production boot protocol.
- Discover UART and other device ranges from FDT instead of hard-coding the
  smoke fixture's PL011 address.
- Define the real platform/firmware entry contract before connecting a
  production loader backend.
- Connect the proven map builder to the production loader's OsMemoryEntry
  array and KernelArgs.areas_base/areas_size, accounting for the real kernel,
  stack, environment, initfs, FDT, page tables and map allocation.
- Replace the QEMU-only DTB source address with the address/bounds supplied by
  the selected production boot protocol.
- Implement storage, ELF32 loading, LPAE page tables and the final kernel
  transition as independently reviewable stages.
- Require the real kernel-side **ARMV7: KMAIN ENTERED** marker for end-to-end
  boot acceptance. The shim marker is not a substitute for that gate.
