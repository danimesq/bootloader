#![no_std]
#![cfg_attr(
    any(target_arch = "arm", target_arch = "riscv64", target_os = "uefi"),
    no_main
)]

extern crate alloc;

// The no_std crate uses the standard test harness only for host-side tests.
#[cfg(test)]
#[macro_use]
extern crate std;

#[cfg(any(target_arch = "riscv64", target_os = "uefi"))]
#[macro_use]
extern crate uefi_std as std;

use alloc::{format, string::String, vec::Vec};
use core::{
    cmp,
    fmt::{self, Write},
    mem, ptr, slice, str,
};
use redoxfs::{Disk, Node, TreeData};

use self::arch::{paging_create, paging_framebuffer};
use self::os::{Os, OsHwDesc, OsKey, OsMemoryEntry, OsMemoryKind, OsVideoMode};

mod memory_abi;

#[macro_use]
mod os;

mod arch;
#[cfg(target_arch = "arm")]
mod armv7;
#[cfg(any(target_arch = "arm", test))]
mod armv7_elf;
#[cfg(target_arch = "arm")]
mod armv7_handoff;
#[cfg(any(target_arch = "arm", test))]
mod armv7_lpae;
#[cfg(any(target_arch = "arm", test))]
mod armv7_memory;
#[cfg(any(target_arch = "arm", test))]
mod armv7_ramdisk;
#[cfg(any(target_arch = "arm", test))]
mod armv7_virtio;
mod editor;
#[cfg(any(target_arch = "arm", test))]
mod fdt;
mod logger;
mod serial_16550;

#[cfg(all(target_arch = "arm", not(feature = "armv7-h3")))]
core::arch::global_asm!(include_str!("../asm/armv7/production-entry.S"));

#[cfg(all(target_arch = "arm", feature = "armv7-h3"))]
core::arch::global_asm!(include_str!("../asm/armv7/production-entry-h3.S"));

#[cfg(target_arch = "arm")]
unsafe extern "C" {
    static __boot_stack_guard: u32;
}

/// Check the canary below the downward-growing ARMv7 SVC stack.
fn check_armv7_boot_stack_guard(stage: &str) {
    #[cfg(target_arch = "arm")]
    {
        const EXPECTED: [u32; 4] = [0xA55A_A55A, 0x5AA5_5AA5, 0xC33C_C33C, 0x3CC3_3CC3];
        let guard = ptr::addr_of!(__boot_stack_guard);
        let observed = unsafe {
            [
                ptr::read_volatile(guard),
                ptr::read_volatile(guard.add(1)),
                ptr::read_volatile(guard.add(2)),
                ptr::read_volatile(guard.add(3)),
            ]
        };
        let intact = observed == EXPECTED;
        println!(
            "ARMV7: BOOT STACK GUARD stage={} intact={} words={:08X} {:08X} {:08X} {:08X}",
            stage, intact, observed[0], observed[1], observed[2], observed[3]
        );
        if !intact {
            panic!("ARMv7 production SVC stack overflowed or its guard was corrupted");
        }
    }
    #[cfg(not(target_arch = "arm"))]
    {
        let _ = stage;
    }
}

#[cfg(all(target_arch = "arm", not(feature = "armv7-h3")))]
#[unsafe(no_mangle)]
pub extern "C" fn armv7_production_rust_entry(fdt_argument: u32) -> ! {
    check_armv7_boot_stack_guard("rust-entry");
    os::armv7::boot(fdt_argument)
}

