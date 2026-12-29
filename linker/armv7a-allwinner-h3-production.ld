OUTPUT_FORMAT("elf32-littlearm")
OUTPUT_ARCH(arm)
ENTRY(_start)

/* H3 DRAM starts at 0x40000000. Keep the loader out of the BootROM/SPL area. */
MEMORY
{
    RAM (rwx) : ORIGIN = 0x40100000, LENGTH = 0x01F00000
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

    /* Exclude metadata from the physical image span used by the loader. */
    __image_end = .;

    /* Retain non-allocatable ARM ABI metadata for readelf -A and CI. */
    .ARM.attributes 0 :
    {
        KEEP(*(.ARM.attributes))
    } :NONE

    /DISCARD/ :
    {
        *(.comment)
        *(.eh_frame)
    }
}
