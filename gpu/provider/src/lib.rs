//! libkrun virtio-gpu context provider for vfm-gpu (transport T2).
//!
//! libkrun (patches/libkrun/0001) loads this library from
//! `KRUN_GPU_CONTEXT_PROVIDER` and routes contexts of capset 29 here. Each guest
//! context gets its own executor process (`vfm-gpu-executor --link`, ADR-0015),
//! so a crash, a macOS GPU ban or the guest's GPU work stays inside that process
//! and never reaches the VMM. The provider:
//!
//! - allocates the context's blobs (shared memory with no name, 16 KiB aligned),
//!   which libkrun maps into the guest, and passes each to the executor by
//!   descriptor (`vfm_gpu_executor::link`);
//! - forwards doorbells (a pipe written without blocking);
//! - completes fences whose wait condition holds (it reads the control blob), when
//!   the executor reports progress and at each fence's deadline;
//! - marks the context LOST if the executor goes away (the guest's client then
//!   stops the game instead of waiting forever), and completes every fence.
//!
//! A blob stays mapped here until the guest destroys it (libkrun removes it from
//! the guest first: patches/libkrun/0003); the executor keeps its own mapping for
//! as long as its arenas and Metal buffers need it.
//!
//! SPDX-License-Identifier: MIT
use std::collections::HashMap;
use std::ffi::c_void;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use vfm_gpu_executor::{Region, link};

use vfm_gpu_proto as p;

type FenceSignalFn = unsafe extern "C" fn(sink: *mut c_void, ctx_id: u32, ring_idx: u32, fence_id: u64);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FenceSink {
    sink: *mut c_void,
    signal: FenceSignalFn,
}
unsafe impl Send for FenceSink {}
unsafe impl Sync for FenceSink {}

#[repr(C)]
pub struct ProviderV1 {
    version: u32,
    capset_id: u32,
    capset_version: u32,
    caps_len: u32,
    caps: *const u8,
    opaque: *mut c_void,
    init: unsafe extern "C" fn(*mut c_void, FenceSink) -> i32,
    create_context: unsafe extern "C" fn(*mut c_void, u32) -> i32,
    destroy_context: unsafe extern "C" fn(*mut c_void, u32),
    submit: unsafe extern "C" fn(*mut c_void, u32, *const u8, u32) -> i32,
    create_fence: unsafe extern "C" fn(*mut c_void, u32, u32, u64) -> i32,
    create_blob: unsafe extern "C" fn(*mut c_void, u32, u32, u64, u64, *mut *mut c_void) -> i32,
    destroy_blob: unsafe extern "C" fn(*mut c_void, u32),
}
unsafe impl Sync for ProviderV1 {}

/// Capset payload: magic, protocol version, host page size.
#[repr(C)]
struct CapsPayload {
    magic: u32,
    proto_major: u16,
    proto_minor: u16,
    page_size: u32,
    reserved: u32,
}
static CAPS: CapsPayload = CapsPayload {
    magic: p::MAGIC,
    proto_major: p::PROTO_MAJOR,
    proto_minor: p::PROTO_MINOR,
    page_size: p::PAGE,
    reserved: 0,
};

static TABLE: ProviderV1 = ProviderV1 {
    version: 1,
    capset_id: p::CAPSET_ID,
    capset_version: 0,
    caps_len: std::mem::size_of::<CapsPayload>() as u32,
    caps: &CAPS as *const CapsPayload as *const u8,
    opaque: std::ptr::null_mut(),
    init,
    create_context,
    destroy_context,
    submit,
    create_fence,
    create_blob,
    destroy_blob,
};

/// Entry point resolved by libkrun.
#[unsafe(no_mangle)]
pub extern "C" fn krun_gpu_context_provider_v1() -> *const ProviderV1 {
    &TABLE
}

#[derive(Clone, Copy)]
enum Wait {
    Reply { slot: u32, seq: u64 },
    Event { slot: u32, value: u64 },
    Space { tail: u64 },
}

struct Pending {
    ring: u32,
    fence_id: u64,
    wait: Option<Wait>,
    /// A fenced command keeps its virtqueue descriptor until the fence signals, so
    /// waits are completed by this time even when unsatisfied (clients re-check and
    /// wait again): a waiting guest thread never holds more than one descriptor.
    deadline: Instant,
}

/// Longest a wait fence stays pending.
const WAIT_FENCE_MAX: Duration = Duration::from_millis(50);

