# 🌈 AArch32 entry-shim smoke test

**Status:** implementation added; the branch's GitHub Actions result is the
source of truth for whether the build and QEMU execution have passed.

## 🌈 Purpose and boundary

This stage adds a real AArch32 ELF entry point with an explicit stack and
observable serial output. It is a deliberately isolated executable named
**armv7-entry-shim**; it is not wired into the production bootloader's UEFI
dispatch or the common Redox kernel-loading path.

The shim proves only that an AArch32 image can be linked, loaded by the selected
emulator path, enter its own assembly entry, initialize its private stack and
reach Rust code that emits a serial marker. It does **not** prove that the
bootloader can discover devices, parse the FDT, read RedoxFS, load the Redox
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
start of RAM. This shim intentionally does not parse or consume it; FDT
discovery and validation remain a separate stage.

The linker intentionally leaves the first 1 MiB untouched. The UART address
and baud configuration are test-fixture details for this specific QEMU board.
Production device discovery must consume the FDT rather than treating this
constant as a portable ARM address.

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

The Rust side initializes PL011 UART0 and must emit all four markers:

~~~text
ARMV7: ENTRY SHIM ENTERED
ARMV7: SVC STACK READY
ARMV7: FDT VALIDATED
ARMV7: FDT PRESERVED
~~~

The shim reads the QEMU virt DTB from the board-specific source window at
**0x4000_0000**, validates the FDT header, block bounds, reservation terminator
and structure tokens, then copies exactly the declared totalsize into its own
page-aligned static storage. It reports the source address, retained-copy
address, byte length and FDT version over serial.

See [FDT discovery, validation and preservation](ARMV7-FDT-DISCOVERY.md) for
the parser and preservation contract. The Make target **qemu-smoke** runs QEMU
under a timeout, captures the serial output in
**build/armv7-entry-shim.log** and fails unless all four markers are present.
A timeout after the markers is expected because the smoke image intentionally
does not return.

Run locally with:

~~~sh
make TARGET=armv7a-none-eabi all
make TARGET=armv7a-none-eabi qemu-smoke
~~~

GitHub Actions has a separate AArch32 job. Its build and runtime checks remain
distinct from the host-side ABI tests and the x86_64/AArch64 UEFI builds.

## 🌈 Follow-up work

- Replace the QEMU-only DTB source address with the address/bounds supplied by
  the selected production boot protocol.
- Discover UART and other device ranges from FDT instead of hard-coding the
  smoke fixture's PL011 address.
- Define the real platform/firmware entry contract before connecting a
  production loader backend.
- Implement memory-map reservations, storage, ELF32 loading, LPAE page tables
  and the final kernel transition as independently reviewable stages.
- Require the real kernel-side **ARMV7: KMAIN ENTERED** marker for end-to-end
  boot acceptance. The shim marker is not a substitute for that gate.
