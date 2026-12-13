.syntax unified
.arch armv7-a
.arm

.section .text.boot, "ax", %progbits
.global _start
.type _start, %function
_start:
    /* Read the kernel-scheme capability table at the fixed ARMv7 ABI address. */
    ldr r0, =0x7fffc000
    ldr r1, [r0]
    add r0, r0, #4
    mov r2, #0

1:  cmp r2, r1
    bhs 4f
    ldrb r3, [r0]
    cmp r3, #1                  /* GlobalSchemes::Debug */
    beq 2f
    add r0, r0, #8              /* sizeof(KernelSchemeInfo) on AArch32 */
    add r2, r2, #1
    b 1b

2:  ldr r0, [r0, #4]            /* debug: scheme-root capability */
    adr r1, empty_path
    mov r2, #0                  /* empty path opens debug: default */
    ldr r3, =0x00020000         /* O_WRONLY */
    mov r4, #1                  /* install as stdout */
    ldr r7, =0x101003da         /* SYS_OPENAT_INTO2 */
    svc #0

    mov r0, #1
    adr r1, message
    mov r2, #41                  /* message length */
    ldr r7, =0x21000004         /* SYS_WRITE */
    svc #0

3:  b 3b                       /* Keep the first userspace context alive. */
4:  b 4b                       /* Missing debug capability: fail closed. */

.align 2
empty_path:
    .byte 0
message:
    .ascii "ARMV7: USERSPACE ENTRY SVC WRITE PASSED\r\n"
message_end:
.ltorg