/// Parse a hexadecimal U-Boot bootelf argument without allocating or relying
/// on UTF-8. U-Boot passes arguments as NUL-terminated strings in argv.
#[cfg(all(target_arch = "arm", feature = "armv7-h3"))]
fn parse_h3_hex_argument(
    argc: i32,
    argv: *const *const u8,
    index: usize,
) -> Result<u64, &'static str> {
    if argc <= index as i32 || argv.is_null() {
        return Err("missing U-Boot bootelf argument");
    }
    let mut cursor = unsafe { *argv.add(index) };
    if cursor.is_null() {
        return Err("null U-Boot bootelf argument");
    }

    let mut value = 0u64;
    let mut digits = 0usize;
    if unsafe { *cursor } == b'0' && unsafe { *cursor.add(1) } == b'x' {
        cursor = unsafe { cursor.add(2) };
    }
    loop {
        let byte = unsafe { *cursor };
        if byte == 0 {
            break;
        }
        let digit = match byte {
            b'0'..=b'9' => u64::from(byte - b'0'),
            b'a'..=b'f' => u64::from(byte - b'a' + 10),
            b'A'..=b'F' => u64::from(byte - b'A' + 10),
            _ => return Err("U-Boot bootelf arguments must be hexadecimal"),
        };
        value = value
            .checked_mul(16)
            .and_then(|value| value.checked_add(digit))
            .ok_or("U-Boot bootelf argument overflow")?;
        digits += 1;
        cursor = unsafe { cursor.add(1) };
    }
    if digits == 0 {
        return Err("empty U-Boot bootelf argument");
    }
    Ok(value)
}

/// U-Boot bootelf invokes an AArch32 ELF entry using main(argc, argv).
/// argv[0] = RAM-backed RedoxFS base, argv[1] = byte length,
/// argv[2] = U-Boot control FDT physical address.
#[cfg(all(target_arch = "arm", feature = "armv7-h3"))]
#[unsafe(no_mangle)]
pub extern "C" fn armv7_h3_production_rust_entry(argc: i32, argv: *const *const u8) -> ! {
    // Select the H3 console before the stack-guard check emits its first log.
    // Otherwise the shared print path still targets QEMU virt's unmapped PL011.
    os::armv7::set_h3_platform();
    os::armv7::console_initialize();
    check_armv7_boot_stack_guard("h3-rust-entry");
    let parsed = (|| {
        let disk_base = parse_h3_hex_argument(argc, argv, 0)?;
        let disk_size = parse_h3_hex_argument(argc, argv, 1)?;
        let fdt_base = parse_h3_hex_argument(argc, argv, 2)?;
        let fdt_base =
            u32::try_from(fdt_base).map_err(|_| "U-Boot FDT address does not fit AArch32")?;
        Ok::<_, &'static str>((disk_base, disk_size, fdt_base))
    })();

    match parsed {
        Ok((disk_base, disk_size, fdt_base)) => os::armv7::boot_h3(fdt_base, disk_base, disk_size),
        Err(error) => {
            os::armv7::set_h3_platform();
            os::armv7::console_initialize();
            println!("ARMV7: H3 BOOT ARGUMENT ERROR: {}", error);
            loop {
                unsafe {
                    core::arch::asm!("wfi", options(nomem, nostack, preserves_flags));
                }
            }
        }
    }
}

const KIBI: usize = 1024;
const MIBI: usize = KIBI * KIBI;

// TODO: allocate this in a more reasonable manner.
const AREAS_CAPACITY: usize = 1024;
static mut AREAS: [OsMemoryEntry; AREAS_CAPACITY] = [OsMemoryEntry {
    base: 0,
    size: 0,
    kind: OsMemoryKind::Null,
}; AREAS_CAPACITY];
static mut AREAS_LEN: usize = 0;

pub fn area_add(area: OsMemoryEntry) {
    #[allow(static_mut_refs)]
    unsafe {
        for existing_area in &mut AREAS[0..AREAS_LEN] {
            if existing_area.kind == area.kind {
                if existing_area.base.unchecked_add(existing_area.size) == area.base {
                    existing_area.size += area.size;
                    return;
                }
                if area.base.unchecked_add(area.size) == existing_area.base {
                    existing_area.size += area.size;
                    existing_area.base = area.base;
                    return;
                }
            }
        }
        *AREAS.get_mut(AREAS_LEN).expect("AREAS overflowed!") = area;
        AREAS_LEN += 1;
    }
}

// Wipe the table. The kernel walks every slot and treats `Null` as empty.
pub fn areas_clear() {
    #[allow(static_mut_refs)]
    unsafe {
        AREAS_LEN = 0;
        for area in &mut AREAS[..] {
            *area = OsMemoryEntry {
                base: 0,
                size: 0,
                kind: OsMemoryKind::Null,
            };
        }
    }
}

