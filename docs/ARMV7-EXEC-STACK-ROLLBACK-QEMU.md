# ARMv7 exec-stack publication/rollback race on full QEMU

## Test topology

The parent userspace Context performs a real `current-addrspace-exec` write into an independent, inactive address space. A second schedulable kernel Context shares the parent's source address space and filetable. The kernel pauses the exec writer after the stack mapping completes and before publication.

The second Context waits through the feature-gated Proc rendezvous, retains the exact target `AddrSpaceWrapper` with `test-retain`, removes the full 64 KiB stack interval, and transfers a private page allocated in the source address space into the first stack page. It then releases the writer.

The writer hits an independent publication failpoint. Production rollback runs unchanged. The parent reads a kernel-generated snapshot and checks:

- The first stack page still has a grant at `0x7ffe0000`.
- The grant is the transferred non-contiguous allocation, not the original stack grant.
- The current physical frame differs from the frame recorded immediately after stack mapping.
- Exactly one grant overlaps the stack interval.
- Destination address-space Arc references remain alive.
- Free and used frame counts return to the pre-exec baseline.
- A normal `MAP_FIXED_NOREPLACE` map reports `EEXIST` at the replacement page.

The parent then removes the replacement grant, ForceKills and reaps the competing Context, and continues the existing partial-frame failure, mid-range collision, and successful retry checks.

## Why two kernel Contexts

This fixture uses two real kernel-scheduled Contexts rather than claiming a userspace pthread test. The current ARMv7 integration exposes the kernel `new-context` path and its scheduler handoff; the `new-thread`/pthread creation path is not the supported way to build this test yet. Both workers execute userspace instructions and enter the kernel through normal syscalls. The synchronization point is deterministic and does not depend on sleeps or timing races.

## Feature-gated instrumentation

The test requires the kernel `armv7-forcekill-probe` feature. The `test-retain` ProcScheme selector clones the exact destination `Arc<AddrSpaceWrapper>` and is only available under the same test cfg. It is not a production ABI. The publication pause, failpoints, and rollback snapshot are likewise test-only.

## Evidence boundary

The workflow `Bootloader ABI, ARMv7 preflight, FDT and memory-map checks` builds the kernel and production loader, assembles the userspace fixture, creates the initfs/RedoxFS disk, and boots the complete stack on QEMU Cortex-A7. The acceptance script requires the replacement-preservation and frame/Arc accounting serial markers.

The regression has not been considered passing until that full-kernel QEMU job completes with all required markers. The kernel's production rollback remains unmodified until the guest demonstrates whether the replacement grant is preserved or removed.