# AArch32 production Relibc CRT0 and TLS DTV smoke

## What the fixture boots

The Orange Pi PC QEMU initfs payload links:

- the real `libcrt0.a` from the paired `danimesq/relibc` branch;
- the production `librelibc.a` built for the AArch32 Redox target with
  `redox_rt_proc` disabled for the bootstrap-only process;
- a C payload with an initialized `.tdata` TLS variable and a zero-filled
  `.tbss` TLS variable.

There is no test implementation of `relibc_start_v1`. The child starts at
the archive-owned `_start` and enters the real `relibc_start_v1`,
`ld_so::init`, static TCB initialization and `__tls_get_addr` code.

## Process and capability setup

The assembly parent creates a separate ProcScheme context and shares its
existing filetable with the child through the real `current-filetable`
handle. It opens the child's `thread-0` and `filetable-binary` handles
directly into the upper descriptor table, then passes them as
`AT_REDOX_THR_FD` and `AT_REDOX_FILETABLE_FD`.

The child receives an AAPCS32-aligned initial stack containing:

- `argc = 1`, `argv[0]`, and terminated `argv` / `envp`;
- `AT_PHDR`, `AT_PHENT`, `AT_PHNUM`, `AT_PAGESZ`, and `AT_ENTRY`;
- the inherited signal masks and umask;
- the real upper-table thread and filetable capability descriptors;
- the terminating `(AT_NULL, 0)` entry.

The linked ELF also carries an `PT_ARM_EXIDX` program header for ARM
EHABI unwind metadata, in addition to the `PT_LOAD` and `PT_TLS` headers.
The fixture therefore reads `e_phentsize` and `e_phnum` directly from its
ELF32 header when constructing `AT_PHENT` and `AT_PHNUM`; hardcoding a
partial program-header count would make Relibc skip the later `PT_TLS`
entry and leave TP uninitialized. The C fixture deliberately puts
`armv7_tls_dtv_probe` at the start of the first TLS image, followed by a
`.tbss` variable.

## Guest-side TLS assertions

The production child verifies all of the following before publishing its
success marker:

1. The incoming stack is 8-byte aligned and `argc` is one.
2. TPIDRURW contains a non-zero TCB allocation base.
3. `__tls_get_addr({ module: 1, offset: 0 })` returns exactly
   `TP + 4096`.
4. That DTV entry equals the address of the first `.tdata` TLS variable.
5. The initialized TLS value is copied from the ELF `PT_TLS` image.
6. The `.tbss` TLS variable is zero-filled.
7. A second `__tls_get_addr` lookup using the symbol's module-relative
   offset resolves to the same variable address.
8. Writes through the resolved pointer and through the C TLS lvalue agree.

The child then increments a shared heartbeat while yielding. The parent
requires the exact success marker, issues ProcScheme `ForceKill`, verifies
that the heartbeat stops, and closes the child capabilities.

## CI build and execution

The bootloader workflow checks out the exact ReLibc revision whose AArch32
CI has passed, builds the production `librelibc.a` and `libcrt0.a`, compiles
the C TLS probe with the AArch32 local-exec TLS model, and links the complete
ELF with the `PT_TLS` program header. The initfs archive is then booted by
the Allwinner H3 Orange Pi PC machine in QEMU.

The QEMU verifier requires both
`ARMV7: PRODUCTION RELIBC TLS DTV PASSED` and
`ARMV7: RELIBC CRT0 CHILD REAPED`. A host fixture or cross-compilation
success is not accepted as a substitute for this guest-side execution.

## Deliberate scope boundary

This smoke proves the first executable's initial static TLS module on the
production AArch32 Redox startup path, including the TCB base, DTV entry,
initialized TLS, TLS BSS, `__tls_get_addr`, and child lifecycle.

It does not yet prove lazy TLS allocation from a subsequently `dlopen`'ed
DSO, C++ dynamic TLS initialization, TLS alignment above 16 bytes, or dynamic
TLSDESC relocation execution in a Redox guest. Those remain separate
acceptance gates.