/// A blob's memory as mapped in this process (for libkrun's guest mapping and,
/// for the control blob, fence checks); unmapped when the last reference goes.
struct Blob {
    map: link::Mapping,
}
impl Blob {
    fn region(&self) -> Region {
        self.map.0
    }
}
impl Drop for Blob {
    fn drop(&mut self) {
        let len = self.map.0.len as u64;
        let left = BLOB_BYTES.fetch_sub(len, Ordering::Relaxed) - len;
        if stats() {
            eprintln!("vfm-gpu: unmapped {:.1} MB of blob memory; {:.1} MB mapped", len as f64 / 1e6, left as f64 / 1e6);
        }
    }
}

/// Blob memory currently mapped by the provider (statistics).
static BLOB_BYTES: AtomicU64 = AtomicU64::new(0);

/// Blob memory the provider has mapped (all contexts), for statistics.
pub fn blob_bytes() -> u64 {
    BLOB_BYTES.load(Ordering::Relaxed)
}

fn stats() -> bool {
    static S: OnceLock<bool> = OnceLock::new();
    *S.get_or_init(|| std::env::var_os("VFMG_STATS").is_some())
}

#[derive(Default)]
struct Shared {
    /// The executor reported progress since the fence worker last looked.
    woken: bool,
    /// A fence arrived since the worker last checked: never sleep over it.
    fences_new: bool,
    shutdown: bool,
    /// The executor process is gone: every fence completes at once.
    lost: bool,
    /// The wait condition of the last WAIT command per ring, consumed by the next fence.
    last_wait: [Option<Wait>; 2],
    pending: Vec<Pending>,
}

struct Ctx {
    shared: Mutex<Shared>,
    cond: Condvar,
    threads: Mutex<Vec<JoinHandle<()>>>,
    /// Socket to the executor process (link messages).
    link: UnixStream,
    /// Write end of the doorbell pipe (non-blocking).
    bell: OwnedFd,
    pid: i32,
    /// The control blob, once created: read by the fence worker.
    ctrl: Mutex<Option<Arc<Blob>>>,
    /// blob id -> resource id, for this context
    blob_ids: Mutex<HashMap<u32, u32>>,
}

impl Ctx {
    fn ring_bell(&self) {
        unsafe extern "C" {
            fn write(fd: i32, buf: *const c_void, n: usize) -> isize;
        }
        // A full pipe (EAGAIN) means the executor has doorbells to read already.
        unsafe { write(self.bell.as_raw_fd(), [1u8].as_ptr() as *const c_void, 1) };
    }
    fn send(&self, m: link::Msg, fd: Option<i32>) -> bool {
        link::send(self.link.as_raw_fd(), m, fd)
    }
}

#[derive(Default)]
struct State {
    sink: Option<FenceSink>,
    contexts: HashMap<u32, Arc<Ctx>>,
    /// resource id -> (ctx id, blob id, memory)
    resources: HashMap<u32, (u32, u32, Arc<Blob>)>,
}

fn state() -> &'static Mutex<State> {
    static STATE: OnceLock<Mutex<State>> = OnceLock::new();
    STATE.get_or_init(Default::default)
}

unsafe extern "C" fn init(_: *mut c_void, sink: FenceSink) -> i32 {
    state().lock().unwrap().sink = Some(sink);
    0
}

fn signal(ctx_id: u32, ring: u32, fence_id: u64) {
    if let Some(s) = state().lock().unwrap().sink {
        unsafe { (s.signal)(s.sink, ctx_id, ring, fence_id) };
    }
}

/// The executor binary: VFM_GPU_EXECUTOR, or vfm-gpu-executor next to the VMM.
fn executor_path() -> Option<String> {
    if let Ok(p) = std::env::var("VFM_GPU_EXECUTOR") {
        return Some(p);
    }
    let exe = std::env::current_exe().ok()?;
    Some(exe.parent()?.join("vfm-gpu-executor").to_str()?.to_string())
}

unsafe extern "C" {
    fn pipe(fds: *mut i32) -> i32;
    fn fcntl(fd: i32, cmd: i32, ...) -> i32;
    fn setsockopt(fd: i32, level: i32, name: i32, value: *const c_void, len: u32) -> i32;
    fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32;
}
const F_SETFD: i32 = 2;
const F_SETFL: i32 = 4;
const FD_CLOEXEC: i32 = 1;
const O_NONBLOCK: i32 = 0x0004;
const F_SETNOSIGPIPE: i32 = 73;
const SOL_SOCKET: i32 = 0xffff;
const SO_NOSIGPIPE: i32 = 0x1022;

