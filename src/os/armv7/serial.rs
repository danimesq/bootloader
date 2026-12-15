//! QEMU virt PL011 console for the AArch32 production loader.

use core::{fmt, fmt::Write, ptr};
use spin::Mutex;

const UART_BASE: usize = 0x0900_0000;
const UART_DR: usize = 0x00;
const UART_FR: usize = 0x18;
const UART_IBRD: usize = 0x24;
const UART_FBRD: usize = 0x28;
const UART_LCR_H: usize = 0x2C;
const UART_CR: usize = 0x30;
const UART_ICR: usize = 0x44;
const UART_FR_RXFE: u32 = 1 << 4;
const UART_FR_TXFF: u32 = 1 << 5;

struct Pl011;

static UART: Mutex<Pl011> = Mutex::new(Pl011);

impl Pl011 {
    #[inline]
    fn read(&self, offset: usize) -> u32 {
        unsafe { ptr::read_volatile((UART_BASE + offset) as *const u32) }
    }

    #[inline]
    fn write(&mut self, offset: usize, value: u32) {
        unsafe {
            ptr::write_volatile((UART_BASE + offset) as *mut u32, value);
        }
    }

    fn initialize(&mut self) {
        self.write(UART_CR, 0);
        self.write(UART_ICR, 0x7FF);
        self.write(UART_IBRD, 13);
        self.write(UART_FBRD, 1);
        self.write(UART_LCR_H, 0x70);
        self.write(UART_CR, 0x301);
    }

    fn send(&mut self, byte: u8) {
        while self.read(UART_FR) & UART_FR_TXFF != 0 {
            core::hint::spin_loop();
        }
        self.write(UART_DR, u32::from(byte));
    }

    fn receive(&mut self) -> u8 {
        while self.read(UART_FR) & UART_FR_RXFE != 0 {
            core::hint::spin_loop();
        }
        self.read(UART_DR) as u8
    }
}

pub(crate) fn initialize() {
    UART.lock().initialize();
}

pub(crate) fn write_fmt(arguments: fmt::Arguments<'_>) {
    let mut writer = SerialWriter;
    let _ = writer.write_fmt(arguments);
}

pub(crate) fn read_byte() -> u8 {
    UART.lock().receive()
}

struct SerialWriter;

impl fmt::Write for SerialWriter {
    fn write_str(&mut self, value: &str) -> fmt::Result {
        let mut uart = UART.lock();
        for byte in value.bytes() {
            if byte == b'\n' {
                uart.send(b'\r');
            }
            uart.send(byte);
        }
        Ok(())
    }
}
