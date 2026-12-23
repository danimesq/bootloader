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
: "${ARM_CC:=arm-none-eabi-gcc}"
: "${ARM_OBJDUMP:=arm-none-eabi-objdump}"
: "${ARM_NM:=arm-none-eabi-nm}"
: "${CRT0_LIB:?Set CRT0_LIB to the production AArch32 Redox CRT0 archive}"
: "${RELIBC_LIB:?Set RELIBC_LIB to the production AArch32 Redox Relibc archive}"
# Allow the complete kernel's initial LPAE remap and startup path to run
# under QEMU, including the first real KMAIN handoff.
: "${QEMU_TIMEOUT:=60s}"
: "${QEMU_LOG:=$PWD/build/armv7-kernel-qemu.log}"
: "${QEMU_TRACE_LOG:=${QEMU_LOG%.log}-trace.log}"
: "${QEMU_TEST_MODE:=positive}"

qemu_dtb_args=()
if [[ "$QEMU_TEST_MODE" == "negative-gic-reg" ]]; then
    : "${QEMU_DTB:?Set QEMU_DTB to the malformed GIC device tree}"
    test -s "$QEMU_DTB"
    qemu_dtb_args=(-dtb "$QEMU_DTB")
elif [[ "$QEMU_TEST_MODE" != "positive" ]]; then
    echo "ERROR: unsupported QEMU_TEST_MODE: $QEMU_TEST_MODE" >&2
    exit 1
fi

for command in "$QEMU" redoxfs-ar "$INITFS_ARCHIVER" "$ARM_AS" "$ARM_CC" "$ARM_OBJDUMP" "$ARM_NM" readelf timeout; do
    command -v "$command" >/dev/null 2>&1 || {
        echo "ERROR: required command not found: $command" >&2
        exit 1
    }
done

test -s "$KERNEL_ELF"
test -s "$BOOTLOADER_ELF"
test -s "$CRT0_LIB"
test -s "$RELIBC_LIB"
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
"$ARM_AS" -march=armv7-a -mfloat-abi=soft -o "$work_dir/userspace-smoke.o" \
    tests/armv7-userspace-smoke.S
"$ARM_CC" \
    -c \
    -std=gnu11 \
    -O2 \
    -march=armv7-a \
    -marm \
    -mfloat-abi=soft \
    -ffreestanding \
    -fno-builtin \
    -fno-stack-protector \
    -fno-pic \
    -fno-pie \
    -ffunction-sections \
    -fdata-sections \
    -o "$work_dir/relibc-tls-smoke.o" \
    tests/armv7-relibc-tls-smoke.c
"$ARM_CC" \
    -nostdlib \
    -static \
    -march=armv7-a \
    -marm \
    -mfloat-abi=soft \
    -Wl,-T,tests/armv7-userspace-smoke.ld \
    -Wl,-e,armv7_smoke_parent_entry \
    -Wl,-u,_start \
    -Wl,--gc-sections \
    -Wl,-z,max-page-size=0x1000 \
    -Wl,--start-group \
    "$work_dir/userspace-smoke.o" \
    "$work_dir/relibc-tls-smoke.o" \
    "$CRT0_LIB" \
    "$RELIBC_LIB" \
    -Wl,--end-group \
    -lgcc \
    -o "$work_dir/userspace-smoke.elf"

# Preserve the exact guest image and disassembly so timeout PCs can be mapped
# to the AArch32 fixture without rebuilding a different binary.
diagnostics_dir="$PWD/build/armv7-userspace-diagnostics"
mkdir -p "$diagnostics_dir"
cp "$work_dir/userspace-smoke.elf" "$diagnostics_dir/userspace-smoke.elf"
"$ARM_OBJDUMP" -d -M reg-names-std "$work_dir/userspace-smoke.elf" > "$diagnostics_dir/userspace-smoke.disasm"
"$ARM_NM" -n "$work_dir/userspace-smoke.elf" > "$diagnostics_dir/userspace-smoke.symbols"
"$ARM_OBJDUMP" -d -M reg-names-std --start-address=0x8820 --stop-address=0x8870 \
    "$work_dir/userspace-smoke.elf" > "$diagnostics_dir/pc-0x884c.disasm"

