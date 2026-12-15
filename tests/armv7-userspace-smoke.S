.syntax unified
.arch armv7-a
.arm

.section .text.boot, "ax", %progbits
.global _start
.type _start, %function
_start:
    /*
     * The kernel starts the initial bootstrap context without a userspace
     * stack. First find the Debug scheme capability so we can report progress.
     * KernelSchemeInfo is 8 bytes on AArch32: u8 scheme id, 3 bytes padding,
     * then a 32-bit descriptor.
     */
    ldr r0, =0x7fffc000
    ldr r1, [r0]                /* Number of kernel scheme entries. */
    add r0, r0, #4              /* First KernelSchemeInfo. */
    mov r2, #0

1:  cmp r2, r1
    bhs 4f
    ldrb r3, [r0]
    cmp r3, #1                  /* GlobalSchemes::Debug */
    beq 2f
    add r0, r0, #8
    add r2, r2, #1
    b 1b

2:  ldr r0, [r0, #4]            /* Debug scheme-root capability. */
    adr r1, empty_path
    mov r2, #0                  /* Empty path opens debug: default. */
    ldr r3, =0x00020000         /* O_WRONLY */
    mov r4, #1                  /* Install as stdout. */
    ldr r7, =0x101003da         /* SYS_OPENAT_INTO2 */
    svc #0
    cmp r0, #0
    blt 5f

    /* Prove that the first userspace SVC can write through the Debug scheme. */
    mov r0, #1
    ldr r1, =entry_message
    ldr r2, =entry_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt 6f

    /*
     * Allocate a private RW stack from the kernel's anonymous-memory path.
     * SYS_FMAP treats fd == usize::MAX as an anonymous mapping.
     * Map is repr(C): offset, size, flags, address (four AArch32 usize words).
     */
    ldr r0, =0xffffffff         /* Anonymous mapping sentinel. */
    ldr r1, =anonymous_stack_map
    mov r2, #16                 /* sizeof(syscall::Map) on AArch32. */
    ldr r7, =0x21000384         /* SYS_FMAP */
    svc #0
    cmp r0, #0
    blt 7f

    /* Enter the newly mapped 64 KiB stack, keeping the ARM EABI 8-byte align. */
    add r1, r0, #0x10000
    bic sp, r1, #7

    /* Touch both ends of an 8-byte stack frame to prove the mapping is RW. */
    ldr r3, =0xa32f00d1
    ldr r4, =0x51accafe
    push {r3, r4}
    pop {r5, r6}
    cmp r3, r5
    bne .Lfmap_stack_failed
    cmp r4, r6
    bne .Lfmap_stack_failed

    mov r0, #1
    ldr r1, =fmap_stack_message
    ldr r2, =fmap_stack_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt 6f

    /* A second write proves execution continued after SYS_FMAP and stack setup. */
    mov r0, #1
    ldr r1, =fmap_message
    ldr r2, =fmap_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt 6f

    /*
     * This image is the initial bootstrap, before the userspace procmgr exists.
     * Exercise the kernel.proc cur-context control path, not ProcCall::Exit
     * (which belongs to the later procmgr protocol).
     */
    ldr r0, =0x7fffc000
    ldr r1, [r0]                /* Number of kernel scheme entries. */
    add r0, r0, #4              /* First KernelSchemeInfo. */
    mov r2, #0

.Lproc_find:
    cmp r2, r1
    bhs .Lproc_missing
    ldrb r3, [r0]
    cmp r3, #9                  /* GlobalSchemes::Proc = kernel.proc. */
    beq .Lproc_found
    add r0, r0, #8
    add r2, r2, #1
    b .Lproc_find

.Lproc_found:
    ldr r0, [r0, #4]            /* kernel.proc scheme-root capability. */
    ldr r1, =cur_context_path
    mov r2, #11                 /* strlen("cur-context"). */
    mov r3, #2                  /* Install the process-control handle as fd 2. */
    ldr r7, =0x201003dc         /* SYS_DUP_INTO: ProcScheme opens through kdup. */
    svc #0
    cmp r0, #0
    blt .Lproc_open_failed

    mov r0, #1
    ldr r1, =proc_open_message
    ldr r2, =proc_open_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt 6f

    mov r0, #1
    ldr r1, =proc_exit_request_message
    ldr r2, =proc_exit_request_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt 6f

    /* ContextVerb::ForceKill == usize::MAX; self-exit must not return. */
    mov r0, #2
    ldr r1, =force_kill_command
    mov r2, #4                  /* sizeof(usize) on AArch32. */
    ldr r7, =0x21000004         /* SYS_WRITE to kernel.proc/cur-context. */
    svc #0

    /* Any return means the Proc scheme failed to terminate this context. */
.Lproc_exit_returned:
    mov r0, #1
    ldr r1, =proc_exit_returned_message
    ldr r2, =proc_exit_returned_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    b .Lhalt

.Lfmap_stack_failed:
    mov r0, #1
    ldr r1, =fmap_stack_error_message
    ldr r2, =fmap_stack_error_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b .Lhalt

.Lproc_missing:
    mov r0, #1
    ldr r1, =proc_missing_message
    ldr r2, =proc_missing_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b .Lhalt

.Lproc_open_failed:
    /* Preserve the original negative errno and format it as eight hex digits. */
    mov r5, r0
    sub sp, sp, #8
    mov r6, #0
.Lproc_errno_hex_loop:
    mov r4, r5, lsr #28
    cmp r4, #9
    addls r4, r4, #48           /* '0'..'9' */
    addhi r4, r4, #87           /* 'a'..'f' */
    strb r4, [sp, r6]
    mov r5, r5, lsl #4
    add r6, r6, #1
    cmp r6, #8
    bne .Lproc_errno_hex_loop

    mov r0, #1
    ldr r1, =proc_open_error_prefix
    ldr r2, =proc_open_error_prefix_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0

    mov r0, #1
    mov r1, sp
    mov r2, #8
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0

    mov r0, #1
    ldr r1, =line_end
    mov r2, #2
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    b .Lhalt

3:  b .Lhalt                   /* Retained only for the existing early failure paths. */

4:  b .Lhalt                   /* Debug scheme capability was not present. */

5:  mov r0, #1
    ldr r1, =open_error_message
    ldr r2, =open_error_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b .Lhalt

6:  mov r0, #1
    ldr r1, =write_error_message
    ldr r2, =write_error_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b .Lhalt

.Lhalt:
    b .Lhalt                  /* Report a failure once; never flood the QEMU serial log. */

7:  mov r0, #1
    ldr r1, =fmap_error_message
    ldr r2, =fmap_error_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b .Lhalt

.align 3
anonymous_stack_map:
    .word 0                      /* offset */
    .word 0x00010000             /* size: 64 KiB */
    .word 0x00060002             /* PROT_READ | PROT_WRITE | MAP_PRIVATE */
    .word 0                      /* address hint: kernel chooses */

.align 2
empty_path:
    .byte 0

entry_message:
    .ascii "ARMV7: USERSPACE ENTRY SVC WRITE PASSED\r\n"
entry_message_end:

fmap_message:
    .ascii "ARMV7: USERSPACE SVC FMAP STACK PASSED\r\n"
fmap_message_end:
fmap_stack_message:
    .ascii "ARMV7: USERSPACE FMAP STACK ACCESS PASSED\r\n"
fmap_stack_message_end:
fmap_stack_error_message:
    .ascii "ARMV7: USERSPACE FMAP STACK ACCESS FAILED\r\n"
fmap_stack_error_message_end:

open_error_message:
    .ascii "ARMV7: USERSPACE DEBUG OPEN FAILED\r\n"
open_error_message_end:

write_error_message:
    .ascii "ARMV7: USERSPACE SVC WRITE FAILED\r\n"
write_error_message_end:

fmap_error_message:
    .ascii "ARMV7: USERSPACE SVC FMAP FAILED\r\n"
fmap_error_message_end:

cur_context_path:
    .ascii "cur-context"

.align 2
force_kill_command:
    .word 0xffffffff            /* ContextVerb::ForceKill == usize::MAX. */

proc_open_message:
    .ascii "ARMV7: USERSPACE PROC OPEN PASSED\r\n"
proc_open_message_end:
proc_exit_request_message:
    .ascii "ARMV7: USERSPACE PROC EXIT REQUESTED\r\n"
proc_exit_request_message_end:
proc_exit_returned_message:
    .ascii "ARMV7: USERSPACE PROC EXIT RETURNED\r\n"
proc_exit_returned_message_end:
proc_missing_message:
    .ascii "ARMV7: USERSPACE PROC SCHEME MISSING\r\n"
proc_missing_message_end:
proc_open_error_prefix:
    .ascii "ARMV7: USERSPACE PROC OPEN FAILED errno=0x"
proc_open_error_prefix_end:

line_end:
    .ascii "\r\n"

.ltorg
