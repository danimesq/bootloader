OUTPUT_FORMAT("elf32-littlearm")
OUTPUT_ARCH(arm)
ENTRY(_start)

/*
 * QEMU virt RAM begins at 0x40000000. The bare-metal DTB is placed at the
 * start of RAM, so keep the smoke image at +512 KiB instead of overwriting it.
 */
MEMORY
{
    RAM (rwx) : ORIGIN = 0x40080000, LENGTH = 0x07F80000
}

PHDRS
{
    text PT_LOAD FLAGS(5);
    data PT_LOAD FLAGS(6);
}

SECTIONS
{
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

    /DISCARD/ :
    {
        *(.comment)
        *(.eh_frame)
        *(.ARM.attributes)
    }
}
