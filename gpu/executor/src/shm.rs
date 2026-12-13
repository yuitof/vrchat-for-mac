//! POSIX shared memory for the cross-process transport (T1).
//!
//! SPDX-License-Identifier: MIT
use std::ffi::{CString, c_char, c_int, c_void};

use crate::Region;

unsafe extern "C" {
    fn shm_open(name: *const c_char, oflag: c_int, ...) -> c_int;
    fn shm_unlink(name: *const c_char) -> c_int;
    fn ftruncate(fd: c_int, len: i64) -> c_int;
    fn mmap(addr: *mut c_void, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) -> *mut c_void;
    fn close(fd: c_int) -> c_int;
}
const O_RDWR: c_int = 0x0002;
const O_CREAT: c_int = 0x0200;
const O_EXCL: c_int = 0x0800;
const PROT_RW: c_int = 0x01 | 0x02;
const MAP_SHARED: c_int = 0x0001;

/// Create (`create = true`) or open a named shared-memory object of `len`
/// bytes and map it. Mappings are page aligned (16 KiB on Apple silicon).
pub fn map(name: &str, len: usize, create: bool) -> Option<Region> {
    let cname = CString::new(name).ok()?;
    let flags = if create { O_RDWR | O_CREAT | O_EXCL } else { O_RDWR };
    unsafe {
        let fd = shm_open(cname.as_ptr(), flags, 0o600 as c_int);
        if fd < 0 {
            return None;
        }
        if create && ftruncate(fd, len as i64) != 0 {
            close(fd);
            return None;
        }
        let p = mmap(std::ptr::null_mut(), len, PROT_RW, MAP_SHARED, fd, 0);
        close(fd);
        if p as isize == -1 {
            return None;
        }
        Some(Region { ptr: p as *mut u8, len })
    }
}

/// Map an existing named object at its full size (fstat).
pub fn map_existing(name: &str) -> Option<Region> {
    unsafe extern "C" {
        fn fstat(fd: c_int, buf: *mut u8) -> c_int;
    }
    let cname = CString::new(name).ok()?;
    unsafe {
        let fd = shm_open(cname.as_ptr(), O_RDWR, 0o600 as c_int);
        if fd < 0 {
            return None;
        }
        let mut st = [0u8; 144]; // struct stat (arm64 macOS); st_size at offset 96
        if fstat(fd, st.as_mut_ptr()) != 0 {
            close(fd);
            return None;
        }
        let len = i64::from_le_bytes(st[96..104].try_into().unwrap()) as usize;
        let p = mmap(std::ptr::null_mut(), len, PROT_RW, MAP_SHARED, fd, 0);
        close(fd);
        if p as isize == -1 || len == 0 {
            return None;
        }
        Some(Region { ptr: p as *mut u8, len })
    }
}

/// Remove the name once both sides have mapped the object.
pub fn unlink(name: &str) {
    if let Ok(c) = CString::new(name) {
        unsafe { shm_unlink(c.as_ptr()) };
    }
}

/// A mapping unmapped when the last reference is dropped (`crate::Keep`).
pub struct Mapping(pub Region);
unsafe impl Sync for Mapping {}
impl Drop for Mapping {
    fn drop(&mut self) {
        unsafe extern "C" {
            fn munmap(addr: *mut c_void, len: usize) -> c_int;
        }
        // SAFETY: mapped by map()/map_existing(); no reference to it is left.
        unsafe { munmap(self.0.ptr as *mut c_void, self.0.len) };
    }
}
