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

## 🌈 U-Boot control FDT artifact
The detailed [H3 / Orange Pi PC hardware inventory](https://github.com/danimesq/kernel/blob/armv7-m3-qemu-h3-kernel-boot/docs/ARMV7-H3-ORANGEPI-PC-HARDWARE-INVENTORY.md) records each declared binding, register range, interrupt, clock/reset dependency, board pin and emulation gap. In particular, the FDT declares PIO/R_PIO and the H3 USB PHY, but QEMU v8.2.2 does not model those MMIO blocks; the UART and EHCI/OHCI devices are instantiated directly by the machine. Therefore a successful QEMU peripheral test must not be reported as PIO pinmux or USB PHY validation.


QEMU's `orangepi-pc` machine does **not synthesize a guest FDT for the Redox kernel handoff** in this boot path. The earlier attempt to use `-machine orangepi-pc,dumpdtb=...` timed out and produced no DTB; do not describe that as a QEMU-generated device tree or depend on it.

The CI now captures the control FDT compiled into the exact U-Boot v2026.10 build made with `orangepi_pc_defconfig`. That defconfig selects:

```
CONFIG_DEFAULT_DEVICE_TREE="sun8i-h3-orangepi-pc"
```

After building SPL/U-Boot, the workflow copies `u-boot.dtb`, decompiles it to DTS, and checks the root model, compatible strings and `/chosen/stdout-path`. The artifact files are:

- `orangepi-pc-u-boot-control.dtb`: raw DTB compiled by the pinned U-Boot build;
- `orangepi-pc-u-boot-control.dts`: decompiled tree for review.

This is the actual board control tree selected by the tested U-Boot configuration, not a runtime dump from QEMU and not yet proof of the exact FDT bytes passed to a future Redox kernel. U-Boot may fix up the tree before handing it to a kernel; that runtime handoff must be captured and compared when the H3 loader/kernel handoff is implemented.

Use this control FDT to inventory the H3 resources: root model/compatibles, `/memory`, `/chosen/stdout-path`, UART0, CCU, PIO, GIC, the ARM architected timer, the Allwinner PIT, MMC0, EMAC, USB and TWI. Keep the Orange Pi One comparison separate: its own DTB and board wiring remain authoritative for the physical board.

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

The kernel already has generic FDT-based serial discovery, including an NS16550/DW-APB UART path, but this does not by itself establish the H3 clocks, pinmux, interrupt routing or UART clock configuration. The current ARMv7 tree has no native Allwinner H3 SD/MMC host driver; the existing block path is VirtIO-MMIO for QEMU virt. The native controller daemon belongs in the active userspace drivers tree inside `danimesq/base`, at `drivers/storage/sunxi-mmc/`, not in the archived standalone `redox-os/drivers` repository. The kernel should expose only the generic FDT/MMIO/IRQ/memory facilities required by that daemon; base owns the daemon, Cargo workspace membership, initfs packaging and service ordering.

The Orange Pi PC H3 DTS declares both timer blocks. The ARM architected timer node uses compatible `arm,armv7-timer` and four PPIs; the existing Redox ARMv7 generic-timer code deliberately selects interrupt index 1, the non-secure physical timer (PPI 14). This is the first timer path to validate on H3. Separately, the SoC exposes an Allwinner PIT at `0x01c20c00`, compatible `allwinner,sun8i-a23-timer`, clocked from the 24 MHz oscillator and using SPI interrupts 18/19. The PIT is an additional H3 timer block, not evidence that the architected timer is absent or unusable.

The next implementation gates should remain separate and evidence-driven:

1. **H3 early platform discovery:** review the captured U-Boot control FDT; validate RAM/reserved regions and inventory UART0, CCU, PIO, GIC, architected timer, Allwinner PIT, MMC0, EMAC, USB and TWI nodes before touching controller registers.
2. **Serial and interrupt path:** the kernel now preserves U-Boot's already-configured H3 DesignWare UART because the generic 16550 initializer writes divisor 1 for a legacy 1.8432 MHz input clock. Keep that safeguard until the CCU-derived UART clock/divisor is implemented; then validate GIC delivery and the architected non-secure physical timer on QEMU.
3. **Native SD/MMC driver:** implement `danimesq/base/drivers/storage/sunxi-mmc/` as a userspace daemon, starting with bounded PIO command and read paths.
4. **RedoxFS block adapter:** expose the SD/MMC device through the existing base block-driver abstractions and validate read-only access/integrity of the raw second partition.
5. **Redox H3 hand-off:** add the H3-specific kernel/loader hand-off, keeping it separate from the current PL011/VirtIO-only QEMU-virt adapter.
6. **Additional H3 peripherals:** EMAC, USB 2.0 host and TWI/I²C follow once the console and persistent storage foundations are stable.

QEMU support for a device is only an emulation capability. It does not imply that Redox already contains the corresponding driver, nor that QEMU emulates every physical-board feature.

## 🌈 Physical board boundary

No Orange Pi One hardware success is claimed by this QEMU gate. The Orange Pi One and Orange Pi PC share the Allwinner H3 family, but board-specific RAM size, device tree, pinmux, regulators, Ethernet PHY and exposed connectors must still be checked before using a physical SD card. The approved QEMU virt gate is retained as an independent control case.
