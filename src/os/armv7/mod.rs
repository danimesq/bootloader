//! Headless ARMv7-A platform backends.
//!
//! QEMU virt uses PL011 plus FDT-discovered VirtIO-MMIO. Allwinner H3 uses
//! UART0 and a read-only RedoxFS image staged in RAM by U-Boot. Both enter
//! with the MMU and caches disabled, but have separate entry/linker paths.

use alloc::alloc::{GlobalAlloc, Layout};
use core::{
    ptr,
    sync::atomic::{AtomicUsize, Ordering},
};

use redoxfs::Disk;
use syscall::{EIO, Error};

use crate::{
    armv7_memory::{self, MemoryEntry, MemoryKind},
    armv7_ramdisk::RamBackedDisk,
    armv7_virtio::{RedoxFsVirtioDisk, VirtioMmioBlock, VirtioQueueMemory, probe_block_device},
    fdt::{FdtError, PhysicalRange, ValidatedFdt},
    logger::LOGGER,
    os::{Os, OsHwDesc, OsKey, OsVideoMode},
};

#[macro_use]
mod macros;
pub(crate) mod serial;
pub(crate) mod serial_h3;

const PAGE_SIZE: usize = 4096;
const FDT_CAPACITY: usize = QEMU_DTB_WINDOW_SIZE as usize;
const MEMORY_MAP_CAPACITY: usize = 1024;
const QEMU_DTB_BASE: u64 = 0x4000_0000;
const QEMU_DTB_WINDOW_SIZE: u64 = 0x0010_0000;
const MAX_HEAP_SIZE: usize = 128 * 1024 * 1024;
const RESERVED_TAIL_SIZE: usize = 16 * 1024 * 1024;
const KERNEL_DIRECT_MAP_LIMIT: u64 = 0x8000_0000;
// The paired kernel layout reserves VA 0xE000_0000 for its heap. With
// PHYS_OFFSET=0x8000_0000, only the first 512 MiB at H3 PA 0x4000_0000
// can be exposed through the contiguous direct map (VA 0xC000_0000..0xE000_0000).
const H3_KERNEL_DIRECT_MAP_END: u64 = 0x6000_0000;

#[repr(C, align(4096))]
struct FdtStorage([u8; FDT_CAPACITY]);

static mut FDT_COPY: FdtStorage = FdtStorage([0; FDT_CAPACITY]);
static mut PREBOOT_MEMORY_MAP: [MemoryEntry; MEMORY_MAP_CAPACITY] = [MemoryEntry {
    base: 0,
    size: 0,
    kind: MemoryKind::Null,
}; MEMORY_MAP_CAPACITY];
static mut VIRTIO_QUEUE: VirtioQueueMemory = VirtioQueueMemory::ZERO;

static HEAP_START: AtomicUsize = AtomicUsize::new(0);
static HEAP_NEXT: AtomicUsize = AtomicUsize::new(0);
static HEAP_END: AtomicUsize = AtomicUsize::new(0);

static mut FDT_BASE: u64 = 0;
static mut FDT_SIZE: usize = 0;
static mut FDT_SOURCE_BASE: u64 = 0;
static mut FDT_SOURCE_SIZE: usize = 0;
static mut QEMU_DTB_FALLBACK: bool = false;
static mut ACTIVE_H3_PLATFORM: bool = false;
static mut H3_RAMDISK_RANGE: PhysicalRange = PhysicalRange { base: 0, size: 0 };

#[global_allocator]
static ARMV7_ALLOCATOR: BumpAllocator = BumpAllocator;

struct BumpAllocator;

unsafe impl GlobalAlloc for BumpAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if layout.size() == 0 {
            return layout.align() as *mut u8;
        }

        let heap_end = HEAP_END.load(Ordering::Acquire);
        if heap_end == 0 {
            return ptr::null_mut();
        }

        let mut current = HEAP_NEXT.load(Ordering::Relaxed);
        loop {
            let aligned = match current.checked_add(layout.align() - 1) {
                Some(value) => value & !(layout.align() - 1),
                None => return ptr::null_mut(),
            };
            let next = match aligned.checked_add(layout.size()) {
                Some(value) if value <= heap_end => value,
                _ => return ptr::null_mut(),
            };

            match HEAP_NEXT.compare_exchange_weak(
                current,
                next,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => return aligned as *mut u8,
                Err(observed) => current = observed,
            }
        }
    }

    unsafe fn dealloc(&self, _pointer: *mut u8, _layout: Layout) {
        // Bootloader allocations are retained until handoff. The final memory
        // map reserves the complete bump-allocated prefix.
    }
}

