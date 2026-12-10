# 🌈 ARMv7 bootloader roadmap

This roadmap deliberately splits the ARMv7/AArch32 work into reviewable increments.
The goal is to make each pull request build on a stable contract and prove one
new capability without pretending that a compile-only check is a successful boot.

## 🌈 Scope of the current PR

The current PR establishes the shared boot ABI and adds a producer-side
preflight validator for the ranges that the ARMv7 handoff will expose.

Included:

- Freeze the 96-byte KernelArgs layout and 24-byte OsMemoryEntry layout.
- Keep the architecture-neutral hardware-description fields; ARM supplies an FDT.
- Validate that all six address/size pairs are present, aligned and contained
  in the 40-bit LPAE physical-address envelope.
- Validate that the memory-map byte length contains whole OsMemoryEntry records.
- Unit-test valid and malformed handoff examples.
- Preserve the existing x86, AArch64 and RISC-V boot paths.

This is not an AArch32 loader yet. The validator call is gated for
target_arch = "arm", but this PR does not add the AArch32 target or platform
backend needed to build that path. Host unit tests exercise the same validator
without claiming that an ARM image has been built or booted.

## 🌈 Proposed follow-up pull requests

The PR numbers below are sequencing labels, not GitHub issue or PR numbers.

### 🌈 Next PR: AArch32 target and entry contract

Define and implement the actual AArch32 boot entry before adding a full loader.

- Use QEMU's Cortex-A7 model as the first reference platform.
- Select and document the firmware/boot protocol supported by that platform.
- Verify which launch and firmware combinations are available in the pinned
  QEMU environment before choosing the first supported path.
- Decide whether the first path is a standalone bare-metal image, a
  firmware-loaded image, or a defined chainload protocol.
- Prefer the existing rustc target `armv7a-none-eabi` for the first bare-metal
  AArch32 shim, subject to a successful build with the repository's pinned
  nightly toolchain. It is a built-in Armv7-A/AArch32 target with `core` and
  `alloc` support; see [the Rust compiler upstream assessment](ARMV7-RUSTC-UPSTREAM-ASSESSMENT.md).
- Do not plan a rust-lang/rust PR merely to add a generic bare-metal ARMv7
  target: the existing target already covers that use case. Revisit upstream
  work only if the pinned compiler has a reproducible target/codegen defect,
  or if a separate first-class Redox OS target is later required.
- Add the correct Rust target, linker configuration and build target.
- Establish a minimal ARMv7 startup path, stack, exception mode and serial output.
- Document incoming register state, FDT location, addressability and CPU state.
- Do not assume the existing asm/arm/start.s is a bootloader entry; it currently
  branches to kstart and needs a separate review.

Acceptance: the AArch32 image links for the selected target and reaches its
own early-entry marker in the intended emulator/firmware setup. This does not
yet claim that Redox's kernel was loaded.

### 🌈 FDT discovery and validation

Implement the hardware-description input path independently of memory allocation.

- Receive the FDT address from the selected boot protocol.
- Validate the FDT magic, total size, version fields, bounds and required alignment.
- Preserve or copy the complete blob into memory whose lifetime extends past handoff.
- Reject truncated, overlapping or out-of-range blobs.
- Add host-side tests with valid and malformed FDT fixtures.

Acceptance: the loader can safely identify and retain the incoming FDT and
report its physical range.

### 🌈 Physical memory map and reservations

Translate the platform memory description into the shared OsMemoryEntry array.

- Parse usable RAM and reserved-memory ranges from the FDT.
- Reserve the loader, kernel destination, stack, environment, FDT, initfs,
  memory-map storage and page tables.
- Keep MMIO and firmware-reserved regions out of Free memory.
- Define and test the meaning of Free, Reclaim and Reserved for this path.
- Check overflow, alignment, overlap and memory-map capacity.

Acceptance: every range handed to the kernel is represented consistently,
and no loader-owned or device range is advertised as free RAM.

### 🌈 Storage and RedoxFS access

Add only the storage path required by the first supported platform.

- Choose the first supported boot medium and its device interface.
- For QEMU virt, evaluate the platform's available virtio transport and use a
  small block-device implementation rather than importing unrelated UEFI code.
- Read and validate the RedoxFS volume.
- Keep device discovery and block I/O separate from the common filesystem flow.

Acceptance: the loader can read the kernel and initfs files from a known test
image, with deterministic failure diagnostics when the device or volume is absent.

### 🌈 ELF32 kernel and initfs loading

Implement the AArch32 image-loading path as a separately testable unit.

- Validate ELF32, little-endian headers and ARM machine type.
- Validate program-header bounds and each PT_LOAD segment.
- Allocate and populate the required load segments, honoring file size,
  memory size, alignment and zero-filled tails.
- Validate the entry point and ensure it lies in an executable loaded segment.
- Allocate the bootstrap/initfs, environment and boot stack.
- Reject address overflow, overlap and unsupported ELF features explicitly.

Acceptance: tests prove segment placement and rejection behavior; a test image
can be loaded without transferring control to it.

### 🌈 ARMv7 LPAE page tables

Implement AArch32 LPAE separately from the existing AArch64 page-table builder.

- Define ARMv7 long-descriptor table and block/page formats.
- Check CPU support and the implemented physical-address width.
- Map the loader transition code, kernel, stack, KernelArgs, FDT, memory map,
  initfs and required MMIO regions.
- Apply correct normal-memory and device-memory attributes.
- Keep the mappings needed across the MMU transition valid.
- Test descriptor encoding and address-boundary behavior on the host.

Acceptance: the table builder produces validated descriptors and a documented
mapping plan. A successful table build alone is not a successful MMU transition.

### 🌈 CPU state and kernel handoff

Perform the final architecture-specific transition only after the earlier
contracts are stable.

- Establish the required ARMv7 exception mode, stack and interrupt state.
- Configure LPAE translation registers and required control bits in the
  architecture-defined order.
- Use barriers and TLB maintenance where required by the transition.
- Ensure the entry address and every pointer passed to the kernel are mapped.
- Pass the KernelArgs pointer in r0, matching the shared ABI.
- Keep the transition in a small assembly boundary with an explicit register
  contract; do not hide the transition inside generic Rust code.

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

1. Shared ABI and preflight validation (this PR).
2. AArch32 target, firmware decision and early entry.
3. FDT discovery and validation.
4. Physical memory map and reservations.
5. Storage and RedoxFS access.
6. ELF32 kernel and initfs loading.
7. ARMv7 LPAE page tables.
8. CPU state and final kernel handoff.
9. End-to-end QEMU boot and CI acceptance.

Some implementation details may be developed in parallel after their interfaces
are agreed, but the integration PR must consume the real outputs of every stage.

## 🌈 Non-goals for the current PR

- No fake armv7-unknown-uefi target.
- No ARMv7 code that reuses AArch64 system-register sequences.
- No placeholder handoff producer populated with test addresses.
- No claim of a working AArch32 boot.
- No changes to the paired kernel PR merely to make this bootloader PR appear complete.