unsafe extern "C" fn create_context(_: *mut c_void, ctx_id: u32) -> i32 {
    if state().lock().unwrap().contexts.contains_key(&ctx_id) {
        return -1;
    }
    let Some(exe) = executor_path() else { return -1 };
    let Ok((ours, theirs)) = UnixStream::pair() else { return -1 };
    let one: i32 = 1;
    // a dead executor must not SIGPIPE the VMM
    unsafe { setsockopt(ours.as_raw_fd(), SOL_SOCKET, SO_NOSIGPIPE, &one as *const i32 as *const c_void, 4) };
    let mut p = [0i32; 2];
    if unsafe { pipe(p.as_mut_ptr()) } != 0 {
        return -1;
    }
    // SAFETY: fresh descriptors owned here.
    let (bell_r, bell_w) = unsafe { (OwnedFd::from_raw_fd(p[0]), OwnedFd::from_raw_fd(p[1])) };
    unsafe {
        fcntl(p[0], F_SETFD, FD_CLOEXEC);
        fcntl(p[1], F_SETFD, FD_CLOEXEC);
        fcntl(p[1], F_SETFL, O_NONBLOCK);
        fcntl(p[1], F_SETNOSIGPIPE, 1);
    }
    let Some(pid) = link::spawn(&exe, &OwnedFd::from(theirs)) else {
        eprintln!("vfm-gpu: cannot start the executor {exe}");
        return -1;
    };
    let ctx = Arc::new(Ctx {
        shared: Mutex::new(Shared::default()),
        cond: Condvar::new(),
        threads: Mutex::new(Vec::new()),
        link: ours,
        bell: bell_w,
        pid,
        ctrl: Mutex::new(None),
        blob_ids: Mutex::new(HashMap::new()),
    });
    if !ctx.send(link::Msg { kind: link::DOORBELL, ..Default::default() }, Some(bell_r.as_raw_fd())) {
        eprintln!("vfm-gpu: ctx {ctx_id}: the executor did not take the doorbell");
    }
    drop(bell_r);
    let (c1, c2) = (ctx.clone(), ctx.clone());
    let fences = std::thread::Builder::new().name(format!("vfm-gpu-ctx{ctx_id}")).spawn(move || fence_worker(ctx_id, c1));
    let reader = std::thread::Builder::new().name(format!("vfm-gpu-link{ctx_id}")).spawn(move || link_reader(ctx_id, c2));
    ctx.threads.lock().unwrap().extend([fences.expect("fence worker"), reader.expect("link reader")]);
    if stats() {
        eprintln!("vfm-gpu: ctx {ctx_id}: executor process {pid}");
    }
    state().lock().unwrap().contexts.insert(ctx_id, ctx);
    0
}

/// Executor -> provider messages; at the end of the link, the executor is gone.
fn link_reader(ctx_id: u32, ctx: Arc<Ctx>) {
    while let Some((m, _)) = link::recv(ctx.link.as_raw_fd()) {
        if m.kind == link::WAKE {
            ctx.shared.lock().unwrap().woken = true;
            ctx.cond.notify_all();
        }
    }
    let shutdown = ctx.shared.lock().unwrap().shutdown;
    if !shutdown {
        // The executor died (crash, or killed): the context is LOST for the guest.
        eprintln!("vfm-gpu: ctx {ctx_id}: the executor process ({}) is gone; context lost", ctx.pid);
        if let Some(ctrl) = ctx.ctrl.lock().unwrap().as_ref() {
            let rec = unsafe { ctrl.region().ptr.add(p::OFF_ERROR) as *mut p::ErrorRecord };
            // SAFETY: the error record lies within the control blob, mapped while held.
            unsafe {
                let mut r = std::ptr::read_volatile(rec);
                if r.sticky_status == 0 {
                    r.sticky_status = p::Status::DeviceLost as u32;
                }
                r.context_lost = 1;
                std::ptr::write_volatile(rec, r);
            }
        }
        ctx.shared.lock().unwrap().lost = true;
        ctx.cond.notify_all();
    }
    // Reap the process (it exits once it has released everything).
    let mut status = 0;
    unsafe { waitpid(ctx.pid, &mut status, 0) };
    if status != 0 {
        eprintln!("vfm-gpu: ctx {ctx_id}: executor process {} ended with status {status:#x}", ctx.pid);
    }
}

