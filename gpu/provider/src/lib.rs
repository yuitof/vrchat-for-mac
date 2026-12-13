//! libkrun virtio-gpu context provider for vfm-gpu (transport T2).
//!
//! libkrun (patches/libkrun/0001) loads this library from
//! `KRUN_GPU_CONTEXT_PROVIDER` and routes contexts of capset 29 here. Each
//! context gets host-visible blobs (anonymous shared memory, 16 KiB aligned,
//! mapped into the guest by libkrun) and a worker thread that runs the
//! executor on doorbells and completes fences whose wait condition holds.
//!
//! Blob memory is reference counted (`Mapping`): the provider holds a reference
//! until the guest destroys the blob (libkrun removes the guest mapping first:
//! patches/libkrun/0001), the executor one per registered arena and per Metal
//! buffer built on it, the worker one for the control blob. The last one to go
//! unmaps the memory, so nothing on the host can reach freed memory.
//!
//! The executor runs in the VMM process here (development mode allowed by
//! ADR-0004); the cross-process variant is gpu/executor's T1 binary.
//!
//! SPDX-License-Identifier: MIT
use std::collections::HashMap;
use std::ffi::c_void;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// How long the worker keeps polling the ring after the last message.
const POLL_WINDOW: Duration = Duration::from_micros(500);

use vfm_gpu_executor::{Blobs, Context, Keep, Region};

unsafe extern "C" {
    fn objc_autoreleasePoolPush() -> *mut c_void;
    fn objc_autoreleasePoolPop(pool: *mut c_void);
}

/// Process the ring inside an autorelease pool: DXMT's unix functions return
/// autoreleased objects; the executor keeps what it needs retained in its tables.
fn process<B: Blobs>(ex: &mut Context<B>) -> usize {
    let pool = unsafe { objc_autoreleasePoolPush() };
    let n = ex.process();
    unsafe { objc_autoreleasePoolPop(pool) };
    n
}

/// DXMT's unix side for protocol v1 (VFM_DXMT_LIB, set by vfm-vmm), loaded once.
fn dxmt_path() -> Option<String> {
    std::env::var("VFM_DXMT_LIB").ok().filter(|p| std::path::Path::new(p).exists())
}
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

#[derive(Default)]
struct Shared {
    kicked: bool,
    /// A fence arrived since the worker last checked: never sleep over it (a condvar
    /// notification while the worker is busy would otherwise be lost, and the fence
    /// would wait for the next timeout: 4-8 ms mean waits measured in VRChat).
    fences_new: bool,
    shutdown: bool,
    /// The wait condition of the last WAIT command per ring, consumed by the next fence.
    last_wait: [Option<Wait>; 2],
    pending: Vec<Pending>,
}

struct Ctx {
    blobs: BlobMap,
    shared: Mutex<Shared>,
    cond: Condvar,
    worker: Mutex<Option<JoinHandle<()>>>,
}

/// One blob's memory, unmapped when the last reference is dropped.
struct Mapping(Region);
unsafe impl Sync for Mapping {}
impl Drop for Mapping {
    fn drop(&mut self) {
        unsafe extern "C" {
            fn munmap(addr: *mut c_void, len: usize) -> i32;
        }
        // SAFETY: mapped by anon_shared(); no reference to it is left.
        unsafe { munmap(self.0.ptr as *mut c_void, self.0.len) };
        let left = BLOB_BYTES.fetch_sub(self.0.len as u64, Ordering::Relaxed) - self.0.len as u64;
        if std::env::var_os("VFMG_STATS").is_some() {
            eprintln!("vfm-gpu: unmapped {:.1} MB of blob memory; {:.1} MB mapped", self.0.len as f64 / 1e6, left as f64 / 1e6);
        }
    }
}

/// Blob memory currently mapped by the provider (statistics).
static BLOB_BYTES: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Default)]
struct BlobMap(Arc<Mutex<HashMap<u32, Arc<Mapping>>>>);
impl Blobs for BlobMap {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.0.lock().unwrap().get(&blob).map(|m| m.0)
    }
    fn resolve_kept(&self, blob: u32) -> Option<(Region, Option<Keep>)> {
        let m = self.0.lock().unwrap().get(&blob)?.clone();
        Some((m.0, Some(m as Keep)))
    }
}

#[derive(Default)]
struct State {
    sink: Option<FenceSink>,
    contexts: HashMap<u32, Arc<Ctx>>,
    /// resource id -> (ctx id, blob id, memory)
    resources: HashMap<u32, (u32, u32, Arc<Mapping>)>,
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

unsafe extern "C" fn create_context(_: *mut c_void, ctx_id: u32) -> i32 {
    let ctx = Arc::new(Ctx {
        blobs: BlobMap::default(),
        shared: Mutex::new(Shared::default()),
        cond: Condvar::new(),
        worker: Mutex::new(None),
    });
    let mut st = state().lock().unwrap();
    if st.contexts.contains_key(&ctx_id) {
        return -1;
    }
    let worker_ctx = ctx.clone();
    let handle = std::thread::Builder::new()
        .name(format!("vfm-gpu-ctx{ctx_id}"))
        .spawn(move || worker(ctx_id, worker_ctx))
        .expect("spawn worker");
    *ctx.worker.lock().unwrap() = Some(handle);
    st.contexts.insert(ctx_id, ctx);
    0
}

unsafe extern "C" fn destroy_context(_: *mut c_void, ctx_id: u32) {
    let ctx = state().lock().unwrap().contexts.remove(&ctx_id);
    if let Some(ctx) = ctx {
        ctx.shared.lock().unwrap().shutdown = true;
        ctx.cond.notify_all();
        if let Some(h) = ctx.worker.lock().unwrap().take() {
            let _ = h.join();
        }
    }
    if std::env::var_os("VFMG_STATS").is_some() {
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
    let mut sh = ctx.shared.lock().unwrap();
    match wait {
        None => sh.kicked = true,
        Some(w) => sh.last_wait[p::VGPU_RING_WAIT as usize] = Some(w),
    }
    drop(sh);
    ctx.cond.notify_all();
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
    let mut blobs = ctx.blobs.0.lock().unwrap();
    if blobs.contains_key(&(blob_id as u32)) {
        return -1;
    }
    if st.resources.contains_key(&resource_id) {
        return -1;
    }
    let Some(region) = anon_shared(size as usize) else { return -1 };
    BLOB_BYTES.fetch_add(size, Ordering::Relaxed);
    let m = Arc::new(Mapping(region));
    blobs.insert(blob_id as u32, m.clone());
    drop(blobs);
    st.resources.insert(resource_id, (ctx_id, blob_id as u32, m));
    unsafe { *host_ptr = region.ptr as *mut c_void };
    ctx.cond.notify_all(); // the control blob may have arrived
    0
}

/// The guest destroyed the blob; libkrun has removed it from the guest's address
/// space. The provider drops its references: the memory is unmapped once the
/// executor and any Metal buffers built on it are done with it too.
unsafe extern "C" fn destroy_blob(_: *mut c_void, resource_id: u32) {
    let mut st = state().lock().unwrap();
    let Some((ctx_id, blob_id, m)) = st.resources.remove(&resource_id) else { return };
    if let Some(ctx) = st.contexts.get(&ctx_id) {
        let mut blobs = ctx.blobs.0.lock().unwrap();
        // only this blob's entry (a blob id may have been reused since)
        if blobs.get(&blob_id).is_some_and(|b| Arc::ptr_eq(b, &m)) {
            blobs.remove(&blob_id);
        }
    }
    drop(st);
    drop(m);
}

/// Blob memory the provider has mapped (all contexts), for statistics.
pub fn blob_bytes() -> u64 {
    BLOB_BYTES.load(Ordering::Relaxed)
}

fn anon_shared(len: usize) -> Option<Region> {
    unsafe extern "C" {
        fn mmap(addr: *mut c_void, len: usize, prot: i32, flags: i32, fd: i32, off: i64) -> *mut c_void;
    }
    const PROT_RW: i32 = 0x01 | 0x02;
    const MAP_SHARED_ANON: i32 = 0x0001 | 0x1000;
    let ptr = unsafe { mmap(std::ptr::null_mut(), len, PROT_RW, MAP_SHARED_ANON, -1, 0) };
    (ptr as isize != -1).then_some(Region { ptr: ptr as *mut u8, len })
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

fn worker(ctx_id: u32, ctx: Arc<Ctx>) {
    let mut executor: Option<Context<BlobMap>> = None;
    // The control blob, held for the worker's lifetime once it exists.
    let mut ctrl: Option<(Region, Option<Keep>)> = None;
    let stats = std::env::var_os("VFMG_STATS").is_some();
    let mut last_stats = Instant::now();
    // With protocol v1 every event/reply change arrives through the waker; the PoC
    // mirrors events from Metal's queues directly, so pending waits are re-checked often.
    let mut v1 = false;
    loop {
        let (kicked, new_waits, have_pending) = {
            let mut sh = ctx.shared.lock().unwrap();
            let poc_pending = !v1 && !sh.pending.is_empty();
            if !sh.kicked && !sh.fences_new && !sh.shutdown {
                let t = if poc_pending {
                    Duration::from_micros(50)
                } else if !sh.pending.is_empty() {
                    WAIT_FENCE_MAX / 2 // expire waits on time
                } else {
                    Duration::from_millis(100)
                };
                sh = ctx.cond.wait_timeout(sh, t).unwrap().0;
            }
            if sh.shutdown {
                return;
            }
            let k = std::mem::take(&mut sh.kicked);
            let n = std::mem::take(&mut sh.fences_new);
            (k, n, !sh.pending.is_empty())
        };
        if stats && last_stats.elapsed() >= Duration::from_secs(10) {
            last_stats = Instant::now();
            let n = ctx.blobs.0.lock().unwrap().len();
            eprintln!("vfm-gpu: ctx {ctx_id}: {n} blobs; blob memory mapped (all contexts) {:.1} MB", blob_bytes() as f64 / 1e6);
        }
        if ctrl.is_none() {
            ctrl = ctx.blobs.resolve_kept(0);
        }
        let ctrl_region = ctrl.as_ref().map(|c| c.0);
        if executor.is_none() {
            if let Some(ctrl) = ctrl_region {
                executor = Context::new(ctrl, ctx.blobs.clone());
                if let (Some(ex), Some(path)) = (executor.as_mut(), dxmt_path()) {
                    match vfm_gpu_executor::v1::Dxmt::load(&path) {
                        Some(dxmt) => {
                            let wake = ctx.clone();
                            ex.enable_v1(dxmt, Some(Box::new(move || {
                                wake.shared.lock().unwrap().kicked = true;
                                wake.cond.notify_one();
                            })));
                            v1 = true;
                        }
                        None => eprintln!("vfm-gpu: cannot load {path}; protocol v1 disabled"),
                    }
                }
                // Context::new sets host_idle; messages published before that got no
                // doorbell, so process once now.
                if let Some(ex) = executor.as_mut() {
                    process(ex);
                    complete_fences(ctx_id, &ctx, ctrl_region);
                }
            }
        }
        if let Some(ex) = executor.as_mut() {
            // A client that starts waiting also gets its messages processed: should a
            // doorbell ever be lost, the wait it is in costs a round trip, not a hang.
            if kicked || new_waits || (have_pending && !v1) {
                // Process, then keep polling the ring for a short while: back-to-back
                // messages then need no doorbell (clients skip it while host_idle == 0).
                let ctrl = ctrl_region.unwrap(); // the executor exists, so does the control blob
                let idle = unsafe { &*(ctrl.ptr.add(p::OFF_RING_CTRL + 136) as *const AtomicU32) };
                idle.store(0, Ordering::SeqCst);
                let until = Instant::now() + POLL_WINDOW;
                loop {
                    if process(ex) > 0 {
                        complete_fences(ctx_id, &ctx, ctrl_region);
                        continue;
                    }
                    if Instant::now() >= until {
                        break;
                    }
                    std::hint::spin_loop();
                }
                idle.store(1, Ordering::SeqCst);
                // Dekker handshake with the client (head store, then host_idle load):
                // a message published before host_idle became visible is processed now.
                std::sync::atomic::fence(Ordering::SeqCst);
                if process(ex) > 0 {
                    complete_fences(ctx_id, &ctx, ctrl_region);
                }
            }
        }
        complete_fences(ctx_id, &ctx, ctrl_region);
    }
}

/// Complete fences whose condition holds; returns whether some remain pending.
/// `ctrl`: the control blob, kept mapped by the caller.
fn complete_fences(ctx_id: u32, ctx: &Ctx, ctrl: Option<Region>) -> bool {
    {
        let done: Vec<(u32, u64)> = {
            let mut sh = ctx.shared.lock().unwrap();
            let mut done = Vec::new();
            let now = Instant::now();
            sh.pending.retain(|pf| {
                if now >= pf.deadline || satisfied(ctrl, pf.wait) {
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
    !ctx.shared.lock().unwrap().pending.is_empty()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A destroyed blob stays mapped while the executor (or a Metal buffer) still holds
    /// a reference, and is unmapped when the last one goes; a blob id can then be reused.
    #[test]
    fn blob_memory_lives_until_the_last_reference() {
        const SIZE: u64 = 4 * p::PAGE as u64;
        let null = std::ptr::null_mut();
        let before = blob_bytes();
        unsafe {
            assert_eq!(create_context(null, 77), 0);
            let mut host: *mut c_void = null;
            assert_eq!(create_blob(null, 77, 900, 3, SIZE, &mut host), 0);
            assert_eq!(create_blob(null, 77, 901, 3, SIZE, &mut host), -1, "blob id in use");
            assert_eq!(blob_bytes(), before + SIZE);
            let blobs = state().lock().unwrap().contexts[&77].blobs.clone();
            let (region, keep) = blobs.resolve_kept(3).unwrap();
            assert_eq!(region.ptr as *mut c_void, host);
            *region.ptr = 0x5a; // writable

            destroy_blob(null, 900);
            assert!(blobs.resolve(3).is_none(), "the guest's blob is gone");
            assert_eq!(blob_bytes(), before + SIZE, "still referenced: still mapped");
            assert_eq!(*region.ptr, 0x5a);
            drop(keep);
            assert_eq!(blob_bytes(), before, "last reference: unmapped");

            assert_eq!(create_blob(null, 77, 902, 3, SIZE, &mut host), 0, "the id is free again");
            // context first, then the guest's blob (a process exiting)
            drop(blobs);
            destroy_context(null, 77);
            assert_eq!(blob_bytes(), before + SIZE, "the guest still maps it");
            destroy_blob(null, 902);
            assert_eq!(blob_bytes(), before);
        }
    }
}
