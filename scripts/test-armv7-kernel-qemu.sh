#!/usr/bin/env bash
set -euo pipefail

# End-to-end ARMv7 test: production bootloader -> RedoxFS -> real kernel ELF -> kmain.
# The initfs is a minimal magic-valid fixture because this milestone ends at kmain;
# first userspace execution is a separate acceptance boundary.

: "${KERNEL_ELF:?Set KERNEL_ELF to the linked ARMv7 kernel.elf}"
: "${BOOTLOADER_ELF:?Set BOOTLOADER_ELF to the production ARMv7 loader ELF}"
: "${QEMU:=qemu-system-arm}"
# Allow the complete kernel's initial LPAE remap and startup path to run
# under QEMU, including the first real KMAIN handoff.
: "${QEMU_TIMEOUT:=60s}"
: "${QEMU_LOG:=$PWD/build/armv7-kernel-qemu.log}"
: "${QEMU_TRACE_LOG:=${QEMU_LOG%.log}-trace.log}"

for command in "$QEMU" redoxfs-ar timeout; do
    command -v "$command" >/dev/null 2>&1 || {
        echo "ERROR: required command not found: $command" >&2
        exit 1
    }
done

test -s "$KERNEL_ELF"
test -s "$BOOTLOADER_ELF"
mkdir -p "$(dirname "$QEMU_LOG")" "$(dirname "$QEMU_TRACE_LOG")"

work_dir="$(mktemp -d)"
cleanup() {
    rm -rf "$work_dir"
}
trap cleanup EXIT

root="$work_dir/root"
disk="$work_dir/redoxfs.img"
mkdir -p "$root/usr/lib/boot"
cp "$KERNEL_ELF" "$root/usr/lib/boot/kernel"

# The real kernel validates the initfs magic before creating its bootstrap frame.
# This tiny fixture is sufficient to reach kmain; it is not a userspace test image.
printf 'RedoxFtw' > "$root/usr/lib/boot/initfs"

# redoxfs-ar creates a RedoxFS filesystem and archives the supplied directory.
truncate -s 64M "$disk"
redoxfs-ar "$disk" "$root"

# The production driver negotiates VirtIO-MMIO v2 / VERSION_1. QEMU's
# virtio-mmio transport defaults to legacy mode unless explicitly disabled.
status=0
timeout --kill-after=5s "$QEMU_TIMEOUT" "$QEMU" \
    -d int -D "$QEMU_TRACE_LOG" \
    -machine virt,secure=off,virtualization=off,highmem=off \
    -global virtio-mmio.force-legacy=false \
    -cpu cortex-a7 \
    -smp 1 -m 128M \
    -display none -monitor none -serial stdio \
    -no-reboot -no-shutdown \
    -drive if=none,format=raw,file="$disk",id=redoxfs \
    -device virtio-blk-device,drive=redoxfs \
    -device loader,file="$BOOTLOADER_ELF",cpu-num=0 \
    >"$QEMU_LOG" 2>&1 || status=$?

cat "$QEMU_LOG"
if [[ -s "$QEMU_TRACE_LOG" ]]; then
    echo "===== QEMU exception trace (last 160 lines) ====="
    tail -n 160 "$QEMU_TRACE_LOG"
fi

# QEMU is expected to remain running after the kernel enters its scheduler.
# A timeout is therefore normal; other non-zero exits indicate emulator failure.
if [[ "$status" -ne 0 && "$status" -ne 124 ]]; then
    echo "ERROR: QEMU exited unexpectedly with status $status" >&2
    exit "$status"
fi

required_markers=(
    "ARMV7: PRODUCTION LOADER ENTRY"
    "ARMV7: HANDOFF READY"
    "ARMV7: KERNEL_ARGS PHYSICAL="
    "ARMV7: EARLY UART READY"
    "ARMV7: PAGE TABLE ENTRIES BUILT"
    "ARMV7: PAGE TABLE LIVE MAPS VERIFIED"
    "ARMV7: PAGE TABLE APPLY BEGIN"
    "RMM:SET-TTBR-BEGIN"
    "RMM:TTBR-WRITTEN"
    "TLBI:BEGIN"
    "TLBI:DSB-ISHST-DONE"
    "TLBI:MCR-DONE"
    "TLBI:DSB-ISH-DONE"
    "TLBI:ISB-DONE"
    "RMM:TLBI-COMPLETE"
    "ARMV7: PAGE TABLE ACTIVE"
    "ARMV7: KMAIN ENTERED"
)

for marker in "${required_markers[@]}"; do
    if ! grep -Fq "$marker" "$QEMU_LOG"; then
        echo "ERROR: full-kernel QEMU boot did not emit required marker: $marker" >&2
        exit 1
    fi
done

echo "PASS: the production ARMv7 bootloader handed off to the real kernel and observed ARMV7: KMAIN ENTERED."
