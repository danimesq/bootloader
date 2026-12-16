#!/usr/bin/env bash
set -euo pipefail

# End-to-end ARMv7 lifecycle test:
# production bootloader -> RedoxFS -> real kernel -> userspace -> ProcScheme.
# Three B contexts share A's address space and are reclaimed independently;
# A then self-terminates to prove final address-space and page reclamation.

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
    "ARMV7: USERSPACE CONTEXT CREATE AFTER INIT FAILPOINT PASSED"
    "ARMV7: USERSPACE CONTEXT CREATE AFTER ADDRSPACE FAILPOINT PASSED"
    "ARMV7: USERSPACE CONTEXT CREATE AFTER REGISTRY FAILPOINT PASSED"
    "ARMV7: USERSPACE CONTEXT HANDLE PUBLISH FAILPOINT PASSED"
    "ARMV7: USERSPACE PROC CREATE HANDLE ROLLBACK PASSED"
    "ARMV7: USERSPACE PROC ADDRSPACE CLONE FAILURE PASSED"
    "ARMV7: USERSPACE PROC ADDRSPACE INVALID SOURCE PASSED"
    "ARMV7: USERSPACE PROC CONFIG FAILURE CLEANUP PASSED"
    "ARMV7: CONTEXT SPAWN FAILPOINT CLEAN stage=1"
    "ARMV7: CONTEXT SPAWN FAILPOINT CLEAN stage=2"
    "ARMV7: CONTEXT SPAWN FAILPOINT CLEAN stage=3"
    "ARMV7: PROC CREATE FAILPOINT HANDLE TABLE CLEAN stage=1"
    "ARMV7: PROC CREATE FAILPOINT HANDLE TABLE CLEAN stage=2"
    "ARMV7: PROC CREATE FAILPOINT HANDLE TABLE CLEAN stage=3"
    "ARMV7: PROC CONTEXT HANDLE PUBLISH FAILPOINT CLEAN"
    "ARMV7: PROC ADDRSPACE CONFIG FAILPOINT CLEAN"
    "ARMV7: PROC ADDRSPACE CONFIG INVALID SOURCE REJECTED"
    "ARMV7: UNSCHEDULED CONTEXT REMOVED"
    "ARMV7: USERSPACE PROC OPEN PASSED"
    "ARMV7: USERSPACE PROC CONTEXT B STARTED"
    "ARMV7: USERSPACE PROC CONTEXT B COUNTER ADVANCED"
    "ARMV7: USERSPACE PROC CONTEXT B FORCEKILL REQUESTED"
    "ARMV7: USERSPACE PROC CONTEXT B COUNTER FROZEN"
    "ARMV7: USERSPACE PROC CONTEXT B HANDLES CLOSED"
    "ARMV7: USERSPACE PROC CONTEXT A HANDLES CLOSED"
    "ARMV7: USERSPACE PROC CONTEXT A FORCEKILL REQUESTED"
    "ARMV7: ADDRESS SPACE FINAL OWNER RELEASED; GRANTS CLEANED"
    "ARMV7: ADDRESS SPACE PAGE TABLE RETURNED TO ALLOCATOR"
    "ARMV7: CONTEXT ADDRESS SPACE REF RELEASED id=2 remaining_strong_refs=0 FINAL"
    "ARMV7: CONTEXT FIELDS RELEASED id=2"
    "ARMV7: CONTEXT RECLAIM SNAPSHOT BEFORE id=2"
    "ARMV7: CONTEXT RECLAIM SNAPSHOT AFTER id=2"
)

