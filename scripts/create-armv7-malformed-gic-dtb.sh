#!/usr/bin/env bash
# Generate a QEMU virt DTB with a deliberately incomplete GICv2 reg property.
# All other QEMU-generated nodes remain intact so the production loader and
# kernel exercise their normal handoff path.

set -Eeuo pipefail

: "${QEMU:=qemu-system-arm}"
: "${DTC:=dtc}"
: "${FDTGET:=fdtget}"
: "${FDTPUT:=fdtput}"

OUTPUT_DTB="${1:?Usage: $0 OUTPUT.dtb}"

for command in "$QEMU" "$DTC" "$FDTGET" "$FDTPUT" truncate; do
    command -v "$command" >/dev/null 2>&1 || {
        printf '[armv7-dtb] ERROR: required command not found: %s\n' "$command" >&2
        exit 1
    }
done

mkdir -p "$(dirname "$OUTPUT_DTB")"
work_dir="$(mktemp -d)"
cleanup() {
    rm -rf "$work_dir"
}
trap cleanup EXIT

raw_dtb="$work_dir/qemu-generated.dtb"
padded_dtb="$work_dir/qemu-padded.dtb"
dts="$work_dir/qemu-malformed.dts"
disk="$work_dir/empty-redoxfs.img"
truncate -s 4M "$disk"

printf '[armv7-dtb] Dumping the same QEMU virt device graph used by the production test\n'
"$QEMU" \
    -machine "virt,secure=off,virtualization=off,highmem=off,dumpdtb=$raw_dtb" \
    -global virtio-mmio.force-legacy=false \
    -cpu cortex-a7 \
    -smp 1 -m 128M \
    -display none -monitor none -serial none \
    -drive "if=none,format=raw,file=$disk,id=redoxfs" \
    -device virtio-blk-device,drive=redoxfs

test -s "$raw_dtb" || {
    echo "[armv7-dtb] ERROR: QEMU did not produce a device tree" >&2
    exit 1
}

# Add spare space before replacing reg, then round-trip through DTS to produce
# a compact blob suitable for QEMU's -dtb option.
"$DTC" -q -I dtb -O dtb -p 4096 -o "$padded_dtb" "$raw_dtb"

find_gic_node() {
    local parent="$1"
    local child path compatible nested

    while IFS= read -r child; do
        [[ -n "$child" ]] || continue
        if [[ "$parent" == "/" ]]; then
            path="/$child"
        else
            path="$parent/$child"
        fi

        compatible="$("$FDTGET" -t s "$padded_dtb" "$path" compatible 2>/dev/null || true)"
        case "$compatible" in
            *arm,cortex-a15-gic*|*arm,gic-400*|*arm,arm11mp-gic*)
                printf '%s' "$path"
                return 0
                ;;
        esac

        if nested="$(find_gic_node "$path")"; then
            printf '%s' "$nested"
            return 0
        fi
    done < <("$FDTGET" -l "$padded_dtb" "$parent" 2>/dev/null || true)

    return 1
}

gic_node="$(find_gic_node /)" || {
    echo "[armv7-dtb] ERROR: QEMU DTB has no supported GICv2 node" >&2
    exit 1
}

compatible="$("$FDTGET" -t s "$padded_dtb" "$gic_node" compatible)"
original_reg="$("$FDTGET" -t x "$padded_dtb" "$gic_node" reg)"
read -r -a original_cells <<< "$original_reg"
if [[ "${#original_cells[@]}" -lt 8 ]]; then
    echo "[armv7-dtb] ERROR: expected at least two complete GIC reg entries; got: $original_reg" >&2
    exit 1
fi

# QEMU virt places the GIC distributor at 0x08000000. Retain only that first
# 16-byte region; GICv2 production discovery requires both distributor and
# CPU-interface windows and must reject this node before touching MMIO.
"$FDTPUT" -t x "$padded_dtb" "$gic_node" reg 0 8000000 0 10000
"$DTC" -q -I dtb -O dts -o "$dts" "$padded_dtb"
"$DTC" -q -I dts -O dtb -o "$OUTPUT_DTB" "$dts"

malformed_reg="$("$FDTGET" -t x "$OUTPUT_DTB" "$gic_node" reg)"
read -r -a malformed_cells <<< "$malformed_reg"
if [[ "${#malformed_cells[@]}" -ne 4 ]]; then
    echo "[armv7-dtb] ERROR: malformed GIC reg did not contain exactly one region: $malformed_reg" >&2
    exit 1
fi

printf '[armv7-dtb] PASS: %s (%s) now has one GIC reg region (%s)\n' \
    "$gic_node" "$compatible" "$malformed_reg"
printf '[armv7-dtb] DTB: %s\n' "$OUTPUT_DTB"