readelf -h "$work_dir/userspace-smoke.elf" | grep -Eq 'Class:[[:space:]]+ELF32'
readelf -h "$work_dir/userspace-smoke.elf" | grep -Eq 'Machine:[[:space:]]+ARM'
readelf -A "$work_dir/userspace-smoke.elf" > "$work_dir/userspace-smoke.attributes"
readelf -l "$work_dir/userspace-smoke.elf" | grep -q "TLS"
if grep -Fq "Tag_ABI_VFP_args: VFP registers" "$work_dir/userspace-smoke.attributes"; then
    echo "ERROR: the initial AArch32 CRT0 smoke must use the base EABI argument convention" >&2
    exit 1
fi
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
    "${qemu_dtb_args[@]}" \
    >"$QEMU_LOG" 2>&1 || status=$?

cat "$QEMU_LOG"
if [[ -s "$QEMU_TRACE_LOG" ]]; then
    echo "===== QEMU exception trace (last 160 lines) ====="
    tail -n 160 "$QEMU_TRACE_LOG"
fi

# The valid-DTB test runs into the scheduler. The malformed-DTB test
# must reach a controlled rejection and remain alive until timeout; an early
# emulator exit is not accepted as evidence of a no-panic kernel response.
if [[ "$QEMU_TEST_MODE" == "negative-gic-reg" ]]; then
    case "$status" in
        124|137) ;;
        *)
            echo "ERROR: malformed-DTB QEMU did not remain alive until timeout (status $status)" >&2
            exit 1
            ;;
    esac
else
    if [[ "$status" -ne 0 && "$status" -ne 124 ]]; then
        echo "ERROR: QEMU exited unexpectedly with status $status" >&2
        exit "$status"
    fi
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
    "ARMV7: PRODUCTION RELIBC TLS DTV PASSED"
    "ARMV7: RELIBC CRT0 CHILD REAPED"
    "ARMV7: USERSPACE CONTEXT CREATE AFTER INIT FAILPOINT PASSED"
    "ARMV7: USERSPACE CONTEXT CREATE AFTER ADDRSPACE FAILPOINT PASSED"
    "ARMV7: USERSPACE CONTEXT CREATE AFTER REGISTRY FAILPOINT PASSED"
    "ARMV7: USERSPACE CONTEXT HANDLE PUBLISH FAILPOINT PASSED"
    "ARMV7: USERSPACE PROC CREATE HANDLE ROLLBACK PASSED"
    "ARMV7: USERSPACE PROC CREATE OPENAT ROLLBACK PASSED"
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
    "ARMV7: EXEC TEST EMPTY ADDRESS SPACE READY"
    "ARMV7: CURRENT-ADDRSPACE-EXEC IMAGE PAGE TRANSFERRED"
    "ARMV7: EXEC HANDLE BUSY WRITE REJECTED"
    "ARMV7: EXEC HANDLE RESTORED AFTER BUSY PROBE"
    "ARMV7: EXEC STACK FRAME ALLOCATION FAILURE REJECTED"
    "ARMV7: EXEC STACK FRAME ROLLBACK VERIFIED"
    "ARMV7: EXEC STACK PUBLISH FAILURE REJECTED"
    "ARMV7: EXEC STACK PUBLISH ROLLBACK VERIFIED"
    "ARMV7: EXEC STACK REPLACEMENT PRESERVED AFTER ROLLBACK"
    "ARMV7: EXEC STACK GRANTS FRAMES ARC COUNTS PASSED"
    "ARMV7: EXEC STACK RACE WORKER REAPED"
    "ARMV7: EXEC STACK MID-RANGE COLLISION REJECTED"
    "ARMV7: EXEC STACK PREFIX ROLLBACK VERIFIED"
    "ARMV7: EXEC STACK RETRY AFTER ROLLBACK PASSED"
    "ARMV7: EXEC CHILD STAGE VECTORS PASSED"
    "ARMV7: EXEC CHILD STAGE POINTERS PASSED"
    "ARMV7: EXEC CHILD STAGE ARGV PASSED"
    "ARMV7: EXEC CHILD STAGE ENVP PASSED"
    "ARMV7: EXEC CHILD STAGE AUXV STATE PASSED"
    "ARMV7: EXEC CHILD STAGE CAPABILITIES PASSED"
    "ARMV7: EXEC CHILD STAGE AUXV TERMINATOR PASSED"
    "ARMV7: CURRENT-ADDRSPACE-EXEC REJECTED STALE PROC FD"
    "ARMV7: CURRENT-ADDRSPACE-EXEC REJECTED STALE FILETABLE FD"
    "ARMV7: CURRENT-ADDRSPACE-EXEC REJECTED FOREIGN THREAD FD"
    "ARMV7: CURRENT-ADDRSPACE-EXEC ABI STARTUP STACK PASSED"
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
    "ARMV7: USERSPACE PROC CREATE OPENAT ROLLBACK FAILED"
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
    "ARMV7: RELIBC AARCH32 CRT0 INITIAL STACK FAILED"
    "ARMV7: RELIBC CRT0 CHILD START TIMEOUT"
    "ARMV7: CURRENT-ADDRSPACE-EXEC INVALID CAPABILITY ACCEPTANCE"
    "ARMV7: CURRENT-ADDRSPACE-EXEC REMOTE MMAP FAILED"
    "ARMV7: CURRENT-ADDRSPACE-EXEC REMOTE FMAP FAILED"
    "ARMV7: CURRENT-ADDRSPACE-EXEC FIXTURE EXCEEDS ONE PAGE"
    "ARMV7: CURRENT-ADDRSPACE-EXEC REMOTE MPROTECT FAILED"
    "ARMV7: CURRENT-ADDRSPACE-EXEC IMAGE PAGE TRANSFER FAILED"
    "ARMV7: EXEC TEST EMPTY ADDRESS SPACE OPEN FAILED"
    "ARMV7: CURRENT-ADDRSPACE-EXEC STACK REQUEST FAILED"
    "ARMV7: EXEC STACK PARTIAL MAPPING ROLLBACK FAILED"
    "ARMV7: EXEC STACK REPLACEMENT ROLLBACK REGRESSION FAILED"
    "ARMV7: EXEC HANDLE BUSY PROBE FAILED"
    "ARMV7: CURRENT-ADDRSPACE-EXEC SWITCH DID NOT OCCUR"
    "ARMV7: CURRENT-ADDRSPACE-EXEC ABI STARTUP STACK FAILED"
)

