//! Shared physical-memory handoff ABI used by the bootloader and kernel.

/// Keep discriminants synchronized with BootloaderMemoryKind in the kernel.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u64)]
pub enum OsMemoryKind {
    Null = 0,
    Free = 1,
    Reclaim = 2,
    Reserved = 3,
}

/// C-compatible memory-map entry consumed directly by KernelArgs.areas_base.
#[derive(Clone, Copy, Debug)]
#[repr(C, packed(8))]
pub struct OsMemoryEntry {
    pub base: u64,
    pub size: u64,
    pub kind: OsMemoryKind,
}

// Kernel reads these entries as a binary ABI, so fail compilation on drift.
const _: () = {
    assert!(core::mem::size_of::<OsMemoryKind>() == 8);
    assert!(core::mem::size_of::<OsMemoryEntry>() == 24);
    assert!(core::mem::align_of::<OsMemoryEntry>() == 8);
    assert!(core::mem::offset_of!(OsMemoryEntry, base) == 0);
    assert!(core::mem::offset_of!(OsMemoryEntry, size) == 8);
    assert!(core::mem::offset_of!(OsMemoryEntry, kind) == 16);
    assert!(OsMemoryKind::Null as u64 == 0);
    assert!(OsMemoryKind::Free as u64 == 1);
    assert!(OsMemoryKind::Reclaim as u64 == 2);
    assert!(OsMemoryKind::Reserved as u64 == 3);
};
