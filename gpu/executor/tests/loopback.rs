//! M7 tests over the in-process transport (T0): the client writes real
//! protocol messages into a shared control blob and the executor runs them.
//!
//!   V1  malformed input is rejected and the error recorded
//!   I1  arenas of one context are unknown in another
//!   F1* randomized garbage never crashes the executor (stand-in for cargo-fuzz)
//!   W1  messages continue across the end of the ring
//!
//! DXMT's calls (protocol v1) are tested by vfm-gpu-fuzz (F2) and
//! gpu/tests/d3d11-triangle/run-remote.sh (D1), which need DXMT's library.
//!
//! SPDX-License-Identifier: MIT
use std::alloc::{Layout, alloc_zeroed};
use std::mem::size_of;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};

use vfm_gpu_executor::{Blobs, Context, Region};
use vfm_gpu_proto as p;

fn alloc_region(len: usize) -> Region {
    let layout = Layout::from_size_align(len, p::PAGE as usize).unwrap();
    // Leaked on purpose: Metal objects may reference it until process exit.
    Region { ptr: unsafe { alloc_zeroed(layout) }, len }
}

#[derive(Clone)]
struct TestBlobs(Vec<Region>);
impl Blobs for TestBlobs {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.0.get(blob as usize).copied()
    }
}

/// Minimal protocol client for tests.
struct Client {
    ctrl: Region,
    head: u64,
    seq: u64,
}

fn bytes_of<T: Copy>(v: &T) -> Vec<u8> {
    unsafe { std::slice::from_raw_parts(v as *const T as *const u8, size_of::<T>()) }.to_vec()
}

impl Client {
    fn new(ctrl: Region) -> Self {
        Client { ctrl, head: 0, seq: 0 }
    }
    fn at(&self, off: usize) -> *mut u8 {
        unsafe { self.ctrl.ptr.add(off) }
    }
    fn raw(&mut self, opcode: u16, flags: u16, slot: u32, body: &[u8]) -> u64 {
        self.seq += 1;
        let seq = self.seq;
        self.raw_seq(opcode, flags, slot, body, seq);
        seq
    }
    fn raw_seq(&mut self, opcode: u16, flags: u16, slot: u32, body: &[u8], seq: u64) {
        let size = (size_of::<p::Msg>() + body.len()).next_multiple_of(16);
        let ring = p::RING_BYTES as u64;
        let off = self.head % ring;
        if off + size as u64 > ring {
            let pad = (ring - off) as u32;
            // a remainder smaller than a header holds no pad message: skipped implicitly
            if pad as usize >= size_of::<p::Msg>() {
                let h = p::Msg { size: pad, opcode: 0, flags: p::F_PAD, seq: 0, reply_slot: 0, reserved: 0 };
                unsafe { ptr::write_unaligned(self.at(p::OFF_RING_DATA + off as usize) as *mut p::Msg, h) };
            }
            self.head += pad as u64;
        }
        let off = (self.head % ring) as usize;
        let h = p::Msg { size: size as u32, opcode, flags, seq, reply_slot: slot, reserved: 0 };
        unsafe {
            let dst = self.at(p::OFF_RING_DATA + off);
            ptr::write_bytes(dst, 0, size);
            ptr::write_unaligned(dst as *mut p::Msg, h);
            ptr::copy_nonoverlapping(body.as_ptr(), dst.add(size_of::<p::Msg>()), body.len());
        }
        self.head += size as u64;
        unsafe { (*(self.at(p::OFF_RING_CTRL) as *const AtomicU64)).store(self.head, Ordering::Release) };
    }
    fn sync<T: Copy, B: Blobs>(&mut self, ctx: &mut Context<B>, opcode: u16, body: &T) -> (p::Status, Vec<u8>) {
        let seq = self.raw(opcode, p::F_SYNC, 0, &bytes_of(body));
        ctx.process();
        self.reply(0, seq)
    }
    fn reply(&self, slot: u32, seq: u64) -> (p::Status, Vec<u8>) {
        let base = p::OFF_SLOTS + slot as usize * size_of::<p::ReplySlot>();
        let done = unsafe { (*(self.at(base) as *const AtomicU64)).load(Ordering::Acquire) };
        assert_eq!(done, seq, "no reply for seq {seq}");
        let status = unsafe { ptr::read_volatile(self.at(base + 8) as *const u32) };
        let len = unsafe { ptr::read_volatile(self.at(base + 12) as *const u32) } as usize;
        let data = unsafe { std::slice::from_raw_parts(self.at(base + 64), len) }.to_vec();
        let st = [p::Status::Ok, p::Status::BadMessage, p::Status::BadHandle, p::Status::BadMemory, p::Status::BadValue,
            p::Status::Unsupported, p::Status::OutOfMemory, p::Status::MetalError, p::Status::Timeout, p::Status::DeviceLost];
        (st[status as usize], data)
    }
    fn error(&self) -> p::ErrorRecord {
        unsafe { ptr::read_volatile(self.at(p::OFF_ERROR) as *const p::ErrorRecord) }
    }
}