unsafe extern "C" fn destroy_context(_: *mut c_void, ctx_id: u32) {
    let ctx = state().lock().unwrap().contexts.remove(&ctx_id);
    let Some(ctx) = ctx else { return };
    ctx.shared.lock().unwrap().shutdown = true;
    ctx.cond.notify_all();
    // Closing the link ends the executor (it releases the context's objects and
    // exits); the reader sees the end and reaps it.
    let _ = ctx.link.shutdown(std::net::Shutdown::Both);
    let threads = std::mem::take(&mut *ctx.threads.lock().unwrap());
    let fence_worker = threads.into_iter().next();
    if let Some(h) = fence_worker {
        let _ = h.join();
    }
    // The reader is left to reap the process: libkrun need not wait for its teardown.
    if stats() {
        let n = state().lock().unwrap().resources.len();
        eprintln!("vfm-gpu: ctx {ctx_id} destroyed; {n} blobs left (all contexts), {:.1} MB mapped", blob_bytes() as f64 / 1e6);
    }
}

unsafe extern "C" fn submit(_: *mut c_void, ctx_id: u32, cmd: *const u8, len: u32) -> i32 {
    if len as usize != std::mem::size_of::<p::VgpuCmd>() {
        return -1;
    }
    // SAFETY: libkrun passes `len` readable bytes.
    let c: p::VgpuCmd = unsafe { std::ptr::read_unaligned(cmd as *const p::VgpuCmd) };
    let Some(ctx) = state().lock().unwrap().contexts.get(&ctx_id).cloned() else { return -1 };
    let wait = match c.ty {
        p::vgpu::KICK => None,
        p::vgpu::WAIT_REPLY if c.index < p::REPLY_SLOTS => Some(Wait::Reply { slot: c.index, seq: c.value }),
        p::vgpu::WAIT_EVENT if c.index < p::EVENT_SLOTS => Some(Wait::Event { slot: c.index, value: c.value }),
        p::vgpu::WAIT_SPACE => Some(Wait::Space { tail: c.value }),
        _ => return -1,
    };
    if c.reserved != 0 {
        return -1;
    }
    if let Some(w) = wait {
        ctx.shared.lock().unwrap().last_wait[p::VGPU_RING_WAIT as usize] = Some(w);
    }
    // A client that starts waiting also gets its messages processed: should a
    // doorbell ever be lost, the wait it is in costs a round trip, not a hang.
    ctx.ring_bell();
    0
}

unsafe extern "C" fn create_fence(_: *mut c_void, ctx_id: u32, ring: u32, fence_id: u64) -> i32 {
    let Some(ctx) = state().lock().unwrap().contexts.get(&ctx_id).cloned() else { return -1 };
    if ring as usize >= 2 {
        return -1;
    }
    let mut sh = ctx.shared.lock().unwrap();
    let wait = sh.last_wait[ring as usize].take();
    sh.pending.push(Pending { ring, fence_id, wait, deadline: Instant::now() + WAIT_FENCE_MAX });
    sh.fences_new = true;
    drop(sh);
    ctx.cond.notify_all();
    0
}

unsafe extern "C" fn create_blob(_: *mut c_void, ctx_id: u32, resource_id: u32, blob_id: u64, size: u64, host_ptr: *mut *mut c_void) -> i32 {
    if blob_id >= p::MAX_ARENAS as u64 || size == 0 || size % p::PAGE as u64 != 0 || size > 1 << 32 {
        return -1;
    }
    let mut st = state().lock().unwrap();
    let Some(ctx) = st.contexts.get(&ctx_id).cloned() else { return -1 };
    if st.resources.contains_key(&resource_id) || ctx.blob_ids.lock().unwrap().contains_key(&(blob_id as u32)) {
        return -1;
    }
    let Some((region, fd)) = link::shared_memory(size as usize) else { return -1 };
    BLOB_BYTES.fetch_add(size, Ordering::Relaxed);
    let blob = Arc::new(Blob { map: link::Mapping(region) });
    // A dead executor does not fail the guest's call: the context is LOST already.
    ctx.send(link::Msg { kind: link::BLOB_ADD, blob: blob_id as u32, size }, Some(fd.as_raw_fd()));
    drop(fd);
    if blob_id == 0 {
        *ctx.ctrl.lock().unwrap() = Some(blob.clone());
    }
    ctx.blob_ids.lock().unwrap().insert(blob_id as u32, resource_id);
    st.resources.insert(resource_id, (ctx_id, blob_id as u32, blob));
    unsafe { *host_ptr = region.ptr as *mut c_void };
    0
}

/// The guest destroyed the blob; libkrun has removed it from the guest's address
/// space. The executor drops its mapping once nothing of its own uses it.
unsafe extern "C" fn destroy_blob(_: *mut c_void, resource_id: u32) {
    let mut st = state().lock().unwrap();
    let Some((ctx_id, blob_id, blob)) = st.resources.remove(&resource_id) else { return };
    if let Some(ctx) = st.contexts.get(&ctx_id) {
        let mut ids = ctx.blob_ids.lock().unwrap();
        if ids.get(&blob_id) == Some(&resource_id) {
            ids.remove(&blob_id);
            ctx.send(link::Msg { kind: link::BLOB_DROP, blob: blob_id, size: 0 }, None);
        }
    }
    drop(st);
    drop(blob);
}