if [[ "$QEMU_TEST_MODE" == "negative-gic-reg" ]]; then
    # This is a separate acceptance contract: production loader and real
    # kernel must reach KMAIN, reject the truncated GIC reg and avoid panic.
    required_markers=(
        "ARMV7: PRODUCTION LOADER ENTRY"
        "ARMV7: HANDOFF READY"
        "ARMV7: KERNEL_ARGS PHYSICAL="
        "ARMV7: EARLY UART READY"
        "ARMV7: PAGE TABLE ACTIVE"
        "ARMV7: DEVICES INIT"
        "FDT IRQ controller initialization was rejected: Invalid argument"
        "ARMV7: DEVICES READY"
        "ARMV7: KMAIN HANDOFF"
        "ARMV7: KMAIN ENTERED"
    )
    failure_markers=(
        "KERNEL PANIC"
        "Unhandled ARMv7 data abort"
        "GICv2 initialized:"
    )
fi

for marker in "${required_markers[@]}"; do
    if ! grep -Fq "$marker" "$QEMU_LOG"; then
        echo "ERROR: full-kernel QEMU boot did not emit required marker: $marker" >&2
        exit 1
    fi
done

for marker in "${failure_markers[@]}"; do
    if grep -Fq "$marker" "$QEMU_LOG"; then
        echo "ERROR: full-kernel QEMU smoke reported forbidden marker: $marker" >&2
        exit 1
    fi
done

if [[ "$QEMU_TEST_MODE" == "negative-gic-reg" ]]; then
    devices_init_line="$(grep -n -m1 -F "ARMV7: DEVICES INIT" "$QEMU_LOG" | cut -d: -f1)"
    reject_line="$(grep -n -m1 -F "FDT IRQ controller initialization was rejected: Invalid argument" "$QEMU_LOG" | cut -d: -f1)"
    devices_ready_line="$(grep -n -m1 -F "ARMV7: DEVICES READY" "$QEMU_LOG" | cut -d: -f1)"
    kmain_handoff_line="$(grep -n -m1 -F "ARMV7: KMAIN HANDOFF" "$QEMU_LOG" | cut -d: -f1)"
    kmain_line="$(grep -n -m1 -F "ARMV7: KMAIN ENTERED" "$QEMU_LOG" | cut -d: -f1)"
    if [[ -z "$devices_init_line" || -z "$reject_line" || -z "$devices_ready_line" || -z "$kmain_handoff_line" || -z "$kmain_line" ]] \
        || [[ "$reject_line" -le "$devices_init_line" ]] \
        || [[ "$devices_ready_line" -le "$reject_line" ]] \
        || [[ "$kmain_handoff_line" -le "$devices_ready_line" ]] \
        || [[ "$kmain_line" -le "$kmain_handoff_line" ]]; then
        echo "ERROR: the malformed GIC DTB was not rejected inside the device-init window before KMAIN handoff" >&2
        exit 1
    fi
    echo "PASS: production loader handed off the malformed GIC DTB; the real kernel rejected GIC initialization, continued through device setup and entered KMAIN without panic."
    exit 0
