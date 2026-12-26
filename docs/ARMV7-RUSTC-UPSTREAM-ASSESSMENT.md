# 🌈 ARMv7 Rust compiler upstream assessment

**Updated:** 2026-12-10  
**Repository toolchain:** `nightly-2026-05-24`  
**Related work:** `danimesq/bootloader#1`, next AArch32 entry-shim stage

## 🌈 Decision

**No upstream `rust-lang/rust` PR is currently required to obtain a generic bare-metal ARMv7/AArch32 compilation target.**

Rust already provides the built-in `armv7a-none-eabi` target for Armv7-A processors running in AArch32 mode. The Rust target documentation classifies it as **Tier 2**, and documents `core` and `alloc` support for `no_std` bare-metal programs. The target uses the ARM instruction set by default and the soft-float EABI.

This is the target family needed for the first Cortex-A7 entry-shim experiment. The immediate work belongs in this bootloader repository: target selection, linker script, entry assembly, minimal runtime boundary, QEMU invocation and CI evidence.

## 🌈 Existing compiler support

- **`armv7a-none-eabi`:** built-in Armv7-A target, AArch32 ARM mode by default, soft-float EABI. It does not require an FPU as part of its calling convention.
- **`armv7a-none-eabihf`:** the corresponding hard-float ABI. It requires an FPU and passes floating-point arguments using the VFP register ABI. Do not select it casually; the bootloader and kernel must agree on their ABI.
- **Library support:** the bare-metal target provides `core` and `alloc`, not the full hosted `std` environment. `alloc` requires the program to provide a global allocator.
- **Linking:** Rust's bundled LLD is the default linker for this target family. A platform-specific linker script is still required; the compiler does not know the QEMU memory layout or boot protocol.
- **Architecture boundary:** this target generates AArch32 code. It does not configure exception modes, set the stack, initialize a UART, discover the FDT, enable the MMU, create LPAE page tables or perform a kernel handoff.

The Rust target specification in upstream source already declared `armv7a-none-eabi` as Tier 2 in commit [`40ebcc0`](https://github.com/rust-lang/rust/commit/40ebcc031da647d6a76deaf05c471b7a1d4aa228), dated 2026-03-22. That predates this repository's pinned `nightly-2026-05-24` toolchain. The current Rust platform-support documentation continues to list the target as Tier 2.

## 🌈 Fit with this repository

The current repository already has the two build ingredients needed for a `no_std` cross-build:

- `rust-toolchain.toml` pins `nightly-2026-05-24` and installs `rust-src`.
- `Makefile` configures `-Z build-std=core,alloc` and `-Z build-std-features=compiler-builtins-mem`.

That configuration matches the target's `core` + `alloc` support. It avoids depending on a hosted standard library and allows the project to build those libraries from the pinned compiler sources.

The repository now includes a dedicated `armv7-entry-shim` binary, linker script and QEMU smoke target. A separate GitHub Actions job builds it with the pinned nightly and requires its serial entry marker on a Cortex-A7 QEMU machine. The workflow result is the evidence for whether these checks passed. Even a passing result validates only this isolated shim, not the production loader or kernel handoff.

## 🌈 What the entry-shim check covers

The isolated entry probe now has a built-in `armv7a-none-eabi` target selection,
a dedicated QEMU `virt` linker script, an AArch32 assembly entry, a private
stack, and PL011 serial output. The CI job builds the ELF with the pinned
nightly and requires the exact serial marker from QEMU's Generic Loader path.

A passing job proves that the standalone shim executes through its assembly
entry and reaches Rust code. It does not validate the production RedoxFS
backend, FDT/memory-map producer, kernel ELF loading, LPAE setup or real kernel
handoff. Those remain separate roadmap stages.

## 🌈 When an upstream Rust PR might become justified

An upstream issue and possibly a compiler PR should be considered only after one of these concrete gaps is demonstrated:

- The pinned compiler cannot recognize or compile the existing `armv7a-none-eabi` target, despite the target being part of the toolchain's supported target set.
- A minimal reproducible Rust/LLVM code-generation or ABI defect affects valid Armv7-A/AArch32 code needed by this loader. File the issue with the smallest reproducer first; propose a compiler change only after locating the defect in upstream-owned code.
- A separate first-class **Redox OS** target is desired, for example an `armv7a-unknown-redox` target for the kernel and userspace. That is a different proposal from a bare-metal loader target. It would need an OS target specification, maintained platform documentation and CI, and a plan for the relevant `std`, `libc` and toolchain ecosystem support. It is outside the scope of the entry shim.

Do not open a Rust compiler PR merely to add an alias such as `armv7-unknown-none`, to add Cortex-A7 assembly or linker settings that belong in this repository, or to implement ARMv7 boot protocol behavior. The existing bare-metal target already covers the compiler target requirement.

## 🌈 References

- [Rust platform support: Armv7-A bare-metal targets](https://doc.rust-lang.org/rustc/platform-support/armv7a-none-eabi.html)
- [Rust platform support: shared `arm-none-eabi` details](https://doc.rust-lang.org/rustc/platform-support/arm-none-eabi.html)
- [Rust target-tier policy](https://doc.rust-lang.org/nightly/rustc/target-tier-policy.html)
- [Upstream Armv7-A target specification at the pre-toolchain commit](https://github.com/rust-lang/rust/blob/40ebcc031da647d6a76deaf05c471b7a1d4aa228/compiler/rustc_target/src/spec/targets/armv7a_none_eabi.rs)
- [Rust custom-target and linker configuration documentation](https://doc.rust-lang.org/rustc/targets/custom.html)
- [QEMU Generic Loader documentation](https://www.qemu.org/docs/master/system/generic-loader.html)