fn satisfied(ctrl: Option<Region>, wait: Option<Wait>) -> bool {
    let Some(w) = wait else { return true };
    let Some(ctrl) = ctrl else { return false };
    let read = |off: usize| unsafe { (*(ctrl.ptr.add(off) as *const AtomicU64)).load(Ordering::Acquire) };
    match w {
        Wait::Reply { slot, seq } => read(p::OFF_SLOTS + slot as usize * std::mem::size_of::<p::ReplySlot>()) >= seq,
        Wait::Event { slot, value } => read(p::OFF_EVENTS + 8 * slot as usize) >= value,
        Wait::Space { tail } => read(p::OFF_RING_CTRL + 128) >= tail,
    }
}

/// Complete the context's fences as their conditions hold (or at their deadlines).
fn fence_worker(ctx_id: u32, ctx: Arc<Ctx>) {
    let mut last_stats = Instant::now();
    loop {
        {
            let mut sh = ctx.shared.lock().unwrap();
            if !sh.woken && !sh.fences_new && !sh.shutdown && !sh.lost {
                let t = if sh.pending.is_empty() { Duration::from_millis(100) } else { WAIT_FENCE_MAX / 2 };
                sh = ctx.cond.wait_timeout(sh, t).unwrap().0;
            }
            if sh.shutdown {
                return;
            }
            sh.woken = false;
            sh.fences_new = false;
        }
        if stats() && last_stats.elapsed() >= Duration::from_secs(10) {
            last_stats = Instant::now();
            let n = ctx.blob_ids.lock().unwrap().len();
            eprintln!("vfm-gpu: ctx {ctx_id}: {n} blobs; blob memory mapped (all contexts) {:.1} MB", blob_bytes() as f64 / 1e6);
        }
        complete_fences(ctx_id, &ctx);
    }
}

/// Complete fences whose condition holds; all of them once the context is lost.
fn complete_fences(ctx_id: u32, ctx: &Ctx) {
    let ctrl = ctx.ctrl.lock().unwrap().clone();
    let region = ctrl.as_ref().map(|b| b.region());
    let done: Vec<(u32, u64)> = {
        let mut sh = ctx.shared.lock().unwrap();
        let lost = sh.lost;
        let now = Instant::now();
        let mut done = Vec::new();
        sh.pending.retain(|pf| {
            if lost || now >= pf.deadline || satisfied(region, pf.wait) {
                done.push((pf.ring, pf.fence_id));
                false
            } else {
                true
            }
        });
        done
    };
    for (ring, fence_id) in done {
        signal(ctx_id, ring, fence_id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Blobs are shared memory the executor process can map; a destroyed blob is
    /// unmapped here, and its id can be used again.
    #[test]
    fn blobs_and_contexts() {
        const SIZE: u64 = 4 * p::PAGE as u64;
        // no real executor: the context is LOST at once, blobs still work for the guest
        unsafe { std::env::set_var("VFM_GPU_EXECUTOR", "/usr/bin/true") };
        let null = std::ptr::null_mut();
        let before = blob_bytes();
        unsafe {
            assert_eq!(create_context(null, 77), 0);
            let mut host: *mut c_void = null;
            assert_eq!(create_blob(null, 77, 900, 3, SIZE, &mut host), 0);
            assert_eq!(create_blob(null, 77, 901, 3, SIZE, &mut host), -1, "blob id in use");
            assert_eq!(blob_bytes(), before + SIZE);
            *(host as *mut u8) = 0x5a; // writable
            destroy_blob(null, 900);
            assert_eq!(blob_bytes(), before, "destroyed: unmapped");
            assert_eq!(create_blob(null, 77, 902, 3, SIZE, &mut host), 0, "the id is free again");
            // the executor (here /usr/bin/true) is gone: fences complete at once
            assert_eq!(create_fence(null, 77, 1, 5), 0);
            let t0 = Instant::now();
            while !state().lock().unwrap().contexts[&77].shared.lock().unwrap().pending.is_empty() {
                assert!(t0.elapsed() < Duration::from_secs(5), "fence of a lost context completed");
                std::thread::sleep(Duration::from_millis(10));
            }
            destroy_context(null, 77);
            destroy_blob(null, 902);
            assert_eq!(blob_bytes(), before);
        }
    }
}