fn initialize_heap(base: usize, size: usize) -> Result<(), &'static str> {
    let end = base.checked_add(size).ok_or("heap range overflow")?;
    if base == 0 || base % PAGE_SIZE != 0 || end > KERNEL_DIRECT_MAP_LIMIT as usize {
        return Err("heap must be page-aligned and inside the ARMv7 direct-map window");
    }
    if HEAP_END
        .compare_exchange(0, end, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return Err("ARMv7 heap was initialized more than once");
    }
    HEAP_START.store(base, Ordering::Release);
    HEAP_NEXT.store(base, Ordering::Release);
    Ok(())
}

/// Physical interval from the allocator base through its current high-water mark.
pub(crate) fn heap_used_range() -> PhysicalRange {
    let start = HEAP_START.load(Ordering::Acquire);
    let next = HEAP_NEXT.load(Ordering::Acquire);
    PhysicalRange {
        base: start as u64,
        size: next.saturating_sub(start) as u64,
    }
}

pub(crate) fn heap_bounds() -> (u64, u64) {
    (
        HEAP_START.load(Ordering::Acquire) as u64,
        HEAP_END.load(Ordering::Acquire) as u64,
    )
}

pub(crate) fn fdt_region() -> (u64, usize) {
    unsafe { (FDT_BASE, FDT_SIZE) }
}

pub(crate) fn fdt_bytes() -> &'static [u8] {
    let (base, size) = fdt_region();
    unsafe { core::slice::from_raw_parts(base as *const u8, size) }
}

/// Physical source DTB range, retained for the complete handoff lifetime.
pub(crate) fn fdt_source_region() -> PhysicalRange {
    unsafe {
        PhysicalRange {
            base: FDT_SOURCE_BASE,
            size: FDT_SOURCE_SIZE as u64,
        }
    }
}

pub(crate) fn qemu_dtb_fallback() -> bool {
    unsafe { QEMU_DTB_FALLBACK }
}

unsafe extern "C" {
    static __image_start: u8;
    static __image_end: u8;
}

fn image_range() -> Result<PhysicalRange, &'static str> {
    let start = unsafe { ptr::addr_of!(__image_start) as u64 };
    let end = unsafe { ptr::addr_of!(__image_end) as u64 };
    let size = end
        .checked_sub(start)
        .filter(|size| *size > 0)
        .ok_or("invalid linker image range")?;
    Ok(PhysicalRange { base: start, size })
}

fn read_fdt_size(source_base: u64) -> Result<usize, &'static str> {
    if source_base == 0 || source_base & 7 != 0 || source_base >= (1u64 << 40) {
        return Err("invalid or unaligned FDT address");
    }
    let header = unsafe { core::slice::from_raw_parts(source_base as *const u8, 8) };
    if header[..4] != [0xD0, 0x0D, 0xFE, 0xED] {
        return Err("FDT magic is absent at the boot-protocol address");
    }
    let size = u32::from_be_bytes(header[4..8].try_into().unwrap()) as usize;
    println!(
        "ARMV7: FDT SOURCE={:#010X} TOTALSIZE={:#X} CAPACITY={:#X}",
        source_base, size, FDT_CAPACITY
    );
    if size < 40 {
        return Err("FDT total size is smaller than the 40-byte header");
    }
    if size > FDT_CAPACITY {
        return Err("FDT total size exceeds the retained-buffer capacity");
    }
    Ok(size)
}