fi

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

log_field() {
    local line="$1"
    local field="$2"
    sed -n "s/.*$field=\\([0-9][0-9]*\\).*/\\1/p" <<<"$line"
}

assert_equal_fields() {
    local marker="$1"
    local left="$2"
    local right="$3"
    local line a b
    line="$(grep -F "$marker" "$QEMU_LOG" | tail -n 1 || true)"
    a="$(log_field "$line" "$left")"
    b="$(log_field "$line" "$right")"
    if [[ -z "$a" || -z "$b" || "$a" != "$b" ]]; then
        echo "ERROR: invariant failed for '$marker': $left=$a, $right=$b" >&2
        exit 1
    fi
}

assert_field_value() {
    local marker="$1"
    local field="$2"
    local expected="$3"
    local line actual
    line="$(grep -F "$marker" "$QEMU_LOG" | tail -n 1 || true)"
    actual="$(log_field "$line" "$field")"
    if [[ -z "$actual" || "$actual" != "$expected" ]]; then
        echo "ERROR: expected $field=$expected in '$marker', found '$actual': $line" >&2
        exit 1
    fi
}

assert_true_field() {
    local marker="$1"
    local field="$2"
    local line
    line="$(grep -F "$marker" "$QEMU_LOG" | tail -n 1 || true)"
    if [[ "$line" != *"$field=true"* ]]; then
        echo "ERROR: expected $field=true in '$marker': $line" >&2
        exit 1
    fi
}

assert_reclaimed_fields() {
    local marker="$1"
    local line free_before free_after used_before used_after
    line="$(grep -F "$marker" "$QEMU_LOG" | tail -n 1 || true)"
    free_before="$(log_field "$line" free_before)"
    free_after="$(log_field "$line" free_after)"
    used_before="$(log_field "$line" used_before)"
    used_after="$(log_field "$line" used_after)"
    if [[ -z "$free_before" || -z "$free_after" || -z "$used_before" || -z "$used_after" ]]; then
        echo "ERROR: missing allocator accounting in '$marker': $line" >&2
        exit 1
    fi
    if [[ "$free_after" -le "$free_before" || "$used_after" -ge "$used_before" ]]; then
        echo "ERROR: partial-failure cleanup did not reclaim memory for '$marker': free $free_before->$free_after, used $used_before->$used_after" >&2
        exit 1
    fi
}

