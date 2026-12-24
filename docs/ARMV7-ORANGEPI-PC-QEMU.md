# 🌈 Orange Pi PC / Allwinner H3 QEMU bring-up

## 🌈 Purpose and evidence boundary

The existing ARMv7 QEMU virt path remains the approved generic reference. This is a separate board-family track for QEMU's orangepi-pc machine, which models an Allwinner H3 platform.

The QEMU machine is **Orange Pi PC**, not an exact Orange Pi One model. It gives us a repeatable H3-family environment for CPU, interrupt, timer, UART, SD/MMC and selected peripheral work. It does not prove that the Orange Pi One board itself is already supported.

The original CI milestone was the BootROM/SPL/U-Boot/SD transport path. The current H3 workflow extends that milestone into a production-loader and kernel-handoff test:

1. QEMU's Allwinner BootROM loads the U-Boot SPL bundle from the SD image.
2. U-Boot loads the H3 production-loader ELF from FAT32 and stages the full 128 MiB raw RedoxFS partition in RAM.
3. U-Boot copies its control FDT into a writable, 1 MiB runtime buffer and asks `bootelf -d` to apply the normal FDT setup/fixups.
4. The H3 loader consumes that same post-fixup FDT plus the RAM-backed RedoxFS descriptor, opens RedoxFS 0.8, and loads the real kernel and initfs.
5. The loader builds the ARMv7 handoff and CI requires the real kernel marker `ARMV7: KMAIN ENTERED`.