fn copy_fdt(source_base: u64) -> Result<(u64, usize), &'static str> {
    let size = read_fdt_size(source_base)?;
    let source = unsafe { core::slice::from_raw_parts(source_base as *const u8, size) };
    let validated = ValidatedFdt::new(source, source_base).map_err(FdtError::as_str)?;

    let destination_pointer = unsafe { ptr::addr_of_mut!(FDT_COPY.0).cast::<u8>() };
    let destination = unsafe { core::slice::from_raw_parts_mut(destination_pointer, FDT_CAPACITY) };
    let destination_base = destination_pointer as u64;
    let preserved = validated
        .preserve_into(destination_base, destination)
        .map_err(FdtError::as_str)?;

    unsafe {
        FDT_BASE = preserved.destination_base;
        FDT_SIZE = preserved.size;
        FDT_SOURCE_BASE = source_base;
        FDT_SOURCE_SIZE = size;
    }
    Ok((preserved.destination_base, preserved.size))
}

fn choose_heap(
    fdt_bytes: &[u8],
    fdt_base: u64,
    qemu_fallback: bool,
    image: PhysicalRange,
    source_fdt: PhysicalRange,
    ramdisk: Option<PhysicalRange>,
) -> Result<(), &'static str> {
    let mut reservations = [PhysicalRange { base: 0, size: 0 }; 5];
    let mut reservation_count = 0;
    reservations[reservation_count] = image;
    reservation_count += 1;
    reservations[reservation_count] = source_fdt;
    reservation_count += 1;
    if qemu_fallback {
        reservations[reservation_count] = PhysicalRange {
            base: QEMU_DTB_BASE,
            size: QEMU_DTB_WINDOW_SIZE,
        };
        reservation_count += 1;
    }
    if let Some(ramdisk) = ramdisk {
        reservations[reservation_count] = ramdisk;
        reservation_count += 1;
    }
    // Keep the upper 512 MiB of QEMU's 1 GiB H3 DRAM out of the allocator.
    // The paired kernel's contiguous PHYS_OFFSET map ends at VA 0xE000_0000.
    if unsafe { ACTIVE_H3_PLATFORM } {
        reservations[reservation_count] = PhysicalRange {
            base: H3_KERNEL_DIRECT_MAP_END,
            size: KERNEL_DIRECT_MAP_LIMIT - H3_KERNEL_DIRECT_MAP_END,
        };
        reservation_count += 1;
    }

    let map_pointer = unsafe { ptr::addr_of_mut!(PREBOOT_MEMORY_MAP).cast::<MemoryEntry>() };
    let map = unsafe { core::slice::from_raw_parts_mut(map_pointer, MEMORY_MAP_CAPACITY) };
    let summary =
        armv7_memory::build_from_fdt(fdt_bytes, fdt_base, &reservations[..reservation_count], map)
            .map_err(|error| {
                println!("ARMV7: FDT MEMORY MAP ERROR: {}", error.as_str());
                "could not build the initial FDT memory map"
            })?;

    // A reservation is clipped to declared RAM by the map builder. Require
    // the complete RAM-backed disk to appear as Reserved, otherwise a bad
    // U-Boot address could point outside RAM while still passing range checks.
    if let Some(ramdisk) = ramdisk {
        let disk_end = ramdisk
            .base
            .checked_add(ramdisk.size)
            .ok_or("RAM-backed RedoxFS range overflow")?;
        let mut covered_until = ramdisk.base;
        for entry in &map[..summary.entries] {
            if entry.kind != MemoryKind::Reserved {
                continue;
            }
            let entry_end = entry
                .base
                .checked_add(entry.size)
                .ok_or("reserved RAM range overflow")?;
            if entry_end <= covered_until {
                continue;
            }
            if entry.base > covered_until {
                break;
            }
            covered_until = entry_end.min(disk_end);
            if covered_until == disk_end {
                break;
            }
        }
        if covered_until != disk_end {
            return Err("RAM-backed RedoxFS image is not fully contained in FDT-declared RAM");
        }
    }

    let mut largest = None;
    for entry in &map[..summary.entries] {
        if entry.kind != MemoryKind::Free {
            continue;
        }
        let end = entry
            .base
            .checked_add(entry.size)
            .ok_or("free RAM range overflow")?;
        if end > KERNEL_DIRECT_MAP_LIMIT {
            continue;
        }
        if largest.is_none_or(|current: PhysicalRange| entry.size > current.size) {
            largest = Some(PhysicalRange {
                base: entry.base,
                size: entry.size,
            });
        }
    }

    let free = largest.ok_or("FDT exposes no Free RAM below the 2 GiB ARMv7 direct-map limit")?;
    let heap_size = free
        .size
        .min(MAX_HEAP_SIZE as u64)
        .checked_sub(RESERVED_TAIL_SIZE as u64)
        .ok_or("not enough RAM remains for the bootloader heap and kernel")?;
    if heap_size < 32 * 1024 * 1024 {
        return Err("less than 32 MiB is available for the ARMv7 boot heap");
    }

    initialize_heap(free.base as usize, heap_size as usize)
}