assert_all_rows_decrement() {
    local marker="$1"
    local before_field="$2"
    local after_field="$3"
    local rows=0 line before after
    while IFS= read -r line; do
        before="$(log_field "$line" "$before_field")"
        after="$(log_field "$line" "$after_field")"
        if [[ -z "$before" || -z "$after" || "$after" -ne $((before - 1)) ]]; then
            echo "ERROR: expected $after_field=$before_field-1 in '$marker': $line" >&2
            exit 1
        fi
        rows=$((rows + 1))
    done < <(grep -F "$marker" "$QEMU_LOG" || true)
    if [[ "$rows" -eq 0 ]]; then
        echo "ERROR: no rows found for decrement assertion '$marker'" >&2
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

# Partial creation failures must leave both registries unchanged and
# return the allocator to its pre-context state.
for stage in 1 2 3; do
    spawn_marker="ARMV7: CONTEXT SPAWN FAILPOINT CLEAN stage=$stage"
    table_marker="ARMV7: PROC CREATE FAILPOINT HANDLE TABLE CLEAN stage=$stage"
    assert_equal_fields "$spawn_marker" contexts_before contexts_after
    assert_reclaimed_fields "$spawn_marker"
    assert_equal_fields "$table_marker" handles_before handles_after
    assert_equal_fields "$table_marker" contexts_before contexts_after
done

publish_marker="ARMV7: PROC CONTEXT HANDLE PUBLISH FAILPOINT CLEAN"
assert_true_field "$publish_marker" registry_removed
assert_equal_fields "$publish_marker" handles_before handles_after
assert_equal_fields "$publish_marker" contexts_before contexts_after
assert_reclaimed_fields "$publish_marker"

config_marker="ARMV7: PROC ADDRSPACE CONFIG FAILPOINT CLEAN"
assert_equal_fields "$config_marker" source_refs_before source_refs_after
assert_true_field "$config_marker" handle_unchanged
assert_true_field "ARMV7: PROC ADDRSPACE CONFIG INVALID SOURCE REJECTED" unchanged

# Failed fd publication and failed configuration each close their final
# unstarted-context handle, remove one registry entry, and reclaim its pages.
assert_all_rows_decrement "ARMV7: UNSCHEDULED CONTEXT REMOVED" contexts_before contexts_after
assert_all_rows_decrement "ARMV7: UNSCHEDULED CONTEXT REMOVED" handles_before handles_after
count_at_least "ARMV7: UNSCHEDULED CONTEXT REMOVED" 3
assert_reclaimed_fields "ARMV7: UNSCHEDULED CONTEXT RECLAIMED id=7"
assert_reclaimed_fields "ARMV7: UNSCHEDULED CONTEXT RECLAIMED id=8"
assert_reclaimed_fields "ARMV7: UNSCHEDULED CONTEXT RECLAIMED id=9"

# The CRT0 child is the next Context (id 10). It must initialize production
# static TLS, execute main, release its pages on ForceKill, and be fully reaped
# before the worker cycles.
previous_line=0
require_next "ARMV7: PRODUCTION RELIBC TLS DTV PASSED"
require_next "ARMV7: CONTEXT RECLAIM SNAPSHOT BEFORE id=10"
require_next "ARMV7: CONTEXT RECLAIM SNAPSHOT AFTER id=10"
require_next "ARMV7: RELIBC CRT0 CHILD REAPED"

# Three independent create -> start -> non-self kill -> close cycles. The
# address-space observer must see A (plus fd 4) still owning the shared space.
# The CRT0 child consumed id 10, so these worker contexts are ids 11 through 13.
previous_line=0
for context_id in 11 12 13; do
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

# Failed exec stack allocation/publication must return every stack data
# frame and any temporary page-table frames to the allocator.
for marker in \
    "ARMV7: EXEC STACK FRAME ALLOCATION FAILPOINT CLEAN" \
    "ARMV7: EXEC STACK PUBLISH FAILPOINT CLEAN"; do
    assert_equal_fields "$marker" free_before free_after
    assert_equal_fields "$marker" used_before used_after
done
assert_field_value "ARMV7: EXEC STACK FRAME ALLOCATION FAILPOINT CLEAN" mapped_pages 1
assert_true_field "ARMV7: EXEC STACK PUBLISH FAILPOINT CLEAN" handle_restored

# A is the final owner. Its self-ForceKill must close the active unpositioned
# status handle, clean the shared address space and finally destroy its Context.
require_next "ARMV7: USERSPACE PROC CONTEXT A HANDLES CLOSED"
require_next "ARMV7: CURRENT-ADDRSPACE-EXEC IMAGE PAGE TRANSFERRED"
require_next "ARMV7: EXEC HANDLE BUSY WRITE REJECTED"
require_next "ARMV7: EXEC HANDLE RESTORED AFTER BUSY PROBE"
require_next "ARMV7: EXEC STACK FRAME ALLOCATION FAILURE REJECTED"
require_next "ARMV7: EXEC STACK FRAME ROLLBACK VERIFIED"
require_next "ARMV7: EXEC STACK PUBLISH FAILURE REJECTED"
require_next "ARMV7: EXEC STACK PUBLISH ROLLBACK VERIFIED"
require_next "ARMV7: EXEC STACK MID-RANGE COLLISION REJECTED"
require_next "ARMV7: EXEC STACK PREFIX ROLLBACK VERIFIED"
require_next "ARMV7: EXEC STACK RETRY AFTER ROLLBACK PASSED"
require_next "ARMV7: CURRENT-ADDRSPACE-EXEC ABI STARTUP STACK PASSED"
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
