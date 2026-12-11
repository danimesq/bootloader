# Vendored redox_syscall 0.5.17

This is the upstream MIT-licensed `redox_syscall 0.5.17` source, pinned from
its `0.5.17` tag. The local copy changes the default Cargo feature set to
empty because this bootloader consumes syscall error/result types, not
userspace syscall entry points.

For `target_arch = "arm"`, this build exports only `PAGE_SIZE`. It
intentionally does not define syscall register conventions or SVC entry
wrappers: the loader does not call them, and this upstream release has no
AArch32 userspace syscall backend. Any future implementation must first be
matched against a verified kernel ABI.
