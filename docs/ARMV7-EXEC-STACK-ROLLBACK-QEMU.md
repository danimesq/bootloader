# ARMv7 exec-stack publication/rollback race on full QEMU

## Test topology

The parent userspace Context performs a real `current-addrspace-exec` write into an independent, inactive address space. A second schedulable kernel Context shares the parent's source address space and filetable. The kernel pauses the exec writer after the stack mapping completes and before publication.

The second Context waits through the feature-gated Proc rendezvous, retains the exact target `AddrSpaceWrapper` with `test-retain`, removes only the first 4 KiB stack page, and transfers a private page allocated in the source address space into that page. The other 15 exec-owned stack pages remain for selective cleanup. It then releases the writer.

The writer hits an independent publication failpoint. Production rollback runs unchanged. The parent reads a kernel-generated snapshot and checks:

- The first stack page still has a grant at `0x7ffe0000`.
- The grant is the transferred non-contiguous allocation, not the original stack grant.
- The current physical frame differs from the frame recorded immediately after stack mapping.
- Exactly one grant overlaps the stack interval.
- Destination address-space Arc references remain alive.
- Free and used frame counts change by exactly +15/-15 across cleanup, matching release of the 15 original exec-owned data frames.
- A normal `MAP_FIXED_NOREPLACE` map reports `EEXIST` at the replacement page.

The parent then removes the replacement grant, ForceKills and reaps the competing Context, and continues the existing partial-frame failure, mid-range collision, and successful retry checks.

## Why two kernel Contexts

This fixture uses two real kernel-scheduled Contexts rather than claiming a userspace pthread test. The current ARMv7 integration exposes the kernel `new-context` path and its scheduler handoff; the `new-thread`/pthread creation path is not the supported way to build this test yet. Both workers execute userspace instructions and enter the kernel through normal syscalls. The synchronization point is deterministic and does not depend on sleeps or timing races.

## Feature-gated instrumentation

The test requires the kernel `armv7-forcekill-probe` feature. The `test-retain` ProcScheme selector clones the exact destination `Arc<AddrSpaceWrapper>` and is only available under the same test cfg. It is not a production ABI. The publication pause, failpoints, and rollback snapshot are likewise test-only.

## Evidence boundary

The workflow `Bootloader ABI, ARMv7 preflight, FDT and memory-map checks` builds the kernel and production loader, assembles the userspace fixture, creates the initfs/RedoxFS disk, and boots the complete stack on QEMU Cortex-A7. The acceptance script requires the replacement-preservation and frame/Arc accounting serial markers.

The first full guest QEMU run (`51207998810`) reproduced the production defect. The serial snapshot showed the replacement grant present before rollback and absent afterward; free frames increased by two and used frames decreased by two. The old range-based cleanup removed a grant it did not own.

The kernel correction assigns a `MappingOwner` identity to every grant installed by the exec stack attempt. That identity is preserved when grants are split. Deferred cleanup unmaps only grants carrying the same owner identity. This production fix is architecture-independent.

The fixed-kernel full guest run (`51210734628`) then reached the same race and logged:

- Before cleanup: `overlapping_grants=16`, `addrspace_refs=3`, `free_frames=19022`, `used_frames=961`; replacement frame differed from the original exec stack frame.
- After cleanup: `grant_present=true`, `grant_base=0x7ffe0000`, `overlapping_grants=1`, `addrspace_refs=3`, `free_frames=19037`, `used_frames=946`.
- Exactly 15 original exec-owned pages were released; the replacement grant survived.

The workflow still failed because the assembly harness branched to `EXEC STACK REPLACEMENT ROLLBACK REGRESSION FAILED` before printing its success markers. The observed kernel values match the intended production behavior, so the remaining issue is an unresolved harness assertion or snapshot ABI/read-layout mismatch.

