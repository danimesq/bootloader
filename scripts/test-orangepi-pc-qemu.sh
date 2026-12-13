#!/usr/bin/env bash
# Boot the real Allwinner H3 BootROM -> U-Boot SPL -> U-Boot chain in QEMU
# and require successful reads of Redox kernel/initfs files plus the RedoxFS
# partition from the generated SD card image.

set -euo pipefail

usage() {
    echo "Usage: $0 SD_IMAGE QEMU_LOG" >&2
    exit 2
}
[[ $# -eq 2 ]] || usage

SD_IMAGE=$1
QEMU_LOG=$2
QEMU=\${QEMU:-qemu-system-arm}
QEMU_TIMEOUT=\${QEMU_TIMEOUT:-90s}

[[ -s "$SD_IMAGE" ]] || {
    echo "ERROR: SD image is missing or empty: $SD_IMAGE" >&2
    exit 1
}
command -v "$QEMU" >/dev/null || {
    echo "ERROR: QEMU system ARM emulator is unavailable: $QEMU" >&2
    exit 1
}

mkdir -p "$(dirname "$QEMU_LOG")"
status=0

timeout --kill-after=5s "$QEMU_TIMEOUT" "$QEMU" \
    -machine orangepi-pc \
    -m 1G \
    -nographic \
    -monitor none \
    -no-reboot \
    -no-shutdown \
    -global allwinner-rtc.base-year=2000 \
    -sd "$SD_IMAGE" \
    >"$QEMU_LOG" 2>&1 || status=$?

cat "$QEMU_LOG"

# QEMU intentionally remains alive after U-Boot completes the SD/MMC reads.
# Timeout (124) is therefore expected; any other non-zero result is not.
if [[ "$status" -ne 0 && "$status" -ne 124 ]]; then
    echo "ERROR: QEMU exited unexpectedly with status $status" >&2
    exit "$status"
fi

required_markers=(
    "U-Boot 2026.10"
    "ORANGEPI_PC_REDOX_KERNEL_LOADED"
    "ORANGEPI_PC_REDOXFS_PARTITION_READ_OK"
)

for marker in "\${required_markers[@]}"; do
    if ! grep -Fq "$marker" "$QEMU_LOG"; then
        echo "ERROR: Orange Pi PC QEMU test did not emit required marker: $marker" >&2
        exit 1
    fi
done

if grep -Fq "ORANGEPI_PC_REDOX_KERNEL_LOAD_FAILED" "$QEMU_LOG" \
    || grep -Fq "ORANGEPI_PC_REDOX_INITFS_LOAD_FAILED" "$QEMU_LOG" \
    || grep -Fq "ORANGEPI_PC_REDOXFS_PARTITION_READ_FAILED" "$QEMU_LOG"; then
    echo "ERROR: a Redox SD/MMC read failed" >&2
    exit 1
fi

echo "PASS: Allwinner H3 BootROM loaded U-Boot from SD; U-Boot read the Redox kernel, initfs and RedoxFS partition."