fn physical_ranges_overlap(a: PhysicalRange, b: PhysicalRange) -> bool {
    let a_end = a.base.saturating_add(a.size);
    let b_end = b.base.saturating_add(b.size);
    a.base < b_end && b.base < a_end
}

fn cpu_has_lpae() -> bool {
    let id_mmfr0: u32;
    unsafe {
        core::arch::asm!(
            "mrc p15, 0, {value}, c0, c1, 4",
            value = out(reg) id_mmfr0,
            options(nomem, nostack, preserves_flags)
        );
    }
    (id_mmfr0 & 0xF) >= 5
}

fn require_disabled_mmu_and_caches() -> Result<(), &'static str> {
    let sctlr: u32;
    unsafe {
        core::arch::asm!(
            "mrc p15, 0, {value}, c1, c0, 0",
            value = out(reg) sctlr,
            options(nomem, nostack, preserves_flags)
        );
    }
    if sctlr & ((1 << 0) | (1 << 2) | (1 << 12)) != 0 {
        return Err("entry requires SCTLR.M, SCTLR.C and SCTLR.I to be clear");
    }
    Ok(())
}

pub struct OsArmv7 {
    virtio_mmio: Option<PhysicalRange>,
    ramdisk: Option<RamBackedDisk>,
    fdt_base: u64,
    fdt_size: usize,
}

impl OsArmv7 {
    pub(crate) fn new(fdt_argument: u32) -> Result<Self, &'static str> {
        Self::new_with_storage(fdt_argument, None)
    }

    pub(crate) fn new_h3(
        fdt_argument: u32,
        ramdisk_base: u64,
        ramdisk_size: u64,
    ) -> Result<Self, &'static str> {
        let ramdisk = RamBackedDisk::new(ramdisk_base, ramdisk_size)?;
        Self::new_with_storage(fdt_argument, Some(ramdisk))
    }

    fn new_with_storage(
        fdt_argument: u32,
        ramdisk: Option<RamBackedDisk>,
    ) -> Result<Self, &'static str> {
        require_disabled_mmu_and_caches()?;
        if !cpu_has_lpae() {
            return Err("CPU does not advertise ARMv7 LPAE in ID_MMFR0.VMSA");
        }

        let h3_platform = ramdisk.is_some();
        unsafe {
            ACTIVE_H3_PLATFORM = h3_platform;
            H3_RAMDISK_RANGE = ramdisk.map_or(PhysicalRange { base: 0, size: 0 }, |disk| {
                disk.physical_range()
            });
        }

        let qemu_fallback = !h3_platform && fdt_argument == 0;
        if h3_platform && fdt_argument == 0 {
            return Err("Allwinner H3 production boot requires a U-Boot FDT address");
        }
        let source_base = if qemu_fallback {
            QEMU_DTB_BASE
        } else {
            u64::from(fdt_argument)
        };
        let (fdt_base, fdt_size) = copy_fdt(source_base)?;
        unsafe {
            QEMU_DTB_FALLBACK = qemu_fallback;
        }

        let image = image_range()?;
        let source_fdt = fdt_source_region();
        let ramdisk_range = ramdisk.map(|disk| disk.physical_range());
        if let Some(disk_range) = ramdisk_range {
            if physical_ranges_overlap(disk_range, image) {
                return Err("RAM-backed RedoxFS image overlaps the H3 loader image");
            }
            if physical_ranges_overlap(disk_range, source_fdt) {
                return Err("RAM-backed RedoxFS image overlaps the source FDT");
            }
        }
        let fdt_bytes = unsafe { core::slice::from_raw_parts(fdt_base as *const u8, fdt_size) };
        choose_heap(
            fdt_bytes,
            fdt_base,
            qemu_fallback,
            image,
            source_fdt,
            ramdisk_range,
        )?;

        let validated = ValidatedFdt::new(fdt_bytes, fdt_base).map_err(FdtError::as_str)?;
        let description = validated.memory_description().map_err(FdtError::as_str)?;
        let virtio_mmio = if h3_platform {
            None
        } else {
            Some(
                unsafe { probe_block_device(description.virtio_mmio()) }
                    .ok_or("FDT contains no accessible VirtIO-MMIO block device")?,
            )
        };

        println!(
            "ARMV7: FDT PRESERVED AT {:#010X}, {} BYTES",
            fdt_base, fdt_size
        );
        println!(
            "ARMV7: HEAP {:#010X}..{:#010X}",
            heap_bounds().0,
            heap_bounds().1
        );
        if let Some(range) = virtio_mmio {
            println!(
                "ARMV7: VIRTIO-MMIO {:#010X} SIZE {:#X}",
                range.base, range.size
            );
        }
        if let Some(range) = ramdisk_range {
            println!(
                "ARMV7: H3 RAM-BACKED REDOXFS BASE={:#010X} SIZE={:#X}",
                range.base, range.size
            );
        }

        Ok(Self {
            virtio_mmio,
            ramdisk,
            fdt_base,
            fdt_size,
        })
    }
}

