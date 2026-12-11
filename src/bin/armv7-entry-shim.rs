#![no_std]
#![no_main]

// This assembly entry is intentionally independent from asm/arm/start.s,
// which belongs to the existing kernel startup path and calls kstart.
use core::{
    arch::{asm, global_asm},
    panic::PanicInfo,
    ptr,
};

#[path = "../fdt.rs"]
mod fdt;
#[path = "../armv7_memory.rs"]
mod armv7_memory;

use armv7_memory::{MemoryEntry, MemoryKind, MemoryMapError, MemoryMapSummary};
use fdt::{FdtError, FdtMemoryDescription, PhysicalRange, ValidatedFdt};

global_asm!(include_str!("../../asm/armv7/entry.S"));

// These constants describe only the QEMU virt Generic Loader smoke fixture.
// QEMU reserves the first MiB of RAM for its generated DTB and boot data.
const QEMU_VIRT_DTB_BASE: usize = 0x4000_0000;
const QEMU_VIRT_DTB_WINDOW_SIZE: usize = 0x0010_0000;

#[repr(align(4096))]
struct DtbStorage([u8; QEMU_VIRT_DTB_WINDOW_SIZE]);

// Keep an independent copy after the source region reserved by QEMU.
static mut QEMU_DTB_COPY: DtbStorage = DtbStorage([0; QEMU_VIRT_DTB_WINDOW_SIZE]);

const MEMORY_MAP_CAPACITY: usize = 1024;
static mut QEMU_MEMORY_MAP: [MemoryEntry; MEMORY_MAP_CAPACITY] = [MemoryEntry {
    base: 0,
    size: 0,
    kind: MemoryKind::Null,
}; MEMORY_MAP_CAPACITY];

unsafe extern "C" {
    static __image_start: u8;
    static __image_end: u8;
}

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

fn serial_write_hex_u64(mut value: u64) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut digits = [b'0'; 16];

    for index in (0..digits.len()).rev() {
        digits[index] = HEX[(value & 0x0F) as usize];
        value >>= 4;
    }

    serial_write(b"0x");
    serial_write(&digits);
}

fn halt() -> ! {
    loop {
        unsafe {
            asm!("wfi", options(nomem, nostack, preserves_flags));
        }
    }
}

fn preserve_qemu_device_tree() -> Result<fdt::PreservedFdt, FdtError> {
    // QEMU virt creates its DTB in RAM at this fixture-specific address.
    // The CPU reset entry does not pass an incoming firmware register ABI.
    let source = unsafe {
        core::slice::from_raw_parts(QEMU_VIRT_DTB_BASE as *const u8, QEMU_VIRT_DTB_WINDOW_SIZE)
    };

    let validated = ValidatedFdt::new(source, QEMU_VIRT_DTB_BASE as u64)?;

    // Use a raw address to avoid forming a mutable reference to static mut.
    let destination_ptr = unsafe { ptr::addr_of_mut!(QEMU_DTB_COPY.0).cast::<u8>() };
    let destination =
        unsafe { core::slice::from_raw_parts_mut(destination_ptr, QEMU_VIRT_DTB_WINDOW_SIZE) };
    let destination_base = destination.as_mut_ptr() as u64;

    validated.preserve_into(destination_base, destination)
}

fn report_preserved_fdt(copy: fdt::PreservedFdt) {
    serial_write(b"ARMV7: FDT SOURCE=");
    serial_write_hex_u64(copy.source_base);
    serial_write(b" SIZE=");
    serial_write_hex_u64(copy.size as u64);
    serial_write(b" COPY=");
    serial_write_hex_u64(copy.destination_base);
    serial_write(b" VERSION=");
    serial_write_hex_u64(copy.version as u64);
    serial_write(b"\r\n");
}


fn preserved_qemu_memory_description() -> Result<FdtMemoryDescription, FdtError> {
    // Parse the retained copy, not the firmware/QEMU-owned source window.
    let source_ptr = unsafe { ptr::addr_of!(QEMU_DTB_COPY.0).cast::<u8>() };
    let source = unsafe {
        core::slice::from_raw_parts(source_ptr, QEMU_VIRT_DTB_WINDOW_SIZE)
    };
    let fdt = ValidatedFdt::new(source, source_ptr as u64)?;
    fdt.memory_description()
}

