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

    /* A second write proves execution continued after SYS_FMAP and stack setup. */
    mov r0, #1
    ldr r1, =fmap_message
    ldr r2, =fmap_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0
    cmp r0, #0
    blt 6f

3:  b 3b                       /* Keep this initial bootstrap context alive. */

4:  b 4b                       /* Debug scheme capability was not present. */

5:  mov r0, #1
    ldr r1, =open_error_message
    ldr r2, =open_error_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b 5b

6:  mov r0, #1
    ldr r1, =write_error_message
    ldr r2, =write_error_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b 6b

7:  mov r0, #1
    ldr r1, =fmap_error_message
    ldr r2, =fmap_error_message_end
    sub r2, r2, r1
    ldr r7, =0x21000004
    svc #0
    b 7b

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

open_error_message:
    .ascii "ARMV7: USERSPACE DEBUG OPEN FAILED\r\n"
open_error_message_end:

write_error_message:
    .ascii "ARMV7: USERSPACE SVC WRITE FAILED\r\n"
write_error_message_end:

fmap_error_message:
    .ascii "ARMV7: USERSPACE SVC FMAP FAILED\r\n"
fmap_error_message_end:

.ltorg
