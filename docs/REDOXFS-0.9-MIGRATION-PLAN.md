# RedoxFS 0.9+ bootloader migration plan

**Status:** planning only. No dependency upgrade or adapter migration is performed by this document.

**Planning baseline:** 2026-12-13.

**Scheduling status:** deferred until Redox is confirmed booting and operating on the physical Orange Pi One (Allwinner H3) with the current RedoxFS 0.8 stack. This document is a post-hardware-milestone plan, not authorization to begin the migration now.

## Current position and sequencing

The maintained bootloader currently declares RedoxFS 0.8 in `Cargo.toml`. The ARMv7 handoff work also uses the 0.8 API, and that version already compiles for ARMv7 without changes to the RedoxFS repository. Keep that dependency, lockfile, adapter and matching CI tooling stable while the QEMU handoff is completed and Redox is brought up on the physical Orange Pi.

The immediate objectives are (1) reaching the real ARMv7 kernel entry (`startup::kmain`) with the current bootloader and RedoxFS 0.8, then (2) getting Redox booting and operating on the physical Orange Pi with that same stack. The filesystem-open timeout does not, on its own, prove that RedoxFS 0.8 needs a source change. First isolate the bootloader transport, disk adapter, execution/stack behavior, and the actual first disk request.

Do not upgrade to 0.9+ during the kmain investigation or the initial Orange Pi bring-up. The 0.9.1 integration begins only after the board is already running Redox with RedoxFS 0.8. Do not change the RedoxFS repository merely to complete the current bootloader-owned ARMv7 bring-up. Revisit RedoxFS source only if a reproducible library defect or target-compatibility blocker is demonstrated.

## API changes to account for

The maintained RedoxFS 0.9.1 source exposes an asynchronous disk contract:

- `read_at` and `write_at` are async methods;
- `write_at_batched` is async, with a sequential default implementation;
- `trait-variant` generates a `Send`-capable trait variant;
- `size()` reports disk size in **bytes**.

The `size()` unit is **not** a 0.8-to-0.9 change: RedoxFS 0.8 already documents and expects the size in bytes. During the current ARMv7 bring-up, the bootloader's VirtIO adapter incorrectly returned a count of 4 KiB filesystem blocks. That adapter bug was corrected in the ARMv7 branch by converting VirtIO's 512-byte sector capacity to bytes and adding a regression test. Keep this correction separate from the future async API migration.

The reviewed 0.9.1 source still declares on-disk `VERSION = 8`. Crate version 0.9.1 is not filesystem-format version 9. Do not change the on-disk format as an incidental part of this API migration.

## Migration scope

Migrate every maintained backend in this repository, not only ARMv7:

- BIOS;
- x86_64 UEFI;
- AArch64 UEFI;
- RISC-V UEFI;
- ARMv7/AArch32.

For each backend, inventory the current adapter, address units, transfer sizes, buffer lifetime, alignment, error handling, and ownership/concurrency model before editing.

## Required engineering work

### 1. Implement the async disk adapter contract

For each backend:

- implement the 0.9+ async read/write methods;
- verify whether offsets are block indices and transfer results are byte counts, and preserve those semantics exactly;
- make `size()` return bytes, with explicit tests around sector/block conversion;
- implement or deliberately use the default batched-write behavior;
- preserve short-read handling, bounds checks, and fail-closed errors for unsupported writes;
- test zero-length, partial-block, multi-block, boundary, and out-of-range operations.

Do not infer units from method names. Confirm them against the exact RedoxFS revision and its tests.

### 2. Choose a correct async execution model for boot

The bootloader is `no_std`; do not copy the userspace `pollster::block_on` usage into firmware code without proving that its executor, waker, stack behavior, and polling model are suitable.

A small bootloader-owned executor may be appropriate if the disk backend is genuinely synchronous and can make progress on each poll. Its waker and wake semantics must be correct, and it must not spin forever when an operation requires an external interrupt or asynchronous event. Document the progress guarantee for every backend.

### 3. Resolve `Send` and MMIO ownership safely

The generated Send-capable disk trait affects adapters that retain MMIO pointers or other non-Send state.

- Prefer representing MMIO base addresses as integers and creating narrowly scoped pointers only for volatile access, where that accurately models ownership.
- Prove that the adapter cannot be moved across contexts while an operation is outstanding if the design depends on that invariant.
- Do not add an unconditional `unsafe impl Send` merely to satisfy the trait.
- Keep DMA buffer ownership, device lifetime, queue state, and memory barriers explicit.

### 4. Validate dependency compatibility

RedoxFS 0.9.1 declares `redox_syscall = 0.9.5`, while the bootloader currently carries a 0.5-era syscall dependency/patch arrangement. Inspect the exact 0.9.5 target support and no_std feature graph before updating anything. Do not invent an AArch32 syscall ABI or assume version compatibility from matching crate names.

Audit `pollster`, `libc`, and other dependencies/features for firmware and no_std builds. Host-only CLI dependencies must not leak into the bootloader target.

### 5. Migrate and test one backend at a time

After the Orange Pi RedoxFS 0.8 hardware gate is satisfied, use this order unless test evidence justifies another sequence:

1. establish x86_64 BIOS/UEFI as a reference backend and create focused adapter tests without changing the active ARMv7 baseline;
2. migrate ARMv7 to the validated RedoxFS 0.9.1 API and prove the physical Orange Pi boot path plus persistent filesystem behavior with the async adapter;
3. complete the ARMv7 kernel/userspace/storage compatibility audit against the maintained RedoxFS userspace;
4. migrate AArch64 UEFI and validate its real kernel handoff and filesystem path against the maintained RedoxFS line;
5. migrate RISC-V UEFI and validate its real kernel handoff and filesystem path against the maintained RedoxFS line;
6. rerun the x86_64 BIOS/UEFI regression matrix and the complete cross-architecture CI matrix.

This keeps the first RedoxFS 0.9.1 consumer migration on ARMv7, but only after Redox is already operating on the Orange Pi with 0.8. AArch64 and RISC-V follow after the updated ARMv7 stack is complete. No architecture coverage may be weakened to achieve this sequence.

## Acceptance criteria

The migration is complete only when:

- all maintained backend adapters satisfy the exact 0.9+ Disk contract;
- every backend builds with the intended no_std target and resolved dependency graph;
- unit/integration tests cover byte units, block addressing, short I/O, boundaries, and failure paths;
- CI exercises all supported bootloader targets;
- QEMU or hardware tests demonstrate the expected kernel-entry marker on each architecture;
- the RedoxFS crate version and on-disk format version are reported separately;
- no unreviewed unsafe Send implementation or unverified executor assumption remains.

## Explicit non-goals

This plan does not authorize changing the current ARMv7 kmain dependency prematurely, rewriting RedoxFS inside the bootloader, changing the filesystem on-disk format, or changing kernel architecture work unrelated to the verified storage interface.