fn setup() -> (Context<TestBlobs>, Client, Region) {
    let ctrl = alloc_region(p::CONTROL_BLOB_BYTES as usize);
    let arena = alloc_region(4 << 20);
    let blobs = TestBlobs(vec![ctrl, arena]);
    let mut ctx = Context::new(ctrl, blobs).expect("Metal device");
    let mut c = Client::new(ctrl);
    let hello = p::Hello { proto_major: 0, proto_minor: 1, reserved: 0, client_features: 0 };
    let (st, r) = c.sync(&mut ctx, p::op::HELLO, &hello);
    assert_eq!(st, p::Status::Ok, "{r:?}");
    (ctx, c, arena)
}

/// Operations of the first proof of concept (its own handles, MSL compilation on the
/// host): removed, so a guest must not reach anything through them.
const REMOVED_OPS: [u16; 17] = [0x0010, 0x0011, 0x0100, 0x0101, 0x0102, 0x0103, 0x0104, 0x0105, 0x0106,
    0x0200, 0x0201, 0x0202, 0x0203, 0x0204, 0x0205, 0x0206, 0x0300];

fn register(arena: u32, blob: u32, size: u64) -> Vec<u8> {
    bytes_of(&p::ArenaRegister { arena, blob, size })
}
fn unregister(arena: u32, reserved: u32) -> Vec<u8> {
    bytes_of(&p::ArenaUnregister { arena, reserved })
}

#[test]
fn v1_validator_rejects_malformed_input() {
    let (mut ctx, mut c, arena) = setup();
    let (len, page) = (arena.len as u64, p::PAGE as u64);
    c.raw(p::op::ARENA_REGISTER, 0, 0, &register(0, 1, len));
    ctx.process();
    assert_eq!(c.error().sticky_status, 0);

    let mut cases: Vec<(&str, u16, Vec<u8>, p::Status)> = vec![
        ("unknown opcode", 0x0999, vec![0; 8], p::Status::Unsupported),
        ("DXMT call without DXMT", 0x1000, vec![0; 8], p::Status::Unsupported),
        ("body too short", p::op::ARENA_REGISTER, vec![0; 8], p::Status::BadMessage),
        ("body too long", p::op::ARENA_UNREGISTER, vec![0; 40], p::Status::BadMessage),
        ("padding not zero", p::op::ARENA_UNREGISTER, vec![0, 0, 0, 0, 0, 0, 0, 0, 1], p::Status::BadMessage),
        ("other protocol version", p::op::HELLO,
            bytes_of(&p::Hello { proto_major: 1, ..Default::default() }), p::Status::Unsupported),
        ("arena id out of range", p::op::ARENA_REGISTER, register(p::MAX_ARENAS, 1, len), p::Status::BadValue),
        ("arena already registered", p::op::ARENA_REGISTER, register(0, 1, len), p::Status::BadValue),
        ("arena size not a page multiple", p::op::ARENA_REGISTER, register(1, 1, page + 8), p::Status::BadValue),
        ("arena larger than its blob", p::op::ARENA_REGISTER, register(1, 1, len + page), p::Status::BadMemory),
        ("unknown blob", p::op::ARENA_REGISTER, register(1, 77, len), p::Status::BadMemory),
        ("arena not registered", p::op::ARENA_UNREGISTER, unregister(9, 0), p::Status::BadValue),
        ("arena id to unregister out of range", p::op::ARENA_UNREGISTER, unregister(p::MAX_ARENAS, 0), p::Status::BadValue),
        ("reserved field set", p::op::ARENA_UNREGISTER, unregister(0, 1), p::Status::BadValue),
    ];
    cases.extend(REMOVED_OPS.map(|op| ("removed operation", op, vec![0; 64], p::Status::Unsupported)));
    for (i, (name, op, body, want)) in cases.iter().enumerate() {
        let slot = i as u32 % p::REPLY_SLOTS;
        let seq = c.raw(*op, p::F_SYNC, slot, body);
        ctx.process();
        assert_eq!(c.reply(slot, seq).0, *want, "case '{name}' (op {op:#x})");
    }
    assert_eq!(c.error().error_count as usize, cases.len());
    // Refused calls are only answered: they do not lose the context, however many.
    assert!(!ctx.is_lost());

    // Non-increasing sequence numbers are rejected.
    let before = c.error().error_count;
    c.raw_seq(p::op::NOP, 0, 0, &[], 1);
    ctx.process();
    assert_eq!(c.error().error_count, before + 1);
    assert!(!ctx.is_lost());

    // Ring corruption (head behind tail) makes the context LOST at once.
    unsafe { (*(c.at(p::OFF_RING_CTRL) as *const AtomicU64)).store(0, Ordering::Release) };
    ctx.process();
    assert!(ctx.is_lost());
    assert_eq!(c.error().context_lost, 1);
}

