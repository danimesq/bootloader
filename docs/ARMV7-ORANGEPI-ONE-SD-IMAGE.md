# Orange Pi One / Allwinner H3 SD image packaging

## Scope

This recipe packages an ARMv7 Redox kernel, InitFS, RedoxFS root, H3 production
loader and a board-specific U-Boot SPL into an SD-card image for the physical
Orange Pi One.

The U-Boot configuration must be built separately with
`orangepi_one_defconfig`. The image packer accepts the resulting
`u-boot-sunxi-with-spl.bin`; it does not build U-Boot and does not install a
U-Boot environment or boot script. The supplied U-Boot build must therefore
contain a boot command compatible with the H3 loader's documented
`bootelf -p` argument contract.

The board configuration is distinct from the QEMU Orange Pi PC configuration.
The Orange Pi One board uses the Allwinner H3 and its board-specific Device
Tree is `sun8i-h3-orangepi-one.dtb`. Do not substitute the QEMU Orange Pi PC
DTB or SPL and claim physical-board validation.

## Build inputs

1. `kernel.elf`: ARMv7 Redox kernel built with the paired kernel tree.
2. `initfs.img`: ARMv7 InitFS built from the matching Base revision.
3. `redoxfs-ar`: the matching RedoxFS 0.8 archive builder.
4. `u-boot-sunxi-with-spl.bin`: SPL/U-Boot built for `orangepi_one_defconfig`.
5. `armv7-h3-production-loader.elf`: H3-specific production loader.

Build the H3 loader from this repository:

```sh
make TARGET=armv7a-none-eabi production-loader-h3
```

## Create the image

```sh
bash scripts/build-orangepi-one-sd-image.sh \
  /path/to/kernel.elf \
  /path/to/initfs.img \
  /path/to/redoxfs-ar \
  /path/to/u-boot-sunxi-with-spl.bin \
  build/armv7-h3-production-loader.elf \
  build/orangepi-one-redox-sd.img
```

The script creates a 256 MiB image with:

| Region | Layout |
|---|---|
| SPL | U-Boot SPL bundle at byte offset 8192 (sector 16) |
| Partition 1 | 64 MiB FAT32 beginning at LBA 8192 |
| Partition 2 | 128 MiB raw RedoxFS beginning at LBA 139264 |

The FAT partition contains `/redox/kernel.elf`, `/redox/initfs.img` and
`/redox/loader.elf`. The raw RedoxFS partition is constructed from the
provided root tree and must fit within 128 MiB.

The script verifies the supplied files, SPL size, final image size, and MBR
signature. It uses loop devices and mounts the FAT partition, so the host
needs `sfdisk`, `losetup`, `mkfs.vfat`, `mount`, `umount`, `dd`,
`truncate`, `stat` and `od`, plus root privileges or `sudo`.

## Boot and persistence boundaries

The current H3 production-loader path reads the RedoxFS partition through
U-Boot and stages it in RAM before entering Redox. The loader attaches that
RAM-backed filesystem read-only. This image therefore provides an initial
boot-media and kernel-handoff target, not a claim that Redox has mounted its
persistent root filesystem through a native SD/MMC driver.

Native H3 MMC work is tracked separately in Base PRs #13 and #14. Before
claiming persistent SD-root operation, a board-specific rootfs service must
wait for the native `disk.mmc` scheme, select and verify the correct
RedoxFS partition/UUID, and mount it only after the storage daemon reports
readiness.

This packaging helper does not validate physical HDMI, USB host input,
regulator sequencing, DRAM timing, board revision, or runtime Device Tree
fixups. Those require separate Orange Pi One hardware acceptance. QEMU's
`orangepi-pc` machine is an H3-family emulation target, not the Orange Pi One
board itself.
