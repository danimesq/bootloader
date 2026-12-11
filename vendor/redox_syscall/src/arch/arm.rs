//! Bare-metal AArch32 surface for the bootloader's redox_syscall dependency.
//!
//! The bootloader consumes syscall error/result types and page-size metadata.
//! It does not execute Redox userspace syscalls, so this module intentionally
//! does not define an unverified AArch32 SVC syscall ABI.

/// Base page size used by the Redox kernel and this bootloader target.
pub const PAGE_SIZE: usize = 4096;
