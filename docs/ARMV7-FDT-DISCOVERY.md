# 🌈 FDT discovery, validation and preservation

**Status:** implemented for the isolated QEMU virt AArch32 smoke path. This is
not yet connected to a production ARM bootloader backend.

## 🌈 Input contract

The current executable is launched directly by QEMU's Generic Loader. That
launch path sets the ELF entry point but does not define a firmware register
ABI for this standalone image. The test therefore uses the QEMU virt board's
documented DTB placement instead of pretending that an incoming register is a
portable source of truth:

- QEMU virt RAM begins at physical address **0x4000_0000**.
- The QEMU test reserves the first **1 MiB** for its generated DTB and boot
  data. The smoke ELF is linked after that reservation at **0x4010_0000**.
- The shim reads a bounded **1 MiB** source window beginning at **0x4000_0000**.
  The FDT header's totalsize, not the reservation size, defines the blob length.

This is a fixture-specific discovery rule. It does not define the entry ABI for
U-Boot, UEFI, EDK2 or another chainloader. A future production backend must
obtain the FDT address and accessible memory bounds from the selected boot
protocol before constructing a readable slice.

## 🌈 Validation contract

The reusable validator in **src/fdt.rs** rejects a blob unless all of these
conditions hold:

- The source address is 8-byte aligned and the accessible source window stays
  inside the 40-bit physical-address envelope used by the ARMv7 preflight.
- The complete 40-byte header is present and the magic is **0xd00dfeed**.
- The declared totalsize is at least the header size and no larger than the
  accessible source window.
- The FDT version is **17 or later**. This reader requires the version-17
  size-of-structure header field; the last-compatible version cannot exceed
  the reader's supported version.
- The structure block is 4-byte aligned, the reservation map is 8-byte
  aligned, and all three data blocks are fully contained in totalsize.
- The reservation map contains its mandatory all-zero terminator.
- The structure block has one empty-name root node, balanced node boundaries,
  valid property-name offsets, bounded property values and a final FDT_END
  token.
- The structure, strings and reservation-map blocks do not overlap.

All offset and length arithmetic is checked before slicing. The validator does
not trust offsets merely because the magic value is correct.

## 🌈 Preservation contract

After validation, the shim copies exactly **totalsize** bytes into its own
page-aligned, 1 MiB static storage in **.bss**. The copy helper checks:

- destination capacity;
- 8-byte destination alignment;
- source and destination address arithmetic against the 40-bit envelope;
- physical overlap between the source and destination blob ranges.

The serial log reports the source physical address, copied physical address,
byte size and FDT version. The QEMU smoke test requires these exact markers:

~~~text
ARMV7: FDT VALIDATED
ARMV7: FDT PRESERVED
~~~

The static buffer proves that the source blob has been copied out of QEMU's
reserved boot-data region and remains available after the copy operation. It
is not yet a general-purpose allocator or a production reservation strategy.
The later memory-map stage must account for the retained copy and pass its
destination address through KernelArgs.hwdesc_base.

## 🌈 Host-side coverage

The host test suite builds small FDT fixtures and checks:

- valid minimal headers and property-name offsets;
- bad magic, truncated input and invalid totalsize;
- unsupported and incompatible versions;
- misaligned, out-of-range and overlapping sections;
- missing reservation-map terminator;
- malformed node/token structure and invalid property-name offsets;
- source-address bounds;
- successful byte-for-byte preservation and the reported physical range;
- undersized, unaligned, out-of-range and overlapping destinations.

These tests run without QEMU. The dedicated QEMU test additionally proves
that the platform-generated DTB can be read, validated and copied by the
AArch32 entry shim.

## 🌈 Explicit boundaries

This stage does **not** interpret RAM nodes or reserved-memory nodes into
OsMemoryEntry records. It does not discover virtio devices, build a usable
physical memory map, allocate the real loader's KernelArgs storage, configure
LPAE, load the kernel or perform the final handoff.

It also does not claim a generic firmware entry ABI. The fixed source address
belongs only to the QEMU virt test fixture. Production firmware/chainloader
integration must supply its own documented FDT location and memory bounds.
