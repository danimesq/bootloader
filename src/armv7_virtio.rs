//! Small, synchronous VirtIO-MMIO v2 block reader for ARMv7.
//!
//! The caller discovers the MMIO base from the FDT and supplies DMA-visible,
//! physically contiguous queue memory. The data buffer passed to read_sectors
//! must also be physically contiguous and its physical address must be known.

use core::{
    ptr::{self, NonNull},
    sync::atomic::{Ordering, compiler_fence},
};

const VIRTIO_MAGIC: u32 = 0x7472_6976;
const VIRTIO_VERSION_MMIO_2: u32 = 2;
const VIRTIO_DEVICE_BLOCK: u32 = 2;
const VIRTIO_FEATURE_VERSION_1: u32 = 1;
const VIRTIO_QUEUE_SIZE: usize = 8;
const VIRTIO_BLOCK_SECTOR_SIZE: usize = 512;
const MAX_POLL_ITERATIONS: usize = 1_000_000;

const REG_MAGIC_VALUE: usize = 0x000;
const REG_VERSION: usize = 0x004;
const REG_DEVICE_ID: usize = 0x008;
const REG_DEVICE_FEATURES: usize = 0x010;
const REG_DEVICE_FEATURES_SEL: usize = 0x014;
const REG_DRIVER_FEATURES: usize = 0x020;
const REG_DRIVER_FEATURES_SEL: usize = 0x024;
const REG_QUEUE_SEL: usize = 0x030;
const REG_QUEUE_NUM_MAX: usize = 0x034;
const REG_QUEUE_NUM: usize = 0x038;
const REG_QUEUE_READY: usize = 0x044;
const REG_QUEUE_NOTIFY: usize = 0x050;
const REG_INTERRUPT_STATUS: usize = 0x060;
const REG_INTERRUPT_ACK: usize = 0x064;
const REG_STATUS: usize = 0x070;
const REG_QUEUE_DESC_LOW: usize = 0x080;
const REG_QUEUE_DRIVER_LOW: usize = 0x090;
const REG_QUEUE_DEVICE_LOW: usize = 0x0A0;
const REG_CONFIG_GENERATION: usize = 0x0FC;
const REG_CONFIG_CAPACITY_LOW: usize = 0x100;
const REG_CONFIG_CAPACITY_HIGH: usize = 0x104;

const STATUS_ACKNOWLEDGE: u32 = 1;
const STATUS_DRIVER: u32 = 2;
const STATUS_DRIVER_OK: u32 = 4;
const STATUS_FEATURES_OK: u32 = 8;
const STATUS_FAILED: u32 = 128;

// The production loader has a direct PL011 print macro. Keep this
// feature-gated because the standalone entry shim builds without the OS
// console and without the optional bootloader dependencies.
macro_rules! virtio_log {
    ($($arg:tt)*) => {{
        #[cfg(all(feature = "bootloader", target_arch = "arm"))]
        {
            crate::print!($($arg)*);
            crate::print!("\n");
        }
    }};
}

const DESC_F_NEXT: u16 = 1;
const DESC_F_WRITE: u16 = 2;
const REQUEST_TYPE_IN: u32 = 0;

#[inline]
fn dma_publish_barrier() {
    compiler_fence(Ordering::Release);
    #[cfg(target_arch = "arm")]
    unsafe {
        core::arch::asm!("dmb oshst", options(nostack, preserves_flags));
    }
}

