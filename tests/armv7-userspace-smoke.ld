OUTPUT_FORMAT("elf32-littlearm")
OUTPUT_ARCH(arm)
ENTRY(armv7_smoke_parent_entry)

PHDRS
{
    /* The parent fixture writes shared status words in its image. */
    image PT_LOAD FILEHDR PHDRS FLAGS(7);
    tls PT_TLS FLAGS(6);
}

SECTIONS
{
    /*
     * The initfs maps the ELF at 0x2000. The PHDR address is exported for the
     * production Relibc startup stack in the child context.
     */
    . = 0x2000 + SIZEOF_HEADERS;
    __ehdr_start = 0x2000;
    __phdr_start = 0x2000 + 52;
    __phdr_end = __phdr_start + SIZEOF_HEADERS - 52;

    .text : ALIGN(4)
    {
        KEEP(*(.text.boot))
        *(.text .text.*)
    } :image

    .rodata : ALIGN(4)
    {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } :image

    .preinit_array : ALIGN(4)
    {
        __preinit_array_start = .;
        KEEP(*(.preinit_array))
        KEEP(*(.preinit_array.*))
        __preinit_array_end = .;
    } :image

    .init_array : ALIGN(4)
    {
        __init_array_start = .;
        KEEP(*(SORT_BY_INIT_PRIORITY(.init_array.*)))
        KEEP(*(.init_array))
        __init_array_end = .;
    } :image

    .fini_array : ALIGN(4)
    {
        __fini_array_start = .;
        KEEP(*(SORT_BY_INIT_PRIORITY(.fini_array.*)))
        KEEP(*(.fini_array))
        __fini_array_end = .;
    } :image

    .data : ALIGN(8)
    {
        *(.data .data.*)
        *(.sdata .sdata.*)
        *(.got .got.*)
    } :image

    /*
     * The C smoke probe is intentionally first in PT_TLS. This makes
     * DTV[module=1, offset=0] point at armv7_tls_dtv_probe.
     */
    .tdata : ALIGN(4)
    {
        __tls_start = .;
        KEEP(*(.tdata.000))
        *(.tdata .tdata.*)
    } :image :tls

    .tbss (NOLOAD) : ALIGN(4)
    {
        *(.tbss.000)
        *(.tbss .tbss.*)
        *(.tcommon)
    } :image :tls

    .bss (NOLOAD) : ALIGN(8)
    {
        *(.bss .bss.*)
        *(COMMON)
    } :image

    /* Keep ARM EHABI unwind tables referenced by the freestanding libgcc. */
    .ARM.extab : ALIGN(4)
    {
        *(.ARM.extab* .gnu.linkonce.armextab.*)
    } :image

    .ARM.exidx : ALIGN(4)
    {
        __exidx_start = .;
        *(.ARM.exidx* .gnu.linkonce.armexidx.*)
        __exidx_end = .;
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
    }
}
