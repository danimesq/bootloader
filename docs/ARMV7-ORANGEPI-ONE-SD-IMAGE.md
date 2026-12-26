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
3. `ROOTFS_DIR`: the complete root filesystem tree installed from `config/armv7/orangepi-one/minimal.toml`. It must contain Ion, Kibi, Coreutils and login, and must not contain Orbital.
4. `redoxfs-ar`: the matching RedoxFS 0.8 archive builder.
5. `u-boot-sunxi-with-spl.bin`: SPL/U-Boot built for `orangepi_one_defconfig`.
6. `armv7-h3-production-loader.elf`: H3-specific production loader.

Build the H3 loader from this repository:

```sh
make TARGET=armv7a-none-eabi production-loader-h3
```

## Build the board-specific U-Boot SPL

The image requires a U-Boot binary whose embedded default boot command matches
the H3 production loader's register/FDT handoff. The existing QEMU H3 workflow
uses the same command shape. For the Orange Pi One, start from the board's own
`orangepi_one_defconfig`, not `orangepi_pc_defconfig`.

The following pins the same U-Boot source revision used by the current H3
bring-up workflow:

```sh
git clone https://github.com/u-boot/u-boot.git
cd u-boot
git checkout 5508406582f6f7120dce0c4b3059819a41788db2

make orangepi_one_defconfig

./scripts/config --enable USE_BOOTCOMMAND
./scripts/config --enable CMD_MMC
./scripts/config --enable CMD_FAT
./scripts/config --enable CMD_ELF
./scripts/config --enable CMD_ELF_FDT_SETUP
./scripts/config --enable CMD_FDT
./scripts/config --enable CMD_CACHE
./scripts/config --enable SYS_ARM_MMU
./scripts/config --disable SYS_DCACHE_OFF
./scripts/config --set-val BOOTDELAY 0
./scripts/config --set-str BOOTCOMMAND \
  'mmc dev 0; if fatload mmc 0:1 0x42000000 redox/loader.elf; then if mmc read 0x44000000 0x22000 0x40000; then setenv redox_fdt_addr 0x41000000; if fdt move ${fdtcontroladdr} ${redox_fdt_addr} 0x000F0000; then setenv autostart yes; fdt addr ${redox_fdt_addr}; dcache; icache; icache off; dcache off; dcache; icache; bootelf -p -d ${redox_fdt_addr} 0x42000000 0x44000000 0x08000000 ${redox_fdt_addr}; fi; fi; fi'
make olddefconfig
make -j"$(nproc)" CROSS_COMPILE=arm-linux-gnueabihf-
```

Install the resulting `u-boot-sunxi-with-spl.bin` as the fourth image-packer
input. The boot command reads the 128 MiB raw RedoxFS partition from LBA
139264 (`0x22000`) to RAM at `0x44000000`, copies the U-Boot control FDT to
writable RAM at `0x41000000`, and invokes the H3 production loader with the
RAM-disk base, size and runtime-FDT address. This is the same handoff sequence
validated in QEMU for the Orange Pi PC H3 path; it is not a claim of physical
Orange Pi One success.

The host needs the ARM hard-float cross compiler, U-Boot build dependencies,
`make`, device-tree tools and the other packages required by U-Boot. On
Debian/Ubuntu, the main cross-compiler package is
`gcc-arm-linux-gnueabihf`.

## Build the board-specific Minimal rootfs

From the `danimesq/redox` build-system checkout, resolve and install the
board configuration. The build system selects
`config/armv7/orangepi-one/minimal.toml` when both `ARCH=armv7` and
`BOARD=orangepi-one` are set:

```sh
export PODMAN_BUILD=0 PREFIX_BINARY=0 FSTOOLS_NO_MOUNT=1 REPO_BINARY=0

make -j1 ARCH=armv7 BOARD=orangepi-one CONFIG_NAME=minimal repo

make -j1 ARCH=armv7 BOARD=orangepi-one CONFIG_NAME=minimal install \
  DESTDIR="$PWD/build/orangepi-one-rootfs"
```

The resulting `build/orangepi-one-rootfs` tree is passed to the SD-image
packer. The packer copies that full tree into RedoxFS, then installs the
matching kernel and InitFS under `/usr/lib/boot/`. It refuses a rootfs that
lacks `ion`, `kibi`, `ls` or `login`, and refuses a rootfs containing
Orbital, OrbLogin, Launcher or the Orbital startup unit.

## Create the image

```sh
bash scripts/build-orangepi-one-sd-image.sh \
  /path/to/kernel.elf \
  /path/to/initfs.img \
  build/orangepi-one-rootfs \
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
`/redox/loader.elf`. The raw RedoxFS partition contains the complete board
rootfs tree, including the CLI tools, plus the matching kernel and InitFS.
The archive must fit within 128 MiB.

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