enum RedoxFsArmv7Storage {
    Virtio(RedoxFsVirtioDisk<'static>),
    RamBacked(RamBackedDisk),
}

/// Public associated type for the `Os` trait. Its storage remains private so
/// the implementation details of the H3 and QEMU disks do not leak.
pub struct RedoxFsArmv7Disk {
    storage: RedoxFsArmv7Storage,
}

impl RedoxFsArmv7Disk {
    fn virtio(disk: RedoxFsVirtioDisk<'static>) -> Self {
        Self {
            storage: RedoxFsArmv7Storage::Virtio(disk),
        }
    }

    fn ram_backed(disk: RamBackedDisk) -> Self {
        Self {
            storage: RedoxFsArmv7Storage::RamBacked(disk),
        }
    }
}

impl redoxfs::Disk for RedoxFsArmv7Disk {
    unsafe fn read_at(&mut self, block: u64, buffer: &mut [u8]) -> syscall::Result<usize> {
        match &mut self.storage {
            RedoxFsArmv7Storage::Virtio(disk) => unsafe { disk.read_at(block, buffer) },
            RedoxFsArmv7Storage::RamBacked(disk) => unsafe { disk.read_at(block, buffer) },
        }
    }

    unsafe fn write_at(&mut self, block: u64, buffer: &[u8]) -> syscall::Result<usize> {
        match &mut self.storage {
            RedoxFsArmv7Storage::Virtio(disk) => unsafe { disk.write_at(block, buffer) },
            RedoxFsArmv7Storage::RamBacked(disk) => unsafe { disk.write_at(block, buffer) },
        }
    }

    fn size(&mut self) -> syscall::Result<u64> {
        match &mut self.storage {
            RedoxFsArmv7Storage::Virtio(disk) => disk.size(),
            RedoxFsArmv7Storage::RamBacked(disk) => disk.size(),
        }
    }
}

fn identity_dma_buffer(pointer: *const u8, length: usize) -> Option<u64> {
    // This conversion is valid only because boot() rejects SCTLR.M != 0
    // before constructing the allocator or attaching the VirtIO device.
    let start = pointer as usize as u64;
    let end = start.checked_add(length as u64)?;
    if start == 0 || end > KERNEL_DIRECT_MAP_LIMIT {
        return None;
    }
    Some(start)
}

impl Os for OsArmv7 {
    type D = RedoxFsArmv7Disk;
    type V = core::iter::Empty<OsVideoMode>;

