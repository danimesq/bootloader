# AArch32 Relibc CRT0 process smoke

## What this exercises

The QEMU virt acceptance fixture now links the actual `libcrt0.a` built by
the paired Relibc branch. Its parent userspace harness creates a separate
ProcScheme context, maps it into the parent's address space, and installs a
prepared AAPCS32 initial stack before starting it at the archive-owned
`_start` symbol.

The child stack contains:

1. `argc = 1`;
2. `argv[0]` pointing at `crt0-smoke`;
3. the terminating null pointer for `argv`;
4. an empty, null-terminated `envp`;
5. an auxiliary vector terminated by `(AT_NULL, 0)`.

The real CRT0 preserves the incoming SP, aligns the active stack for the
AAPCS32 call boundary, and calls `relibc_crt0`. The fixture supplies a
test-only `relibc_start_v1` bridge with the same C signature expected by the
CRT0 crate. That bridge checks the stack layout, calls a test `main(argc,
argv, envp)`, checks its result in the parent, then yields until the parent
terminates the child.

The harness also verifies that the child's heartbeat stops after ForceKill
and closes the remaining ProcScheme handles. The CRT0 child receives Context
ID 10; the pre-existing three-worker lifecycle check therefore validates
IDs 11 through 13.

## Explicit boundary

This is a real execution of the Relibc CRT0 archive and its ARM `_start`
symbol in a real AArch32 user context. It validates the stack handoff, public
C-call boundary and child lifecycle.

The `relibc_start_v1` bridge is a test fixture, not the production
`relibc/src/start.rs` implementation. The ARM backend for `redox-rt`,
a Redox userspace target/sysroot, initial process construction from exec,
thread/filetable auxiliary-vector setup, dynamic linking and full libc startup
remain separate work. The kernel's first initfs bootstrap context still starts
without a stack and is intentionally not passed directly to CRT0.

## CI

The bootloader workflow checks out the paired Relibc CRT0 branch, builds the
archive for Rust's existing `armv7a-none-eabi` target, links it into the
static smoke ELF, and executes the child process under QEMU Cortex-A7. The
linked ELF retains `.ARM.attributes` so its procedure-call ABI can be
inspected; the initial smoke rejects VFP-register argument passing.
