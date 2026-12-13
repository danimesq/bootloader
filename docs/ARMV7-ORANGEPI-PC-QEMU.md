# 🌈 Orange Pi PC / Allwinner H3 QEMU bring-up

## 🌈 Purpose and evidence boundary

The existing ARMv7 QEMU virt path remains the approved generic reference. This is a separate board-family track for QEMU's orangepi-pc machine, which models an Allwinner H3 platform.

The QEMU machine is **Orange Pi PC**, not an exact Orange Pi One model. It gives us a repeatable H3-family environment for CPU, interrupt, timer, UART, SD/MMC and selected peripheral work. It does not prove that the Orange Pi One board itself is already supported.

The first CI gate is deliberately narrow:

1. QEMU's Allwinner BootROM loads the U-Boot SPL bundle from the SD image.
2. U-Boot initializes the H3 SD/MMC path.
3. U-Boot reads the real ARMv7 Redox kernel ELF and initfs from the FAT32 boot partition.
4. U-Boot reads sectors from the raw RedoxFS partition.
5. CI preserves the SD image and serial log.

This is a **BootROM/SPL/U-Boot/SD-image transport test**, not a Redox kernel boot on H3. The existing QEMU-virt production adapter remains separate until a native H3 platform backend is implemented.

## 🌈 QEMU machine coverage

QEMU documents the orangepi-pc machine as an Allwinner H3 board with Cortex-A7 SMP, GIC, SRAM/SDRAM, RTC, timer, UART, SD/MMC, EMAC, USB 2.0, clock-control, system-control, SID and TWI devices. The QEMU model does not implement HDMI/GPU/display output or audio, and its hardware-watchdog support is limited.

QEMU can either load an executable directly with -kernel, or emulate the Allwinner BootROM and load the first-stage bootloader from an SD card passed with -sd. This CI uses the second route because it exercises the SD boot-media layout rather than bypassing it.

## 🌈 SD image layout

The generated image is 256 MiB, a power-of-two size accepted by QEMU's Orange Pi PC SD path.

| Area | Layout | Purpose |
| --- | --- | --- |
| Raw area before partitions | U-Boot u-boot-sunxi-with-spl.bin at byte offset 8192 (sector 16) | Allwinner BootROM/SPL |
| MBR partition 1 | FAT32, 64 MiB, starts at sector 8192 | U-Boot-readable boot staging |
| MBR partition 2 | Raw RedoxFS, 128 MiB, starts at sector 139264 | Future persistent Redox root |

The first 4 MiB are left outside the partitions so the raw SPL bundle and future board boot metadata do not collide with the FAT volume. The second partition uses MBR type 0xDA (non-filesystem data), not a new Redox-specific partition identifier.

Both partitions contain the same kernel/initfs payload in their intended roles: the FAT32 partition exposes /redox/kernel.elf and /redox/initfs.img to U-Boot, while the RedoxFS root stores them under /usr/lib/boot/. The SD image is built from the pinned initfs builder, the paired ARMv7 kernel branch and RedoxFS 0.8 tooling.

## 🌈 Build and run locally

Build U-Boot v2026.10 with orangepi_pc_defconfig, enabling the test boot command used by CI. Then build the real ARMv7 kernel ELF and official initfs archive, and create the image:

~~~sh
bash scripts/build-orangepi-pc-sd-image.sh \
  /path/to/kernel.elf \
  /path/to/initfs.img \
  /path/to/redoxfs-ar \
  /path/to/u-boot-sunxi-with-spl.bin \
  build/orangepi-pc-redox-sd.img

bash scripts/test-orangepi-pc-qemu.sh \
  build/orangepi-pc-redox-sd.img \
  build/orangepi-pc-qemu.log
~~~

The GitHub Actions workflow performs these builds using pinned dependencies and uploads both the SD image and serial evidence.

## 🌈 Verified QEMU SD boot (2026-12-13)

[GitHub Actions run 49128287185](https://github.com/danimesq/bootloader/actions/runs/49128287185) completed successfully on bootloader branch HEAD `092eb099a65e5a69daa054fe2a8c8081f8235048`.

The serial log confirms:

- `U-Boot SPL 2026.10-g5508406582f6` was loaded by the Allwinner BootROM from the SD image.
- U-Boot identified `Xunlong Orange Pi PC`, `Allwinner H3`, 1 GiB DRAM and MMC device 0.
- U-Boot loaded the real ARMv7 kernel ELF (18,682,744 bytes) and initfs (8,204 bytes) from the FAT32 partition.
- U-Boot read 256 sectors beginning at LBA 139264, the raw RedoxFS partition, and emitted `ORANGEPI_PC_REDOXFS_PARTITION_READ_OK`.

The artifact contains the 256 MiB SD image and the QEMU serial log:
[orangepi-pc-redox-sd-qemu artifact](https://github.com/danimesq/bootloader/actions/runs/49128287185/artifacts/16681759627).

QEMU/U-Boot also prints non-fatal board-model warnings about setting the CPU core voltage/frequency, the HDMI PHY timing out, and the optional `uboot.env` file being absent. U-Boot continues and completes every required SD read.

**Evidence boundary:** this proves the emulated H3 BootROM/SPL/U-Boot and SD/MMC media path. U-Boot, not the Redox kernel, performed the MMC operations. It does not yet prove a native Redox sunxi-mmc driver, H3 kernel handoff, or Orange Pi One hardware support.

## 🌈 Current platform gaps

The present production adapter in src/os/armv7/ is QEMU-virt-specific: it initializes a PL011 console and discovers a VirtIO-MMIO block device. It is not yet a sunxi/Allwinner H3 adapter and must not be pointed at orangepi-pc unchanged.

The kernel already has generic FDT-based serial discovery, including an NS16550/DW-APB UART path, but this does not by itself establish the H3 clocks, pinmux, interrupt routing or UART clock configuration. The current ARMv7 tree has no native Allwinner H3 SD/MMC host driver; the existing block path is VirtIO-MMIO for QEMU virt.

The next implementation gates should remain separate and evidence-driven:

1. **H3 early platform discovery:** parse the QEMU H3 DTB, validate RAM/reserved regions, select UART0 and establish clocks/pinmux without board-specific address guesses.
2. **Serial and interrupt path:** confirm the H3 UART compatible/clock contract, then validate GIC and timer delivery on the QEMU machine.
3. **SD/MMC controller:** implement the Allwinner sunxi-mmc host path, including command/data transfer, response/error handling, DMA or PIO constraints, block addressing, card capacity and timeout/reset behavior.
4. **RedoxFS block adapter:** expose the SD/MMC block device to RedoxFS and validate reads from the raw second partition before attempting writes or mounting it as the system root.
5. **Redox hand-off:** add an H3-specific loader/backend which consumes the FDT and SD image layout; do not reuse the current PL011/VirtIO-only QEMU-virt backend unchanged.
6. **Additional H3 peripherals:** EMAC, USB, TWI/I²C and other required controllers can follow once the serial console and persistent storage are stable.

QEMU support for a device is only an emulation capability. It does not imply that Redox already contains the corresponding driver, nor that QEMU emulates every physical-board feature.

## 🌈 Physical board boundary

No Orange Pi One hardware success is claimed by this QEMU gate. The Orange Pi One and Orange Pi PC share the Allwinner H3 family, but board-specific RAM size, device tree, pinmux, regulators, Ethernet PHY and exposed connectors must still be checked before using a physical SD card. The approved QEMU virt gate is retained as an independent control case.