Bootloader commit `f83a9bddcc5817ab6397f58411f800fa388dc5ac` adds one serial checkpoint after the stats read and after every individual field assertion. Workflow `51225261283` is queued to isolate the comparison. The regression is not green until the exact assertion is corrected and the subsequent worker-reap, partial-failure, collision and retry markers pass.

## Final full-guest verification — 2026-12-23

The outstanding harness and lifecycle issues described in the earlier checkpoint sections are resolved. This section supersedes the earlier statements that the complete guest regression was still pending.

Full workflow [#51348183898](https://github.com/danimesq/bootloader/actions/runs/51348183898) completed with **success across all seven jobs**, including formatting, ARMv7 preflight, standalone Cortex-A7 entry/FDT smoke, production loader build, both UEFI builds, and the production handoff guest.

The production guest job checked out these exact source commits:

- Kernel: `6c77991522c553b716dfdacd89484e05a05e6bd2` (the ownership-scoped rollback implementation).
- Relibc: `9d1708bf235f60dbeb167f86641b671fe17d13b2`.
- Bootloader fixture: `f9be88219440d2294d56a286c5c30fbf14e765e2`.

### Concurrent replacement result

The two real scheduler-managed kernel Contexts executed the intended interleaving. The post-rollback snapshot read returned exactly 60 bytes using AArch32 `SYS_READ2` with an explicit offset.

The serial snapshot showed:

- Before rollback: 16 overlapping grants, destination Arc strong count 3, free/used frames 19016/963. The replacement frame differed from the original exec stack frame.
- After rollback: one overlapping grant remained at `0x7ffe0000`, Arc strong count remained 3, free/used frames were 19031/948.
- Delta: exactly 15 original exec-owned stack data frames were released; the replacement grant and frame survived.

The guest emitted `EXEC STACK REPLACEMENT PRESERVED AFTER ROLLBACK`, `EXEC STACK GRANTS FRAMES ARC COUNTS PASSED`, and `EXEC STACK RACE WORKER REAPED`.

### Remaining stack and exec acceptance stages

The same full guest also passed:

- Partial data-frame allocation failure after one successful allocation, with rollback verified.
- Forced publication failure and complete stack rollback.
- Mid-range collision rejection and prefix rollback.
- Retry after rollback using the same exec request.
- Child startup validation for vectors, pointers, argc/argv, envp, auxv state, inherited capabilities and auxv terminator.
- The production `current-addrspace-exec` ABI startup stack.
- Final self-ForceKill and context/address-space reclamation: `CONTEXT ADDRESS SPACE REF RELEASED id=2 remaining_strong_refs=0 FINAL`.

The guest used two real kernel-scheduled Contexts, not a pthread runtime test. The Relibc pthread-oriented C harness remains compile-only coverage.

### Harness corrections established by evidence

Three independent fixture defects were isolated and fixed without changing the production rollback algorithm or ABI:

1. The snapshot reader now uses the AArch32 `SYS_READ2` number (`0x22000023`) with offset zero. The earlier number selected the wrong syscall class; the no-offset read path converted its sentinel offset to an empty slice on AArch32.
2. The parent now branches around the literal pool emitted by `.ltorg` after closing the race worker's source address-space descriptor. The previous fall-through executed literal data as instructions.
3. The parent's self-ForceKill status capability is held in fd 19, not fd 5. The worker shares the parent's filetable and legitimately reuses fd 5 for its own `current-addrspace` handle. Reusing fd 5 had closed the parent's status handle before exec.

No changes were made to `MappingOwner`, `munmap_owned`, the legacy `current-addrspace` ABI, or the fork handoff.

### Preserved evidence

The successful workflow preserved artifact [`armv7-full-kernel-qemu-evidence` (ID 17669850827)](https://github.com/danimesq/bootloader/actions/runs/51348183898/artifacts/17669850827), containing the full-kernel QEMU logs and trace, malformed-DTB negative logs, the exact guest ELF, full disassembly and symbol table.

PR #5 remains draft pending review. No merge was performed.
