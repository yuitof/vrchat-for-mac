//! vfm-gpu host executor (docs/gpu-remoting-poc.md).
//!
//! One [`Context`] serves one guest client: it reads messages from the shared
//! submission ring, **copies each one into private memory before parsing it**,
//! validates every field (checklist §9) and executes it: the ring, the arenas and
//! the handshake here, DXMT's Metal calls in [`v1`]. Guest values are never used
//! as pointers, paths, ports or selectors.
//!
//! SPDX-License-Identifier: MIT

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

/// Validation failures within one second that make the context LOST.
const LOSS_THRESHOLD: u32 = 3;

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
        let _ctrl_keep = blobs.resolve_kept(0).filter(|(r, _)| r.ptr == ctrl.ptr).and_then(|(_, k)| k);
        let ctx = Context {
            ctrl,
            _ctrl_keep,
            blobs,
            arenas: (0..p::MAX_ARENAS).map(|_| None).collect(),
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
