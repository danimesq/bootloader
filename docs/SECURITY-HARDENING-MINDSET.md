# Bootloader security hardening mindset

**Status:** Engineering policy and review checklist. This document is not a security audit and does not certify the bootloader.

## Threat model and trust boundary

The bootloader executes before the kernel with broad firmware or machine privileges. It parses firmware-provided information, discovers devices, reads attacker-controlled storage, interprets filesystem metadata, handles boot configuration and secrets, allocates memory, and transfers control to architecture-specific kernel entry points.

Assume every byte from disk, firmware tables, device descriptors, environment/configuration input, and optional boot payloads may be malformed or adversarial. Firmware and hardware are dependencies, not proof of trustworthy input.

## Core rules

1. **Validate before use.** Check signatures, versions, lengths, offsets, alignment, arithmetic, ranges, checksums, and cross-field invariants before dereferencing or allocating.
2. **Bound every resource.** Bound scans, retries, allocations, metadata traversal, filesystem work, strings, and buffers. Reject attacker-controlled sizes that exceed explicit limits.
3. **Make arithmetic explicit.** Use checked arithmetic for address-plus-length, count-times-element-size, block/sector conversions, and memory-map ranges.
4. **Keep unsafe code small.** Document the invariant beside each unsafe operation. Prefer checked slices and typed wrappers. Avoid panic-prone operations on firmware, disk, or device-controlled data.
5. **Treat the handoff as a security boundary.** Define and validate the kernel entry ABI per architecture: execution state, privilege, endianness, interrupt state, MMU/cache state, stack alignment, BSS, register arguments, DTB/FDT address and lifetime, memory map, and reserved regions.
6. **Protect secrets.** Minimize password lifetime and copies, never log credentials or key material, validate physical-memory secret ranges, and document ownership and clearing.
7. **Treat device I/O as hostile.** Validate reported capacities and transfer lengths. Keep DMA ownership, buffer lifetime, alignment, cache maintenance, barriers, queue state, and reset/error paths explicit.
8. **Fail safely.** On malformed metadata, I/O errors, unsupported features, or failed validation, stop with a bounded diagnostic. Never continue with partially initialized state.

## Bootloader-specific attack surfaces

### Firmware and platform discovery
- Validate ACPI RSDP/XSDT/RSDT signatures, declared lengths, checksums, table bounds, and physical address ranges before parsing.
- Validate FDT/DTB header fields, total size, structure/string block bounds, cell widths, and address/size translations. Check reg, ranges, interrupt, and reserved-memory properties against the platform memory map.
- Treat UEFI protocol results, memory descriptors, GOP/framebuffer information, device paths, and firmware allocations as untrusted. Check returned lengths and capacities before using pointers or setting collection lengths.
- Keep BIOS scratch areas, thunk stacks, DMA buffers, framebuffer regions, kernel image, boot arguments, and firmware-reserved memory non-overlapping.

### Storage and RedoxFS
- Validate disk capacity, partition boundaries, block sizes, and every filesystem-derived address before I/O.
- Preserve byte/block/sector units explicitly. VirtIO sector capacity must be converted to bytes when implementing a byte-sized Disk size contract. Test zero, maximum, and overflow boundaries.
- Treat filesystem headers, generation rings, trees, allocator metadata, checksums, compression lengths, and encrypted metadata as attacker-controlled.
- A checksum detects corruption; it does not automatically authenticate an image or prevent rollback.
- Keep the current RedoxFS 0.8 bring-up separate from the planned 0.9.1 async migration. Do not mix dependency upgrades with boot-path debugging without independent justification and regression evidence.
- Bound filesystem-open scans and reject inconsistent metadata rather than following unchecked pointers.

### Kernel image and memory handoff
- Validate executable format, architecture, endianness, entry point, segment sizes, alignment, load ranges, overlap, and total memory requirements before copying or jumping.
- Ensure loaded segments cannot overwrite the bootloader, stack, page tables, DTB, memory map, boot arguments, or firmware-reserved areas.
- Validate the complete memory map, including overflow, zero-length entries, overlap, and maximum entry count. A fixed-capacity table must reject overflow explicitly.
- Establish stack and CPU state deliberately before entering Rust or the kernel. Keep architecture-specific startup separate; do not reuse AArch64 assumptions for AArch32.

## Async I/O and ownership

For every async disk adapter, document how operations make progress, who owns buffers and devices, whether state may move between contexts, and how cancellation/errors behave. A minimal executor is acceptable only if each poll can make progress and the waker contract is correct. Never busy-wait forever for an event that cannot arrive during boot.

## Review checklist

- [ ] Firmware, storage, device, and configuration inputs have explicit validation and bounds.
- [ ] Address and size calculations use checked arithmetic.
- [ ] Unsafe blocks state their invariants and have focused tests where feasible.
- [ ] Disk adapters test short I/O, zero-length, partial-block, multi-block, boundary, and out-of-range operations.
- [ ] Kernel image and boot argument ranges are checked for overlap and lifetime.
- [ ] ACPI/FDT/DTB parsers reject malformed lengths, checksums, and references.
- [ ] Password/key material is never logged and has a documented lifetime.
- [ ] QEMU and physical-board results are recorded separately with board, firmware, image, and toolchain details.
- [ ] Failure paths are bounded and do not continue with partial state.
- [ ] CI covers maintained BIOS/UEFI targets and parser/adapter tests.

## Evidence discipline

Label claims as **implemented**, **unit-tested**, **QEMU-tested**, **physical-hardware-tested**, or **not yet validated**. A successful build is not proof of a successful boot; emulator success is not physical hardware evidence; a checksum is not proof of authenticity; and a checklist is not a security audit.

For each finding, record affected input, violated invariant, impact, reproduction, mitigation, regression test, and residual limitation. Fix the root invariant rather than adding a one-off guard at a single call site.
