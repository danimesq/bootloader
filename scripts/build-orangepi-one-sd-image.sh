#!/usr/bin/env bash
# Build a Redox-oriented SD image for the physical Orange Pi One / Allwinner H3.
#
# Build U-Boot SPL separately with orangepi_one_defconfig and pass that
# board-specific u-boot-sunxi-with-spl.bin as argument five. This script
# packages the supplied payload; it does not build U-Boot.
#
# Layout:
#   raw sectors at 8 KiB: Allwinner BootROM-compatible U-Boot SPL bundle
#   MBR partition 1: FAT32 boot staging area with kernel ELF and initfs
#   MBR partition 2: raw RedoxFS filesystem image
#
# This script packages the supplied Orange Pi One U-Boot SPL bundle. It does
# not claim physical board boot success or validate the board's HDMI, USB,
# regulator, DRAM timing or runtime Device Tree wiring.

set -euo pipefail

usage() {
    echo "Usage: $0 KERNEL_ELF INITFS_IMAGE ROOTFS_DIR REDOXFS_AR U_BOOT_SUNXI_WITH_SPL H3_LOADER_ELF OUTPUT_IMAGE" >&2
    exit 2
}

[[ $# -eq 7 ]] || usage

KERNEL_ELF=$1
INITFS_IMAGE=$2
ROOTFS_DIR=$3
REDOXFS_AR=$4
UBOOT_SPL=$5
H3_LOADER_ELF=$6
OUTPUT_IMAGE=$7

for path in "$KERNEL_ELF" "$INITFS_IMAGE" "$UBOOT_SPL" "$H3_LOADER_ELF"; do
    [[ -s "$path" ]] || {
        echo "ERROR: required input is missing or empty: $path" >&2
        exit 1
    }
done

[[ -d "$ROOTFS_DIR" ]] || {
    echo "ERROR: root filesystem tree does not exist: $ROOTFS_DIR" >&2
    exit 1
}

# The Orange Pi One image must contain a usable CLI login environment and
# must not accidentally include a desktop-only package graph.
for path in usr/bin/ion usr/bin/kibi usr/bin/ls usr/bin/login; do
    [[ -x "$ROOTFS_DIR/$path" ]] || {
        echo "ERROR: CLI rootfs is missing required executable: $ROOTFS_DIR/$path" >&2
        exit 1
    }
done
for path in usr/bin/orbital usr/bin/orblogin usr/bin/launcher usr/lib/init.d/50_orbital.service; do
    [[ ! -e "$ROOTFS_DIR/$path" ]] || {
        echo "ERROR: desktop component found in CLI rootfs: $ROOTFS_DIR/$path" >&2
        exit 1
    }
done

[[ -x "$REDOXFS_AR" ]] || {
    echo "ERROR: RedoxFS archiver is not executable: $REDOXFS_AR" >&2
    exit 1
}

for command in sfdisk losetup mkfs.vfat mount umount dd truncate stat od; do
    command -v "$command" >/dev/null || {
        echo "ERROR: required command is unavailable: $command" >&2
        exit 1
    }
done

# GitHub-hosted runners execute as an unprivileged user; local root runs need
# no sudo wrapper.
SUDO=()
if [[ ${EUID} -ne 0 ]]; then
    command -v sudo >/dev/null || {
        echo "ERROR: sudo is required to create and mount loop partitions" >&2
        exit 1
    }
    SUDO=(sudo)
fi

OUTPUT_DIR=$(dirname "$OUTPUT_IMAGE")
mkdir -p "$OUTPUT_DIR"
OUTPUT_IMAGE=$(cd "$OUTPUT_DIR" && pwd)/$(basename "$OUTPUT_IMAGE")

WORK_DIR=$(mktemp -d)
LOOP_DEVICE=""
MOUNT_DIR=""

cleanup() {
    if [[ -n "$MOUNT_DIR" ]]; then
        "${SUDO[@]}" umount "$MOUNT_DIR" >/dev/null 2>&1 || true
    fi
    if [[ -n "$LOOP_DEVICE" ]]; then
        "${SUDO[@]}" losetup -d "$LOOP_DEVICE" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

ROOT_TREE="$WORK_DIR/root"
ROOTFS_IMAGE="$WORK_DIR/redoxfs-root.img"
mkdir -p "$ROOT_TREE"

# Preserve the complete userspace produced by the board-specific Minimal
# profile. This is the actual CLI rootfs, not just a kernel/InitFS container.
cp -a "$ROOTFS_DIR/." "$ROOT_TREE/"
mkdir -p "$ROOT_TREE/usr/lib/boot" "$ROOT_TREE/etc"

# Keep the exact kernel and InitFS supplied to the board image in RedoxFS.
# The H3 loader stages this RedoxFS partition in RAM and reads these artifacts.
install -m 0644 "$KERNEL_ELF" "$ROOT_TREE/usr/lib/boot/kernel"
install -m 0644 "$INITFS_IMAGE" "$ROOT_TREE/usr/lib/boot/initfs"
printf '%s\n' "orangepi-one" > "$ROOT_TREE/etc/hostname"
printf '%s\n' \
    "Redox Orange Pi One SD image" \
    "BootROM: U-Boot SPL bundle at byte offset 8192" \
    "Boot partition: FAT32, /redox/kernel.elf and /redox/initfs.img" \
    "Root partition: raw RedoxFS image" \
    "Status: SD/MMC transport smoke fixture; native Redox H3 handoff is a later gate" \
    > "$ROOT_TREE/etc/armv7-board-profile"

# The persistent partition is deliberately 128 MiB. Keep its size identical
# to the MBR partition so the image has no hidden truncation/resize step.
truncate -s 128M "$ROOTFS_IMAGE"
"$REDOXFS_AR" "$ROOTFS_IMAGE" "$ROOT_TREE"

# Keep the SD image size and partition offsets explicit for this board.
# The first 4 MiB remain unpartitioned for the sunxi BootROM/SPL area and
# future boot metadata; the Orange Pi One board uses the supplied One-specific SPL.
truncate -s 256M "$OUTPUT_IMAGE"
sfdisk "$OUTPUT_IMAGE" <<'SFDISK'
label: dos
unit: sectors

start=8192, size=131072, type=c, bootable
start=139264, size=262144, type=da
SFDISK

# Attach the MBR partitions so the FAT volume can be populated. Partition 1
# begins at 4 MiB; partition 2 begins at 68 MiB and is a raw RedoxFS image.
LOOP_DEVICE=$("${SUDO[@]}" losetup --find --show --partscan "$OUTPUT_IMAGE")
if command -v udevadm >/dev/null; then
    "${SUDO[@]}" udevadm settle --timeout=10 || true
fi
PART1="${LOOP_DEVICE}p1"
PART2="${LOOP_DEVICE}p2"

[[ -b "$PART1" && -b "$PART2" ]] || {
    echo "ERROR: loop partition devices were not created for $LOOP_DEVICE" >&2
    exit 1
}

"${SUDO[@]}" mkfs.vfat -F 32 -n REDOXBOOT "$PART1"
MOUNT_DIR="$WORK_DIR/boot"
mkdir -p "$MOUNT_DIR"
"${SUDO[@]}" mount "$PART1" "$MOUNT_DIR"
"${SUDO[@]}" mkdir -p "$MOUNT_DIR/redox"
"${SUDO[@]}" install -m 0644 "$KERNEL_ELF" "$MOUNT_DIR/redox/kernel.elf"
"${SUDO[@]}" install -m 0644 "$INITFS_IMAGE" "$MOUNT_DIR/redox/initfs.img"
"${SUDO[@]}" install -m 0644 "$H3_LOADER_ELF" "$MOUNT_DIR/redox/loader.elf"
"${SUDO[@]}" install -m 0644 "$ROOT_TREE/etc/armv7-board-profile" "$MOUNT_DIR/redox/README.txt"
sync
"${SUDO[@]}" umount "$MOUNT_DIR"
MOUNT_DIR=""

"${SUDO[@]}" dd if="$ROOTFS_IMAGE" of="$PART2" bs=4M conv=fsync status=none
sync
"${SUDO[@]}" losetup -d "$LOOP_DEVICE"
LOOP_DEVICE=""

# The Allwinner H3 BootROM looks for the SPL image at sector 16 (8 KiB).
# The FAT partition starts at 4 MiB, leaving ample room for the full bundle.
UBOOT_SIZE=$(stat -c '%s' "$UBOOT_SPL")
MAX_UBOOT_SIZE=$((4 * 1024 * 1024 - 8192))
if (( UBOOT_SIZE > MAX_UBOOT_SIZE )); then
    echo "ERROR: U-Boot SPL bundle ($UBOOT_SIZE bytes) overlaps the first partition" >&2
    exit 1
fi
dd if="$UBOOT_SPL" of="$OUTPUT_IMAGE" bs=1K seek=8 conv=notrunc status=none

IMAGE_SIZE=$(stat -c '%s' "$OUTPUT_IMAGE")
[[ "$IMAGE_SIZE" -eq $((256 * 1024 * 1024)) ]] || {
    echo "ERROR: SD image is not the expected 256 MiB power-of-two size" >&2
    exit 1
}

MBR_SIGNATURE=$(od -An -tx1 -j510 -N2 "$OUTPUT_IMAGE" | tr -d ' \n')
[[ "$MBR_SIGNATURE" == "55aa" ]] || {
    echo "ERROR: generated image has no valid MBR signature" >&2
    exit 1
}

echo "PASS: created Redox Orange Pi One SD image: $OUTPUT_IMAGE"
echo "  size:       256 MiB"
echo "  SPL:        byte offset 8192"
echo "  partition1: FAT32, start sector 8192, size 64 MiB"
echo "  partition2: RedoxFS, start sector 139264, size 128 MiB (MBR type 0xDA)"
echo "  H3 loader:   FAT32 /redox/loader.elf (U-Boot bootelf -p)"