#[inline]
fn dma_consume_barrier() {
    #[cfg(target_arch = "arm")]
    unsafe {
        core::arch::asm!("dmb osh", options(nostack, preserves_flags));
    }
    compiler_fence(Ordering::Acquire);
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Descriptor {
    address: u64,
    length: u32,
    flags: u16,
    next: u16,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct UsedElement {
    id: u32,
    length: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct RequestHeader {
    request_type: u32,
    reserved: u32,
    sector: u64,
}

/// Queue storage. Its 4 KiB alignment is stricter than VirtIO-MMIO requires.
#[repr(C, align(4096))]
pub(crate) struct VirtioQueueMemory {
    descriptors: [Descriptor; VIRTIO_QUEUE_SIZE],
    available_flags: u16,
    available_index: u16,
    available_ring: [u16; VIRTIO_QUEUE_SIZE],
    used_flags: u16,
    used_index: u16,
    used_ring: [UsedElement; VIRTIO_QUEUE_SIZE],
    request_header: RequestHeader,
    request_status: u8,
}

impl VirtioQueueMemory {
    pub(crate) const ZERO: Self = Self {
        descriptors: [Descriptor {
            address: 0,
            length: 0,
            flags: 0,
            next: 0,
        }; VIRTIO_QUEUE_SIZE],
        available_flags: 0,
        available_index: 0,
        available_ring: [0; VIRTIO_QUEUE_SIZE],
        used_flags: 0,
        used_index: 0,
        used_ring: [UsedElement { id: 0, length: 0 }; VIRTIO_QUEUE_SIZE],
        request_header: RequestHeader {
            request_type: 0,
            reserved: 0,
            sector: 0,
        },
        request_status: 0xFF,
    };
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum VirtioError {
    MisalignedMmioBase,
    MisalignedQueue,
    QueueOutOfRange,
    InvalidMagic,
    UnsupportedVersion,
    NotBlockDevice,
    MissingVersionOneFeature,
    QueueUnavailable,
    InvalidCapacity,
    InvalidBuffer,
    SectorOutOfRange,
    DeviceTimeout,
    DeviceFailed,
    QueueNotDrained { available: u16, used: u16 },
    InvalidUsedIndex { expected: u16, observed: u16 },
    DeviceRejectedRequest(u8),
    InvalidUsedDescriptor,
    InvalidUsedLength,
}

/// Probe only FDT-declared MMIO ranges; never scan arbitrary physical space.
///
/// # Safety
/// Each supplied range must already be mapped as Device memory and its reg
/// address must be directly accessible by the CPU (identity bus translation).
pub(crate) unsafe fn probe_block_device(
    ranges: &[crate::fdt::PhysicalRange],
) -> Option<crate::fdt::PhysicalRange> {
    for range in ranges {
        if range.size < (REG_CONFIG_CAPACITY_HIGH + 4) as u64
            || range.base & 3 != 0
            || range.base > usize::MAX as u64
        {
            continue;
        }
        let base = range.base as *const u32;
        let magic = unsafe { ptr::read_volatile(base.add(REG_MAGIC_VALUE / 4)) };
        let version = unsafe { ptr::read_volatile(base.add(REG_VERSION / 4)) };
        let device_id = unsafe { ptr::read_volatile(base.add(REG_DEVICE_ID / 4)) };
        if magic == VIRTIO_MAGIC
            && version == VIRTIO_VERSION_MMIO_2
            && device_id == VIRTIO_DEVICE_BLOCK
        {
            return Some(*range);
        }
    }
    None
}

pub(crate) struct VirtioMmioBlock<'a> {
    registers: NonNull<u32>,
    queue: &'a mut VirtioQueueMemory,
    queue_physical_base: u64,
    queue_size: u16,
    capacity_sectors: u64,
    available_index: u16,
    used_index: u16,
    requests_submitted: u32,
    failed: bool,
}

impl<'a> VirtioMmioBlock<'a> {
    /// Attach to a VirtIO-MMIO v2 block device and configure queue zero.
    ///
    /// # Safety
    /// The MMIO base must be a valid device mapping for this driver's lifetime.
    /// The queue must be writable, physically contiguous, DMA-coherent and
    /// mapped at queue_physical_base for the device.
    pub(crate) unsafe fn attach(
        mmio_base: usize,
        queue: &'a mut VirtioQueueMemory,
        queue_physical_base: u64,
    ) -> Result<Self, VirtioError> {
        if mmio_base & 3 != 0 {
            return Err(VirtioError::MisalignedMmioBase);
        }
        if (queue as *mut VirtioQueueMemory as usize) & 4095 != 0 || queue_physical_base & 4095 != 0
        {
            return Err(VirtioError::MisalignedQueue);
        }

        let queue_bytes = core::mem::size_of::<VirtioQueueMemory>() as u64;
        queue_physical_base
            .checked_add(queue_bytes)
            .filter(|end| *end <= (1u64 << 40))
            .ok_or(VirtioError::QueueOutOfRange)?;

        let registers =
            NonNull::new(mmio_base as *mut u32).ok_or(VirtioError::MisalignedMmioBase)?;
        let mut device = Self {
            registers,
            queue,
            queue_physical_base,
            queue_size: 0,
            capacity_sectors: 0,
            available_index: 0,
            used_index: 0,
            requests_submitted: 0,
            failed: false,
        };

        if device.read_reg(REG_MAGIC_VALUE) != VIRTIO_MAGIC {
            return Err(VirtioError::InvalidMagic);
        }
        if device.read_reg(REG_VERSION) != VIRTIO_VERSION_MMIO_2 {
            return Err(VirtioError::UnsupportedVersion);
        }
        if device.read_reg(REG_DEVICE_ID) != VIRTIO_DEVICE_BLOCK {
            return Err(VirtioError::NotBlockDevice);
        }

        virtio_log!("ARMV7: VQ ATTACH STATUS RESET BEGIN");
        device.write_reg(REG_STATUS, 0);
        device.wait_for_status(0)?;
        virtio_log!("ARMV7: VQ ATTACH STATUS RESET DONE");
        device.write_reg(REG_STATUS, STATUS_ACKNOWLEDGE);
        device.write_reg(REG_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);

        device.write_reg(REG_DEVICE_FEATURES_SEL, 1);
        let feature_high = device.read_reg(REG_DEVICE_FEATURES);
        if feature_high & VIRTIO_FEATURE_VERSION_1 == 0 {
            device.fail_device();
            return Err(VirtioError::MissingVersionOneFeature);
        }

        // Negotiate only the mandatory VERSION_1 feature. No optional feature
        // changes the descriptor or ring layouts used by this implementation.
        device.write_reg(REG_DRIVER_FEATURES_SEL, 0);
        device.write_reg(REG_DRIVER_FEATURES, 0);
        device.write_reg(REG_DRIVER_FEATURES_SEL, 1);
        device.write_reg(REG_DRIVER_FEATURES, VIRTIO_FEATURE_VERSION_1);
        virtio_log!("ARMV7: VQ ATTACH VERSION_1 OFFERED={:#X}", feature_high);
        device.write_reg(
            REG_STATUS,
            STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK,
        );
        if device.read_reg(REG_STATUS) & STATUS_FEATURES_OK == 0 {
            device.fail_device();
            return Err(VirtioError::MissingVersionOneFeature);
        }

        device.queue.descriptors.fill(Descriptor::default());
        device.queue.available_flags = 0;
        device.queue.available_index = 0;
        device.queue.available_ring.fill(0);
        device.queue.used_flags = 0;
        device.queue.used_index = 0;
        device.queue.used_ring.fill(UsedElement::default());
        device.queue.request_status = 0xFF;
        dma_publish_barrier();

        device.write_reg(REG_QUEUE_SEL, 0);
        let max_size = device.read_reg(REG_QUEUE_NUM_MAX) as usize;
        let queue_size = core::cmp::min(max_size, VIRTIO_QUEUE_SIZE);
        let mut selected_size = 1usize;
        while selected_size * 2 <= queue_size {
            selected_size *= 2;
        }
        if selected_size < 4 {
            device.fail_device();
            return Err(VirtioError::QueueUnavailable);
        }
        device.queue_size = selected_size as u16;
        virtio_log!(
            "ARMV7: VQ ATTACH QUEUE MAX={} SELECTED={}",
            max_size,
            selected_size
        );
        device.write_reg(REG_QUEUE_NUM, selected_size as u32);

        let descriptor_address = queue_physical_base;
        let available_address =
            queue_physical_base + core::mem::offset_of!(VirtioQueueMemory, available_flags) as u64;
        let used_address =
            queue_physical_base + core::mem::offset_of!(VirtioQueueMemory, used_flags) as u64;

        device.write_address(REG_QUEUE_DESC_LOW, descriptor_address);
        device.write_address(REG_QUEUE_DRIVER_LOW, available_address);
        device.write_address(REG_QUEUE_DEVICE_LOW, used_address);
        virtio_log!(
            "ARMV7: VQ ATTACH QUEUE ADDRESSES desc={:#X} avail={:#X} used={:#X}",
            descriptor_address,
            available_address,
            used_address
        );
        device.write_reg(REG_QUEUE_READY, 1);
        if device.read_reg(REG_QUEUE_READY) != 1 {
            device.fail_device();
            return Err(VirtioError::QueueUnavailable);
        }

        virtio_log!("ARMV7: VQ ATTACH CAPACITY READ BEGIN");
        device.capacity_sectors = device.read_capacity()?;
        virtio_log!(
            "ARMV7: VQ ATTACH CAPACITY SECTORS={}",
            device.capacity_sectors
        );
        if device.capacity_sectors == 0 {
            device.fail_device();
            return Err(VirtioError::InvalidCapacity);
        }

        device.write_reg(
            REG_STATUS,
            STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK,
        );
        virtio_log!("ARMV7: VQ ATTACH DRIVER_OK WAIT");
        device.wait_for_driver_ok()?;
        virtio_log!("ARMV7: VQ ATTACH COMPLETE");
        Ok(device)
    }

    pub(crate) const fn capacity_sectors(&self) -> u64 {
        self.capacity_sectors
    }

    /// Read whole 512-byte sectors into a physically contiguous DMA buffer.
    pub(crate) fn read_sectors(
        &mut self,
        first_sector: u64,
        destination: &mut [u8],
        destination_physical_address: u64,
    ) -> Result<(), VirtioError> {
        virtio_log!(
            "ARMV7: VQ READ BEGIN sector={} bytes={} dma={:#X}",
            first_sector,
            destination.len(),
            destination_physical_address
        );
        if self.failed {
            return Err(VirtioError::DeviceFailed);
        }
        validate_dma_buffer(destination.len(), destination_physical_address)?;
        virtio_log!("ARMV7: VQ READ DMA BUFFER VALID");

        let sectors = (destination.len() / VIRTIO_BLOCK_SECTOR_SIZE) as u64;
        let last_sector = first_sector
            .checked_add(sectors)
            .filter(|end| *end <= self.capacity_sectors)
            .ok_or(VirtioError::SectorOutOfRange)?;
        let _ = last_sector;

        // This transport deliberately has one outstanding request. A timeout
        // must never let the next call overwrite descriptors or buffers that
        // the device may still be using.
        let outstanding = self.available_index.wrapping_sub(self.used_index);
        if outstanding != 0 {
            virtio_log!(
                "ARMV7: VQ NOT DRAINED avail={} used={} outstanding={}",
                self.available_index,
                self.used_index,
                outstanding
            );
            self.reset_after_dma_timeout();
            return Err(VirtioError::QueueNotDrained {
                available: self.available_index,
                used: self.used_index,
            });
        }

        let sequence = self.requests_submitted;
        let current_available_index = self.available_index;
        let slot = current_available_index % self.queue_size;
        let header_physical = self.queue_physical_base
            + core::mem::offset_of!(VirtioQueueMemory, request_header) as u64;
        let status_physical = self.queue_physical_base
            + core::mem::offset_of!(VirtioQueueMemory, request_status) as u64;

        self.queue.request_header = RequestHeader {
            request_type: REQUEST_TYPE_IN.to_le(),
            reserved: 0,
            sector: first_sector.to_le(),
        };
        self.queue.request_status = 0xFF;
        self.queue.descriptors[0] = Descriptor {
            address: header_physical.to_le(),
            length: core::mem::size_of::<RequestHeader>() as u32,
            flags: DESC_F_NEXT.to_le(),
            next: 1,
        };
        self.queue.descriptors[1] = Descriptor {
            address: destination_physical_address.to_le(),
            length: destination.len() as u32,
            flags: (DESC_F_NEXT | DESC_F_WRITE).to_le(),
            next: 2,
        };
        self.queue.descriptors[2] = Descriptor {
            address: status_physical.to_le(),
            length: 1,
            flags: DESC_F_WRITE.to_le(),
            next: 0,
        };
        virtio_log!(
            "ARMV7: VQ READ DESCRIPTORS READY header={:#X} data={:#X} status={:#X}",
            header_physical,
            destination_physical_address,
            status_physical
        );

        // Publish the descriptor chain and avail-ring head before publishing
        // avail.idx. The second barrier orders the index before QUEUE_NOTIFY.
        let available_ring_pointer = ptr::addr_of_mut!(self.queue.available_ring)
            .cast::<u16>()
            .wrapping_add(slot as usize);
        unsafe {
            ptr::write_volatile(available_ring_pointer, 0);
        }
        dma_publish_barrier();
        virtio_log!("ARMV7: VQ READ AVAIL HEAD PUBLISHED slot={} head=0", slot);

        let next_available_index = current_available_index.wrapping_add(1);
        unsafe {
            ptr::write_volatile(
                ptr::addr_of_mut!(self.queue.available_index),
                next_available_index.to_le(),
            );
        }
        self.available_index = next_available_index;
        dma_publish_barrier();
        virtio_log!(
            "ARMV7: VQ READ NOTIFY BEGIN avail={} used={}",
            self.available_index,
            self.used_index
        );
        self.write_reg(REG_QUEUE_NOTIFY, 0);
        virtio_log!("ARMV7: VQ READ NOTIFY RETURNED");
        self.requests_submitted = self.requests_submitted.wrapping_add(1);

        if sequence < 16 {
            virtio_log!(
                "ARMV7: VQ SUBMIT seq={} avail={} used={} head=0 sector={} bytes={}",
                sequence,
                self.available_index,
                self.used_index,
                first_sector,
                destination.len()
            );
        }

        let mut completed_index = None;
        for _ in 0..MAX_POLL_ITERATIONS {
            let used_index = unsafe { ptr::read_volatile(ptr::addr_of!(self.queue.used_index)) };
            let observed = u16::from_le(used_index);
            let completed = observed.wrapping_sub(self.used_index);
            if completed == 1 {
                completed_index = Some(observed);
                break;
            }
            if completed != 0 {
                virtio_log!(
                    "ARMV7: VQ INVALID USED INDEX seq={} expected={} observed={} avail={}",
                    sequence,
                    self.available_index,
                    observed,
                    self.available_index
                );
                self.reset_after_dma_timeout();
                return Err(VirtioError::InvalidUsedIndex {
                    expected: self.available_index,
                    observed,
                });
            }
            core::hint::spin_loop();
        }

        let Some(completed_index) = completed_index else {
            let observed_used =
                unsafe { u16::from_le(ptr::read_volatile(ptr::addr_of!(self.queue.used_index))) };
            virtio_log!(
                "ARMV7: VQ TIMEOUT seq={} avail={} used={} observed_used={} device_status={:#X}",
                sequence,
                self.available_index,
                self.used_index,
                observed_used,
                self.read_reg(REG_STATUS)
            );
            self.reset_after_dma_timeout();
            return Err(VirtioError::DeviceTimeout);
        };

        dma_consume_barrier();
        let used_slot = self.used_index % self.queue_size;
        let used = unsafe {
            ptr::read_volatile(
                ptr::addr_of!(self.queue.used_ring)
                    .cast::<UsedElement>()
                    .add(used_slot as usize),
            )
        };
        self.used_index = completed_index;

        let interrupt_status = self.read_reg(REG_INTERRUPT_STATUS);
        if interrupt_status != 0 {
            self.write_reg(REG_INTERRUPT_ACK, interrupt_status);
        }

        let status = unsafe { ptr::read_volatile(ptr::addr_of!(self.queue.request_status)) };
        if sequence < 16 {
            virtio_log!(
                "ARMV7: VQ COMPLETE seq={} avail={} used={} slot={} id={} len={} status={}",
                sequence,
                self.available_index,
                self.used_index,
                used_slot,
                u32::from_le(used.id),
                u32::from_le(used.length),
                status
            );
        }

        if u32::from_le(used.id) != 0 {
            return Err(VirtioError::InvalidUsedDescriptor);
        }
        if status != 0 {
            return Err(VirtioError::DeviceRejectedRequest(status));
        }
        if u32::from_le(used.length) < destination.len() as u32 + 1 {
            return Err(VirtioError::InvalidUsedLength);
        }
        Ok(())
    }

    /// Reset the transport before returning from a request that may still be
    /// using caller-owned DMA memory. If reset cannot be observed, halt rather
    /// than returning while the device could still write into a dead buffer.
    fn reset_after_dma_timeout(&mut self) {
        self.write_reg(REG_STATUS, 0);
        for _ in 0..MAX_POLL_ITERATIONS {
            if self.read_reg(REG_STATUS) == 0 {
                self.failed = true;
                virtio_log!("ARMV7: VQ RESET COMPLETE; DMA QUEUE DISABLED");
                return;
            }
            core::hint::spin_loop();
        }

        virtio_log!("ARMV7: VQ RESET DID NOT COMPLETE; HALTING TO PROTECT DMA BUFFER");
        loop {
            core::hint::spin_loop();
        }
    }

    fn read_capacity(&self) -> Result<u64, VirtioError> {
        for _ in 0..8 {
            let before = self.read_reg(REG_CONFIG_GENERATION);
            let low = self.read_reg(REG_CONFIG_CAPACITY_LOW) as u64;
            let high = self.read_reg(REG_CONFIG_CAPACITY_HIGH) as u64;
            let after = self.read_reg(REG_CONFIG_GENERATION);
            if before == after {
                return Ok((high << 32) | low);
            }
        }
        Err(VirtioError::DeviceTimeout)
    }

    fn read_reg(&self, offset: usize) -> u32 {
        unsafe { ptr::read_volatile(self.registers.as_ptr().add(offset / 4)) }
    }

    fn write_reg(&mut self, offset: usize, value: u32) {
        unsafe { ptr::write_volatile(self.registers.as_ptr().add(offset / 4), value) };
    }

    fn write_address(&mut self, low_register: usize, address: u64) {
        self.write_reg(low_register, address as u32);
        self.write_reg(low_register + 4, (address >> 32) as u32);
    }

    fn wait_for_status(&self, expected: u32) -> Result<(), VirtioError> {
        for _ in 0..MAX_POLL_ITERATIONS {
            if self.read_reg(REG_STATUS) == expected {
                return Ok(());
            }
            core::hint::spin_loop();
        }
        Err(VirtioError::DeviceTimeout)
    }

    fn wait_for_driver_ok(&self) -> Result<(), VirtioError> {
        for _ in 0..MAX_POLL_ITERATIONS {
            if self.read_reg(REG_STATUS) & STATUS_DRIVER_OK != 0 {
                return Ok(());
            }
            core::hint::spin_loop();
        }
        Err(VirtioError::DeviceTimeout)
    }

    fn fail_device(&mut self) {
        let status = self.read_reg(REG_STATUS);
        self.write_reg(REG_STATUS, status | STATUS_FAILED);
    }
}

/// Convert the VirtIO capacity register (512-byte sectors) to bytes.
///
/// RedoxFS 0.8 and 0.9+ both define Disk::size() in bytes. Keep this
/// conversion separate from filesystem-block addressing used by read_at().
fn disk_capacity_bytes(capacity_sectors: u64) -> Option<u64> {
    capacity_sectors.checked_mul(VIRTIO_BLOCK_SECTOR_SIZE as u64)
}

/// Validate a DMA buffer according to VirtIO's byte-addressed descriptor
/// contract. Sector-sized transfers need not start on a sector boundary.
fn validate_dma_buffer(length: usize, physical_address: u64) -> Result<(), VirtioError> {
    if length == 0 || length % VIRTIO_BLOCK_SECTOR_SIZE != 0 || length > (u32::MAX - 1) as usize {
        return Err(VirtioError::InvalidBuffer);
    }

    physical_address
        .checked_add(length as u64)
        .filter(|end| *end <= (1u64 << 40))
        .map(|_| ())
        .ok_or(VirtioError::InvalidBuffer)
}

/// RedoxFS adapter. The backend supplies a translator that must verify the
/// requested buffer is physically contiguous and DMA-accessible.
#[cfg(feature = "bootloader")]
pub struct RedoxFsVirtioDisk<'a> {
    device: VirtioMmioBlock<'a>,
    buffer_physical_address: fn(*const u8, usize) -> Option<u64>,
}

#[cfg(feature = "bootloader")]
impl<'a> RedoxFsVirtioDisk<'a> {
    pub(crate) fn new(
        device: VirtioMmioBlock<'a>,
        buffer_physical_address: fn(*const u8, usize) -> Option<u64>,
    ) -> Self {
        Self {
            device,
            buffer_physical_address,
        }
    }
}

#[cfg(feature = "bootloader")]
impl redoxfs::Disk for RedoxFsVirtioDisk<'_> {
    unsafe fn read_at(&mut self, block: u64, buffer: &mut [u8]) -> syscall::Result<usize> {
        virtio_log!(
            "ARMV7: REDOXFS DISK READ BEGIN block={} bytes={}",
            block,
            buffer.len()
        );
        let sectors_per_fs_block = redoxfs::BLOCK_SIZE / VIRTIO_BLOCK_SECTOR_SIZE as u64;
        let first_sector = block
            .checked_mul(sectors_per_fs_block)
            .ok_or_else(|| syscall::Error::new(syscall::EIO))?;
        let physical_address = (self.buffer_physical_address)(buffer.as_ptr(), buffer.len())
            .ok_or_else(|| syscall::Error::new(syscall::EIO))?;
        virtio_log!(
            "ARMV7: REDOXFS DISK READ DMA TRANSLATED={:#X} sector={}",
            physical_address,
            first_sector
        );
        self.device
            .read_sectors(first_sector, buffer, physical_address)
            .map_err(|error| {
                virtio_log!("ARMV7: REDOXFS DISK READ FAILED: {:?}", error);
                syscall::Error::new(syscall::EIO)
            })?;
        virtio_log!("ARMV7: REDOXFS DISK READ COMPLETE block={}", block);
        Ok(buffer.len())
    }

    unsafe fn write_at(&mut self, _block: u64, _buffer: &[u8]) -> syscall::Result<usize> {
        Err(syscall::Error::new(syscall::EIO))
    }

    fn size(&mut self) -> syscall::Result<u64> {
        disk_capacity_bytes(self.device.capacity_sectors())
            .ok_or_else(|| syscall::Error::new(syscall::EIO))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn queue_and_descriptor_abi_have_expected_alignment() {
        assert_eq!(core::mem::align_of::<VirtioQueueMemory>(), 4096);
        assert_eq!(core::mem::size_of::<Descriptor>(), 16);
        assert_eq!(core::mem::size_of::<RequestHeader>(), 16);
        assert_eq!(
            core::mem::offset_of!(VirtioQueueMemory, available_flags) % 2,
            0
        );
        assert_eq!(core::mem::offset_of!(VirtioQueueMemory, used_flags) % 4, 0);
    }

    #[test]
    fn dma_buffers_require_sector_sized_transfers_but_not_sector_alignment() {
        assert_eq!(validate_dma_buffer(512, 0x1003), Ok(()));
        assert_eq!(
            validate_dma_buffer(511, 0x1000),
            Err(VirtioError::InvalidBuffer)
        );
        assert_eq!(
            validate_dma_buffer(512, (1u64 << 40) - 256),
            Err(VirtioError::InvalidBuffer)
        );
    }

    #[test]
    fn redoxfs_block_to_virtio_sector_conversion_is_eight_to_one() {
        assert_eq!(4096 / VIRTIO_BLOCK_SECTOR_SIZE, 8);
    }

    #[test]
    fn redoxfs_disk_size_is_reported_in_bytes_not_blocks() {
        // The QEMU fixture exposes a 64 MiB disk as 131072 VirtIO sectors.
        assert_eq!(disk_capacity_bytes(131_072), Some(64 * 1024 * 1024));
        assert_eq!(disk_capacity_bytes(u64::MAX), None);
    }
}
