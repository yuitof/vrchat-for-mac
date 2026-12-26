//! Protocol v1: forwarding of DXMT's winemetal unix calls (docs/m10-dxmt-integration.md).
//!
//! A message `0x1000 + n` carries call `n` of DXMT's unix-call table: the params
//! struct (`params_size` bytes) followed by extra data. Pointer fields hold
//! references, never addresses:
//!
//!   0                                   NULL
//!   REF_INLINE | offset                 bytes at `offset` in the extra data
//!   REF_ARENA  | arena << 40 | offset   bytes in a registered shared arena
//!
//! The executor resolves every handle (type, generation, state) and every
//! reference (bounds) against the generated descriptor tables, copies
//! referenced data into private memory, substitutes host objects and host
//! pointers, calls DXMT's own unix function, then restores the guest's values
//! in every handle/pointer field before replying, so no host address leaves the
//! executor. Reply: the sanitized params struct, then the outputs (PTR_OUT /
//! PTR_INOUT structs and inline BYTES_OUT) in descriptor order.
//!
//! Object lifetime: the executor holds its own retain on every object in the
//! table and mirrors the guest's retain/release count; an over-release is
//! rejected instead of being forwarded to Metal.
//!
//! SPDX-License-Identifier: MIT

use std::ffi::{CString, c_void};

use vfm_gpu_proto::v1_tables as t;
use vfm_gpu_proto::{self as p, Status};

mod pipeline;
mod special;
mod state;

pub const OP_BASE: u16 = 0x1000;
pub const REF_TAG_MASK: u64 = 0xff << 56;
pub const REF_INLINE: u64 = 0x01 << 56;
pub const REF_ARENA: u64 = 0x02 << 56;
/// Largest single byte transfer accepted (bytes_in / bytes_out / strings).
const MAX_TRANSFER: u64 = 256 << 20;
/// Live objects per type (a quota; handle indices themselves may grow to 2^32: clients
/// number objects with a counter, and a busy VRChat world creates ~1500 render encoders a
/// second, so an index limit of 2^20 ran out after ~12 minutes and the game flickered).
const MAX_OBJECTS: usize = 1 << 20;

/// Objects of one type by handle index.
type Table = std::collections::HashMap<u32, Obj, std::hash::BuildHasherDefault<IndexHasher>>;

/// Handle indices are dense counters: a multiplicative mix is enough and much cheaper than SipHash.
#[derive(Default)]
struct IndexHasher(u64);
impl std::hash::Hasher for IndexHasher {
    fn finish(&self) -> u64 {
        self.0
    }
    fn write(&mut self, bytes: &[u8]) {
        for b in bytes {
            self.0 = (self.0 ^ *b as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
        }
    }
    fn write_u32(&mut self, i: u32) {
        self.0 = (i as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
    }
}

type UnixFn = unsafe extern "C" fn(*mut c_void) -> i32;

unsafe extern "C" {
    fn vfmx_guarded_call(f: UnixFn, params: *mut c_void, what: *mut i8, what_len: usize) -> i32;
    fn vfmx_buffer_cpu_length(buffer: *mut c_void) -> u64;
    fn vfmx_cstring_slack(string: *mut c_void, encoding: u64) -> u64;
    fn dlopen(path: *const i8, mode: i32) -> *mut c_void;
    fn dlsym(handle: *mut c_void, sym: *const i8) -> *mut c_void;
}

/// DXMT's Unix-side Metal functions, built by scripts/build-dxmt-host.sh.
#[derive(Clone)]
pub struct Dxmt {
    funcs: *const Option<UnixFn>,
}
unsafe impl Send for Dxmt {}

impl Dxmt {
    pub fn load(path: &str) -> Option<Dxmt> {
        let c = CString::new(path).ok()?;
        // RTLD_NOW | RTLD_LOCAL
        let h = unsafe { dlopen(c.as_ptr(), 0x2 | 0x4) };
        if h.is_null() {
            return None;
        }
        let f = unsafe { dlsym(h, c"__wine_unix_call_funcs".as_ptr()) };
        (!f.is_null()).then_some(Dxmt { funcs: f as *const Option<UnixFn> })
    }

    fn call(&self, index: usize, params: *mut u8) -> Result<i32, Status> {
        // SAFETY: index < t::CALLS (checked by the caller); the table has t::CALLS entries.
        let f = unsafe { *self.funcs.add(index) }.ok_or(Status::Unsupported)?;
        let mut what = [0u8; 256];
        let r = unsafe { vfmx_guarded_call(f, params as *mut c_void, what.as_mut_ptr() as *mut i8, what.len()) };
        if r == 0x7ffffffe {
            let n = what.iter().position(|b| *b == 0).unwrap_or(what.len());
            let name = t::CALL_TABLE.get(index).map_or("?", |c| c.name);
            eprintln!("executor: {name} raised an Objective-C exception: {}", String::from_utf8_lossy(&what[..n]));
            return Err(Status::BadValue);
        }
        Ok(r)
    }

    /// NSObject_retain / NSObject_release on a host object.
    fn retain(&self, obj: u64) {
        let mut o = obj;
        let _ = self.call(0, &mut o as *mut u64 as *mut u8);
    }
    fn release(&self, obj: u64) {
        let mut o = obj;
        let _ = self.call(1, &mut o as *mut u64 as *mut u8);
    }
}

#[derive(Clone, Copy)]
struct Obj {
    ty: u16,
    generation: u32,
    host: u64,
    guest_refs: i64,
    /// Pending autoreleases in guest pools: a non-owned result (a getter's) stays
    /// valid until the guest pool that received it drains (op AUTORELEASE_DRAIN).
    pool_refs: i64,
    /// Not an Objective-C object (airconv shader/bitcode/error, placeholders):
    /// never retained or released through NSObject; destroyed by its own call.
    foreign: bool,
    /// Per-object facts the host keeps (SM50 shader: constant buffer and argument counts).
    aux: [u32; 2],
}

/// Event notifications fired on Metal's queues, waiting to be mirrored into the
/// control blob by the executor thread (never written from the callback: the
/// guest mapping may be gone by the time a late notification fires).
pub struct EventQueue {
    pending: std::sync::Mutex<Vec<(u32, u64)>>,
    /// Arena ranges (arena, offset, length) whose buffer Metal has freed, for ARENA_RECLAIM.
    freed: std::sync::Mutex<Vec<(u32, u64, u64)>>,
    /// Deferred replies (reply slot, seq, reply bytes) of blocking waits.
    replies: std::sync::Mutex<Vec<(u32, u64, Vec<u8>)>>,
    pipelines: std::sync::Mutex<Vec<pipeline::CompletedPipeline>>,
    /// Wakes the executor's thread (the provider worker) after a notification.
    waker: Option<Box<dyn Fn() + Send + Sync>>,
}

impl EventQueue {
    pub fn new(waker: Option<Box<dyn Fn() + Send + Sync>>) -> std::sync::Arc<EventQueue> {
        std::sync::Arc::new(EventQueue {
            pending: std::sync::Mutex::new(Vec::new()),
            freed: std::sync::Mutex::new(Vec::new()),
            replies: std::sync::Mutex::new(Vec::new()),
            pipelines: std::sync::Mutex::new(Vec::new()),
            waker,
        })
    }
    pub fn take(&self) -> Vec<(u32, u64)> {
        std::mem::take(&mut *self.pending.lock().unwrap())
    }
    pub fn take_replies(&self) -> Vec<(u32, u64, Vec<u8>)> {
        std::mem::take(&mut *self.replies.lock().unwrap())
    }
    fn wake(&self) {
        if let Some(w) = &self.waker {
            w();
        }
    }
}

extern "C" fn event_fired(ctx: *mut c_void, value: u64) {
    // SAFETY: created by Box::into_raw in special.rs; Metal calls each block once.
    let b = unsafe { Box::from_raw(ctx as *mut (std::sync::Arc<EventQueue>, u32)) };
    b.0.pending.lock().unwrap().push((b.1, value));
    b.0.wake();
}

/// Dealloc hook of a buffer built on arena memory: reports the range to the client
/// (ARENA_RECLAIM) and drops the buffer's reference to the memory.
extern "C" fn arena_freed(ctx: *mut c_void, _: u64) {
    // SAFETY: created by Box::into_raw in call(); a dealloc hook fires once.
    let b = unsafe { Box::from_raw(ctx as *mut ArenaUse) };
    b.events.freed.lock().unwrap().push((b.arena, b.off, b.len));
}

struct ArenaUse {
    events: std::sync::Arc<EventQueue>,
    arena: u32,
    off: u64,
    len: u64,
    _keep: Option<crate::Keep>,
}

/// A deferred reply: the context for a blocking wait running on a helper queue.
struct Deferred {
    events: std::sync::Arc<EventQueue>,
    slot: u32,
    seq: u64,
    reply: Vec<u8>,
    /// offset of a bool in `reply` that receives "timed out" (waitUntilSignaledValue)
    timeout_flag: Option<usize>,
    /// append the callback's value to the reply (waitUntilCompleted: the final status)
    append_value: bool,
}

extern "C" fn wait_done(ctx: *mut c_void, reached: u64) {
    // SAFETY: created by Box::into_raw in special.rs; each wait calls back once.
    let mut d = unsafe { Box::from_raw(ctx as *mut Deferred) };
    if let Some(off) = d.timeout_flag {
        d.reply[off] = (reached == 0) as u8;
    }
    if d.append_value {
        d.reply.extend_from_slice(&reached.to_le_bytes());
    }
    let Deferred { events, slot, seq, reply, .. } = *d;
    events.replies.lock().unwrap().push((slot, seq, reply));
    events.wake();
}

/// Per-call counts and host time, reported every 5 s on stderr (VFMG_STATS).
struct Stats {
    since: std::time::Instant,
    calls: Vec<(u64, u64, u64)>, // (count, nanoseconds, synchronous count) per call index
    sync: u64,
    bytes: u64,
    presents: u64,
    drawables: u64,
    /// Time of the last present (kept across windows) and the intervals since, in ms.
    last_present: Option<std::time::Instant>,
    intervals: Vec<f32>,
}

/// UTC wall-clock time of day, to line the statistics up with what the user saw.
fn clock() -> String {
    let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    format!("{:02}:{:02}:{:02}", t / 3600 % 24, t / 60 % 60, t % 60)
}

impl Stats {
    fn new() -> Stats {
        Stats { since: std::time::Instant::now(), calls: vec![(0, 0, 0); t::CALLS], sync: 0, bytes: 0, presents: 0, drawables: 0, last_present: None, intervals: Vec::new() }
    }

    /// "p50/p95/p99/max" of the present intervals in this window, in ms.
    fn pacing(&mut self) -> String {
        if self.intervals.is_empty() {
            return "none".into();
        }
        self.intervals.sort_by(f32::total_cmp);
        let at = |q: f64| self.intervals[((self.intervals.len() - 1) as f64 * q).round() as usize];
        format!("{:.1}/{:.1}/{:.1}/{:.1} ms", at(0.5), at(0.95), at(0.99), at(1.0))
    }

    fn record(&mut self, index: usize, bytes: usize, sync: bool, took: std::time::Duration) {
        if let Some(c) = self.calls.get_mut(index) {
            c.0 += 1;
            c.1 += took.as_nanos() as u64;
            c.2 += sync as u64;
        }
        self.sync += sync as u64;
        self.bytes += bytes as u64;
        if t::CALL_TABLE.get(index).is_some_and(|c| c.name.starts_with("_MTLCommandBuffer_presentDrawable")) {
            self.presents += 1;
            let now = std::time::Instant::now();
            if let Some(last) = self.last_present.replace(now) {
                self.intervals.push(now.duration_since(last).as_secs_f32() * 1e3);
            }
        }
        if t::CALL_TABLE.get(index).is_some_and(|c| c.name == "_MetalLayer_nextDrawable") {
            self.drawables += 1;
        }
        let secs = self.since.elapsed().as_secs_f64();
        if secs < 5.0 {
            return;
        }
        let total: u64 = self.calls.iter().map(|c| c.0).sum();
        let frames = self.presents.max(1) as f64;
        let mut syncs: Vec<(usize, u64)> = self.calls.iter().enumerate().filter(|(_, c)| c.2 > 0).map(|(i, c)| (i, c.2)).collect();
        syncs.sort_by_key(|(_, n)| std::cmp::Reverse(*n));
        let syncs: Vec<String> = syncs
            .iter()
            .take(8)
            .map(|(i, n)| format!("{} {:.1}", t::CALL_TABLE[*i].name.trim_start_matches('_'), *n as f64 / frames))
            .collect();
        let mut top: Vec<(usize, (u64, u64, u64))> = self.calls.iter().copied().enumerate().filter(|(_, c)| c.0 > 0).collect();
        top.sort_by_key(|(_, c)| std::cmp::Reverse(c.1));
        let top: Vec<String> = top
            .iter()
            .take(6)
            .map(|(i, (n, ns, _))| {
                format!("{} {:.0}/s {:.1}ms/s", t::CALL_TABLE[*i].name.trim_start_matches('_'), *n as f64 / secs, *ns as f64 / secs / 1e6)
            })
            .collect();
        eprintln!(
            "vfmg-stats: [{}] {:.1} fps ({:.1} drawables/s), GPU memory {:.2} GB, {:.0} calls/s ({:.1}/frame, {:.1} sync/frame), {:.1} MB/s in; top host time: {}",
            clock(),
            self.presents as f64 / secs,
            self.drawables as f64 / secs,
            crate::metal::device_allocated() as f64 / 1e9,
            total as f64 / secs,
            total as f64 / frames,
            self.sync as f64 / frames,
            self.bytes as f64 / secs / 1e6,
            top.join(", ")
        );
        eprintln!("vfmg-stats: sync calls per frame: {}", syncs.join(", "));
        eprintln!("vfmg-stats: present interval p50/p95/p99/max: {}", self.pacing());
        let last_present = self.last_present;
        *self = Stats::new();
        self.last_present = last_present;
    }
}

/// Arena lookup provided by the context: (host pointer, length) of an arena.
pub trait Arenas {
    fn arena(&self, id: u32) -> Option<(*mut u8, usize)>;
    /// A reference keeping the arena's memory mapped (transports that free memory).
    fn keep(&self, _id: u32) -> Option<crate::Keep> {
        None
    }
}

pub struct V1 {
    dxmt: Dxmt,
    /// One table per handle type, indexed by handle index.
    objs: Vec<Table>,
    /// Private copies the current call's pointers refer to (kept alive until the call returns).
    scratch: Vec<Box<[u8]>>,
    pub events: std::sync::Arc<EventQueue>,
    /// Call statistics (VFMG_STATS).
    stats: Option<Stats>,
    /// Arena range (arena, offset, length) an ARENA_MEMORY field of the current call used.
    arena_use: Option<(u32, u64, u64)>,
    /// (reply slot, seq) of the message being executed, when it is synchronous.
    pub current: Option<(u32, u64)>,
    /// Set by a call that answers later: the context must not reply now.
    pub deferred: bool,
    pipelines: pipeline::PendingPipelines,
    /// Command buffer and encoder state (Metal's usage rules: state.rs).
    enc: state::Encoding,
}

/// The guest process is gone (its context ends): drop every reference it and the
/// executor held, so its Metal objects, and the arena memory under its buffers, are
/// freed (they used to live until the VMM exited).
impl Drop for V1 {
    fn drop(&mut self) {
        unsafe extern "C" {
            fn objc_autoreleasePoolPush() -> *mut c_void;
            fn objc_autoreleasePoolPop(pool: *mut c_void);
        }
        // SAFETY: balanced below; deallocation may autorelease.
        let pool = unsafe { objc_autoreleasePoolPush() };
        // Metal asserts when an encoder that was not ended is deallocated.
        let mut encoders = Vec::new();
        for ty in [t::TY_RENDERENCODER, t::TY_COMPUTEENCODER, t::TY_BLITENCODER] {
            for (&idx, o) in &self.objs[ty as usize] {
                if !o.foreign && o.host != 0 {
                    encoders.push((p::handle_make(ty as u8, o.generation, idx), o.host));
                }
            }
        }
        for (h, host) in encoders {
            self.end_if_active(h, host);
        }
        for table in std::mem::take(&mut self.objs) {
            for o in table.into_values() {
                if o.foreign || o.host == 0 {
                    continue; // placeholders: nothing on the host
                }
                for _ in 0..o.guest_refs.max(0) {
                    self.dxmt.release(o.host);
                }
                self.dxmt.release(o.host); // the executor's own reference
            }
        }
        unsafe { objc_autoreleasePoolPop(pool) };
    }
}

fn rd(buf: &[u8], off: usize, width: usize) -> Result<u64, Status> {
    let b = buf.get(off..off + width).ok_or(Status::BadMessage)?;
    let mut v = [0u8; 8];
    v[..width].copy_from_slice(b);
    Ok(u64::from_le_bytes(v))
}
fn wr(buf: &mut [u8], off: usize, v: u64) -> Result<(), Status> {
    buf.get_mut(off..off + 8).ok_or(Status::BadMessage)?.copy_from_slice(&v.to_le_bytes());
    Ok(())
}


impl V1 {
    pub fn new(dxmt: Dxmt, events: std::sync::Arc<EventQueue>) -> V1 {
        V1 { dxmt, enc: Default::default(), objs: (0..256).map(|_| Table::default()).collect(), scratch: Vec::new(), events, stats: None, arena_use: None, current: None, deferred: false, pipelines: Default::default() }
    }

    // ---- handles -------------------------------------------------------------

    fn lookup(&self, h: u64, ty: u16, optional: bool) -> Result<u64, Status> {
        if h == 0 {
            return if optional { Ok(0) } else { Err(Status::BadHandle) };
        }
        let (hty, gen_, idx) = (p::handle_type(h) as u16, p::handle_gen(h), p::handle_index(h));
        let o = *self.objs[hty as u8 as usize].get(&idx).ok_or(Status::BadHandle)?;
        // wildcard lookups (NSObject calls) only reach Objective-C objects
        let type_ok = (ty == t::TY_ANY && !(o.foreign && o.host != 0))
            || o.ty == ty
            || (ty == t::TY_ANYEVENT && [t::TY_EVENT, t::TY_SHAREDEVENT].contains(&o.ty))
            || (ty == t::TY_ALLOCATION && [t::TY_BUFFER, t::TY_TEXTURE, t::TY_HEAP].contains(&o.ty))
            || (ty == t::TY_ANYENCODER && [t::TY_BLITENCODER, t::TY_COMPUTEENCODER, t::TY_RENDERENCODER].contains(&o.ty));
        if o.generation != gen_ || o.ty != hty || !type_ok {
            return Err(Status::BadHandle);
        }
        Ok(o.host)
    }

    /// Validate a client-chosen handle for a new object of type `ty`.
    fn check_new(&self, h: u64, ty: u16) -> Result<(), Status> {
        let (hty, gen_, idx) = (p::handle_type(h) as u16, p::handle_gen(h), p::handle_index(h));
        let tbl = &self.objs[hty as u8 as usize];
        if hty != ty || gen_ == 0 || tbl.contains_key(&idx) || self.pipelines.reserves(hty, idx) {
            return Err(Status::BadHandle);
        }
        if self.pipelines.at_quota(hty, tbl.len()) {
            return Err(Status::OutOfMemory);
        }
        Ok(())
    }

    fn install(&mut self, h: u64, host: u64, owned: bool) {
        // The executor's own reference keeps the object alive while it is in the table.
        self.dxmt.retain(host);
        if owned {
            // the guest owns the +1 the creation returned
        }
        self.objs[p::handle_type(h) as usize].insert(p::handle_index(h), Obj {
            ty: p::handle_type(h) as u16,
            generation: p::handle_gen(h),
            host,
            guest_refs: owned as i64,
            pool_refs: !owned as i64,
            foreign: false,
            aux: [0; 2],
        });
    }

    /// Install a non-Objective-C object (or a placeholder with `host` 0).
    fn install_foreign(&mut self, h: u64, host: u64, aux: [u32; 2]) {
        self.objs[p::handle_type(h) as usize]
            .insert(p::handle_index(h), Obj { ty: p::handle_type(h) as u16, generation: p::handle_gen(h), host, guest_refs: 1, pool_refs: 0, foreign: true, aux });
    }

    fn obj(&self, h: u64) -> Option<Obj> {
        self.objs[p::handle_type(h) as usize].get(&p::handle_index(h)).copied()
    }

    /// Remove a foreign object after its destroy call; returns its host value.
    fn take_foreign(&mut self, h: u64, ty: u16) -> Result<u64, Status> {
        let host = self.lookup(h, ty, false)?;
        let o = self.obj(h).ok_or(Status::BadHandle)?;
        if !o.foreign {
            return Err(Status::BadHandle);
        }
        self.objs[p::handle_type(h) as usize].remove(&p::handle_index(h));
        Ok(host)
    }

    fn guest_retain(&mut self, h: u64) -> Result<(), Status> {
        let host = self.lookup(h, t::TY_ANY, false)?;
        if self.obj(h).is_some_and(|o| o.foreign && o.host != 0) {
            return Err(Status::BadHandle);
        }
        self.dxmt.retain(host);
        self.objs[p::handle_type(h) as usize].get_mut(&p::handle_index(h)).unwrap().guest_refs += 1;
        Ok(())
    }

    /// Metal asserts when an encoder that was not ended is deallocated: end it first.
    fn end_if_active(&mut self, h: u64, host: u64) {
        if self.enc.check("_MTLCommandEncoder_endEncoding", h).is_ok() {
            if let Some(i) = t::CALL_TABLE.iter().position(|c| c.name == "_MTLCommandEncoder_endEncoding") {
                let mut q = host.to_le_bytes();
                let _ = self.dxmt.call(i, q.as_mut_ptr());
                self.enc.after("_MTLCommandEncoder_endEncoding", h, None, 0);
            }
        }
    }

    fn guest_release(&mut self, h: u64) -> Result<(), Status> {
        let host = self.lookup(h, t::TY_ANY, false)?;
        let idx = p::handle_index(h);
        let ty = p::handle_type(h) as usize;
        let o = self.objs[ty].get_mut(&idx).unwrap();
        if o.guest_refs <= 0 || (o.foreign && o.host != 0) {
            return Err(Status::BadHandle); // over-release: never forwarded
        }
        if o.foreign {
            // placeholder (autorelease pool): nothing on the host to release
            o.guest_refs -= 1;
            if o.guest_refs == 0 {
                self.objs[ty].remove(&idx);
                self.enc.forget(h);
            }
            return Ok(());
        }
        o.guest_refs -= 1;
        let last = o.guest_refs == 0 && o.pool_refs == 0;
        if last {
            self.end_if_active(h, host);
        }
        self.dxmt.release(host);
        if last {
            self.dxmt.release(host); // the executor's own reference
            self.objs[ty].remove(&idx);
            self.enc.forget(h);
        }
        Ok(())
    }

    /// ARENA_RECLAIM: report arena ranges whose buffers Metal has freed (as many as fit
    /// a reply: 24 bytes each, [u32 arena][u32 0][u64 offset][u64 length]).
    pub fn arena_reclaim(&mut self, out: &mut Vec<u8>) -> Result<(), Status> {
        let mut freed = self.events.freed.lock().unwrap();
        let n = freed.len().min(p::REPLY_SLOT_DATA / 24);
        for (arena, off, len) in freed.drain(..n) {
            out.extend_from_slice(&arena.to_le_bytes());
            out.extend_from_slice(&0u32.to_le_bytes());
            out.extend_from_slice(&off.to_le_bytes());
            out.extend_from_slice(&len.to_le_bytes());
        }
        Ok(())
    }

    /// A guest autorelease pool drained: drop the pool reference of each handle it held.
    /// (The real autorelease was balanced by the executor's own per-batch pool.)
    pub fn autorelease_drain(&mut self, body: &[u8]) -> Result<(), Status> {
        if body.len() % 8 != 0 {
            return Err(Status::BadMessage);
        }
        // ring messages are padded to 16 bytes: one trailing zero handle is padding
        let body = match body.len() >= 8 && body[body.len() - 8..] == [0; 8] {
            true => &body[..body.len() - 8],
            false => body,
        };
        for c in body.chunks_exact(8) {
            let h = u64::from_le_bytes(c.try_into().unwrap());
            let dbg = crate::diag::debug();
            let host = self.lookup(h, t::TY_ANY, false).inspect_err(|_| {
                if dbg {
                    eprintln!("v1: drain: unknown handle {h:#x}");
                }
            })?;
            let (ty, idx) = (p::handle_type(h) as usize, p::handle_index(h));
            let o = self.objs[ty].get_mut(&idx).unwrap();
            if o.pool_refs <= 0 || o.foreign {
                if dbg {
                    eprintln!("v1: drain: {h:#x} has no pool reference (guest_refs {})", o.guest_refs);
                }
                return Err(Status::BadHandle);
            }
            o.pool_refs -= 1;
            if o.guest_refs == 0 && o.pool_refs == 0 {
                self.end_if_active(h, host);
                self.dxmt.release(host);
                self.objs[ty].remove(&idx);
                self.enc.forget(h);
            }
        }
        Ok(())
    }

    // ---- references ----------------------------------------------------------

    /// Resolve a reference to `len` readable bytes: inline extra data or arena memory.
    fn resolve<A: Arenas>(&self, r: u64, len: u64, extra: &[u8], arenas: &A) -> Result<*mut u8, Status> {
        if len > MAX_TRANSFER {
            return Err(Status::BadValue);
        }
        match r & REF_TAG_MASK {
            REF_INLINE => {
                let off = r & !REF_TAG_MASK;
                let end = off.checked_add(len).ok_or(Status::BadMemory)?;
                if end > extra.len() as u64 {
                    return Err(Status::BadMemory);
                }
                Ok(extra[off as usize..].as_ptr() as *mut u8)
            }
            REF_ARENA => {
                let arena = ((r >> 40) & 0xffff) as u32;
                let off = r & ((1 << 40) - 1);
                let (base, size) = arenas.arena(arena).ok_or(Status::BadMemory)?;
                let end = off.checked_add(len).ok_or(Status::BadMemory)?;
                if end > size as u64 {
                    return Err(Status::BadMemory);
                }
                // SAFETY: within the registered arena.
                Ok(unsafe { base.add(off as usize) })
            }
            _ => Err(Status::BadMemory),
        }
    }

    fn private_copy(&mut self, src: *const u8, len: usize) -> *mut u8 {
        let mut b = vec![0u8; len.max(1)].into_boxed_slice();
        // SAFETY: `src` was resolved for `len` bytes.
        unsafe { std::ptr::copy_nonoverlapping(src, b.as_mut_ptr(), len) };
        let ptr = b.as_mut_ptr();
        self.scratch.push(b);
        ptr
    }

    fn private_zeroed(&mut self, len: usize) -> *mut u8 {
        let mut b = vec![0u8; len.max(1)].into_boxed_slice();
        let ptr = b.as_mut_ptr();
        self.scratch.push(b);
        ptr
    }

    /// Byte length of a BYTES field: a length field, or (exactly what Metal reads) a
    /// texture region sized by the texture's pixel format, or a function constant's type.
    fn length(&self, d: &t::Desc, container: &[u8]) -> Result<u64, Status> {
        use vfm_gpu_proto::formats;
        match d.len_offset {
            t::LEN_TEXTURE_REGION => {
                // the texture field (d.arg) already holds the host texture: handles go first
                let texture = rd(container, d.arg as usize, 8)?;
                let index = t::CALL_TABLE.iter().position(|c| c.name == "_MTLTexture_pixelFormat").ok_or(Status::Unsupported)?;
                let mut q = [0u8; 16];
                wr(&mut q, 0, texture)?;
                self.dxmt.call(index, q.as_mut_ptr())?;
                let g = |o| rd(container, o, 8);
                formats::region_bytes(
                    rd(&q, 8, 8)? as u32,
                    g(t::REGION_WIDTH)?,
                    g(t::REGION_HEIGHT)?,
                    g(t::REGION_DEPTH)?,
                    g(t::REGION_BYTES_PER_ROW)?,
                    g(t::REGION_BYTES_PER_IMAGE)?,
                )
                .ok_or(Status::BadValue)
            }
            t::LEN_BY_DATA_TYPE => match formats::data_type_size(rd(container, d.arg as usize, 2)? as u32) {
                0 => Err(Status::BadValue),
                n => Ok(n as u64),
            },
            off => rd(container, off as usize, d.len_width as usize),
        }
    }

    /// Process the descriptors of one struct in place (`buf` is a private copy).
    /// Pointer fields get host addresses; outputs are queued in `outs`.
    /// `NSString getCString` writes past `maxLength` in Foundation (UTF-8, length 1,
    /// non-ASCII: found by testing it, as this executor lets a guest choose both). Give
    /// it a private buffer with room for the whole string and copy `maxLength` bytes to
    /// the real destination afterwards.
    fn widen_cstring_out(&mut self, call: &str, params: &mut [u8], outs: &mut Vec<Out>) -> Result<(), Status> {
        if call != "_NSString_getCString" {
            return Ok(());
        }
        let (string, dst, max, enc) = (rd(params, 0, 8)?, rd(params, 8, 8)?, rd(params, 16, 8)?, rd(params, 24, 8)?);
        // SAFETY: `string` came from the handle table (translated, type-checked).
        let slack = unsafe { vfmx_cstring_slack(string as *mut c_void, enc) };
        if slack == 0 || slack > 1 << 24 {
            return Err(Status::BadValue);
        }
        let room = self.private_zeroed((max + slack) as usize);
        wr(params, 8, room as u64)?;
        outs.insert(0, Out::Copy { from: room, to: dst as *mut u8, len: max as usize });
        Ok(())
    }

    fn translate<A: Arenas>(
        &mut self,
        buf: &mut [u8],
        descs: &[t::Desc],
        extra: &[u8],
        arenas: &A,
        outs: &mut Vec<Out>,
        new_handles: &mut Vec<(*mut u8, u64)>,
    ) -> Result<(), Status> {
        // Handles first: other fields may depend on them (a texture region's length).
        let handles = descs.iter().filter(|d| matches!(d.kind, t::K_HANDLE_IN | t::K_HANDLE_IN_OPT));
        let others = descs.iter().filter(|d| !matches!(d.kind, t::K_HANDLE_IN | t::K_HANDLE_IN_OPT));
        for d in handles.chain(others) {
            let off = d.offset as usize;
            if d.kind == t::K_ENUM {
                check_enum(rd(buf, off, d.len_width as usize)?, d.arg)?;
                continue;
            }
            if d.kind == t::K_RANGE {
                let v = rd(buf, off, d.len_width as usize)?;
                let &(lo, hi) = t::RANGES.get(d.arg as usize).ok_or(Status::BadValue)?;
                if v < lo || v > hi {
                    return Err(Status::BadValue);
                }
                continue;
            }
            let v = rd(buf, off, 8)?;
            match d.kind {
                t::K_HANDLE_IN | t::K_HANDLE_IN_OPT => {
                    let host = self.lookup(v, d.arg, d.kind == t::K_HANDLE_IN_OPT).inspect_err(|_| {
                        if crate::diag::debug() {
                            eprintln!("v1:   handle field @{} (type {}) = {:#x} rejected", off, d.arg, v);
                        }
                    })?;
                    wr(buf, off, host)?;
                }
                t::K_HANDLE_OUT => {
                    self.check_new(v, d.arg)?;
                    if new_handles.len() >= 64 || new_handles.iter().any(|&(_, h)| h == v) {
                        return Err(Status::BadHandle);
                    }
                    wr(buf, off, 0)?;
                    // SAFETY: `off + 8 <= buf.len()` (wr succeeded); `buf` is the params copy or a
                    // private scratch allocation, neither of which moves until the call returns.
                    new_handles.push((unsafe { buf.as_mut_ptr().add(off) }, v));
                }
                t::K_PTR_IN | t::K_PTR_INOUT | t::K_PTR_OUT => {
                    let st = &t::STRUCTS[d.arg as usize];
                    if v == 0 {
                        // DXMT reads or writes through these pointers unconditionally: never
                        // hand it NULL (found by F2). Outputs go to a discarded scratch struct;
                        // a missing input is a zeroed struct, validated like any other.
                        let ptr = self.private_zeroed(st.size as usize);
                        if d.kind != t::K_PTR_OUT {
                            // SAFETY: private allocation of st.size bytes owned by `scratch`.
                            let sub = unsafe { std::slice::from_raw_parts_mut(ptr, st.size as usize) };
                            self.translate(sub, st.desc, extra, arenas, outs, new_handles)?;
                            if !descriptor_ok(st.name, sub) {
                                return Err(Status::BadValue); // e.g. an all-zero texture
                            }
                        }
                        wr(buf, off, ptr as u64)?;
                        continue;
                    }
                    let ptr = if d.kind == t::K_PTR_OUT {
                        self.private_zeroed(st.size as usize)
                    } else {
                        let src = self.resolve(v, st.size as u64, extra, arenas)?;
                        self.private_copy(src, st.size as usize)
                    };
                    // SAFETY: private allocation of st.size bytes owned by `scratch`.
                    let sub = unsafe { std::slice::from_raw_parts_mut(ptr, st.size as usize) };
                    let original = sub.to_vec();
                    if d.kind != t::K_PTR_OUT {
                        vfm_gpu_proto::formats::normalize(st.name, sub);
                        self.translate(sub, st.desc, extra, arenas, outs, new_handles)?;
                        // Metal aborts the process on an invalid texture descriptor (F2)
                        if !descriptor_ok(st.name, sub) {
                            return Err(Status::BadValue);
                        }
                    }
                    if d.kind != t::K_PTR_IN {
                        outs.push(Out::Struct { ptr, len: st.size as usize, original, desc: st.desc });
                    }
                    wr(buf, off, ptr as u64)?;
                }
                t::K_BYTES_IN | t::K_BYTES_OUT => {
                    if v == 0 {
                        // DXMT copies `len` bytes through the pointer: NULL only for nothing
                        // (and then a valid dummy pointer, found by F2)
                        if self.length(d, buf).unwrap_or(1) != 0 {
                            return Err(Status::BadMemory);
                        }
                        let dummy = self.private_zeroed(0);
                        wr(buf, off, dummy as u64)?;
                        continue;
                    }
                    let len = self.length(d, buf)?;
                    if d.kind == t::K_BYTES_IN {
                        let src = self.resolve(v, len, extra, arenas)?;
                        let ptr = self.private_copy(src, len as usize);
                        wr(buf, off, ptr as u64)?;
                    } else if v & REF_TAG_MASK == REF_ARENA {
                        let dst = self.resolve(v, len, extra, arenas)?;
                        wr(buf, off, dst as u64)?;
                    } else {
                        if len > p::REPLY_SLOT_DATA as u64 {
                            return Err(Status::BadValue); // large outputs must use an arena
                        }
                        let ptr = self.private_zeroed(len as usize);
                        outs.push(Out::Bytes { ptr, len: len as usize });
                        wr(buf, off, ptr as u64)?;
                    }
                }
                t::K_STRING_IN => {
                    if v == 0 {
                        // NSString and friends dereference it: an empty string instead (F2)
                        let empty = self.private_zeroed(1);
                        wr(buf, off, empty as u64)?;
                        continue;
                    }
                    let max = d.arg as u64;
                    let src = self.resolve(v, max.min(available(v, extra, arenas)?), extra, arenas)?;
                    let avail = max.min(available(v, extra, arenas)?) as usize;
                    // SAFETY: `avail` bytes resolved above.
                    let s = unsafe { std::slice::from_raw_parts(src, avail) };
                    let n = s.iter().position(|b| *b == 0).ok_or(Status::BadValue)?;
                    std::str::from_utf8(&s[..n]).map_err(|_| Status::BadValue)?;
                    let ptr = self.private_copy(src, n + 1);
                    wr(buf, off, ptr as u64)?;
                }
                t::K_HANDLE_ARRAY_IN => {
                    let count = rd(buf, d.len_offset as usize, d.len_width as usize)?;
                    if v == 0 && count != 0 {
                        return Err(Status::BadMemory); // DXMT would read `count` entries from NULL
                    }
                    if v == 0 || count == 0 {
                        continue;
                    }
                    if count > 4096 {
                        return Err(Status::BadValue);
                    }
                    let src = self.resolve(v, count * 8, extra, arenas)?;
                    let ptr = self.private_copy(src, (count * 8) as usize);
                    // SAFETY: private array of `count` u64.
                    let arr = unsafe { std::slice::from_raw_parts_mut(ptr as *mut u64, count as usize) };
                    for e in arr.iter_mut() {
                        *e = self.lookup(*e, d.arg, false)?;
                    }
                    wr(buf, off, ptr as u64)?;
                }
                t::K_STRUCT_ARRAY_IN => {
                    let count = rd(buf, d.len_offset as usize, d.len_width as usize)?;
                    if v == 0 && count != 0 {
                        return Err(Status::BadMemory); // DXMT would read `count` entries from NULL
                    }
                    if v == 0 || count == 0 {
                        continue;
                    }
                    let st = &t::STRUCTS[d.arg as usize];
                    if count > 4096 {
                        return Err(Status::BadValue);
                    }
                    let total = count * st.size as u64;
                    let src = self.resolve(v, total, extra, arenas)?;
                    let ptr = self.private_copy(src, total as usize);
                    for i in 0..count as usize {
                        // SAFETY: element i of the private array.
                        let sub = unsafe { std::slice::from_raw_parts_mut(ptr.add(i * st.size as usize), st.size as usize) };
                        self.translate(sub, st.desc, extra, arenas, outs, new_handles)?;
                    }
                    wr(buf, off, ptr as u64)?;
                }
                t::K_ARENA_MEMORY => {
                    if v == 0 {
                        continue; // private storage: Metal allocates
                    }
                    if v & REF_TAG_MASK != REF_ARENA {
                        return Err(Status::BadMemory);
                    }
                    let len = rd(buf, d.len_offset as usize, d.len_width as usize)?;
                    let host = self.resolve(v, len, extra, arenas)?;
                    if host as usize % p::PAGE as usize != 0 {
                        return Err(Status::BadMemory);
                    }
                    wr(buf, off, host as u64)?;
                    // the buffer created on this range reports when Metal frees it
                    self.arena_use = Some((((v >> 40) & 0xffff) as u32, v & ((1 << 40) - 1), len));
                }
                t::K_MUST_BE_ZERO => {
                    if rd(buf, off, 4)? != 0 {
                        return Err(Status::BadValue);
                    }
                }
                _ => return Err(Status::Unsupported),
            }
        }
        Ok(())
    }

    /// Execute call `index` with `body` (params + extra); append the reply to `out`.
    pub fn call<A: Arenas>(&mut self, index: usize, body: &[u8], arenas: &A, out: &mut Vec<u8>) -> Result<(), Status> {
        if !crate::diag::stats() {
            return self.call_inner(index, body, arenas, out);
        }
        let t0 = std::time::Instant::now();
        let r = self.call_inner(index, body, arenas, out);
        let sync = self.current.is_some();
        self.stats.get_or_insert_with(Stats::new).record(index, body.len(), sync, t0.elapsed());
        r
    }

    fn call_inner<A: Arenas>(&mut self, index: usize, body: &[u8], arenas: &A, out: &mut Vec<u8>) -> Result<(), Status> {
        let call = t::CALL_TABLE.get(index).ok_or(Status::Unsupported)?;
        if crate::diag::trace() {
            eprintln!("v1: {} ({} bytes)", call.name, body.len());
        }
        // Shader translation runs in the guest (ADR-0014): the host never parses DXBC.
        // A clean error (not a lost context) tells an old client what happened.
        if call.flags & t::CF_LOCAL != 0 {
            return Err(Status::Unsupported);
        }
        if call.flags & t::CF_FORBIDDEN != 0 {
            return Err(Status::BadValue);
        }
        let size = call.params_size as usize;
        if body.len() < size {
            return Err(Status::BadMessage);
        }
        if call.flags & (t::CF_HOST_IMPL | t::CF_SPECIAL) != 0 {
            self.scratch.clear();
            let r = self.special(index, &body[..size], &body[size..], arenas, out);
            self.scratch.clear();
            if let Err(e) = r {
                if crate::diag::debug() {
                    eprintln!("v1: {} rejected: {:?}", call.name, e);
                }
            }
            return r;
        }
        if matches!(call.name, "_MTLDevice_newRenderPipelineState" | "_MTLDevice_newMeshRenderPipelineState") {
            return self.compile_pipeline(index, &body[..size], &body[size..], arenas, out);
        }
        // retain/release are mirrored, never forwarded blindly
        if index == 0 || index == 1 {
            let h = rd(body, 0, 8)?;
            return if index == 0 { self.guest_retain(h) } else { self.guest_release(h) };
        }
        let (params_in, extra) = body.split_at(size);
        let mut params = params_in.to_vec();
        let original = params.clone();
        let mut outs = Vec::new();
        let mut new_handles = Vec::new();
        self.arena_use = None;
        self.scratch.clear();
        let receiver = rd(&params, 0, 8).unwrap_or(0);
        if let Err(e) = self.enc.check(call.name, receiver) {
            if crate::diag::debug() {
                eprintln!("v1: {} refused: receiver {receiver:#x} is not in a state that allows it", call.name);
            }
            return Err(e);
        }
        let result = (|| {
            self.translate(&mut params, call.desc, extra, arenas, &mut outs, &mut new_handles)?;
            check_cpu_range(call.name, &params)?;
            check_new_buffer(call.name, &params)?;
            self.widen_cstring_out(call.name, &mut params, &mut outs)?;
            if call.name == "_MetalLayer_nextDrawable" {
                crate::metal::layer_pace(rd(&params, 0, 8)?); // the translated (host) layer
            }
            if call.name.starts_with("_MTLCommandBuffer_presentDrawable") {
                // the translated (host) command buffer, which is open and without an encoder, and the drawable
                crate::metal::blur_corner(rd(&params, 0, 8)?, rd(&params, 8, 8)?);
            }
            let status = self.dxmt.call(index, params.as_mut_ptr())?;
            if status == 0 && call.name == "_WMTQueryDisplaySettingForLayer" {
                let layer = rd(&params, t::off::UNIXCALL_QUERY_DISPLAY_SETTING_FOR_LAYER__LAYER, 8)?;
                let rate = crate::metal::layer_refresh_rate(layer);
                wr(&mut params, t::off::UNIXCALL_QUERY_DISPLAY_SETTING_FOR_LAYER__REFRESH_RATE, rate.to_bits())?;
                let pixels = crate::metal::layer_window_pixels(layer);
                wr(&mut params, t::off::UNIXCALL_QUERY_DISPLAY_SETTING_FOR_LAYER__WINDOW_PIXELS, pixels)?;
                let guest_pixels = rd(&params, t::off::UNIXCALL_QUERY_DISPLAY_SETTING_FOR_LAYER__GUEST_WINDOW_SIZE, 8)?;
                let guest_fullscreen = rd(&params, t::off::UNIXCALL_QUERY_DISPLAY_SETTING_FOR_LAYER__GUEST_FULLSCREEN, 4)?;
                let width = guest_pixels as u32;
                let height = (guest_pixels >> 32) as u32;
                if guest_fullscreen > 2 || (guest_pixels != 0 &&
                    (!(1..=16384).contains(&width) || !(1..=16384).contains(&height))) {
                    return Err(Status::BadValue);
                }
                let fullscreen = crate::metal::layer_window_state(layer, guest_pixels, guest_fullscreen as u32);
                let off = t::off::UNIXCALL_QUERY_DISPLAY_SETTING_FOR_LAYER__HOST_FULLSCREEN;
                params[off..off + 4].copy_from_slice(&fullscreen.to_le_bytes());
                let desktop = crate::metal::layer_guest_desktop(layer);
                wr(&mut params, t::off::UNIXCALL_QUERY_DISPLAY_SETTING_FOR_LAYER__GUEST_DESKTOP, desktop)?;
            }
            Ok(status)
        })();
        let status = match result {
            Ok(s) => s,
            Err(e) => {
                self.scratch.clear();
                if crate::diag::debug() {
                    eprintln!("v1: {} rejected: {:?} (params {:02x?})", call.name, e, &params_in[..size.min(48)]);
                }
                return Err(e);
            }
        };
        // new objects; bit i of `created` reports new handle i (traversal order)
        let mut created = 0u64;
        for (i, &(field, h)) in new_handles.iter().enumerate() {
            // SAFETY: see translate(): the field is still live.
            let host = unsafe { (field as *const u64).read_unaligned() };
            if host != 0 {
                self.install(h, host, call.flags & t::CF_OWNED != 0);
                created |= 1 << i;
                if p::handle_type(h) as u16 == t::TY_BUFFER {
                    if let Some((arena, off, len)) = self.arena_use.take() {
                        let u = ArenaUse { events: self.events.clone(), arena, off, len, _keep: arenas.keep(arena) };
                        let ctx = Box::into_raw(Box::new(u));
                        crate::metal::on_dealloc(host, arena_freed, ctx as *mut c_void);
                    }
                }
            }
        }
        if status == 0 {
            let made = new_handles.first().filter(|_| created & 1 != 0).map(|&(_, h)| h);
            self.enc.after(call.name, receiver, made, rd(&original, 8, 8).unwrap_or(0));
        }
        // restore the guest's values in every handle/pointer field of the params
        restore(&mut params, &original, call.desc);
        out.extend_from_slice(&params);
        for o in outs {
            match o {
                Out::Struct { ptr, len, original, desc } => {
                    // SAFETY: private allocation still owned by `scratch`.
                    let mut s = unsafe { std::slice::from_raw_parts(ptr, len) }.to_vec();
                    restore(&mut s, &original, desc);
                    out.extend_from_slice(&s);
                }
                Out::Bytes { ptr, len } => {
                    out.extend_from_slice(unsafe { std::slice::from_raw_parts(ptr, len) });
                }
                Out::Copy { from, to, len } => {
                    // SAFETY: `from` is a private allocation of at least `len` bytes; `to`
                    // is the destination translate() resolved for `len` bytes.
                    unsafe { std::ptr::copy_nonoverlapping(from, to, len) };
                }
            }
        }
        if !new_handles.is_empty() {
            out.extend_from_slice(&created.to_le_bytes());
        }
        self.scratch.clear();
        if status != 0 {
            return Err(Status::MetalError);
        }
        Ok(())
    }
}

enum Out {
    Struct { ptr: *mut u8, len: usize, original: Vec<u8>, desc: &'static [t::Desc] },
    Bytes { ptr: *mut u8, len: usize },
    /// copy `len` bytes from a private buffer to the call's real destination (first)
    Copy { from: *const u8, to: *mut u8, len: usize },
}

/// Put back the guest's original bytes in every descriptor field (handles,
/// pointers, references) so host objects and addresses never reach the guest.
fn restore(buf: &mut [u8], original: &[u8], descs: &[t::Desc]) {
    for d in descs {
        if d.kind == t::K_ENUM || d.kind == t::K_RANGE {
            continue; // a value, not a reference
        }
        let off = d.offset as usize;
        let w = if d.kind == t::K_MUST_BE_ZERO { 4 } else { 8 };
        if off + w <= buf.len() && off + w <= original.len() {
            buf[off..off + w].copy_from_slice(&original[off..off + w]);
        }
    }
}

/// Metal aborts the process on an invalid enum ("failed assertion"), so every enum
/// field is checked against DXMT's definitions before DXMT sees it (found by F2).
/// Calls that write a range of a buffer's CPU contents, which DXMT does not bound:
/// (buffer field, offset field, length field). Checked after handle translation.
fn check_cpu_range(call: &str, params: &[u8]) -> Result<(), Status> {
    let (b, o, l) = match call {
        "_MTLBuffer_updateContents" => (0, 8, 24),
        "_MTLBuffer_didModifyRange" => (0, 8, 16),
        _ => return Ok(()),
    };
    let (buf, off, len) = (rd(params, b, 8)?, rd(params, o, 8)?, rd(params, l, 8)?);
    // SAFETY: `buf` came from the handle table (translated and type-checked).
    let have = unsafe { vfmx_buffer_cpu_length(buf as *mut c_void) };
    if off.checked_add(len).is_none_or(|end| end > have) {
        return Err(Status::BadValue);
    }
    Ok(())
}

/// `MTLDevice newBuffer` over guest memory (`newBufferWithBytesNoCopy`): Metal asserts
/// on private or memoryless storage there (F2). `params.info` is the private copy.
fn check_new_buffer(call: &str, params: &[u8]) -> Result<(), Status> {
    if call != "_MTLDevice_newBuffer" {
        return Ok(());
    }
    let info = rd(params, 8, 8)? as *const u8;
    // SAFETY: translate() replaced the field with a private WMTBufferInfo (32 bytes).
    let info = unsafe { std::slice::from_raw_parts(info, 32) };
    let (options, memory) = (rd(info, 8, 8)?, rd(info, 16, 8)?);
    let storage = (options >> 4) & 0xf; // MTLResourceStorageModeShift
    if memory != 0 && storage >= 2 {
        return Err(Status::BadValue);
    }
    Ok(())
}

/// Descriptors Metal or MetalFX abort the process on (F2); other structs pass.
fn descriptor_ok(name: &str, s: &[u8]) -> bool {
    use vfm_gpu_proto::formats::{fx_scaler_info_ok, texture_info_ok};
    match name {
        "WMTTextureInfo" => texture_info_ok(s),
        "WMTFXSpatialScalerInfo" => fx_scaler_info_ok(s, false),
        "WMTFXTemporalScalerInfo" => fx_scaler_info_ok(s, true),
        _ => true,
    }
}

fn check_enum(v: u64, id: u16) -> Result<(), Status> {
    let e = t::ENUMS.get(id as usize).ok_or(Status::BadValue)?;
    let ok = match e.kind {
        // flags: only defined bits
        1 => v & !e.values.iter().fold(0, |m, x| m | x) == 0,
        // pixel format: a base format, optionally with DXMT's swizzle bits (>= 1 << 12)
        2 => {
            let (base, swizzle) = (v & 0xfff, v & !0xfff);
            e.values.contains(&base) && (swizzle == 0 || e.values.contains(&swizzle))
        }
        _ => e.values.contains(&v),
    };
    if ok { Ok(()) } else { Err(Status::BadValue) }
}

/// Bytes available behind a reference (for bounded string scans).
fn available<A: Arenas>(r: u64, extra: &[u8], arenas: &A) -> Result<u64, Status> {
    match r & REF_TAG_MASK {
        REF_INLINE => (extra.len() as u64).checked_sub(r & !REF_TAG_MASK).ok_or(Status::BadMemory),
        REF_ARENA => {
            let (_, size) = arenas.arena(((r >> 40) & 0xffff) as u32).ok_or(Status::BadMemory)?;
            (size as u64).checked_sub(r & ((1 << 40) - 1)).ok_or(Status::BadMemory)
        }
        _ => Err(Status::BadMemory),
    }
}
