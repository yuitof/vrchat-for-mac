//! vfm-gpu host executor (docs/gpu-remoting-poc.md).
//!
//! One [`Context`] serves one guest client: it reads messages from the shared
//! submission ring, **copies each one into private memory before parsing it**,
//! validates every field (checklist §9), resolves handles through per-type
//! tables (type, index, generation, state), and executes the operation on Metal
//! through the Objective-C shim in `metal_shim.m`. Guest values are never used
//! as pointers, paths, ports or selectors.
//!
//! SPDX-License-Identifier: MIT

use std::ffi::c_void;
use std::mem::size_of;
use std::ptr;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering, fence};
use std::time::{Duration, Instant};

use vfm_gpu_proto as p;
use vfm_gpu_proto::v1_tables as t;

mod metal;
pub mod diag;
pub mod shm;
pub mod v1;
use metal::Obj;

pub use vfm_gpu_link::Region;

/// Keeps a blob's memory mapped while held (dropping the last one may unmap it).
pub type Keep = std::sync::Arc<dyn std::any::Any + Send + Sync>;

/// Resolves transport blob ids to host mappings (16 KiB aligned).
pub trait Blobs {
    fn resolve(&self, blob: u32) -> Option<Region>;
    /// The mapping and, for transports that free blob memory, a reference that keeps
    /// it mapped: the executor holds one per registered arena and per Metal buffer
    /// built on arena memory, so memory is never unmapped while anything can reach it.
    fn resolve_kept(&self, blob: u32) -> Option<(Region, Option<Keep>)> {
        self.resolve(blob).map(|r| (r, None))
    }
    /// The client unregistered the arena on `blob` (ARENA_UNREGISTER). Transports
    /// whose blobs have no destroy notification of their own drop them here.
    fn unregistered(&self, _blob: u32) {}
}

/// A registered arena.
struct Arena {
    region: Region,
    blob: u32,
    keep: Option<Keep>,
}

/// Per-type handle limits (quotas).
pub const MAX_HANDLES_PER_TYPE: u32 = 1 << 16;
/// Validation failures within one second that make the context LOST.
const LOSS_THRESHOLD: u32 = 3;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum State {
    Free,
    Live,
    Poisoned,
}

#[derive(Clone, Copy)]
struct Slot {
    generation: u32,
    state: State,
    obj: Obj,
    gpu_id: u64,
    mirror_slot: u32,
}

impl Default for Slot {
    fn default() -> Self {
        Slot { generation: 0, state: State::Free, obj: Obj::NULL, gpu_id: 0, mirror_slot: 0 }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Error(pub p::Status);

type Result<T> = std::result::Result<T, Error>;

fn bad<T>(s: p::Status) -> Result<T> {
    Err(Error(s))
}

/// Executes one client's message stream.
pub struct Context<B: Blobs> {
    ctrl: Region,
    /// keeps the control blob mapped (blob 0)
    _ctrl_keep: Option<Keep>,
    blobs: B,
    arenas: Vec<Option<Arena>>,
    tables: Vec<Vec<Slot>>,
    device: Obj,
    last_seq: u64,
    lost: bool,
    recent_failures: Vec<Instant>,
    /// Protocol v1 (DXMT call forwarding), enabled with `enable_v1`.
    v1: Option<v1::V1>,
    deferred_slots: [bool; p::REPLY_SLOTS as usize],
    /// Messages processed and rejected (statistics / tests).
    pub processed: u64,
    pub rejected: u64,
}

impl<B: Blobs> Drop for Context<B> {
    fn drop(&mut self) {
        for table in &self.tables {
            for slot in table {
                if slot.state == State::Live {
                    metal::release(slot.obj);
                }
            }
        }
        metal::release(self.device);
    }
}

fn read_pod<T: Copy>(bytes: &[u8], offset: usize) -> Result<T> {
    let end = offset.checked_add(size_of::<T>()).ok_or(Error(p::Status::BadMessage))?;
    if end > bytes.len() {
        return bad(p::Status::BadMessage);
    }
    // SAFETY: bounds checked; T is a plain #[repr(C)] wire struct (any bit pattern valid).
    Ok(unsafe { ptr::read_unaligned(bytes.as_ptr().add(offset) as *const T) })
}

impl<B: Blobs> Context<B> {
    /// `ctrl` is the control blob (blob 0), at least `CONTROL_BLOB_BYTES` long.
    pub fn new(ctrl: Region, blobs: B) -> Option<Self> {
        if ctrl.len < p::CONTROL_BLOB_BYTES as usize || ctrl.ptr as usize % p::PAGE as usize != 0 {
            return None;
        }
        let device = metal::device()?;
        let mut tables = Vec::with_capacity(p::TYPE_COUNT);
        tables.resize_with(p::TYPE_COUNT, Vec::new);
        let _ctrl_keep = blobs.resolve_kept(0).filter(|(r, _)| r.ptr == ctrl.ptr).and_then(|(_, k)| k);
        let ctx = Context {
            ctrl,
            _ctrl_keep,
            blobs,
            arenas: (0..p::MAX_ARENAS).map(|_| None).collect(),
            tables,
            device,
            last_seq: 0,
            lost: false,
            recent_failures: Vec::new(),
            v1: None,
            deferred_slots: [false; p::REPLY_SLOTS as usize],
            processed: 0,
            rejected: 0,
        };
        ctx.write_caps();
        // Not polling: clients must ring the doorbell (a polling executor clears this).
        ctx.ring_ctrl().2.store(1, Ordering::SeqCst);
        Some(ctx)
    }

    /// Serve protocol v1 messages with DXMT's Unix-side Metal functions.
    /// `waker` is called from Metal's queues when an event notification is ready
    /// to be mirrored; it must make the owner call `process()` soon.
    pub fn enable_v1(&mut self, dxmt: v1::Dxmt, waker: Option<Box<dyn Fn() + Send + Sync>>) {
        self.v1 = Some(v1::V1::new(dxmt, v1::EventQueue::new(waker)));
    }

    /// Mirror fired event notifications: raise each slot, then bump the generation
    /// in slot 0 that guest listener threads wait on.
    fn flush_events(&mut self) {
        let Some(v) = &mut self.v1 else { return };
        let pipelines = v.take_pipeline_replies();
        let replies = v.events.take_replies();
        let fired = v.events.take();
        for (slot, seq, out) in replies {
            self.deferred_slots[slot as usize] = false;
            self.reply(slot, seq, p::Status::Ok, &out);
        }
        for reply in pipelines {
            self.deferred_slots[reply.slot as usize] = false;
            if reply.status != p::Status::Ok {
                self.fail(reply.seq, reply.opcode, reply.status, false);
            }
            self.reply(reply.slot, reply.seq, reply.status, &reply.body);
        }
        if fired.is_empty() {
            return;
        }
        for (slot, value) in fired {
            // SAFETY: slot < EVENT_SLOTS (validated when registered); inside the control blob.
            unsafe { &*self.at::<AtomicU64>(p::OFF_EVENTS + 8 * slot as usize) }.fetch_max(value, Ordering::AcqRel);
        }
        unsafe { &*self.at::<AtomicU64>(p::OFF_EVENTS) }.fetch_add(1, Ordering::AcqRel);
    }

    pub fn is_lost(&self) -> bool {
        self.lost
    }

    fn at<T>(&self, offset: usize) -> *mut T {
        debug_assert!(offset + size_of::<T>() <= self.ctrl.len);
        // SAFETY: offsets are protocol constants within the control blob (checked in `new`).
        unsafe { self.ctrl.ptr.add(offset) as *mut T }
    }

    fn write_caps(&self) {
        let mut caps: p::Caps = unsafe { std::mem::zeroed() };
        caps.magic = p::MAGIC;
        caps.size = size_of::<p::Caps>() as u32;
        let info = metal::device_info(self.device);
        caps.gpu_families = info.families;
        caps.registry_id = info.registry_id;
        caps.max_buffer_length = info.max_buffer;
        caps.recommended_working_set = info.working_set;
        caps.unified_memory = info.unified;
        caps.argument_buffers_tier = info.ab_tier;
        let n = info.name.len().min(63);
        caps.device_name[..n].copy_from_slice(&info.name.as_bytes()[..n]);
        let v = os_version();
        (caps.macos_major, caps.macos_minor, caps.macos_patch) = v;
        // SAFETY: VFMG_OFF_CAPS + size_of::<Caps>() fits the control blob (static assertion).
        unsafe { ptr::write_volatile(self.at::<p::Caps>(p::OFF_CAPS), caps) };
    }

    fn ring_ctrl(&self) -> (&AtomicU64, &AtomicU64, &AtomicU32) {
        let base = p::OFF_RING_CTRL;
        // SAFETY: naturally aligned u64/u32 fields inside the control blob.
        unsafe {
            (
                &*self.at::<AtomicU64>(base),
                &*self.at::<AtomicU64>(base + 128),
                &*self.at::<AtomicU32>(base + 136),
            )
        }
    }

    /// Record a failure in the sticky error record. Protocol violations (`violation`:
    /// malformed headers, sequence errors) make the context LOST when repeated; a call
    /// that fails validation or execution is only answered with its status: every call is
    /// checked before it runs, and losing the context froze the game (VRChat stopped
    /// rendering with its messages unprocessed).
    fn fail(&mut self, seq: u64, opcode: u16, status: p::Status, violation: bool) {
        self.rejected += 1;
        let rec = self.at::<p::ErrorRecord>(p::OFF_ERROR);
        // SAFETY: the error record lies within the control blob.
        unsafe {
            let mut r = ptr::read_volatile(rec);
            if r.sticky_status == 0 {
                r.sticky_status = status as u32;
                r.failing_seq = seq;
                r.failing_opcode = opcode;
            }
            r.error_count = r.error_count.saturating_add(1);
            if !violation {
                ptr::write_volatile(rec, r);
                return;
            }
            let now = Instant::now();
            self.recent_failures.retain(|t| now.duration_since(*t) < Duration::from_secs(1));
            self.recent_failures.push(now);
            if self.recent_failures.len() as u32 >= LOSS_THRESHOLD {
                eprintln!("executor: context lost after {LOSS_THRESHOLD} protocol violations within 1 s (last: seq {seq}, op {opcode:#x}, {status:?})");
                self.lost = true;
                r.context_lost = 1;
            }
            ptr::write_volatile(rec, r);
        }
    }

    /// Ring corruption (impossible head/size): the context is LOST at once.
    fn corrupt(&mut self, seq: u64, opcode: u16) {
        eprintln!("executor: context lost (malformed ring at seq {seq}, op {opcode:#x})");
        self.fail(seq, opcode, p::Status::BadMessage, true);
        self.lost = true;
        // SAFETY: the error record lies within the control blob.
        unsafe { (*self.at::<p::ErrorRecord>(p::OFF_ERROR)).context_lost = 1 };
    }

    /// Process every complete message currently in the ring. Returns how many
    /// were consumed. Never blocks on the client.
    pub fn process(&mut self) -> usize {
        if self.lost {
            return 0;
        }
        self.flush_events();
        let mut count = 0;
        let ring_bytes = p::RING_BYTES as u64;
        loop {
            if self.lost {
                return count;
            }
            let (head_a, tail_a, _) = self.ring_ctrl();
            let head = head_a.load(Ordering::Acquire);
            let tail = tail_a.load(Ordering::Relaxed);
            if head == tail {
                return count;
            }
            if head < tail || head - tail > ring_bytes {
                self.corrupt(0, 0);
                return count;
            }
            let off = (tail % ring_bytes) as usize;
            let avail = (head - tail) as usize;
            let room = p::RING_BYTES as usize - off;
            if room < size_of::<p::Msg>() {
                // Too little room before the ring end for a header (or a pad message):
                // the writer leaves it unused and continues at offset 0.
                if avail < room {
                    self.corrupt(0, 0);
                    return count;
                }
                self.ring_ctrl().1.store(tail + room as u64, Ordering::Release);
                continue;
            }
            if avail < size_of::<p::Msg>() {
                self.corrupt(0, 0);
                return count;
            }
            let data = p::OFF_RING_DATA + off;
            // SAFETY: header lies within the ring (room checked); read once.
            let hdr: p::Msg = unsafe { ptr::read_volatile(self.at::<p::Msg>(data)) };
            let size = hdr.size as usize;
            if size < size_of::<p::Msg>()
                || size % p::MSG_ALIGN as usize != 0
                || size > p::MAX_MSG as usize
                || size > avail
                || size > room
            {
                self.corrupt(hdr.seq, hdr.opcode);
                return count;
            }
            // Copy the whole message out of shared memory before parsing (no double fetch).
            let mut msg = vec![0u8; size];
            // SAFETY: `size` bytes at `data` lie within the ring (checked above).
            unsafe { ptr::copy_nonoverlapping(self.at::<u8>(data), msg.as_mut_ptr(), size) };
            fence(Ordering::Acquire);
            let hdr: p::Msg = read_pod(&msg, 0).unwrap();
            let next = tail + size as u64;
            if hdr.flags & p::F_PAD != 0 {
                // filler up to the ring end
                if hdr.flags != p::F_PAD || next % ring_bytes != 0 {
                    self.corrupt(hdr.seq, hdr.opcode);
                    return count;
                }
            } else {
                self.dispatch(&hdr, &msg[size_of::<p::Msg>()..]);
                self.processed += 1;
            }
            self.ring_ctrl().1.store(next, Ordering::Release);
            count += 1;
        }
    }

    fn reply(&self, slot: u32, seq: u64, status: p::Status, out: &[u8]) {
        let base = p::OFF_SLOTS + slot as usize * size_of::<p::ReplySlot>();
        let n = out.len().min(p::REPLY_SLOT_DATA);
        // SAFETY: slot < REPLY_SLOTS (validated), so the slot lies within the control blob.
        unsafe {
            ptr::copy_nonoverlapping(out.as_ptr(), self.at::<u8>(base + 64), n);
            ptr::write_volatile(self.at::<u32>(base + 8), status as u32);
            ptr::write_volatile(self.at::<u32>(base + 12), n as u32);
            (*self.at::<AtomicU64>(base)).store(seq, Ordering::Release);
        }
    }

    fn dispatch(&mut self, hdr: &p::Msg, body: &[u8]) {
        let sync = hdr.flags & p::F_SYNC != 0;
        let valid_header = hdr.flags & !p::F_KNOWN == 0
            && hdr.reserved == 0
            && hdr.seq > self.last_seq
            && (!sync || (hdr.reply_slot < p::REPLY_SLOTS
                && !self.deferred_slots[hdr.reply_slot as usize]));
        if !valid_header {
            self.fail(hdr.seq, hdr.opcode, p::Status::BadMessage, true);
            return;
        }
        self.last_seq = hdr.seq;
        let mut out = Vec::new();
        if let Some(v) = self.v1.as_mut() {
            v.current = sync.then_some((hdr.reply_slot, hdr.seq));
            v.deferred = false;
        }
        let status = match self.execute(hdr.opcode, body, &mut out) {
            Ok(()) => p::Status::Ok,
            Err(Error(s)) => {
                // Rare in normal operation: always reported, then thinned out.
                if crate::diag::debug() || self.rejected < 50 || self.rejected % 1000 == 0 {
                    let name = (hdr.opcode >= 0x1000)
                        .then(|| t::CALL_TABLE.get((hdr.opcode - 0x1000) as usize).map(|c| c.name))
                        .flatten()
                        .unwrap_or("");
                    eprintln!("executor: rejected {name} (op {:#x}) seq {}: {:?} [{} so far]", hdr.opcode, hdr.seq, s, self.rejected + 1);
                }
                self.fail(hdr.seq, hdr.opcode, s, false);
                s
            }
        };
        let deferred = self.v1.as_ref().is_some_and(|v| v.deferred) && status == p::Status::Ok;
        if deferred {
            self.deferred_slots[hdr.reply_slot as usize] = true;
        } else if sync {
            self.reply(hdr.reply_slot, hdr.seq, status, &out);
        }
    }

    // ---- handles -------------------------------------------------------------

    fn table(&mut self, ty: p::Type) -> &mut Vec<Slot> {
        &mut self.tables[ty as usize]
    }

    /// Validate a new handle chosen by the client and reserve its slot.
    fn claim(&mut self, h: p::Handle, ty: p::Type) -> Result<usize> {
        let (t, g, i) = (p::handle_type(h), p::handle_gen(h), p::handle_index(h));
        if t != ty as u8 || g == 0 || i >= MAX_HANDLES_PER_TYPE {
            return bad(p::Status::BadHandle);
        }
        let table = self.table(ty);
        if table.len() <= i as usize {
            table.resize(i as usize + 1, Slot::default());
        }
        let slot = &mut table[i as usize];
        if slot.state != State::Free || g <= slot.generation {
            return bad(p::Status::BadHandle);
        }
        slot.generation = g;
        slot.state = State::Poisoned; // until the creation succeeds
        Ok(i as usize)
    }

    fn install(&mut self, ty: p::Type, index: usize, obj: Obj, gpu_id: u64) -> Result<()> {
        if obj.is_null() {
            return bad(p::Status::MetalError);
        }
        let slot = &mut self.table(ty)[index];
        slot.obj = obj;
        slot.gpu_id = gpu_id;
        slot.state = State::Live;
        Ok(())
    }

    fn lookup(&self, h: p::Handle, ty: p::Type) -> Result<Slot> {
        let (t, g, i) = (p::handle_type(h), p::handle_gen(h), p::handle_index(h));
        if t != ty as u8 {
            return bad(p::Status::BadHandle);
        }
        match self.tables[ty as usize].get(i as usize) {
            Some(s) if s.generation == g && s.state == State::Live => Ok(*s),
            _ => bad(p::Status::BadHandle),
        }
    }

    fn release(&mut self, h: p::Handle) -> Result<()> {
        let ty = handle_type_of(h)?;
        self.lookup(h, ty)?;
        let slot = &mut self.tables[ty as usize][p::handle_index(h) as usize];
        metal::release(slot.obj);
        slot.obj = Obj::NULL;
        slot.state = State::Free;
        Ok(())
    }

    /// Validate a reference to arena memory and return its host address.
    fn memory(&self, m: &p::MemRef, align: u64) -> Result<*mut u8> {
        if m.reserved != 0 || m.arena >= p::MAX_ARENAS || m.length == 0 || m.offset % align != 0 {
            return bad(p::Status::BadMemory);
        }
        let region = self.arenas[m.arena as usize].as_ref().ok_or(Error(p::Status::BadMemory))?.region;
        let end = m.offset.checked_add(m.length).ok_or(Error(p::Status::BadMemory))?;
        if end > region.len as u64 {
            return bad(p::Status::BadMemory);
        }
        // SAFETY: offset + length within the registered region.
        Ok(unsafe { region.ptr.add(m.offset as usize) })
    }

    // ---- operations ------------------------------------------------------------

    fn execute(&mut self, opcode: u16, body: &[u8], out: &mut Vec<u8>) -> Result<()> {
        use p::op::*;
        match opcode {
            HELLO => {
                let h: p::Hello = exact(body)?;
                if h.proto_major != p::PROTO_MAJOR || h.reserved != 0 {
                    return bad(p::Status::Unsupported);
                }
                let r = p::HelloReply {
                    proto_major: p::PROTO_MAJOR,
                    proto_minor: p::PROTO_MINOR.min(h.proto_minor),
                    caps_offset: p::OFF_CAPS as u32,
                    features: 0,
                };
                out.extend_from_slice(as_bytes(&r));
                Ok(())
            }
            NOP => Ok(()),
            0x0005 => {
                // V1_HELLO: client and executor must be built from the same DXMT interface
                if body.len() < 64 || &body[..64] != vfm_gpu_proto::v1_tables::DIGEST.as_bytes() {
                    return bad(p::Status::Unsupported);
                }
                Ok(())
            }
            ARENA_REGISTER => {
                let a: p::ArenaRegister = exact(body)?;
                if a.arena >= p::MAX_ARENAS || self.arenas[a.arena as usize].is_some() || a.size % p::PAGE as u64 != 0 {
                    return bad(p::Status::BadValue);
                }
                let (region, keep) = self.blobs.resolve_kept(a.blob).ok_or(Error(p::Status::BadMemory))?;
                if (region.len as u64) < a.size || region.ptr as usize % p::PAGE as usize != 0 {
                    return bad(p::Status::BadMemory);
                }
                self.arenas[a.arena as usize] = Some(Arena { region: Region { ptr: region.ptr, len: a.size as usize }, blob: a.blob, keep });
                Ok(())
            }
            ARENA_UNREGISTER => {
                let a: p::ArenaUnregister = exact(body)?;
                if a.arena >= p::MAX_ARENAS || a.reserved != 0 || self.arenas[a.arena as usize].is_none() {
                    return bad(p::Status::BadValue);
                }
                // Buffers created over the arena hold their own reference to the memory
                // (dropped when Metal frees them): it stays mapped until the last one goes.
                if let Some(old) = self.arenas[a.arena as usize].take() {
                    self.blobs.unregistered(old.blob);
                }
                Ok(())
            }
            RETAIN => bad(p::Status::Unsupported), // reference counting is client-side in the PoC
            RELEASE => {
                let h: p::HandleOp = exact(body)?;
                self.release(h.handle)
            }
            NEW_COMMAND_QUEUE => {
                let m: p::NewCommandQueue = exact(body)?;
                if m.max_command_buffers > 1024 {
                    return bad(p::Status::BadValue);
                }
                let i = self.claim(m.handle, p::Type::Queue)?;
                let q = metal::queue(self.device, m.max_command_buffers);
                self.install(p::Type::Queue, i, q, 0)
            }
            NEW_BUFFER => {
                let m: p::NewBuffer = exact(body)?;
                if m.reserved != 0 || m.length == 0 || m.length > metal::device_info(self.device).max_buffer {
                    return bad(p::Status::BadValue);
                }
                let gpu = match m.storage {
                    p::STORAGE_SHARED => {
                        if m.memory.length != m.length || m.length % p::PAGE as u64 != 0 {
                            return bad(p::Status::BadMemory);
                        }
                        let ptr = self.memory(&m.memory, p::PAGE as u64)?;
                        let i = self.claim(m.handle, p::Type::Buffer)?;
                        let (o, g) = metal::buffer_nocopy(self.device, ptr, m.length);
                        if !o.is_null() {
                            if let Some(k) = self.arenas[m.memory.arena as usize].as_ref().and_then(|a| a.keep.clone()) {
                                metal::on_dealloc(o.addr(), drop_keep, Box::into_raw(Box::new(k)) as *mut std::ffi::c_void);
                            }
                        }
                        self.install(p::Type::Buffer, i, o, g)?;
                        g
                    }
                    p::STORAGE_PRIVATE => {
                        if m.memory != p::MemRef::default() {
                            return bad(p::Status::BadValue);
                        }
                        let i = self.claim(m.handle, p::Type::Buffer)?;
                        let (o, g) = metal::buffer_private(self.device, m.length);
                        self.install(p::Type::Buffer, i, o, g)?;
                        g
                    }
                    _ => return bad(p::Status::BadValue),
                };
                out.extend_from_slice(&gpu.to_le_bytes());
                Ok(())
            }
            NEW_TEXTURE => {
                let m: p::NewTexture = exact(body)?;
                let formats = [p::pixel::RGBA8_UNORM, p::pixel::BGRA8_UNORM, p::pixel::RGBA16_FLOAT, p::pixel::RGBA32_FLOAT, p::pixel::DEPTH32_FLOAT];
                let usage_ok = m.usage != 0 && m.usage & !(p::USAGE_SHADER_READ | p::USAGE_SHADER_WRITE | p::USAGE_RENDER_TARGET) == 0;
                if !formats.contains(&m.pixel_format)
                    || !(1..=16384).contains(&m.width)
                    || !(1..=16384).contains(&m.height)
                    || !usage_ok
                    || !(m.storage == p::STORAGE_SHARED || m.storage == p::STORAGE_PRIVATE)
                    || m.reserved != 0
                {
                    return bad(p::Status::BadValue);
                }
                let i = self.claim(m.handle, p::Type::Texture)?;
                let (o, rid) = metal::texture(self.device, m.pixel_format, m.width, m.height, m.usage, m.storage);
                self.install(p::Type::Texture, i, o, rid)?;
                out.extend_from_slice(&rid.to_le_bytes());
                Ok(())
            }
            NEW_LIBRARY => {
                let m: p::NewLibrary = exact(body)?;
                if m.kind > 1 || m.reserved != 0 || m.code.length > 64 << 20 {
                    return bad(p::Status::BadValue);
                }
                let src = self.memory(&m.code, 1)?;
                // Copy the code out of shared memory before handing it to Metal.
                // SAFETY: range validated by `memory`.
                let code = unsafe { std::slice::from_raw_parts(src, m.code.length as usize) }.to_vec();
                let i = self.claim(m.handle, p::Type::Library)?;
                match metal::library(self.device, m.kind, &code) {
                    Ok(o) => self.install(p::Type::Library, i, o, 0),
                    Err(text) => {
                        out.extend_from_slice(text.as_bytes());
                        bad(p::Status::MetalError)
                    }
                }
            }
            NEW_FUNCTION => {
                let m: p::NewFunction = read_pod(body, 0)?;
                let fixed = size_of::<p::NewFunction>();
                let name_len = m.name_len as usize;
                if m.reserved != 0 || name_len == 0 || name_len > p::MAX_NAME as usize || !padding_ok(body, fixed + name_len) {
                    return bad(p::Status::BadValue);
                }
                let name = &body[fixed..fixed + name_len];
                if std::str::from_utf8(name).is_err() || name.contains(&0) {
                    return bad(p::Status::BadValue);
                }
                let lib = self.lookup(m.library, p::Type::Library)?;
                let i = self.claim(m.handle, p::Type::Function)?;
                let f = metal::function(lib.obj, name);
                self.install(p::Type::Function, i, f, 0)
            }
            NEW_RENDER_PIPELINE => {
                let m: p::NewRenderPipeline = exact(body)?;
                let color_ok = m.color_formats.iter().all(|f| *f == 0 || [p::pixel::RGBA8_UNORM, p::pixel::BGRA8_UNORM, p::pixel::RGBA16_FLOAT, p::pixel::RGBA32_FLOAT].contains(f));
                if !color_ok || !(m.depth_format == 0 || m.depth_format == p::pixel::DEPTH32_FLOAT) || !(m.sample_count == 1 || m.sample_count == 4) {
                    return bad(p::Status::BadValue);
                }
                let vfn = self.lookup(m.vertex_function, p::Type::Function)?;
                let ffn = self.lookup(m.fragment_function, p::Type::Function)?;
                let i = self.claim(m.handle, p::Type::RenderPipeline)?;
                match metal::render_pipeline(self.device, vfn.obj, ffn.obj, &m.color_formats, m.depth_format, m.sample_count) {
                    Ok(o) => self.install(p::Type::RenderPipeline, i, o, 0),
                    Err(text) => {
                        out.extend_from_slice(text.as_bytes());
                        bad(p::Status::MetalError)
                    }
                }
            }
            NEW_SHARED_EVENT => {
                let m: p::NewSharedEvent = exact(body)?;
                if m.mirror_slot >= p::EVENT_SLOTS || m.reserved != 0 {
                    return bad(p::Status::BadValue);
                }
                let i = self.claim(m.handle, p::Type::SharedEvent)?;
                let e = metal::shared_event(self.device);
                self.install(p::Type::SharedEvent, i, e, 0)?;
                self.table(p::Type::SharedEvent)[i].mirror_slot = m.mirror_slot;
                // SAFETY: mirror slot within the control blob's event table.
                unsafe { (*self.at::<AtomicU64>(p::OFF_EVENTS + 8 * m.mirror_slot as usize)).store(0, Ordering::Release) };
                Ok(())
            }
            COMMAND_BUFFER => {
                let m: p::CommandBuffer = exact(body)?;
                let q = self.lookup(m.queue, p::Type::Queue)?;
                let i = self.claim(m.handle, p::Type::CommandBuffer)?;
                let c = metal::command_buffer(q.obj);
                self.install(p::Type::CommandBuffer, i, c, 0)
            }
            RENDER_ENCODER => {
                let m: p::RenderEncoder = exact(body)?;
                let cb = self.lookup(m.command_buffer, p::Type::CommandBuffer)?;
                let mut colors = [metal::Color::default(); 8];
                let mut any = false;
                for (c, a) in colors.iter_mut().zip(m.color.iter()) {
                    if a.texture == 0 {
                        continue;
                    }
                    if a.load_action > p::LOAD_CLEAR || a.store_action > p::STORE_STORE || !a.clear.iter().all(|v| v.is_finite()) {
                        return bad(p::Status::BadValue);
                    }
                    let t = self.lookup(a.texture, p::Type::Texture)?;
                    *c = metal::Color { texture: t.obj, load: a.load_action, store: a.store_action, clear: a.clear };
                    any = true;
                }
                if !any {
                    return bad(p::Status::BadValue);
                }
                let i = self.claim(m.handle, p::Type::RenderEncoder)?;
                let e = metal::render_encoder(cb.obj, &colors);
                self.install(p::Type::RenderEncoder, i, e, 0)
            }
            RENDER_ENCODE => {
                let m: p::RenderEncode = read_pod(body, 0)?;
                let fixed = size_of::<p::RenderEncode>();
                let used = fixed + m.record_bytes as usize;
                if !padding_ok(body, used) {
                    return bad(p::Status::BadMessage);
                }
                let enc = self.lookup(m.encoder, p::Type::RenderEncoder)?;
                self.encode_records(enc.obj, &body[fixed..used], m.record_count)
            }
            END_ENCODING => {
                let h: p::HandleOp = exact(body)?;
                let e = self.lookup(h.handle, p::Type::RenderEncoder)?;
                metal::enc_end(e.obj);
                self.release(h.handle)
            }
            ENCODE_SIGNAL_EVENT => {
                let m: p::EncodeSignalEvent = exact(body)?;
                let cb = self.lookup(m.command_buffer, p::Type::CommandBuffer)?;
                let ev = self.lookup(m.event, p::Type::SharedEvent)?;
                let mirror = self.at::<AtomicU64>(p::OFF_EVENTS + 8 * ev.mirror_slot as usize);
                metal::encode_signal(cb.obj, ev.obj, m.value);
                metal::event_notify(ev.obj, m.value, mirror);
                Ok(())
            }
            COMMIT => {
                let h: p::HandleOp = exact(body)?;
                let cb = self.lookup(h.handle, p::Type::CommandBuffer)?;
                metal::commit(cb.obj);
                self.release(h.handle) // Metal keeps the committed buffer alive
            }
            WAIT_EVENT => {
                let m: p::WaitEvent = exact(body)?;
                let ev = self.lookup(m.event, p::Type::SharedEvent)?;
                let ms = (m.timeout_ns / 1_000_000).min(1000); // bounded: never stall the ring long
                if metal::event_wait(ev.obj, m.value, ms) { Ok(()) } else { bad(p::Status::Timeout) }
            }
            TEXTURE_READ => {
                let m: p::TextureRead = exact(body)?;
                let t = self.lookup(m.texture, p::Type::Texture)?;
                let rows = m.height as u64;
                let row_bytes = m.width as u64 * 4;
                if m.reserved != 0 || m.width == 0 || m.height == 0 || (m.bytes_per_row as u64) < row_bytes
                    || m.x.checked_add(m.width).is_none_or(|v| v > 16384)
                    || m.y.checked_add(m.height).is_none_or(|v| v > 16384)
                {
                    return bad(p::Status::BadValue);
                }
                let need = m.bytes_per_row as u64 * (rows - 1) + row_bytes;
                if m.destination.length < need {
                    return bad(p::Status::BadMemory);
                }
                let dst = self.memory(&m.destination, 1)?;
                metal::texture_read(t.obj, m.x, m.y, m.width, m.height, dst, m.bytes_per_row);
                Ok(())
            }
            0x0007 => match self.v1.as_mut() {
                // ARENA_RECLAIM (SYNC): arena ranges whose buffers Metal has freed
                Some(v) if body.iter().all(|b| *b == 0) => v.arena_reclaim(out).map_err(Error),
                _ => bad(p::Status::Unsupported),
            },
            0x0006 => match self.v1.as_mut() {
                // AUTORELEASE_DRAIN: body is the handles a drained guest pool held
                Some(v) => v.autorelease_drain(body).map_err(Error),
                None => bad(p::Status::Unsupported),
            },
            op if op >= v1::OP_BASE => {
                let index = (op - v1::OP_BASE) as usize;
                let arenas = ArenaView(&self.arenas);
                match self.v1.as_mut() {
                    Some(v) => v.call(index, body, &arenas, out).map_err(Error),
                    None => bad(p::Status::Unsupported),
                }
            }
            _ => bad(p::Status::Unsupported),
        }
    }

    fn encode_records(&mut self, enc: Obj, records: &[u8], count: u32) -> Result<()> {
        let mut off = 0usize;
        for _ in 0..count {
            let r: p::Rec = read_pod(records, off)?;
            let size = r.size as usize;
            if size < size_of::<p::Rec>() || size % 8 != 0 || off + size > records.len() || r.reserved != 0 {
                return bad(p::Status::BadMessage);
            }
            let rec = &records[off..off + size];
            match r.ty {
                p::rec::SET_PIPELINE => {
                    let m: p::RecSetPipeline = exact_rec(rec)?;
                    let pso = self.lookup(m.pipeline, p::Type::RenderPipeline)?;
                    metal::enc_pipeline(enc, pso.obj);
                }
                p::rec::SET_VERTEX_BUFFER => {
                    let m: p::RecSetVertexBuffer = exact_rec(rec)?;
                    if m.index > 30 || m.reserved != 0 {
                        return bad(p::Status::BadValue);
                    }
                    let b = self.lookup(m.buffer, p::Type::Buffer)?;
                    metal::enc_vertex_buffer(enc, b.obj, m.offset, m.index);
                }
                p::rec::SET_VERTEX_BYTES => {
                    let m: p::RecSetVertexBytes = read_pod(rec, 0)?;
                    let fixed = size_of::<p::RecSetVertexBytes>();
                    if m.index > 30 || m.length == 0 || m.length > p::MAX_INLINE_BYTES || size != fixed + pad8(m.length as usize) {
                        return bad(p::Status::BadValue);
                    }
                    metal::enc_vertex_bytes(enc, &rec[fixed..fixed + m.length as usize], m.index);
                }
                p::rec::SET_VIEWPORT => {
                    let m: p::RecSetViewport = exact_rec(rec)?;
                    let v = [m.origin_x, m.origin_y, m.width, m.height, m.znear, m.zfar];
                    if !v.iter().all(|x| x.is_finite()) {
                        return bad(p::Status::BadValue);
                    }
                    metal::enc_viewport(enc, &v);
                }
                p::rec::DRAW => {
                    let m: p::RecDraw = exact_rec(rec)?;
                    if m.primitive > p::prim::TRIANGLE_STRIP || m.instance_count == 0 || m.reserved != 0
                        || m.vertex_count > 1 << 28 || m.instance_count > 1 << 20
                    {
                        return bad(p::Status::BadValue);
                    }
                    metal::enc_draw(enc, m.primitive, m.vertex_start, m.vertex_count, m.instance_count, m.base_instance);
                }
                _ => return bad(p::Status::Unsupported),
            }
            off += size;
        }
        if off != records.len() {
            return bad(p::Status::BadMessage);
        }
        Ok(())
    }
}

struct ArenaView<'a>(&'a [Option<Arena>]);
impl v1::Arenas for ArenaView<'_> {
    fn arena(&self, id: u32) -> Option<(*mut u8, usize)> {
        self.0.get(id as usize)?.as_ref().map(|a| (a.region.ptr, a.region.len))
    }
    fn keep(&self, id: u32) -> Option<Keep> {
        self.0.get(id as usize)?.as_ref()?.keep.clone()
    }
}

/// Dealloc hook of a Metal buffer built on arena memory: drops its reference.
extern "C" fn drop_keep(ctx: *mut std::ffi::c_void, _: u64) {
    // SAFETY: created by Box::into_raw where the hook was installed; fires once.
    drop(unsafe { Box::from_raw(ctx as *mut Keep) });
}

fn handle_type_of(h: p::Handle) -> Result<p::Type> {
    use p::Type::*;
    Ok(match p::handle_type(h) {
        1 => Queue,
        2 => Buffer,
        3 => Texture,
        4 => Library,
        5 => Function,
        6 => RenderPipeline,
        7 => SharedEvent,
        8 => CommandBuffer,
        9 => RenderEncoder,
        _ => return bad(p::Status::BadHandle),
    })
}

/// Messages are padded to `MSG_ALIGN`; a body may carry up to 15 trailing pad
/// bytes after its `used` bytes, which must be zero.
fn padding_ok(body: &[u8], used: usize) -> bool {
    body.len() >= used && body.len() - used < p::MSG_ALIGN as usize && body[used..].iter().all(|b| *b == 0)
}

/// Read a body that must be exactly one `T` (plus message padding).
fn exact<T: Copy>(body: &[u8]) -> Result<T> {
    if !padding_ok(body, size_of::<T>()) {
        return bad(p::Status::BadMessage);
    }
    read_pod(body, 0)
}

/// Read a record that must be exactly one `T` (records are 8-aligned, no slack).
fn exact_rec<T: Copy>(rec: &[u8]) -> Result<T> {
    if rec.len() != size_of::<T>() {
        return bad(p::Status::BadMessage);
    }
    read_pod(rec, 0)
}

fn pad8(n: usize) -> usize {
    (n + 7) & !7
}

fn as_bytes<T: Copy>(v: &T) -> &[u8] {
    // SAFETY: plain #[repr(C)] wire struct without padding.
    unsafe { std::slice::from_raw_parts(v as *const T as *const u8, size_of::<T>()) }
}

fn os_version() -> (u32, u32, u32) {
    let out = std::process::Command::new("/usr/bin/sw_vers").arg("-productVersion").output();
    let s = out.map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()).unwrap_or_default();
    let mut it = s.split('.').map(|x| x.parse().unwrap_or(0));
    (it.next().unwrap_or(0), it.next().unwrap_or(0), it.next().unwrap_or(0))
}

/// Raw pointer helper so tests and transports can treat the control blob as
/// shared memory.
pub fn region_from(ptr: *mut c_void, len: usize) -> Region {
    Region { ptr: ptr as *mut u8, len }
}