    fn name(&self) -> &str {
        if is_h3_platform() {
            "armv7/Allwinner H3"
        } else {
            "armv7/QEMU virt"
        }
    }

    fn alloc_zeroed_page_aligned(&self, size: usize) -> *mut u8 {
        let layout = Layout::from_size_align(size.max(1), PAGE_SIZE)
            .expect("invalid page-aligned ARMv7 allocation");
        let pointer = unsafe { ARMV7_ALLOCATOR.alloc_zeroed(layout) };
        assert!(!pointer.is_null(), "ARMv7 physical allocator exhausted");
        pointer
    }

    fn page_size(&self) -> usize {
        PAGE_SIZE
    }

    fn filesystem(
        &self,
        password_opt: Option<&[u8]>,
    ) -> syscall::Result<redoxfs::FileSystem<Self::D>> {
        let disk = if let Some(ramdisk) = self.ramdisk {
            println!("ARMV7: H3 RAM-BACKED REDOXFS ATTACH OK");
            RedoxFsArmv7Disk::ram_backed(ramdisk)
        } else {
            let range = self.virtio_mmio.ok_or_else(|| Error::new(EIO))?;
            let queue_pointer = unsafe { ptr::addr_of_mut!(VIRTIO_QUEUE) };
            let queue = unsafe { &mut *queue_pointer };
            println!("ARMV7: FILESYSTEM VIRTIO ATTACH BEGIN");
            let device = match unsafe {
                VirtioMmioBlock::attach(range.base as usize, queue, queue_pointer as u64)
            } {
                Ok(device) => device,
                Err(error) => {
                    println!("ARMV7: FILESYSTEM VIRTIO ATTACH FAILED: {:?}", error);
                    return Err(Error::new(EIO));
                }
            };
            println!(
                "ARMV7: FILESYSTEM VIRTIO ATTACH OK CAPACITY={}",
                device.capacity_sectors()
            );
            RedoxFsArmv7Disk::virtio(RedoxFsVirtioDisk::new(device, identity_dma_buffer))
        };
        println!("ARMV7: FILESYSTEM REDOXFS OPEN BEGIN");
        let result = redoxfs::FileSystem::open(disk, password_opt, Some(0), false);
        println!(
            "ARMV7: FILESYSTEM REDOXFS OPEN RETURNED ok={}",
            result.is_ok()
        );
        result
    }

    fn hwdesc(&self) -> OsHwDesc {
        OsHwDesc::DeviceTree(self.fdt_base, self.fdt_size as u64)
    }

    fn video_outputs(&self) -> usize {
        0
    }

    fn video_modes(&self, _output_i: usize) -> Self::V {
        core::iter::empty()
    }

    fn set_video_mode(&self, _output_i: usize, _mode: &mut OsVideoMode) {}

    fn best_resolution(&self, _output_i: usize) -> Option<(u32, u32)> {
        None
    }

    fn get_key(&self) -> OsKey {
        match console_read_byte() {
            b'\r' | b'\n' => OsKey::Enter,
            8 | 127 => OsKey::Backspace,
            byte if byte.is_ascii() => OsKey::Char(byte as char),
            _ => OsKey::Other,
        }
    }

    fn clear_text(&self) {
        print!("\x1B[2J\x1B[H");
    }

    fn get_text_position(&self) -> (usize, usize) {
        (0, 0)
    }

    fn set_text_position(&self, x: usize, y: usize) {
        print!("\x1B[{};{}H", y + 1, x + 1);
    }