/// Replace the production AREAS table with the validated ARMv7 FDT map.
///
/// The platform backend must pass a retained FDT copy and reservations for
/// every loader-owned allocation. AREAS itself lives inside the loader image,
/// so the image reservation must cover this table through kernel handoff.
#[cfg(any(target_arch = "arm", test))]
pub(crate) fn install_armv7_memory_map(
    fdt_bytes: &[u8],
    fdt_physical_base: u64,
    platform_reservations: &[fdt::PhysicalRange],
) -> Result<armv7_memory::MemoryMapSummary, armv7_memory::FdtMemoryMapError> {
    areas_clear();

    let areas_pointer = unsafe { ptr::addr_of_mut!(AREAS).cast::<OsMemoryEntry>() };
    let areas = unsafe { slice::from_raw_parts_mut(areas_pointer, AREAS_CAPACITY) };
    let summary = match armv7_memory::build_from_fdt(
        fdt_bytes,
        fdt_physical_base,
        platform_reservations,
        areas,
    ) {
        Ok(summary) => summary,
        Err(error) => return Err(error),
    };

    // KernelArgs describes only initialized records, not the reserved capacity.
    unsafe {
        AREAS_LEN = summary.entries;
    }
    Ok(summary)
}

pub static mut KERNEL_64BIT: bool = false;

pub static mut LIVE_OPT: Option<(u64, &'static [u8])> = None;

struct SliceWriter<'a> {
    slice: &'a mut [u8],
    i: usize,
}

impl<'a> Write for SliceWriter<'a> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        for b in s.bytes() {
            if let Some(slice_b) = self.slice.get_mut(self.i) {
                *slice_b = b;
                self.i += 1;
            } else {
                return Err(fmt::Error);
            }
        }
        Ok(())
    }
}

/// Cross-architecture hand-off data passed to the kernel entry point.
///
/// All address/size pairs describe physical memory regions. The hardware
/// description is an ACPI RSDP on x86 and a device tree blob on ARM.
#[allow(dead_code)]
#[derive(Debug)]
#[repr(C, packed(8))]
pub struct KernelArgs {
    kernel_base: u64,
    kernel_size: u64,
    stack_base: u64,
    stack_size: u64,
    env_base: u64,
    env_size: u64,
    hwdesc_base: u64,
    hwdesc_size: u64,
    areas_base: u64,
    areas_size: u64,
    bootstrap_base: u64,
    bootstrap_size: u64,
}

// Keep in sync with startup::KernelArgs in redox-os/kernel. ARMv7 consumes
// this exact 96-byte layout with the hardware-description pair pointing to
// its FDT rather than an ACPI RSDP.
const _: () = {
    assert!(core::mem::size_of::<KernelArgs>() == 96);
    assert!(core::mem::align_of::<KernelArgs>() == 8);
    assert!(core::mem::offset_of!(KernelArgs, kernel_base) == 0);
    assert!(core::mem::offset_of!(KernelArgs, kernel_size) == 8);
    assert!(core::mem::offset_of!(KernelArgs, stack_base) == 16);
    assert!(core::mem::offset_of!(KernelArgs, stack_size) == 24);
    assert!(core::mem::offset_of!(KernelArgs, env_base) == 32);
    assert!(core::mem::offset_of!(KernelArgs, env_size) == 40);
    assert!(core::mem::offset_of!(KernelArgs, hwdesc_base) == 48);
    assert!(core::mem::offset_of!(KernelArgs, hwdesc_size) == 56);
    assert!(core::mem::offset_of!(KernelArgs, areas_base) == 64);
    assert!(core::mem::offset_of!(KernelArgs, areas_size) == 72);
    assert!(core::mem::offset_of!(KernelArgs, bootstrap_base) == 80);
    assert!(core::mem::offset_of!(KernelArgs, bootstrap_size) == 88);
};

