//! The link between the vfm-gpu provider (inside vfm-vmm) and an executor process
//! (ADR-0015), with one executor process per guest GPU context.
//!
//! The provider allocates blob memory (shared memory with no name) and passes each
//! blob to the executor as a file descriptor; the executor tells the provider when
//! replies or events may have completed a fence. Messages are 16 bytes on a Unix
//! stream socket (the executor's fd 3). Doorbells go through a pipe of their own,
//! written without blocking: a full pipe means the executor has doorbells to read
//! already, so a guest's doorbell never waits for a busy executor.
//!
//! SPDX-License-Identifier: MIT
use std::ffi::{CString, c_void};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

/// Shared memory the transport mapped for this context.
#[derive(Clone, Copy)]
pub struct Region {
    pub ptr: *mut u8,
    pub len: usize,
}
unsafe impl Send for Region {}

/// provider -> executor: a blob (descriptor attached), `size` bytes
pub const BLOB_ADD: u32 = 1;
/// provider -> executor: the guest destroyed the blob
pub const BLOB_DROP: u32 = 2;
/// provider -> executor: the read end of the doorbell pipe (descriptor attached),
/// first message after the start
pub const DOORBELL: u32 = 3;
/// executor -> provider: replies, ring space or events may have changed
pub const WAKE: u32 = 4;

#[repr(C)]
#[derive(Clone, Copy, Default, Debug)]
pub struct Msg {
    pub kind: u32,
    pub blob: u32,
    pub size: u64,
}

unsafe extern "C" {
    fn vfmx_shm_create(len: u64, fd_out: *mut i32) -> *mut c_void;
    fn vfmx_shm_map(fd: i32, len: u64) -> *mut c_void;
    fn vfmx_unmap(p: *mut c_void, len: u64);
    fn vfmx_link_send(sock: i32, msg: *const c_void, len: u32, pass_fd: i32) -> i32;
    fn vfmx_link_recv(sock: i32, msg: *mut c_void, len: u32, fd_out: *mut i32) -> i32;
    fn vfmx_spawn_executor(exe: *const i8, link_fd: i32) -> i32;
}

/// Shared memory with no name: the mapping and a descriptor to share it.
pub fn shared_memory(len: usize) -> Option<(Region, OwnedFd)> {
    let mut fd = -1;
    let p = unsafe { vfmx_shm_create(len as u64, &mut fd) };
    if p.is_null() {
        return None;
    }
    // SAFETY: a fresh descriptor owned by us.
    Some((Region { ptr: p as *mut u8, len }, unsafe { OwnedFd::from_raw_fd(fd) }))
}

/// Map shared memory received over the link (`len` bytes, which it must hold).
pub fn map(fd: &OwnedFd, len: usize) -> Option<Region> {
    let p = unsafe { vfmx_shm_map(fd.as_raw_fd(), len as u64) };
    (!p.is_null()).then_some(Region { ptr: p as *mut u8, len })
}

/// A mapping unmapped when dropped. A region from it is valid while it is held.
pub struct Mapping(pub Region);
unsafe impl Sync for Mapping {}
impl Drop for Mapping {
    fn drop(&mut self) {
        // SAFETY: mapped by shared_memory()/map(); nothing refers to it any more.
        unsafe { vfmx_unmap(self.0.ptr as *mut c_void, self.0.len as u64) };
    }
}

pub fn send(sock: RawFd, m: Msg, pass: Option<RawFd>) -> bool {
    let r = unsafe { vfmx_link_send(sock, &m as *const Msg as *const c_void, size_of::<Msg>() as u32, pass.unwrap_or(-1)) };
    r == 0
}

/// One message (and the descriptor that came with it). None at end of stream or on error.
pub fn recv(sock: RawFd) -> Option<(Msg, Option<OwnedFd>)> {
    let mut m = Msg::default();
    let mut fd = -1;
    let r = unsafe { vfmx_link_recv(sock, &mut m as *mut Msg as *mut c_void, size_of::<Msg>() as u32, &mut fd) };
    // SAFETY: a descriptor received for us.
    let fd = (fd >= 0).then(|| unsafe { OwnedFd::from_raw_fd(fd) });
    (r == 1).then_some((m, fd))
}

/// Start `exe --link 3` with `link` as its fd 3 (and nothing else of this process).
pub fn spawn(exe: &str, link: &OwnedFd) -> Option<i32> {
    let exe = CString::new(exe).ok()?;
    let pid = unsafe { vfmx_spawn_executor(exe.as_ptr(), link.as_raw_fd()) };
    (pid > 0).then_some(pid)
}