    fn set_text_highlight(&self, highlight: bool) {
        print!("{}", if highlight { "\x1B[7m" } else { "\x1B[0m" });
    }
}

pub(crate) fn is_h3_platform() -> bool {
    unsafe { ACTIVE_H3_PLATFORM }
}

pub(crate) fn set_h3_platform() {
    unsafe {
        ACTIVE_H3_PLATFORM = true;
    }
}

pub(crate) fn ramdisk_region() -> Option<PhysicalRange> {
    let range = unsafe { H3_RAMDISK_RANGE };
    (range.size != 0).then_some(range)
}

pub(crate) fn uart_region() -> PhysicalRange {
    if is_h3_platform() {
        PhysicalRange {
            base: 0x01C2_8000,
            size: 0x1000,
        }
    } else {
        PhysicalRange {
            base: 0x0900_0000,
            size: 0x1000,
        }
    }
}

pub(crate) fn console_initialize() {
    if is_h3_platform() {
        serial_h3::initialize();
    } else {
        serial::initialize();
    }
}

pub(crate) fn console_write_fmt(arguments: core::fmt::Arguments<'_>) {
    if is_h3_platform() {
        serial_h3::write_fmt(arguments);
    } else {
        serial::write_fmt(arguments);
    }
}

fn console_read_byte() -> u8 {
    if is_h3_platform() {
        serial_h3::read_byte()
    } else {
        serial::read_byte()
    }
}

pub(crate) fn boot(fdt_argument: u32) -> ! {
    if require_disabled_mmu_and_caches().is_err() {
        halt();
    }
    unsafe {
        ACTIVE_H3_PLATFORM = false;
    }
    console_initialize();
    println!("ARMV7: PRODUCTION LOADER ENTRY");
    LOGGER.init();

    let os = match OsArmv7::new(fdt_argument) {
        Ok(os) => os,
        Err(error) => {
            println!("ARMV7: BOOT SETUP FAILED: {}", error);
            halt();
        }
    };
    boot_kernel(os)
}

pub(crate) fn boot_h3(fdt_argument: u32, ramdisk_base: u64, ramdisk_size: u64) -> ! {
    if require_disabled_mmu_and_caches().is_err() {
        halt();
    }
    unsafe {
        ACTIVE_H3_PLATFORM = true;
    }
    console_initialize();
    println!("ARMV7: H3 PRODUCTION LOADER ENTRY");
    LOGGER.init();

    let os = match OsArmv7::new_h3(fdt_argument, ramdisk_base, ramdisk_size) {
        Ok(os) => os,
        Err(error) => {
            println!("ARMV7: H3 BOOT SETUP FAILED: {}", error);
            halt();
        }
    };
    boot_kernel(os)
}

fn boot_kernel(mut os: OsArmv7) -> ! {
    let (page_table, kernel_entry, arguments) = crate::main(&mut os);
    println!(
        "ARMV7: HANDOFF READY ENTRY={:#010X} TTBR0={:#010X}",
        kernel_entry, page_table
    );

    // KernelArgs must survive the kernel's own TTBR switch. A local variable
    // here would live in the loader image/stack, which the final kernel page
    // tables do not promise to retain. Store it at the start of the already
    // reserved boot-stack allocation; the kernel maps that range at
    // PHYS_OFFSET + PA and therefore can safely dereference this virtual alias.
    let arguments_physical = arguments.stack_base;
    let arguments_virtual =
        crate::arch::armv7::kernel_args_virtual_address(arguments.stack_base, arguments.stack_size)
            .unwrap_or_else(|error| {
                println!("ARMV7: INVALID KERNEL_ARGS STORAGE: {:?}", error);
                halt();
            });
    unsafe {
        ptr::write(
            arguments_physical as usize as *mut crate::KernelArgs,
            arguments,
        );
    }
    println!(
        "ARMV7: KERNEL_ARGS PHYSICAL={:#010X} VIRTUAL={:#010X}",
        arguments_physical, arguments_virtual
    );

    if kernel_entry > u32::MAX as u64 {
        println!("ARMV7: KERNEL ENTRY DOES NOT FIT AARCH32");
        halt();
    }

    unsafe {
        crate::armv7_handoff::armv7_lpae_enter(
            kernel_entry as u32,
            arguments_virtual,
            page_table as u64,
        );
    }
}

fn halt() -> ! {
    loop {
        unsafe {
            core::arch::asm!("wfi", options(nomem, nostack, preserves_flags));
        }
    }
}

#[cfg(all(target_arch = "arm", not(test)))]
#[panic_handler]
fn panic(info: &core::panic::PanicInfo<'_>) -> ! {
    console_initialize();
    println!("ARMV7: PANIC: {}", info);
    halt()
}
