#!/usr/bin/env bash
set -euo pipefail

# End-to-end ARMv7 test:
# production bootloader -> RedoxFS -> real kernel -> userspace -> ProcScheme
# new-context -> address-space/stack setup -> worker start -> non-self ForceKill.
# Context B shares A's address space but has its own mapped stack and register state.

: "${KERNEL_ELF:?Set KERNEL_ELF to the linked ARMv7 kernel.elf}"
: "${BOOTLOADER_ELF:?Set BOOTLOADER_ELF to the production ARMv7 loader ELF}"
: "${QEMU:=qemu-system-arm}"
: "${INITFS_ARCHIVER:=redox-initfs-ar}"
: "${ARM_AS:=arm-none-eabi-as}"
: "${ARM_LD:=arm-none-eabi-ld}"
# Allow the complete kernel's initial LPAE remap and startup path to run
# under QEMU, including the first real KMAIN handoff.
: "${QEMU_TIMEOUT:=60s}"
: "${QEMU_LOG:=$PWD/build/armv7-kernel-qemu.log}"
: "${QEMU_TRACE_LOG:=${QEMU_LOG%.log}-trace.log}"

for command in "$QEMU" redoxfs-ar "$INITFS_ARCHIVER" "$ARM_AS" "$ARM_LD" readelf timeout; do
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
initfs_source="$work_dir/initfs-source"
mkdir -p "$root/usr/lib/boot" "$initfs_source"
cp "$KERNEL_ELF" "$root/usr/lib/boot/kernel"

# Build a tiny static ARM ELF that exercises two real userspace contexts and
# the complete ProcScheme handle lifecycle, including non-self ForceKill.
"$ARM_AS" -march=armv7-a -o "$work_dir/userspace-smoke.o" \
    tests/armv7-userspace-smoke.S
"$ARM_LD" -T tests/armv7-userspace-smoke.ld \
    -o "$work_dir/userspace-smoke.elf" "$work_dir/userspace-smoke.o"
readelf -h "$work_dir/userspace-smoke.elf" | grep -Eq 'Class:[[:space:]]+ELF32'
readelf -h "$work_dir/userspace-smoke.elf" | grep -Eq 'Machine:[[:space:]]+ARM'
entry="$(readelf -h "$work_dir/userspace-smoke.elf" | awk '/Entry point address:/ { print $4 }')"
test -n "$entry"
test "$entry" != "0x0"

# Use the pinned official initfs archiver. The kernel maps the initfs at 0x1000;
# the bootstrap ELF starts at offset 0x1000, so its linked entry is file-relative.
"$INITFS_ARCHIVER" "$initfs_source" "$work_dir/userspace-smoke.elf" \
    --output "$work_dir/initfs.img"
head -c 8 "$work_dir/initfs.img" | cmp - <(printf 'RedoxFtw')
test -s "$work_dir/initfs.img"
cp "$work_dir/initfs.img" "$root/usr/lib/boot/initfs"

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
    "ARMV7: PAGE TABLE ACTIVE"
    "ARMV7: KMAIN ENTERED"
    "ARMV7: USERMODE BOOTSTRAP ENTERED"
    "ARMV7: BOOTSTRAP PROCESS RUNNABLE"
    "ARMV7: KMAIN ENTERING SCHEDULER"
    "ARMV7: USERSPACE ENTRY SVC WRITE PASSED"
    "ARMV7: USERSPACE SVC FMAP STACK PASSED"
    "ARMV7: USERSPACE FMAP STACK ACCESS PASSED"
    "ARMV7: USERSPACE PROC OPEN PASSED"
    "ARMV7: USERSPACE PROC CONTEXT B STARTED"
    "ARMV7: USERSPACE PROC CONTEXT B COUNTER ADVANCED"
    "ARMV7: USERSPACE PROC CONTEXT B FORCEKILL REQUESTED"
    "ARMV7: USERSPACE PROC CONTEXT B COUNTER FROZEN"
    "ARMV7: USERSPACE PROC HANDLES CLOSED"
    "ARMV7: CONTEXT ADDRESS SPACE OBSERVER ARMED id=3 present=true"
    "ARMV7: CONTEXT ADDRESS SPACE REF RELEASED id=3"
    "ARMV7: CONTEXT FIELDS RELEASED id=3"
    "ARMV7: USERSPACE CONTEXT STATUS DEAD"
    "ARMV7: USERSPACE CONTEXT REMOVED FROM SCHEDULER REGISTRY"
    "ARMV7: SCHEDULER SWITCHED AWAY FROM DEAD USER CONTEXT"
)

