.syntax unified
.cpu cortex-a7
.arm

.section .text.entry, "ax", %progbits
.balign 16
.global _start
.type _start, %function

/*
 * Allwinner H3 entry contract:
 * - U-Boot bootelf invokes the ELF entry using AArch32 main(argc, argv).
 * - argv[0] = RAM-backed RedoxFS physical base (hex).
 * - argv[1] = RAM-backed RedoxFS byte length (hex).
 * - argv[2] = U-Boot control FDT physical address (hex).
 * - The entry owns its SVC stack and initializes .bss before Rust.
 */
.macro H3_PUTC value
    ldr r6, =0x01C28014          @ UART0 LSR (register 5, stride 4).
    mov r7, #0x100000            @ Bound the wait if UART is unavailable.
.Lh3_uart_wait\\@:
    ldr r8, [r6]
    tst r8, #0x20                @ THR empty?
    bne .Lh3_uart_ready\\@
    subs r7, r7, #1
    bne .Lh3_uart_wait\\@
    b .Lh3_uart_done\\@
.Lh3_uart_ready\\@:
    ldr r6, =0x01C28000          @ UART0 THR.
    mov r7, #\\value
    str r7, [r6]
.Lh3_uart_done\\@:
.endm

_start:
    cpsid aif
    cps #0x13
    mov r4, r0                  @ Preserve argc.
    mov r5, r1                  @ Preserve argv.

    @ Emit a tiny pre-Rust marker to distinguish ELF dispatch from Rust startup.
    H3_PUTC 0x48                 @ H
    H3_PUTC 0x33                 @ 3
    H3_PUTC 0x41                 @ A
    H3_PUTC 0x53                 @ S
    H3_PUTC 0x4D                 @ M
    H3_PUTC 0x0D                 @ CR
    H3_PUTC 0x0A                 @ LF

    ldr sp, =__stack_top

    ldr r0, =__bss_start
    ldr r1, =__bss_end
    mov r2, #0
.Lh3_clear_bss:
    cmp r0, r1
    strlo r2, [r0], #4
    blo .Lh3_clear_bss

    dsb sy
    isb

    ldr r0, =__boot_stack_guard
    ldr r1, =0xA55AA55A
    str r1, [r0, #0]
    ldr r1, =0x5AA55AA5
    str r1, [r0, #4]
    ldr r1, =0xC33CC33C
    str r1, [r0, #8]
    ldr r1, =0x3CC33CC3
    str r1, [r0, #12]

    mov r0, r4
    mov r1, r5
    bl armv7_h3_production_rust_entry

.Lh3_halt:
    wfi
    b .Lh3_halt

.size _start, . - _start

.section .bss.stack, "aw", %nobits
.balign 16
.global __boot_stack_guard
__boot_stack_guard:
    .space 16
.balign 16
.global __boot_stack_bottom
__boot_stack_bottom:
    .space 262144
.global __stack_top
__stack_top:
