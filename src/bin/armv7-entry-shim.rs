#![no_std]
#![no_main]

// This assembly entry is intentionally independent from asm/arm/start.s,
// which belongs to the existing kernel startup path and calls kstart.
use core::{
    arch::{asm, global_asm},
    panic::PanicInfo,
    ptr,
};

global_asm!(include_str!("../../asm/armv7/entry.S"));

const PL011_BASE: usize = 0x0900_0000;
const UART_DR: usize = 0x00;
const UART_FR: usize = 0x18;
const UART_IBRD: usize = 0x24;
const UART_FBRD: usize = 0x28;
const UART_LCR_H: usize = 0x2C;
const UART_CR: usize = 0x30;
const UART_ICR: usize = 0x44;

const UART_FR_TXFF: u32 = 1 << 5;

#[inline]
fn write_register(offset: usize, value: u32) {
    // This fixed MMIO address is specific to the QEMU virt smoke fixture.
    unsafe {
        ptr::write_volatile((PL011_BASE + offset) as *mut u32, value);
    }
}

#[inline]
fn read_register(offset: usize) -> u32 {
    unsafe { ptr::read_volatile((PL011_BASE + offset) as *const u32) }
}

fn serial_init() {
    // QEMU virt exposes UART0 as a PL011 at 0x0900_0000. Its reference clock
    // is 24 MHz; 13 + 1/64 gives the conventional 115200 baud divisor.
    write_register(UART_CR, 0);
    write_register(UART_ICR, 0x7FF);
    write_register(UART_IBRD, 13);
    write_register(UART_FBRD, 1);
    write_register(UART_LCR_H, 0x70); // FIFO enabled, 8 data bits, no parity.
    write_register(UART_CR, 0x301); // UART enabled, transmitter and receiver.
}

fn serial_write_byte(byte: u8) {
    while read_register(UART_FR) & UART_FR_TXFF != 0 {
        core::hint::spin_loop();
    }

    write_register(UART_DR, u32::from(byte));
}

fn serial_write(bytes: &[u8]) {
    for &byte in bytes {
        serial_write_byte(byte);
    }
}

fn halt() -> ! {
    loop {
        unsafe {
            asm!("wfi", options(nomem, nostack, preserves_flags));
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn armv7_entry_rust() -> ! {
    serial_init();
    serial_write(b"ARMV7: ENTRY SHIM ENTERED\r\n");
    serial_write(b"ARMV7: SVC STACK READY\r\n");
    halt()
}

#[panic_handler]
fn panic(_info: &PanicInfo<'_>) -> ! {
    halt()
}