failure_markers=(
    "ARMV7: USERSPACE DEBUG OPEN FAILED"
    "ARMV7: USERSPACE SVC WRITE FAILED"
    "ARMV7: USERSPACE SVC FMAP FAILED"
    "ARMV7: USERSPACE FMAP STACK ACCESS FAILED"
    "ARMV7: USERSPACE PROC SCHEME MISSING"
    "ARMV7: USERSPACE PROC OPEN FAILED"
    "ARMV7: USERSPACE PROC CONTEXT CONFIG FAILED"
    "ARMV7: USERSPACE PROC CONTEXT START FAILED"
    "ARMV7: USERSPACE PROC WORKER DID NOT ADVANCE"
    "ARMV7: USERSPACE PROC FORCEKILL FAILED"
    "ARMV7: USERSPACE PROC HANDLE CLOSE FAILED"
    "KERNEL PANIC"
    "Unhandled ARMv7 data abort"
)

for marker in "${required_markers[@]}"; do
    if ! grep -Fq "$marker" "$QEMU_LOG"; then
        echo "ERROR: full-kernel QEMU boot did not emit required marker: $marker" >&2
        exit 1
    fi
done

for marker in "${failure_markers[@]}"; do
    if grep -Fq "$marker" "$QEMU_LOG"; then
        echo "ERROR: full-kernel QEMU userspace smoke reported failure: $marker" >&2
        exit 1
    fi
done

# Presence alone is insufficient: prove the lifecycle happened in causal order.
ordered_markers=(
    "ARMV7: USERSPACE PROC OPEN PASSED"
    "ARMV7: USERSPACE PROC CONTEXT B STARTED"
    "ARMV7: USERSPACE PROC CONTEXT B COUNTER ADVANCED"
    "ARMV7: USERSPACE PROC CONTEXT B FORCEKILL REQUESTED"
    "ARMV7: USERSPACE CONTEXT STATUS DEAD"
    "ARMV7: USERSPACE CONTEXT REMOVED FROM SCHEDULER REGISTRY"
    "ARMV7: SCHEDULER SWITCHED AWAY FROM DEAD USER CONTEXT"
    "ARMV7: USERSPACE PROC CONTEXT B COUNTER FROZEN"
    # Closing the last handle for B destroys its Context immediately.
    # B shares A's address space, so the observer must report the two remaining
    # owners rather than claim that the shared address space itself was freed.
    "ARMV7: FRAME PAGES RETURNED TO ALLOCATOR"
    "ARMV7: CONTEXT ADDRESS SPACE REF RELEASED id=3 remaining_strong_refs=2"
    "ARMV7: CONTEXT FIELDS RELEASED id=3"
    "ARMV7: USERSPACE PROC HANDLES CLOSED"
)
previous_line=0
for marker in "${ordered_markers[@]}"; do
    line="$(awk -v marker="$marker" -v previous_line="$previous_line" \
        'NR > previous_line && index($0, marker) { print NR; exit }' "$QEMU_LOG")"
    if [[ -z "$line" || "$line" -le "$previous_line" ]]; then
        echo "ERROR: ForceKill lifecycle marker is missing or out of order: $marker" >&2
        exit 1
    fi
    previous_line="$line"
done

echo "PASS: production ARMv7 handoff created and started a second userspace context through ProcScheme, observed its shared counter advance, requested non-self ForceKill, proved the counter frozen while the requester continued, observed B\047s Context destruction and release of its address-space Arc while A retained the shared address space, closed all fixture handles, and observed physical pages returned to the buddy allocator."
