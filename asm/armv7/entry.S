.syntax unified
.cpu cortex-a7
.arm

.section .text.entry, "ax", %progbits
.balign 16
.global _start
.type _start, %function

/*
 * Direct entry contract for the QEMU Cortex-A7 Generic Loader smoke test:
 * - AArch32 ARM state, privileged QEMU reset context.
 * - No firmware ABI or incoming general-purpose register is consumed.
 * - Interrupts are masked, SVC mode and a private stack are established here.
 */
_start:
    cpsid aif
    cps #0x13                  @ Explicitly select SVC mode.

    ldr sp, =__stack_top       @ 16 KiB stack owned by this shim.

    @ Initialize all zero-initialized storage before entering Rust.
    ldr r0, =__bss_start
    ldr r1, =__bss_end
    mov r2, #0
.Lclear_bss:
    cmp r0, r1
    strlo r2, [r0], #4
    blo .Lclear_bss

    dsb sy
    isb
    bl armv7_entry_rust

.Lhalt:
    wfi
    b .Lhalt

.size _start, . - _start

.section .bss.stack, "aw", %nobits
.balign 16
.global __boot_stack_bottom
__boot_stack_bottom:
    .space 16384
.global __stack_top
__stack_top:
