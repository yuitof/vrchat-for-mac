//! libkrun virtio-gpu context provider for vfm-gpu (transport T2).
//!
//! libkrun (patches/libkrun/0001) loads this library from
//! `KRUN_GPU_CONTEXT_PROVIDER` and routes contexts of capset 29 here. Each
//! context gets host-visible blobs (anonymous shared memory, 16 KiB aligned,
//! mapped into the guest by libkrun) and a worker thread that runs the
//! executor on doorbells and completes fences whose wait condition holds.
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

use vfm_gpu_executor::{Blobs, Context, Region};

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

#[derive(Clone, Default)]
struct BlobMap(Arc<Mutex<HashMap<u32, Region>>>);
impl Blobs for BlobMap {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.0.lock().unwrap().get(&blob).copied()
    }
}

#[derive(Default)]
struct State {
    sink: Option<FenceSink>,
    contexts: HashMap<u32, Arc<Ctx>>,
    /// resource id -> (ctx id, blob id, memory)
    resources: HashMap<u32, (u32, u32, Region)>,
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
    let Some(region) = anon_shared(size as usize) else { return -1 };
    blobs.insert(blob_id as u32, region);
    drop(blobs);
    st.resources.insert(resource_id, (ctx_id, blob_id as u32, region));
    unsafe { *host_ptr = region.ptr as *mut c_void };
    ctx.cond.notify_all(); // the control blob may have arrived
    0
}

unsafe extern "C" fn destroy_blob(_: *mut c_void, resource_id: u32) {
    // Memory stays mapped: Metal objects and event listeners of the context may
    // still reference it. Reclaiming it with the context is future work (M15).
    state().lock().unwrap().resources.remove(&resource_id);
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
        if executor.is_none() {
            if let Some(ctrl) = ctx.blobs.resolve(0) {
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
                    complete_fences(ctx_id, &ctx);
                }
            }
        }
        if let Some(ex) = executor.as_mut() {
            // A client that starts waiting also gets its messages processed: should a
            // doorbell ever be lost, the wait it is in costs a round trip, not a hang.
            if kicked || new_waits || (have_pending && !v1) {
                // Process, then keep polling the ring for a short while: back-to-back
                // messages then need no doorbell (clients skip it while host_idle == 0).
                let ctrl = ctx.blobs.resolve(0).unwrap();
                let idle = unsafe { &*(ctrl.ptr.add(p::OFF_RING_CTRL + 136) as *const AtomicU32) };
                idle.store(0, Ordering::SeqCst);
                let until = Instant::now() + POLL_WINDOW;
                loop {
                    if process(ex) > 0 {
                        complete_fences(ctx_id, &ctx);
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
                    complete_fences(ctx_id, &ctx);
                }
            }
        }
        complete_fences(ctx_id, &ctx);
    }
}

/// Complete fences whose condition holds; returns whether some remain pending.
fn complete_fences(ctx_id: u32, ctx: &Ctx) -> bool {
    {
        let ctrl = ctx.blobs.resolve(0);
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