failure_markers=(
    "ARMV7: USERSPACE DEBUG OPEN FAILED"
    "ARMV7: USERSPACE SVC WRITE FAILED"
    "ARMV7: USERSPACE SVC FMAP FAILED"
    "ARMV7: USERSPACE FMAP STACK ACCESS FAILED"
    "ARMV7: USERSPACE PROC SCHEME MISSING"
    "ARMV7: USERSPACE PROC OPEN FAILED"
    "ARMV7: USERSPACE PROC CREATE FAILPOINT RETURNED WRONG RESULT"
    "ARMV7: USERSPACE PROC CREATE HANDLE ROLLBACK FAILED"
    "ARMV7: USERSPACE PROC ADDRSPACE CLONE FAILPOINT RETURNED WRONG RESULT"
    "ARMV7: USERSPACE PROC ADDRSPACE INVALID SOURCE RETURNED WRONG RESULT"
    "ARMV7: USERSPACE PROC CONTEXT CONFIG FAILED"
    "ARMV7: USERSPACE PROC CONTEXT START FAILED"
    "ARMV7: USERSPACE PROC WORKER DID NOT ADVANCE"
    "ARMV7: USERSPACE PROC FORCEKILL FAILED"
    "ARMV7: USERSPACE PROC HANDLE CLOSE FAILED"
    "ARMV7: USERSPACE PROC CONTEXT A FORCEKILL RETURNED"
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

count_at_least() {
    local marker="$1"
    local expected="$2"
    local actual
    actual="$(grep -Fc "$marker" "$QEMU_LOG" || true)"
    if [[ "$actual" -lt "$expected" ]]; then
        echo "ERROR: expected at least $expected occurrences of '$marker', found $actual" >&2
        exit 1
    fi
}

snapshot_value() {
    local context_id="$1"
    local phase="$2"
    local field="$3"
    local line value
    line="$(grep -F "ARMV7: CONTEXT RECLAIM SNAPSHOT $phase id=$context_id " "$QEMU_LOG" | tail -n 1 || true)"
    value="$(sed -n "s/.*$field=\\([0-9][0-9]*\\).*/\\1/p" <<<"$line")"
    if [[ -z "$value" ]]; then
        echo "ERROR: missing $field in $phase allocator snapshot for context $context_id" >&2
        exit 1
    fi
    printf '%s' "$value"
}

assert_reclaimed_pages() {
    local context_id="$1"
    local before_free after_free before_used after_used
    before_free="$(snapshot_value "$context_id" BEFORE free_frames)"
    after_free="$(snapshot_value "$context_id" AFTER free_frames)"
    before_used="$(snapshot_value "$context_id" BEFORE used_frames)"
    after_used="$(snapshot_value "$context_id" AFTER used_frames)"
    if [[ "$after_free" -le "$before_free" || "$after_used" -ge "$before_used" ]]; then
        echo "ERROR: allocator did not reclaim pages for context $context_id: free $before_free->$after_free, used $before_used->$after_used" >&2
        exit 1
    fi
    echo "Allocator reclamation verified for context $context_id: free_frames $before_free->$after_free; used_frames $before_used->$after_used"
}

require_next() {
    local marker="$1"
    local line
    line="$(awk -v marker="$marker" -v previous_line="$previous_line" \
        'NR > previous_line && index($0, marker) { print NR; exit }' "$QEMU_LOG")"
    if [[ -z "$line" || "$line" -le "$previous_line" ]]; then
        echo "ERROR: lifecycle marker missing or out of order after line $previous_line: $marker" >&2
        exit 1
    fi
    previous_line="$line"
}

# Three independent create -> start -> non-self kill -> close cycles. The
# address-space observer must see A (plus fd 4) still owning the shared space.
previous_line=0
for context_id in 9 10 11; do
    require_next "ARMV7: USERSPACE PROC CONTEXT B STARTED"
    require_next "ARMV7: USERSPACE PROC CONTEXT B COUNTER ADVANCED"
    require_next "ARMV7: USERSPACE PROC CONTEXT B FORCEKILL REQUESTED"
    require_next "ARMV7: CONTEXT RECLAIM SNAPSHOT BEFORE id=$context_id"
    require_next "ARMV7: USERSPACE CONTEXT STATUS DEAD id=$context_id"
    require_next "ARMV7: USERSPACE CONTEXT REMOVED FROM SCHEDULER REGISTRY id=$context_id"
    require_next "ARMV7: SCHEDULER SWITCHED AWAY FROM DEAD USER CONTEXT id=$context_id"
    require_next "ARMV7: USERSPACE PROC CONTEXT B COUNTER FROZEN"
    require_next "ARMV7: FRAME PAGES RETURNED TO ALLOCATOR"
    require_next "ARMV7: CONTEXT ADDRESS SPACE REF RELEASED id=$context_id remaining_strong_refs=3"
    require_next "ARMV7: CONTEXT FIELDS RELEASED id=$context_id"
    require_next "ARMV7: CONTEXT RECLAIM SNAPSHOT AFTER id=$context_id"
    require_next "ARMV7: USERSPACE PROC CONTEXT B HANDLES CLOSED"
    count_at_least "ARMV7: CONTEXT ADDRESS SPACE OBSERVER ARMED id=$context_id present=true" 1
    assert_reclaimed_pages "$context_id"
done

# A is the final owner. Its self-ForceKill must close the active unpositioned
# status handle, clean the shared address space and finally destroy its Context.
require_next "ARMV7: USERSPACE PROC CONTEXT A HANDLES CLOSED"
require_next "ARMV7: USERSPACE PROC CONTEXT A FORCEKILL REQUESTED"
require_next "ARMV7: CONTEXT RECLAIM SNAPSHOT BEFORE id=2"
require_next "ARMV7: ADDRESS SPACE FINAL OWNER RELEASED; GRANTS CLEANED"
require_next "ARMV7: FRAME PAGES RETURNED TO ALLOCATOR"
require_next "ARMV7: ADDRESS SPACE PAGE TABLE RETURNED TO ALLOCATOR"
require_next "ARMV7: USERSPACE CONTEXT STATUS DEAD id=2"
require_next "ARMV7: USERSPACE CONTEXT REMOVED FROM SCHEDULER REGISTRY id=2"
require_next "ARMV7: SCHEDULER SWITCHED AWAY FROM DEAD USER CONTEXT id=2"
require_next "ARMV7: CONTEXT ADDRESS SPACE REF RELEASED id=2 remaining_strong_refs=0 FINAL"
require_next "ARMV7: CONTEXT FIELDS RELEASED id=2"
require_next "ARMV7: CONTEXT RECLAIM SNAPSHOT AFTER id=2"
assert_reclaimed_pages 2

count_at_least "ARMV7: USERSPACE PROC CONTEXT B STARTED" 3
count_at_least "ARMV7: USERSPACE PROC CONTEXT B COUNTER FROZEN" 3
count_at_least "ARMV7: USERSPACE PROC CONTEXT B HANDLES CLOSED" 3

echo "PASS: three B create/start/kill/close cycles reclaimed their Context resources without destroying A's shared address space; A then self-ForceKilled, released the final address-space owner, destroyed its Context, returned the page table and user pages, and passed before/after physical allocator accounting."
