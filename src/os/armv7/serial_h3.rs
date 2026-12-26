//! Allwinner H3 UART0 console.
//!
//! U-Boot SPL/U-Boot has already configured the H3 CCU, PIO and UART divisor
//! before bootelf transfers control. Do not reprogram those registers here.
//! The H3 DTB describes a DesignWare APB UART with 32-bit registers at shift 2.

use core::{fmt, fmt::Write, ptr};

const UART_BASE: usize = 0x01C2_8000;
const UART_REGISTER_SHIFT: usize = 2;
const UART_THR: usize = 0;
const UART_RBR: usize = 0;
const UART_LSR: usize = 5;
const LSR_DATA_READY: u32 = 1 << 0;
const LSR_THR_EMPTY: u32 = 1 << 5;

#[inline]
fn read(register: usize) -> u32 {
    unsafe { ptr::read_volatile((UART_BASE + (register << UART_REGISTER_SHIFT)) as *const u32) }
}

#[inline]
fn write(register: usize, value: u32) {
    unsafe {
        ptr::write_volatile(
            (UART_BASE + (register << UART_REGISTER_SHIFT)) as *mut u32,
            value,
        );
    }
}

/// Preserve the clock, pinmux, divisor and line configuration established by U-Boot.
pub(crate) fn initialize() {}

fn send(byte: u8) {
    while read(UART_LSR) & LSR_THR_EMPTY == 0 {
        core::hint::spin_loop();
    }
    write(UART_THR, u32::from(byte));
}

pub(crate) fn read_byte() -> u8 {
    while read(UART_LSR) & LSR_DATA_READY == 0 {
        core::hint::spin_loop();
    }
    read(UART_RBR) as u8
}

pub(crate) fn write_fmt(arguments: fmt::Arguments<'_>) {
    let mut writer = SerialWriter;
    let _ = writer.write_fmt(arguments);
}

struct SerialWriter;

impl fmt::Write for SerialWriter {
    fn write_str(&mut self, value: &str) -> fmt::Result {
        for byte in value.bytes() {
            if byte == b'\n' {
                send(b'\r');
            }
            send(byte);
        }
        Ok(())
    }
}