fn build_qemu_memory_map(
    description: &FdtMemoryDescription,
) -> Result<MemoryMapSummary, MemoryMapError> {
    let image_base = unsafe { ptr::addr_of!(__image_start) as u64 };
    let image_end = unsafe { ptr::addr_of!(__image_end) as u64 };
    let image_size = image_end
        .checked_sub(image_base)
        .filter(|size| *size > 0)
        .ok_or(MemoryMapError::InvalidRange)?;

    // The QEMU boot-data/DTB window and the complete shim image (including
    // stack, copied FDT and map buffer) must never be exposed as Free RAM.
    let platform_reservations = [
        PhysicalRange {
            base: QEMU_VIRT_DTB_BASE as u64,
            size: QEMU_VIRT_DTB_WINDOW_SIZE as u64,
        },
        PhysicalRange {
            base: image_base,
            size: image_size,
        },
    ];

    let map_ptr = unsafe { ptr::addr_of_mut!(QEMU_MEMORY_MAP).cast::<MemoryEntry>() };
    let map = unsafe { core::slice::from_raw_parts_mut(map_ptr, MEMORY_MAP_CAPACITY) };

    armv7_memory::build(
        description.ram(),
        description.reserved(),
        &platform_reservations,
        map,
    )
}

fn report_memory_map(summary: MemoryMapSummary) {
    serial_write(b"ARMV7: MEMORY MAP BUILT\r\n");
    serial_write(b"ARMV7: MEMORY ENTRIES=");
    serial_write_hex_u64(summary.entries as u64);
    serial_write(b" FREE_BYTES=");
    serial_write_hex_u64(summary.free_bytes);
    serial_write(b" RESERVED_BYTES=");
    serial_write_hex_u64(summary.reserved_bytes);
    serial_write(b"\r\n");

    let map_ptr = unsafe { ptr::addr_of!(QEMU_MEMORY_MAP).cast::<MemoryEntry>() };
    for index in 0..summary.entries {
        let entry = unsafe { ptr::read(map_ptr.add(index)) };
        serial_write(b"ARMV7: MEMORY RANGE BASE=");
        serial_write_hex_u64(entry.base);
        serial_write(b" SIZE=");
        serial_write_hex_u64(entry.size);
        match entry.kind {
            MemoryKind::Free => serial_write(b" KIND=FREE\r\n"),
            MemoryKind::Reserved => serial_write(b" KIND=RESERVED\r\n"),
            MemoryKind::Reclaim => serial_write(b" KIND=RECLAIM\r\n"),
            MemoryKind::Null => serial_write(b" KIND=NULL\r\n"),
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn armv7_entry_rust() -> ! {
    serial_init();
    serial_write(b"ARMV7: ENTRY SHIM ENTERED\r\n");
    serial_write(b"ARMV7: SVC STACK READY\r\n");

    match preserve_qemu_device_tree() {
        Ok(copy) => {
            serial_write(b"ARMV7: FDT VALIDATED\r\n");
            serial_write(b"ARMV7: FDT PRESERVED\r\n");
            report_preserved_fdt(copy);

            match preserved_qemu_memory_description() {
                Ok(description) => match build_qemu_memory_map(&description) {
                    Ok(summary) => report_memory_map(summary),
                    Err(error) => {
                        serial_write(b"ARMV7: MEMORY MAP ERROR ");
                        serial_write(error.as_str().as_bytes());
                        serial_write(b"\r\n");
                        halt();
                    }
                },
                Err(error) => {
                    serial_write(b"ARMV7: FDT MEMORY ERROR ");
                    serial_write(error.as_str().as_bytes());
                    serial_write(b"\r\n");
                    halt();
                }
            }
        }
        Err(error) => {
            serial_write(b"ARMV7: FDT ERROR ");
            serial_write(error.as_str().as_bytes());
            serial_write(b"\r\n");
            halt();
        }
    }

    halt()
}

#[panic_handler]
fn panic(_info: &PanicInfo<'_>) -> ! {
    halt()
}