The H3 end-to-end kernel-entry gate **passed on 2026-12-14** in [GitHub Actions run 49189438262](https://github.com/danimesq/bootloader/actions/runs/49189438262). The QEMU-virt production path remains a separate control; H3 does not reuse its PL011/VirtIO devices.

## 🌈 QEMU machine coverage

QEMU documents the orangepi-pc machine as an Allwinner H3 board with Cortex-A7 SMP, GIC, SRAM/SDRAM, RTC, timer, UART, SD/MMC, EMAC, USB 2.0, clock-control, system-control, SID and TWI devices. The QEMU model does not implement HDMI/GPU/display output or audio, and its hardware-watchdog support is limited.

QEMU can either load an executable directly with -kernel, or emulate the Allwinner BootROM and load the first-stage bootloader from an SD card passed with -sd. This CI uses the second route because it exercises the SD boot-media layout rather than bypassing it.

## 🌈 U-Boot control FDT artifact
The detailed [H3 / Orange Pi PC hardware inventory](https://github.com/danimesq/kernel/blob/armv7-m3-qemu-h3-kernel-boot/docs/ARMV7-H3-ORANGEPI-PC-HARDWARE-INVENTORY.md) records each declared binding, register range, interrupt, clock/reset dependency, board pin and emulation gap. In particular, the FDT declares PIO/R_PIO and the H3 USB PHY, but QEMU v8.2.2 does not model those MMIO blocks; the UART and EHCI/OHCI devices are instantiated directly by the machine. Therefore a successful QEMU peripheral test must not be reported as PIO pinmux or USB PHY validation.


QEMU's `orangepi-pc` machine does **not synthesize a guest FDT for the Redox kernel handoff** in this boot path. The earlier attempt to use `-machine orangepi-pc,dumpdtb=...` timed out and produced no DTB; do not describe that as a QEMU-generated device tree or depend on it.

The CI now captures the control FDT compiled into the exact U-Boot v2026.10 build made with `orangepi_pc_defconfig`. That defconfig selects:
The workflow also runs `scripts/validate-orangepi-pc-fdt.sh` against this exact DTB. It checks the UART0 compatible/register shift/width and enabled status, the `arm,gic-400` register ranges, the architected timer's PPI 14, and the H3 CCU binding. This is a static DTB contract test only; it does not claim runtime FDT fixups or live MMIO behavior.


```
CONFIG_DEFAULT_DEVICE_TREE="sun8i-h3-orangepi-pc"
```

After building SPL/U-Boot, the workflow copies `u-boot.dtb`, decompiles it to DTS, and checks the root model, compatible strings and `/chosen/stdout-path`. The artifact files are:

- `orangepi-pc-u-boot-control.dtb`: raw DTB compiled by the pinned U-Boot build;
- `orangepi-pc-u-boot-control.dts`: decompiled tree for review.

This artifact is the static board control tree selected by the tested U-Boot configuration, not a runtime dump from QEMU. It intentionally does not contain a root `/memory` node: the H3 DRAM size is discovered by U-Boot at runtime. The H3 boot command copies the control tree to writable RAM at `0x41000000` inside a 1 MiB reserved window. The `fdt move` command opens the working FDT to `0x000F0000`, leaving room for U-Boot's `CONFIG_SYS_FDT_PAD` when `bootelf -d` expands its declared size. U-Boot's `image_setup_libfdt()` path calls ARM's `arch_fixup_fdt()`, which uses the detected `gd->dram[]` banks to populate the runtime memory node. The same runtime FDT address is also passed as the loader's third `argv` argument. The compiled artifact therefore proves only the static peripheral contract; the H3 QEMU boot log is the evidence for reaching the post-fixup parser.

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

The GitHub Actions workflow performs these builds using pinned dependencies and uploads both the SD image and serial evidence. QEMU's `orangepi-pc` model requires 1 GiB of RAM, so the acceptance script uses `-m 1G`. The paired kernel layout currently exposes only the lower 512 MiB of H3 DRAM through its contiguous direct map: PA `0x40000000..0x60000000` maps to VA `0xC0000000..0xE0000000`. The upper physical half, PA `0x60000000..0x80000000`, remains represented as Reserved in the bootloader's final memory map and is not installed in the kernel physmap. This preserves the real 1 GiB QEMU machine without colliding with the kernel heap at VA `0xE0000000` or the high-half image at `0xF0000000`.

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

**Evidence boundary for this 2026-12-13 run:** this artifact proves the emulated H3 BootROM/SPL/U-Boot and SD/MMC media path, with U-Boot performing the MMC operations. The separate 2026-12-14 run below proves the H3 loader handoff and real kernel entry. Neither run proves native Redox MMC access or physical Orange Pi One support.

## 🌈 Current platform gaps

The present production adapter in src/os/armv7/ is QEMU-virt-specific: it initializes a PL011 console and discovers a VirtIO-MMIO block device. It is not yet a sunxi/Allwinner H3 adapter and must not be pointed at orangepi-pc unchanged.

The kernel already has generic FDT-based serial discovery, including an NS16550/DW-APB UART path, but this does not by itself establish the H3 clocks, pinmux, interrupt routing or UART clock configuration. The current ARMv7 tree has no native Allwinner H3 SD/MMC host driver; the existing block path is VirtIO-MMIO for QEMU virt. The native controller daemon belongs in the active userspace drivers tree inside `danimesq/base`, at `drivers/storage/sunxi-mmc/`, not in the archived standalone `redox-os/drivers` repository. Its CCU/PIO and PIO-only driver implementation is tracked in [danimesq/base#5](https://github.com/danimesq/base/issues/5). The kernel should expose only the generic FDT/MMIO/IRQ/memory facilities required by that daemon; base owns the daemon, Cargo workspace membership, initfs packaging and service ordering.

The Orange Pi PC H3 DTS declares both timer blocks. The ARM architected timer node uses compatible `arm,armv7-timer` and four PPIs; the existing Redox ARMv7 generic-timer code deliberately selects interrupt index 1, the non-secure physical timer (PPI 14). This is the first timer path to validate on H3. Separately, the SoC exposes an Allwinner PIT at `0x01c20c00`, compatible `allwinner,sun8i-a23-timer`, clocked from the 24 MHz oscillator and using SPI interrupts 18/19. The PIT is an additional H3 timer block, not evidence that the architected timer is absent or unusable.

The cross-repository prerequisites are tracked separately: [danimesq/base#3](https://github.com/danimesq/base/issues/3) defines the missing AArch32 userspace target/syscall/bootstrap; [danimesq/base#4](https://github.com/danimesq/base/issues/4) adds strong Init readiness semantics so the rootfs cannot race MMC startup; and [danimesq/base#5](https://github.com/danimesq/base/issues/5) implements H3 CCU/PIO providers plus the native PIO-only `sunxi-mmc` driver.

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


## 🌈 H3 kernel handoff: verified implementation contract

The production-loader handoff is now exercised end to end by [run 49189438262](https://github.com/danimesq/bootloader/actions/runs/49189438262). The acceptance script requires `ARMV7: H3 PRODUCTION LOADER ENTRY`, `ARMV7: H3 RAM-BACKED REDOXFS ATTACH OK`, `ARMV7: HANDOFF READY`, and the real kernel marker `ARMV7: KMAIN ENTERED`.

This proves the emulated H3 path through kernel entry with RedoxFS staged in RAM. It does not prove that the kernel or userspace can read/write the SD card after handoff.

### Why the existing production adapter cannot be reused

The current `src/os/armv7/` implementation is intentionally QEMU-virt-only:

- `serial.rs` unconditionally accesses PL011 at `0x09000000`. H3 UART0
  is the DesignWare APB UART at `0x01c28000`, with a register shift of 2.
- `OsArmv7::new` requires an FDT-discovered VirtIO-MMIO block device and
  `OsArmv7::filesystem` is hard-wired to `VirtioMmioBlock` /
  `RedoxFsVirtioDisk`. The H3 machine has no equivalent VirtIO block device.
- `armv7.rs::paging_create_inner` currently includes the PL011 and VirtIO
  mappings as platform assumptions. A native H3 adapter must supply its own
  initial MMIO mapping plan; it must not inherit the QEMU-virt addresses.
- The entry shim requires a physical FDT address in r2, with MMU and caches
  disabled. The existing successful H3 SD test only runs U-Boot commands; it
  has not demonstrated that U-Boot invokes this ELF with that register
  contract or that the runtime post-fixup FDT is preserved.

A direct jump from U-Boot to the kernel ELF is also invalid: the Redox
`kstart` contract requires the 96-byte `KernelArgs` object in the kernel
direct map, the high-half ELF mapping, valid LPAE tables, reserved memory
areas, and a bootstrap image. Linux-style kernel entry registers alone do
not satisfy that contract.

### Storage without starting the Redox MMC driver

The next loader milestone can continue using U-Boot's already-working MMC
implementation. This does **not** require implementing `sunxi-mmc` in Redox.

A viable staging design to prototype is:

1. U-Boot loads the H3-specific production-loader ELF and the final runtime
   FDT, and reads the raw RedoxFS partition into a reserved RAM buffer using
   its existing `mmc read` command.
2. A deliberately small H3 entry trampoline passes the FDT address and
   reserved RAM-disk descriptor through a documented, tested register/ABI
   contract. Do not assume `bootelf` supplies r2 correctly; verify its
   actual ARM implementation or use an explicit trampoline.
3. A read-only RAM-backed `redoxfs::Disk` implementation exposes the staged
   RedoxFS 0.8 image to the existing loader. This lets the common loader read
   the real kernel and initfs without a Redox SD/MMC driver.
4. The H3 `Os` adapter owns the H3 console and RAM-disk transport. Keep the
   QEMU-virt `OsArmv7` implementation and its PL011/VirtIO path unchanged.
5. The adapter reserves the staged disk, loader, runtime FDT, kernel image,
   stack, environment, memory-area array, initfs and LPAE table pool before
   creating the final memory map.

This is a loader-side staging mechanism, not the future native
`sunxi-mmc` userspace daemon. It preserves the intended ownership boundary:
U-Boot supplies boot media, the loader constructs the kernel handoff, and
`base` eventually owns the native Redox MMC daemon.

### H3 implementation gates

**Passed in QEMU CI:**
- [x] Verify U-Boot's `bootelf -p` entry convention and provide the H3-specific
      AArch32 entry shim and linker script.
- [x] Preserve the firmware-configured DesignWare UART0 clock, pinmux, divisor
      and line settings for the loader console.
- [x] Stage the complete 128 MiB RedoxFS image in RAM and attach it through a
      read-only RAM-backed `redoxfs::Disk`.
- [x] Keep the H3 memory/FDT handoff separate from QEMU-virt PL011/VirtIO and
      reserve the staged RedoxFS region against loader/kernel allocation.
- [x] Reach the real kernel and require `ARMV7: KMAIN ENTERED` in
      [run 49189438262](https://github.com/danimesq/bootloader/actions/runs/49189438262).
- [x] Preserve the passing QEMU-virt production workflow as a separate control.

**Still open after kernel entry:**
- [ ] Validate the complete H3 clock/reset/pinmux ownership model rather than
      relying on U-Boot's preserved state for UART or any future device.
- [ ] Implement the native Allwinner MMC0 PIO host driver and expose it through
      the Redox `driver-block` scheme.
- [ ] Start the H3 rootfs from the SD-backed RedoxFS partition only after the
      native MMC block scheme reports ready.
- [ ] Exercise persistent writes, error recovery and power-cycle durability.
- [ ] Validate the 512 MiB physical Orange Pi One profile and its actual board
      wiring. QEMU Orange Pi PC is not physical-board evidence.

The next storage gate belongs in `danimesq/base`, not in the H3 loader: the
loader's current RAM-backed RedoxFS adapter remains useful as the boot-handoff
test fixture, but it must not be mistaken for persistent SD storage.

## 🌈 H3 production-loader handoff

The H3 production-loader target is separate from the QEMU-virt loader:
`make TARGET=armv7a-none-eabi production-loader-h3` builds
`build/armv7-h3-production-loader.elf` with an H3-specific linker script and
entry shim. U-Boot's `bootelf -p` invokes the ELF entry using the documented
AArch32 `argc/argv` convention; the loader accepts three hexadecimal arguments:
the RAM-backed raw RedoxFS base, its byte length, and the post-fixup runtime-FDT
physical address.

The CI boot command reads the complete 128 MiB raw RedoxFS partition from LBA
139264 into RAM at `0x44000000`, loads `/redox/loader.elf` from FAT32, and
moves the U-Boot control FDT to writable RAM at `0x41000000` with a 1 MiB
buffer. The command then uses `bootelf -p -d <runtime-fdt> <loader-elf>
<ramdisk-base> <ramdisk-size> <runtime-fdt>`: `-d` prepares the FDT through
U-Boot's normal image setup path, while the final repeated FDT argument remains
in the application's `argv`. The latter is required because U-Boot consumes
the `-d` option before invoking the ELF entry. The loader opens RedoxFS through
a read-only RAM-backed `redoxfs::Disk`; it does not use the QEMU-virt VirtIO
transport on H3.

The H3 console uses DesignWare UART0 at `0x01c28000`, with the DTB's
32-bit register width and shift of 2. It deliberately preserves the clock,
pinmux, divisor and line configuration established by U-Boot instead of
reinitializing the UART with the QEMU PL011 settings.

### H3 peripheral MMIO mapping

The H3 LPAE handoff maps the SoC peripheral aperture at physical
`0x01c00000..0x01f04000` as writable, execute-never Device memory. This is
separate from the 512 MiB RAM direct map and from the UART's firmware-preserved
register configuration. It covers the main PIO (`0x01c20800`), GICv2
distributor/CPU interface (`0x01c81000`/`0x01c82000`), R_INTC
(`0x01f00c00`) and R_PIO (`0x01f02c00`).

This aperture is necessary because the loader replaces the translation table
before entering `kstart`. Mapping UART alone would leave the GIC and the
Allwinner interrupt controllers inaccessible after the transition. The
QEMU H3 EINT runtime gate now relies on these explicit Device mappings; the
ordinary QEMU-virt mapping plan remains unchanged.

The CI gate passed in [run 49189438262](https://github.com/danimesq/bootloader/actions/runs/49189438262). It requires the complete RedoxFS RAM load, H3 loader entry, RAM-backed filesystem attachment, final handoff and the real kernel marker `ARMV7: KMAIN ENTERED`. The RAM image is reserved from both the bootloader heap and the final kernel `KernelArgs.areas` map. This is verified QEMU kernel-entry evidence, not a native SD-backed rootfs or physical-board result.


Before `bootelf`, the QEMU H3 boot command explicitly runs
`dcache off; icache off` after the SD read has completed and sets
`autostart=yes`. This is intentional: U-Boot's `bootelf` command invokes
the application entry directly and does not call Linux's
`cleanup_before_linux()` path. On ARMv7, U-Boot's D-cache disable path flushes
the data cache and disables the MMU; the I-cache is then disabled as well.
The H3 loader therefore receives the physical-addressing, MMU/cache-disabled
entry state required by its startup and memory-discovery code.


## 🌈 H3 IRQ/timer follow-up and display ceiling (2026-12-20)

The H3 production handoff and real kernel entry are already verified. The
latest observed H3 QEMU run, [49452928268](https://github.com/danimesq/bootloader/actions/runs/49452928268),
reached `ARMV7: KMAIN ENTERED`, completed the userspace SVC/FMAP smoke, and
successfully attached the staged 128 MiB RedoxFS image.

That run also emitted two important diagnostics before kernel entry:

- `invalid FDT IRQ controller graph: interrupt parent is not an interrupt controller`;
- `failed to find the ARM timer interrupt parent`.

Therefore, H3 `KMAIN` is a real milestone, but GIC initialization and the
architected timer are **not yet accepted**. A successful boot job must not
silently turn those failures into a claim that interrupts or scheduler ticks
work. The next H3 kernel gate is to make the runtime FDT IRQ graph resolve to
the H3 GICv2 correctly, then require positive GIC and timer readiness evidence
and an actual timer interrupt/tick. The H3 QEMU workflow now pins the current
kernel main commit explicitly so the next run tests the latest merged FDT
implementation rather than an older kernel revision.

### Display compatibility requirement

The eventual physical Orange Pi One bring-up must never require a 1080p mode.
Cap the selected HDMI mode at **1280×720 (720p)**, and choose it only when the
monitor/HDMI-to-VGA adapter EDID advertises it as supported. Otherwise select
a lower supported mode (for example 1024×576, 800×600 or 640×480). Do not force
a mode the display did not advertise.

QEMU v8.2.2's `orangepi-pc` model does not emulate HDMI/GPU/display output,
so this requirement belongs to the physical-board display/firmware and future
Redox display-driver acceptance plan. Serial/QEMU boot tests remain independent
of video mode. No monitor should be needed to configure a lower resolution
during first boot.