#[test]
fn i1_contexts_are_isolated() {
    let (mut a, mut ca, arena) = setup();
    let (mut b, mut cb, _) = setup();
    let call = |ctx: &mut Context<TestBlobs>, c: &mut Client, op: u16, body: Vec<u8>| {
        let seq = c.raw(op, p::F_SYNC, 0, &body);
        ctx.process();
        c.reply(0, seq).0
    };
    assert_eq!(call(&mut a, &mut ca, p::op::ARENA_REGISTER, register(3, 1, arena.len as u64)), p::Status::Ok);
    assert_eq!(call(&mut b, &mut cb, p::op::ARENA_UNREGISTER, unregister(3, 0)), p::Status::BadValue);
    assert_eq!(call(&mut a, &mut ca, p::op::ARENA_UNREGISTER, unregister(3, 0)), p::Status::Ok);
}

#[test]
fn f1_random_garbage_never_crashes() {
    let fresh = || {
        let (ctx, mut c, arena) = setup();
        c.raw(p::op::ARENA_REGISTER, 0, 0, &register(0, 1, arena.len as u64));
        (ctx, c)
    };
    let (mut ctx, mut c) = fresh();
    let (mut total_processed, mut total_rejected, mut contexts) = (0u64, 0u64, 1u32);
    let mut ops = vec![p::op::HELLO, p::op::ARENA_REGISTER, p::op::ARENA_UNREGISTER, p::op::NOP, 0x0005, 0x0006, 0x0007, 0x1000, 0x9999];
    ops.extend(REMOVED_OPS);
    let mut x: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut rnd = || {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x
    };
    let mut sent = 0;
    for _ in 0..20000 {
        let op = ops[(rnd() % ops.len() as u64) as usize];
        let len = (rnd() % 512) as usize;
        let mut body: Vec<u8> = (0..len).map(|_| rnd() as u8).collect();
        // half of the arena messages name plausible arenas, blobs and sizes
        if rnd() % 2 == 0 {
            let (arena, blob) = ((rnd() % 4) as u32, (rnd() % 3) as u32);
            match op {
                p::op::ARENA_REGISTER => body = register(arena, blob, rnd() % 512 * p::PAGE as u64),
                p::op::ARENA_UNREGISTER => body = unregister(arena, 0),
                _ => {}
            }
        }
        c.raw(op, 0, 0, &body);
        sent += 1;
        if sent % 16 == 0 {
            ctx.process();
            if ctx.is_lost() {
                // A LOST context ignores everything (defined outcome); continue on a new one.
                total_processed += ctx.processed;
                total_rejected += ctx.rejected;
                (ctx, c) = fresh();
                contexts += 1;
            }
        }
    }
    ctx.process();
    total_processed += ctx.processed;
    total_rejected += ctx.rejected;
    println!("F1: sent={sent} processed={total_processed} rejected={total_rejected} contexts={contexts}");
    assert!(total_processed > 5000, "too few messages reached the executor");
}

/// W1: a ring remainder too small for a header (16 bytes) is skipped by both sides,
/// and messages continue across the wrap (found in M12: the context was lost).
#[test]
fn w1_wrap_with_a_remainder_smaller_than_a_header() {
    let (mut ctx, mut c, _ctrl) = setup();
    let ring = p::RING_BYTES as u64;
    // 32-byte NOPs up to 48 bytes before the end, one 48-byte NOP: 16 bytes remain
    let mut n = 0u32;
    while c.head % ring != ring - 48 - 16 {
        c.raw(p::op::NOP, 0, 0, &[]);
        n += 1;
        if n % 128 == 0 {
            ctx.process();
        }
    }
    ctx.process();
    assert_eq!(c.error().context_lost, 0, "lost while filling");
    c.raw(p::op::NOP, 0, 0, &[0u8; 24 - 8]);
    ctx.process();
    assert_eq!(c.error().context_lost, 0, "lost at the 48-byte message");
    assert_eq!(c.head % ring, ring - 16);
    for i in 0..4 {
        let seq = c.raw(p::op::NOP, p::F_SYNC, 0, &[]);
        ctx.process();
        let e = c.error();
        assert_eq!(e.context_lost, 0, "context lost at {i}: status {} op {:#x}", { e.sticky_status }, { e.failing_opcode });
        let (st, _) = c.reply(0, seq);
        assert_eq!(st, p::Status::Ok);
    }
    assert_eq!(c.error().context_lost, 0);
    assert!(c.head > ring);
}
