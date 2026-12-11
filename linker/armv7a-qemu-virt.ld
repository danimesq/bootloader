OUTPUT_FORMAT("elf32-littlearm")
OUTPUT_ARCH(arm)
ENTRY(_start)

/*
 * QEMU virt RAM begins at 0x40000000. QEMU reserves the first 1 MiB for
 * its DTB/boot-data region, so the smoke image starts immediately after it.
 */
MEMORY
{
    RAM (rwx) : ORIGIN = 0x40100000, LENGTH = 0x07F00000
}

PHDRS
{
    text PT_LOAD FLAGS(5);
    data PT_LOAD FLAGS(6);
}

SECTIONS
{
    __image_start = ORIGIN(RAM);
    . = ORIGIN(RAM);

    .text : ALIGN(16)
    {
        KEEP(*(.text.entry))
        *(.text .text.*)
    } > RAM :text

    .rodata : ALIGN(16)
    {
        *(.rodata .rodata.*)
    } > RAM :text

    .ARM.extab : ALIGN(4)
    {
        *(.ARM.extab* .gnu.linkonce.armextab.*)
    } > RAM :text

    .ARM.exidx : ALIGN(4)
    {
        __exidx_start = .;
        *(.ARM.exidx* .gnu.linkonce.armexidx.*)
        __exidx_end = .;
    } > RAM :text

    .data : ALIGN(16)
    {
        *(.data .data.*)
        *(.got .got.*)
    } > RAM :data

    .bss (NOLOAD) : ALIGN(16)
    {
        __bss_start = .;
        *(.bss.stack)
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } > RAM :data

    __image_end = .;

    /DISCARD/ :
    {
        *(.comment)
        *(.eh_frame)
        *(.ARM.attributes)
    }
}
