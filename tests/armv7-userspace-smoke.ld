OUTPUT_FORMAT("elf32-littlearm")
OUTPUT_ARCH(arm)
ENTRY(armv7_smoke_parent_entry)

PHDRS
{
    image PT_LOAD FILEHDR PHDRS FLAGS(5);
}

SECTIONS
{
    /* The initfs is mapped at 0x1000 and the ELF begins at initfs offset 0x1000.
       The ELF header therefore resides at 0x2000 and its file offsets are
       directly addressable in the flat mapping created by usermode_bootstrap. */
    . = 0x2000 + SIZEOF_HEADERS;

    .text : ALIGN(4)
    {
        KEEP(*(.text.boot))
        *(.text .text.*)
    } :image

    .rodata : ALIGN(4)
    {
        *(.rodata .rodata.*)
    } :image

    /* Preserve ABI attributes so CI can inspect the linked ELF. */
    .ARM.attributes 0 :
    {
        KEEP(*(.ARM.attributes))
    }

    /DISCARD/ :
    {
        *(.comment)
        *(.note*)
        *(.ARM.exidx*)
        *(.ARM.extab*)
    }
}
