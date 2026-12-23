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