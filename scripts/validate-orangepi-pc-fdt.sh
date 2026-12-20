#!/usr/bin/env bash
# Validate the H3 resources the Redox ARMv7 kernel expects from U-Boot's
# pinned Orange Pi PC control FDT. This is a DTB contract test, not a
# runtime-handoff or peripheral-emulation test.

set -Eeuo pipefail

if [[ $# -ne 1 || ! -s "$1" ]]; then
    echo "Usage: $0 U_BOOT_CONTROL_DTB" >&2
    exit 2
fi

DTB=$1
FDTGET=${FDTGET:-fdtget}

command -v "$FDTGET" >/dev/null 2>&1 || {
    echo "ERROR: fdtget is required" >&2
    exit 1
}

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

property() {
    "$FDTGET" -t "$1" "$DTB" "$2" "$3"
}

contains() {
    local value=$1 expected=$2 description=$3
    [[ "$value" == *"$expected"* ]] || fail "$description: expected '$expected', got '$value'"
}

model=$(property s / model) || fail "missing root model"
compatible=$(property s / compatible) || fail "missing root compatible"
stdout=$(property s /chosen stdout-path) || fail "missing /chosen/stdout-path"
contains "$model" "Xunlong Orange Pi PC" "root model"
contains "$compatible" "xunlong,orangepi-pc" "board compatible"
contains "$compatible" "allwinner,sun8i-h3" "SoC compatible"
contains "$stdout" "serial0:115200n8" "stdout path"

aliases_serial=$(property s /aliases serial0) || fail "missing serial0 alias"
[[ "$aliases_serial" == "/soc/serial@1c28000" ]] || fail "serial0 must resolve to H3 UART0, got '$aliases_serial'"

uart=/soc/serial@1c28000
uart_compatible=$(property s "$uart" compatible) || fail "missing H3 UART0 compatible"
uart_reg=$(property x "$uart" reg) || fail "missing H3 UART0 reg"
uart_shift=$(property x "$uart" reg-shift) || fail "missing H3 UART0 reg-shift"
uart_width=$(property x "$uart" reg-io-width) || fail "missing H3 UART0 reg-io-width"
uart_status=$(property s "$uart" status) || fail "missing H3 UART0 status"
contains "$uart_compatible" "snps,dw-apb-uart" "H3 UART0 compatible"
[[ "$uart_reg" == "1c28000 400" ]] || fail "unexpected H3 UART0 register range '$uart_reg'"
[[ "$uart_shift" == "2" ]] || fail "H3 UART0 register shift must be 2, got '$uart_shift'"
[[ "$uart_width" == "4" ]] || fail "H3 UART0 register width must be 4, got '$uart_width'"
[[ "$uart_status" == "okay" ]] || fail "H3 UART0 must be enabled, got '$uart_status'"

# PIO is a nested interrupt controller. Its own IRQ inputs must target H3
# R_INTC, and R_INTC's parent is the GIC. Keep this edge explicit in the
# control FDT so the kernel's fallible graph builder can validate it.
pio=/soc/pinctrl@1c20800
pio_compatible=$(property s "$pio" compatible) || fail "missing H3 PIO compatible"
pio_parent=$(property x "$pio" interrupt-parent) || fail "H3 PIO node is missing interrupt-parent"
r_intc=/soc/interrupt-controller@1f00c00
r_intc_phandle=$(property x "$r_intc" phandle) || fail "missing H3 R_INTC phandle"
contains "$pio_compatible" "allwinner,sun8i-h3-pinctrl" "H3 PIO compatible"
[[ "$pio_parent" == "$r_intc_phandle" ]] || fail "H3 PIO interrupt-parent $pio_parent does not match R_INTC phandle $r_intc_phandle"

gic=/soc/interrupt-controller@1c81000
gic_compatible=$(property s "$gic" compatible) || fail "missing H3 GIC compatible"
gic_reg=$(property x "$gic" reg) || fail "missing H3 GIC register ranges"
contains "$gic_compatible" "arm,gic-400" "H3 GIC compatible"
contains "$gic_reg" "1c81000 1000 1c82000 2000" "H3 GIC distributor/CPU interface ranges"

timer_compatible=$(property s /timer compatible) || fail "missing ARM architected timer"
timer_interrupts=$(property x /timer interrupts) || fail "missing ARM architected timer interrupts"
contains "$timer_compatible" "arm,armv7-timer" "architected timer compatible"
# GIC_PPI 14 is encoded as type=1, number=0xe. The fourth cell is flags.
contains " $timer_interrupts " " 1 e " "non-secure physical timer PPI 14"

ccu=/soc/clock@1c20000
ccu_compatible=$(property s "$ccu" compatible) || fail "missing H3 CCU compatible"
ccu_reg=$(property x "$ccu" reg) || fail "missing H3 CCU register range"
contains "$ccu_compatible" "allwinner,sun8i-h3-ccu" "H3 CCU compatible"
[[ "$ccu_reg" == "1c20000 400" ]] || fail "unexpected H3 CCU register range '$ccu_reg'"

printf 'PASS: Orange Pi PC control FDT matches the kernel H3 UART/GIC/timer/CCU discovery contract.\n'
printf 'Evidence boundary: this validates the compiled U-Boot control FDT only, not runtime FDT fixups or MMIO behavior.\n'