fn select_mode(
    os: &impl Os,
    output_i: usize,
    live: &mut bool,
    edit_env: &mut bool,
) -> Option<OsVideoMode> {
    let mut modes = Vec::new();
    for mode in os.video_modes(output_i) {
        let mut aspect_w = mode.width;
        let mut aspect_h = mode.height;
        for i in 2..cmp::min(aspect_w / 2, aspect_h / 2) {
            while aspect_w % i == 0 && aspect_h % i == 0 {
                aspect_w /= i;
                aspect_h /= i;
            }
        }

        modes.push((
            mode,
            format!(
                "{:>4}x{:<4} {:>3}:{:<3}",
                mode.width, mode.height, aspect_w, aspect_h
            ),
        ));
    }

    if modes.is_empty() {
        return None;
    }

    // Sort modes by pixel area, reversed
    modes.sort_by(|a, b| (b.0.width * b.0.height).cmp(&(a.0.width * a.0.height)));

    // Set selected based on best resolution
    print!("Output {}", output_i);
    let mut selected = modes.first().map_or(0, |x| x.0.id);
    if let Some((best_width, best_height)) = os.best_resolution(output_i) {
        print!(", best resolution: {}x{}", best_width, best_height);
        for (mode, _text) in modes.iter() {
            if mode.width == best_width && mode.height == best_height {
                selected = mode.id;
                break;
            }
        }
    }
    println!();

    println!("Arrow keys and enter select mode");
    let live_mode = os.get_text_position();
    if *live {
        println!("Press l to disable live mode");
    } else {
        println!("Press l to  enable live mode");
    }
    println!("Press e to edit boot environment");
    println!();
    print!(" ");

    let (off_x, off_y) = os.get_text_position();
    let rows = 12;
    let mut mode_opt = None;
    while !modes.is_empty() {
        let mut row = 0;
        let mut col = 0;
        for (mode, text) in modes.iter() {
            if row >= rows {
                col += 1;
                row = 0;
            }

            os.set_text_position(off_x + col * 20, off_y + row);
            os.set_text_highlight(mode.id == selected);

            print!("{}", text);

            row += 1;
        }

        // Read keypress
        match os.get_key() {
            OsKey::Left => {
                if let Some(mut mode_i) = modes.iter().position(|x| x.0.id == selected) {
                    if mode_i < rows {
                        while mode_i < modes.len() {
                            mode_i += rows;
                        }
                    }
                    mode_i -= rows;
                    if let Some(new) = modes.get(mode_i) {
                        selected = new.0.id;
                    }
                }
            }
            OsKey::Right => {
                if let Some(mut mode_i) = modes.iter().position(|x| x.0.id == selected) {
                    mode_i += rows;
                    if mode_i >= modes.len() {
                        mode_i %= rows;
                    }
                    if let Some(new) = modes.get(mode_i) {
                        selected = new.0.id;
                    }
                }
            }
            OsKey::Up => {
                if let Some(mut mode_i) = modes.iter().position(|x| x.0.id == selected) {
                    if mode_i % rows == 0 {
                        mode_i += rows;
                        if mode_i > modes.len() {
                            mode_i = modes.len();
                        }
                    }
                    mode_i -= 1;
                    if let Some(new) = modes.get(mode_i) {
                        selected = new.0.id;
                    }
                }
            }
            OsKey::Down => {
                if let Some(mut mode_i) = modes.iter().position(|x| x.0.id == selected) {
                    mode_i += 1;
                    if mode_i % rows == 0 {
                        mode_i -= rows;
                    }
                    if mode_i >= modes.len() {
                        mode_i = mode_i - mode_i % rows;
                    }
                    if let Some(new) = modes.get(mode_i) {
                        selected = new.0.id;
                    }
                }
            }
            OsKey::Enter => {
                if let Some(mode_i) = modes.iter().position(|x| x.0.id == selected) {
                    if let Some((mode, _text)) = modes.get(mode_i) {
                        mode_opt = Some(*mode);
                    }
                }
                break;
            }
            OsKey::Char('l') => {
                *live = !*live;
                os.set_text_position(live_mode.0, live_mode.1);
                if *live {
                    println!("Press l to disable live mode");
                } else {
                    println!("Press l to  enable live mode");
                }
            }
            OsKey::Char('e') => {
                if let Some(mode_i) = modes.iter().position(|x| x.0.id == selected) {
                    if let Some((mode, _text)) = modes.get(mode_i) {
                        *edit_env = true;
                        mode_opt = Some(*mode);
                    }
                }
                break;
            }
            _ => (),
        }
    }

    os.set_text_position(0, off_y + rows);
    os.set_text_highlight(false);
    println!();

    mode_opt
}

