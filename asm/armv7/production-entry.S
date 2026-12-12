.syntax unified
.cpu cortex-a7
.arm

.section .text.entry, "ax", %progbits
.balign 16
.global _start
.type _start, %function

/*
 * AArch32 production entry contract:
 * - privileged ARM state with physical addressing (SCTLR.M/C/I clear);
 * - r2 carries the boot protocol's physical FDT address;
 * - this entry owns its SVC stack and initializes .bss before Rust.
 * The QEMU-only zero-r2 fallback is handled by the Rust platform backend.
 */
_start:
    cpsid aif
    cps #0x13
    mov r4, r2                  @ Preserve the incoming FDT argument.
    ldr sp, =__stack_top

    ldr r0, =__bss_start
    ldr r1, =__bss_end
    mov r2, #0
.Lclear_bss:
    cmp r0, r1
    strlo r2, [r0], #4
    blo .Lclear_bss

    dsb sy
    isb
    mov r0, r4
    bl armv7_production_rust_entry

.Lhalt:
    wfi
    b .Lhalt

.size _start, . - _start

.section .bss.stack, "aw", %nobits
.balign 16
.global __boot_stack_bottom
__boot_stack_bottom:
    /* RedoxFS metadata headers are 4 KiB stack objects. Keep enough room for
     * nested filesystem-open and block-I/O frames before the kernel handoff. */
    .space 65536
.global __stack_top
__stack_top:
