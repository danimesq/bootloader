#!/usr/bin/env bash
# Boot the real Allwinner H3 BootROM -> U-Boot SPL -> U-Boot chain in QEMU
# and require the H3 production loader to consume a RAM-backed RedoxFS image
# and transfer control into the real ARMv7 kernel.

set -euo pipefail

usage() {
    echo "Usage: $0 SD_IMAGE QEMU_LOG" >&2
    exit 2
}
[[ $# -eq 2 ]] || usage

SD_IMAGE=$1
QEMU_LOG=$2
QEMU=${QEMU:-qemu-system-arm}
QEMU_TIMEOUT=${QEMU_TIMEOUT:-90s}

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
    "ORANGEPI_PC_REDOXFS_RAM_LOAD_OK"
    "ORANGEPI_PC_RUNTIME_FDT_COPY_OK"
    "Data (writethrough) Cache is ON"
    "Data (writethrough) Cache is OFF"
    "Instruction Cache is OFF"
    "ORANGEPI_PC_BOOTELF_CALL"
    "H3ASM"
    "ARMV7: H3 PRODUCTION LOADER ENTRY"
    "ARMV7: H3 RAM-BACKED REDOXFS ATTACH OK"
    "ARMV7: HANDOFF READY"
    "ARMV7: ROOT INTERRUPT PARENT RESOLVED"
    "GICv2 initialized:"
    "ARMV7: ARCHITECTED TIMER PPI14 READY"
    "ARMV7: KMAIN ENTERED"
)

for marker in "${required_markers[@]}"; do
    if ! grep -Fq "$marker" "$QEMU_LOG"; then
        echo "ERROR: Orange Pi PC QEMU test did not emit required marker: $marker" >&2
        exit 1
    fi
done

if grep -Fq "ORANGEPI_PC_H3_LOADER_LOAD_FAILED" "$QEMU_LOG" \
    || grep -Fq "ORANGEPI_PC_REDOXFS_RAM_LOAD_FAILED" "$QEMU_LOG" \
    || grep -Fq "ORANGEPI_PC_RUNTIME_FDT_COPY_FAILED" "$QEMU_LOG" \
    || grep -Fq "ARMV7: H3 BOOT SETUP FAILED" "$QEMU_LOG" \
    || grep -Fq "ARMV7: H3 BOOT ARGUMENT ERROR" "$QEMU_LOG" \
    || grep -Fq "FDT IRQ parent unresolved:" "$QEMU_LOG" \
    || grep -Fq "FDT IRQ controller initialization was rejected:" "$QEMU_LOG" \
    || grep -Fq "ARMV7 root interrupt-parent does not name a registered controller" "$QEMU_LOG" \
    || grep -Fq "ARM architected timer has no non-secure physical interrupt" "$QEMU_LOG" \
    || grep -Fq "failed to find the ARM timer interrupt parent" "$QEMU_LOG"; then
    echo "ERROR: the H3 production-loader boot chain failed" >&2
    exit 1
fi

echo "PASS: Allwinner H3 BootROM/U-Boot loaded the H3 production loader and RAM-backed RedoxFS, then reached the real kernel kmain."