fn redoxfs<O: Os>(os: &O) -> (redoxfs::FileSystem<O::D>, Option<&'static [u8]>) {
    let attempts = 10;
    for attempt in 0..=attempts {
        let mut password_opt = None;
        if attempt > 0 {
            print!("\rRedoxFS password ({}/{}): ", attempt, attempts);

            let mut password = String::new();

            loop {
                match os.get_key() {
                    OsKey::Backspace | OsKey::Delete => {
                        if !password.is_empty() {
                            print!("\x08 \x08");
                            password.pop();
                        }
                    }
                    OsKey::Char(c) => {
                        print!("*");
                        password.push(c)
                    }
                    OsKey::Enter => break,
                    _ => (),
                }
            }

            // Erase password information
            while os.get_text_position().0 > 0 {
                print!("\x08 \x08");
            }

            if !password.is_empty() {
                password_opt = Some(password);
            }
        }
        match os.filesystem(password_opt.as_ref().map(|x| x.as_bytes())) {
            Ok(fs) => {
                return (
                    fs,
                    password_opt.map(|password| {
                        // Copy password to page aligned memory
                        let password_size = password.len();
                        let password_base = os.alloc_zeroed_page_aligned(password_size);

                        area_add(OsMemoryEntry {
                            base: password_base as u64,
                            size: password_size as u64,
                            kind: OsMemoryKind::Reserved,
                        });

                        unsafe {
                            ptr::copy(password.as_ptr(), password_base, password_size);
                            slice::from_raw_parts(password_base, password_size)
                        }
                    }),
                );
            }
            Err(err) => match err.errno {
                // Incorrect password, try again
                syscall::ENOKEY => (),
                _ => {
                    panic!("Failed to open RedoxFS: {}", err);
                }
            },
        }
    }
    panic!("RedoxFS out of unlock attempts");
}

#[derive(PartialEq)]
enum Filetype {
    Elf,
    Initfs,
}
fn load_to_memory<O: Os>(
    os: &O,
    fs: &mut redoxfs::FileSystem<O::D>,
    path: &str,
    filetype: Filetype,
) -> &'static mut [u8] {
    fs.tx(|tx| {
        let mut node = None;
        for component in path.split('/') {
            node = Some(
                tx.find_node(
                    node.map_or(redoxfs::TreePtr::root(), |node: TreeData<Node>| node.ptr()),
                    component,
                )
                .unwrap_or_else(|err| panic!("Failed to find {component}: {err}")),
            );
        }
        let node = node.unwrap();
        check_armv7_boot_stack_guard("path-resolved");
        println!("ARMV7: LOAD FILE PATH RESOLVED {}", path);

        let size = node.data().size();
        println!("ARMV7: LOAD FILE NODE SIZE path={} bytes={}", path, size);
        check_armv7_boot_stack_guard("node-size");

        print!("{}: 0/{} MiB", path, size / MIBI as u64);

        let ptr = os.alloc_zeroed_page_aligned(size as usize);
        if ptr.is_null() {
            panic!("Failed to allocate memory for {}", path);
        }
        check_armv7_boot_stack_guard("file-buffer-allocated");
        println!(
            "ARMV7: LOAD FILE BUFFER path={} address={:#X} bytes={}",
            path, ptr as usize, size
        );

        let slice = unsafe { slice::from_raw_parts_mut(ptr, size as usize) };

        let mut i = 0;
        for chunk in slice.chunks_mut(MIBI) {
            print!("\r{}: {}/{} MiB", path, i / MIBI as u64, size / MIBI as u64);
            check_armv7_boot_stack_guard("before-read-node-inner");
            println!(
                "ARMV7: LOAD FILE READ BEGIN path={} offset={} bytes={}",
                path,
                i,
                chunk.len()
            );
            let read = tx
                .read_node_inner(&node, i, chunk)
                .unwrap_or_else(|err| panic!("Failed to read `{}` file: {}", path, err));
            println!(
                "ARMV7: LOAD FILE READ RETURNED path={} offset={} bytes={}",
                path, i, read
            );
            check_armv7_boot_stack_guard("after-read-node-inner");
            i += read as u64;
        }
        println!("\r{}: {}/{} MiB", path, i / MIBI as u64, size / MIBI as u64);

        if filetype == Filetype::Elf {
            let magic = &slice[..4];
            if magic != b"\x7FELF" {
                panic!("{} has invalid magic number {:#X?}", path, magic);
            }
        } else if filetype == Filetype::Initfs {
            let magic = &slice[..8];
            if magic != b"RedoxFtw" {
                panic!("{} has invalid magic number {:#X?}", path, magic);
            }
        }

        Ok(slice)
    })
    .unwrap_or_else(|err| {
        panic!(
            "RedoxFS transaction failed while loading `{}`: {}",
            path, err
        )
    })
}

