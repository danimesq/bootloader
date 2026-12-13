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
_start:
    cpsid aif
    cps #0x13
    mov r4, r0                  @ Preserve argc.
    mov r5, r1                  @ Preserve argv.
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