fn elf_entry(data: &[u8]) -> (u64, bool) {
    match (data[4], data[5]) {
        // 32-bit, little endian
        (1, 1) => (
            u32::from_le_bytes(
                <[u8; 4]>::try_from(&data[0x18..0x18 + 4]).expect("conversion cannot fail"),
            ) as u64,
            false,
        ),
        // 32-bit, big endian
        (1, 2) => (
            u32::from_be_bytes(
                <[u8; 4]>::try_from(&data[0x18..0x18 + 4]).expect("conversion cannot fail"),
            ) as u64,
            false,
        ),
        // 64-bit, little endian
        (2, 1) => (
            u64::from_le_bytes(
                <[u8; 8]>::try_from(&data[0x18..0x18 + 8]).expect("conversion cannot fail"),
            ),
            true,
        ),
        // 64-bit, big endian
        (2, 2) => (
            u64::from_be_bytes(
                <[u8; 8]>::try_from(&data[0x18..0x18 + 8]).expect("conversion cannot fail"),
            ),
            true,
        ),
        (ei_class, ei_data) => {
            panic!("Unsupported ELF EI_CLASS {} EI_DATA {}", ei_class, ei_data);
        }
    }
}

fn main(os: &impl Os) -> (usize, u64, KernelArgs) {
    println!(
        "Redox OS Bootloader {} on {}",
        env!("CARGO_PKG_VERSION"),
        os.name()
    );

    let hwdesc = os.hwdesc();
    println!("Hardware descriptor: {:x?}", hwdesc);
    let (hwdesc_base, hwdesc_size) = match hwdesc {
        OsHwDesc::Acpi(base, size) => (base, size),
        OsHwDesc::DeviceTree(base, size) => (base, size),
        OsHwDesc::NotFound => (0, 0),
    };

    let (mut fs, password_opt) = redoxfs(os);

    print!("RedoxFS ");
    for i in 0..fs.header.uuid().len() {
        if i == 4 || i == 6 || i == 8 || i == 10 {
            print!("-");
        }

        print!("{:>02x}", fs.header.uuid()[i]);
    }
    println!(": {} MiB", fs.header.size() / MIBI as u64);
    println!();

    let mut mode_opts = Vec::new();
    let mut live = cfg!(feature = "live");
    let mut edit_env = false;
    for output_i in 0..os.video_outputs() {
        if output_i > 0 {
            os.clear_text();
        }
        mode_opts.push(select_mode(os, output_i, &mut live, &mut edit_env));
    }

    let stack_size = 128 * KIBI;
    let stack_base = os.alloc_zeroed_page_aligned(stack_size);
    if stack_base.is_null() {
        panic!("Failed to allocate memory for stack");
    }

    let live_opt = if live {
        let size = fs.header.size();

        print!("live: 0/{} MiB", size / MIBI as u64);

        let ptr = os.alloc_zeroed_page_aligned(size as usize);
        if ptr.is_null() {
            panic!("Failed to allocate memory for live");
        }

        let live = unsafe { slice::from_raw_parts_mut(ptr, size as usize) };

        let mut i = 0;
        for chunk in live.chunks_mut(MIBI) {
            let mut failed = true;
            let mut num_attempts = 0;

            while failed {
                print!("\rlive: {}/{} MiB", i / MIBI as u64, size / MIBI as u64);
                i += unsafe {
                    let increment = fs
                        .disk
                        .read_at(fs.block + i / redoxfs::BLOCK_SIZE, chunk)
                        .map(|e| {
                            failed = false;
                            e
                        })
                        .unwrap_or_else(|e| {
                            if num_attempts > 25 {
                                panic!("Failed to read load live image due to {:?}", e);
                            }
                            0
                        }) as u64;
                    num_attempts += 1;
                    increment
                };
            }
        }
        println!("\rlive: {}/{} MiB", i / MIBI as u64, size / MIBI as u64);

        println!("Switching to live disk");
        unsafe {
            LIVE_OPT = Some((fs.block, slice::from_raw_parts_mut(ptr, size as usize)));
        }

        area_add(OsMemoryEntry {
            base: live.as_ptr() as u64,
            size: live.len() as u64,
            kind: OsMemoryKind::Reserved,
        });

        Some(live)
    } else {
        None
    };

    let (kernel, kernel_entry) = {
        let kernel = load_to_memory(os, &mut fs, "usr/lib/boot/kernel", Filetype::Elf);
        let (kernel_entry, kernel_64bit) = elf_entry(kernel);
        unsafe {
            KERNEL_64BIT = kernel_64bit;
        }
        (kernel, kernel_entry)
    };

    let (bootstrap_size, bootstrap_base) = {
        let initfs_slice = load_to_memory(os, &mut fs, "usr/lib/boot/initfs", Filetype::Initfs);

        let memory = unsafe {
            let total_size = initfs_slice.len().next_multiple_of(4096);
            let ptr = os.alloc_zeroed_page_aligned(total_size);
            assert!(!ptr.is_null(), "failed to allocate bootstrap+initfs memory");
            core::slice::from_raw_parts_mut(ptr, total_size)
        };
        memory[..initfs_slice.len()].copy_from_slice(initfs_slice);

        (memory.len() as u64, memory.as_mut_ptr() as u64)
    };

    let max_env_size = 64 * KIBI;
    let mut env_size = max_env_size;
    let env_base = os.alloc_zeroed_page_aligned(env_size);
    if env_base.is_null() {
        panic!("Failed to allocate memory for stack");
    }

    // Select the final video modes before taking the UEFI memory-map snapshot
    // used to build the AArch64 page tables. SetMode may change the framebuffer
    // address and its cacheability descriptors.
    for (output_i, mode_opt) in mode_opts.iter_mut().enumerate() {
        if let Some(mode) = mode_opt {
            os.set_video_mode(output_i, mode);
        }
    }

    let page_phys = unsafe { paging_create(os, kernel.as_ptr() as u64, kernel.len() as u64) }
        .expect("Failed to set up paging");

    {
        let mut w = SliceWriter {
            slice: unsafe { slice::from_raw_parts_mut(env_base, max_env_size) },
            i: 0,
        };

        match hwdesc {
            OsHwDesc::Acpi(addr, size) => {
                writeln!(w, "RSDP_ADDR={addr:016x}").unwrap();
                writeln!(w, "RSDP_SIZE={size:016x}").unwrap();
            }
            OsHwDesc::DeviceTree(addr, size) => {
                writeln!(w, "DTB_ADDR={addr:016x}").unwrap();
                writeln!(w, "DTB_SIZE={size:016x}").unwrap();
            }
            OsHwDesc::NotFound => {}
        }

        if let Some(live) = live_opt {
            writeln!(w, "DISK_LIVE_ADDR={:016x}", live.as_ptr() as usize).unwrap();
            writeln!(w, "DISK_LIVE_SIZE={:016x}", live.len()).unwrap();
            writeln!(w, "REDOXFS_BLOCK={:016x}", 0).unwrap();
        } else {
            writeln!(w, "REDOXFS_BLOCK={:016x}", fs.block).unwrap();
        }
        write!(w, "REDOXFS_UUID=").unwrap();
        for i in 0..fs.header.uuid().len() {
            if i == 4 || i == 6 || i == 8 || i == 10 {
                write!(w, "-").unwrap();
            }

            write!(w, "{:>02x}", fs.header.uuid()[i]).unwrap();
        }
        writeln!(w).unwrap();
        if let Some(password) = password_opt {
            writeln!(
                w,
                "REDOXFS_PASSWORD_ADDR={:016x}",
                password.as_ptr() as usize
            )
            .unwrap();
            writeln!(w, "REDOXFS_PASSWORD_SIZE={:016x}", password.len()).unwrap();
        }

        #[cfg(target_arch = "riscv64")]
        {
            let boot_hartid = os::efi_get_boot_hartid()
                .expect("Could not retrieve boot hart id from EFI implementation!");
            writeln!(w, "BOOT_HART_ID={:016x}", boot_hartid).unwrap();
        }
        if edit_env {
            editor::edit_env(os, env_base, &mut w.i, max_env_size);
        }

        for output_i in 0..os.video_outputs() {
            if let Some(mode) = mode_opts[output_i] {
                if output_i == 0 {
                    let virt = unsafe {
                        paging_framebuffer(
                            os,
                            page_phys,
                            mode.base,
                            (mode.stride * mode.height * 4) as u64,
                        )
                    }
                    .expect("Failed to map framebuffer");

                    writeln!(w, "FRAMEBUFFER_ADDR={:016x}", mode.base).unwrap();
                    writeln!(w, "FRAMEBUFFER_VIRT={virt:016x}").unwrap();
                    writeln!(w, "FRAMEBUFFER_WIDTH={:016x}", mode.width).unwrap();
                    writeln!(w, "FRAMEBUFFER_HEIGHT={:016x}", mode.height).unwrap();
                    writeln!(w, "FRAMEBUFFER_STRIDE={:016x}", mode.stride).unwrap();
                } else {
                    writeln!(
                        w,
                        "FRAMEBUFFER{}={:#x},{},{},{}",
                        output_i, mode.base, mode.width, mode.height, mode.stride,
                    )
                    .unwrap();
                }
            }
        }
        env_size = w.i;
    }

    #[allow(static_mut_refs)]
    #[cfg(target_arch = "arm")]
    let (kernel_base, kernel_size) = arch::armv7::kernel_physical_range()
        .expect("ARMv7 paging did not publish the loaded kernel physical range");
    #[cfg(not(target_arch = "arm"))]
    let (kernel_base, kernel_size) = (kernel.as_ptr() as u64, kernel.len() as u64);

    let args = KernelArgs {
        // Describe the copied PT_LOAD image, not the temporary ELF file buffer.
        kernel_base,
        kernel_size,
        stack_base: stack_base as u64,
        stack_size: stack_size as u64,
        env_base: env_base as u64,
        env_size: env_size as u64,
        hwdesc_base,
        hwdesc_size,
        areas_base: ptr::addr_of!(AREAS).cast::<OsMemoryEntry>() as u64,
        areas_size: {
            #[cfg(target_arch = "arm")]
            {
                unsafe { (AREAS_LEN * mem::size_of::<OsMemoryEntry>()) as u64 }
            }
            #[cfg(not(target_arch = "arm"))]
            {
                (AREAS_CAPACITY * mem::size_of::<OsMemoryEntry>()) as u64
            }
        },
        bootstrap_base,
        bootstrap_size,
    };

    // Keep the ARMv7 preflight adjacent to the final producer of KernelArgs.
    // This validates the physical handoff ranges; it does not configure LPAE.
    #[cfg(target_arch = "arm")]
    arch::armv7::validate_kernel_args(&args).expect("Invalid ARMv7 kernel handoff");

    (page_phys, kernel_entry, args)
}
