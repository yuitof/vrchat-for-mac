//! M7 tests over the in-process transport (T0): the client writes real
//! protocol messages into a shared control blob and the executor runs them.
//!
//!   R1  triangle rendered through the protocol, checked against the analytic
//!       reference used by the native M5 test
//!   V1  every validator rule rejects malformed input and records the error
//!   I1  handles of one context are invalid in another
//!   F1* randomized garbage never crashes the executor (stand-in for cargo-fuzz)
//!
//! SPDX-License-Identifier: MIT
use std::alloc::{Layout, alloc_zeroed};
use std::mem::size_of;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};

use vfm_gpu_executor::{Blobs, Context, Region};
use vfm_gpu_proto as p;

const SIZE: u32 = 256;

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
    fn send<T: Copy>(&mut self, opcode: u16, body: &T) -> u64 {
        self.raw(opcode, 0, 0, &bytes_of(body))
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

fn h(ty: p::Type, gen_: u32, i: u32) -> p::Handle {
    p::handle_make(ty as u8, gen_, i)
}

const VERTICES: [f32; 18] = [0.0, 0.8, 1.0, 0.0, 0.0, 1.0, -0.8, -0.8, 0.0, 1.0, 0.0, 1.0, 0.8, -0.8, 0.0, 0.0, 1.0, 1.0];
const CLEAR: [f64; 4] = [0.1, 0.1, 0.1, 1.0];

fn rec<T: Copy>(v: &mut Vec<u8>, r: T) {
    v.extend_from_slice(&bytes_of(&r));
}

/// Analytic reference shared with gpu/tests/native-triangle: (mismatches, inside, max_error).
fn check_triangle(pixels: &[u8]) -> (usize, usize, i32) {
    let s = SIZE as f64;
    let pt = |i: usize| (((VERTICES[i * 6] + 1.0) / 2.0) as f64 * s, ((1.0 - VERTICES[i * 6 + 1]) / 2.0) as f64 * s);
    let pts = [pt(0), pt(1), pt(2)];
    let edge = |a: (f64, f64), b: (f64, f64), x: f64, y: f64| (b.0 - a.0) * (y - a.1) - (b.1 - a.1) * (x - a.0);
    let area = edge(pts[0], pts[1], pts[2].0, pts[2].1);
    let len = |i: usize, j: usize| ((pts[j].0 - pts[i].0).powi(2) + (pts[j].1 - pts[i].1).powi(2)).sqrt();
    let el = [len(1, 2), len(2, 0), len(0, 1)];
    let (mut bad, mut inside, mut maxe) = (0, 0, 0);
    for y in 0..SIZE as usize {
        for x in 0..SIZE as usize {
            let (cx, cy) = (x as f64 + 0.5, y as f64 + 0.5);
            let w = [edge(pts[1], pts[2], cx, cy) / area, edge(pts[2], pts[0], cx, cy) / area, edge(pts[0], pts[1], cx, cy) / area];
            let d: Vec<f64> = (0..3).map(|k| w[k] * area.abs() / el[k]).collect();
            let is_in = d.iter().all(|v| *v > 1.0);
            let is_out = d.iter().any(|v| *v < -1.0);
            if !is_in && !is_out {
                continue;
            }
            let expected: Vec<f64> = if is_in {
                inside += 1;
                (0..3).map(|c| (0..3).map(|k| w[k] * VERTICES[k * 6 + 2 + c] as f64).sum()).collect()
            } else {
                CLEAR[..3].to_vec()
            };
            let o = (y * SIZE as usize + x) * 4;
            let got = [pixels[o + 2], pixels[o + 1], pixels[o]];
            for c in 0..3 {
                let e = (got[c] as i32 - (expected[c] * 255.0).round() as i32).abs();
                maxe = maxe.max(e);
                if e > 2 {
                    bad += 1;
                }
            }
        }
    }
    (bad, inside, maxe)
}

#[test]
fn r1_triangle_through_the_protocol() {
    let (mut ctx, mut c, arena) = setup();
    // shader source into the arena
    let src = std::fs::read(concat!(env!("CARGO_MANIFEST_DIR"), "/../tests/native-triangle/triangle.metal")).unwrap();
    unsafe { ptr::copy_nonoverlapping(src.as_ptr(), arena.ptr, src.len()) };
    c.send(p::op::ARENA_REGISTER, &p::ArenaRegister { arena: 0, blob: 1, size: arena.len as u64 });

    let lib = h(p::Type::Library, 1, 0);
    let code = p::MemRef { arena: 0, reserved: 0, offset: 0, length: src.len() as u64 };
    let (st, err) = c.sync(&mut ctx, p::op::NEW_LIBRARY, &p::NewLibrary { handle: lib, kind: 1, reserved: 0, code });
    assert_eq!(st, p::Status::Ok, "{}", String::from_utf8_lossy(&err));

    let mut fns = Vec::new();
    for (i, name) in ["tri_vertex", "tri_fragment"].iter().enumerate() {
        let f = h(p::Type::Function, 1, i as u32);
        let mut body = bytes_of(&p::NewFunction { handle: f, library: lib, name_len: name.len() as u32, reserved: 0 });
        body.extend_from_slice(name.as_bytes());
        body.resize(size_of::<p::NewFunction>() + name.len().next_multiple_of(8), 0);
        c.raw(p::op::NEW_FUNCTION, 0, 0, &body);
        fns.push(f);
    }
    let pso = h(p::Type::RenderPipeline, 1, 0);
    let mut colors = [0u32; 8];
    colors[0] = p::pixel::BGRA8_UNORM;
    let (st, err) = c.sync(&mut ctx, p::op::NEW_RENDER_PIPELINE, &p::NewRenderPipeline {
        handle: pso, vertex_function: fns[0], fragment_function: fns[1], color_formats: colors, depth_format: 0, sample_count: 1 });
    assert_eq!(st, p::Status::Ok, "{}", String::from_utf8_lossy(&err));

    let tex = h(p::Type::Texture, 1, 0);
    let (st, _) = c.sync(&mut ctx, p::op::NEW_TEXTURE, &p::NewTexture {
        handle: tex, pixel_format: p::pixel::BGRA8_UNORM, width: SIZE, height: SIZE,
        usage: p::USAGE_RENDER_TARGET | p::USAGE_SHADER_READ, storage: p::STORAGE_SHARED, reserved: 0 });
    assert_eq!(st, p::Status::Ok);

    let queue = h(p::Type::Queue, 1, 0);
    let cmd = h(p::Type::CommandBuffer, 1, 0);
    let enc = h(p::Type::RenderEncoder, 1, 0);
    let ev = h(p::Type::SharedEvent, 1, 0);
    c.send(p::op::NEW_COMMAND_QUEUE, &p::NewCommandQueue { handle: queue, max_command_buffers: 8 });
    c.send(p::op::NEW_SHARED_EVENT, &p::NewSharedEvent { handle: ev, mirror_slot: 7, reserved: 0 });
    c.send(p::op::COMMAND_BUFFER, &p::CommandBuffer { handle: cmd, queue });
    let mut re = p::RenderEncoder { handle: enc, command_buffer: cmd, ..Default::default() };
    re.color[0] = p::ColorAttachment { texture: tex, load_action: p::LOAD_CLEAR, store_action: p::STORE_STORE, clear: CLEAR };
    c.send(p::op::RENDER_ENCODER, &re);

    let mut records = Vec::new();
    rec(&mut records, p::RecSetPipeline { rec: p::Rec { ty: p::rec::SET_PIPELINE, size: 16, reserved: 0 }, pipeline: pso });
    let vbytes: Vec<u8> = VERTICES.iter().flat_map(|f| f.to_le_bytes()).collect();
    rec(&mut records, p::RecSetVertexBytes { rec: p::Rec { ty: p::rec::SET_VERTEX_BYTES, size: (16 + vbytes.len()) as u16, reserved: 0 }, index: 0, length: vbytes.len() as u32 });
    records.extend_from_slice(&vbytes);
    rec(&mut records, p::RecDraw { rec: p::Rec { ty: p::rec::DRAW, size: 40, reserved: 0 }, primitive: p::prim::TRIANGLE, instance_count: 1, vertex_start: 0, vertex_count: 3, base_instance: 0, reserved: 0 });
    let mut body = bytes_of(&p::RenderEncode { encoder: enc, record_count: 3, record_bytes: records.len() as u32 });
    body.extend_from_slice(&records);
    c.raw(p::op::RENDER_ENCODE, 0, 0, &body);
    c.send(p::op::END_ENCODING, &p::HandleOp { handle: enc });
    c.send(p::op::ENCODE_SIGNAL_EVENT, &p::EncodeSignalEvent { command_buffer: cmd, event: ev, value: 1 });
    c.send(p::op::COMMIT, &p::HandleOp { handle: cmd });
    let (st, _) = c.sync(&mut ctx, p::op::WAIT_EVENT, &p::WaitEvent { event: ev, value: 1, timeout_ns: 5_000_000_000 });
    assert_eq!(st, p::Status::Ok);
    assert_eq!(c.error().sticky_status, 0, "unexpected rejection: {:?}", c.error());

    // the event mirror is updated asynchronously by Metal's listener
    let mirror = unsafe { &*(c.at(p::OFF_EVENTS + 8 * 7) as *const AtomicU64) };
    let t0 = std::time::Instant::now();
    while mirror.load(Ordering::Acquire) < 1 && t0.elapsed().as_secs() < 5 {
        std::thread::yield_now();
    }
    assert_eq!(mirror.load(Ordering::Acquire), 1, "event mirror not updated");

    let out_off = 1 << 20;
    let (st, _) = c.sync(&mut ctx, p::op::TEXTURE_READ, &p::TextureRead {
        texture: tex, x: 0, y: 0, width: SIZE, height: SIZE, bytes_per_row: SIZE * 4, reserved: 0,
        destination: p::MemRef { arena: 0, reserved: 0, offset: out_off, length: (SIZE * SIZE * 4) as u64 } });
    assert_eq!(st, p::Status::Ok);
    let pixels = unsafe { std::slice::from_raw_parts(arena.ptr.add(out_off as usize), (SIZE * SIZE * 4) as usize) };
    let (bad, inside, maxe) = check_triangle(pixels);
    println!("R1: inside={inside} max_error={maxe} mismatches={bad}");
    assert!(inside > 1000);
    assert_eq!(bad, 0);
    assert!(!ctx.is_lost());
}

#[test]
fn v1_validator_rejects_malformed_input() {
    let (mut ctx, mut c, arena) = setup();
    c.send(p::op::ARENA_REGISTER, &p::ArenaRegister { arena: 0, blob: 1, size: arena.len as u64 });
    let queue = h(p::Type::Queue, 1, 0);
    c.send(p::op::NEW_COMMAND_QUEUE, &p::NewCommandQueue { handle: queue, max_command_buffers: 4 });
    ctx.process();
    assert_eq!(c.error().sticky_status, 0);

    let cases: Vec<(&str, u16, Vec<u8>, p::Status)> = vec![
        ("unknown opcode", 0x7777, vec![0; 8], p::Status::Unsupported),
        ("body too short", p::op::NEW_COMMAND_QUEUE, vec![0; 8], p::Status::BadMessage),
        ("wrong handle type", p::op::COMMAND_BUFFER,
            bytes_of(&p::CommandBuffer { handle: h(p::Type::CommandBuffer, 1, 0), queue: h(p::Type::Buffer, 1, 0) }), p::Status::BadHandle),
        ("stale generation", p::op::COMMAND_BUFFER,
            bytes_of(&p::CommandBuffer { handle: h(p::Type::CommandBuffer, 1, 1), queue: h(p::Type::Queue, 2, 0) }), p::Status::BadHandle),
        ("handle reuse while live", p::op::NEW_COMMAND_QUEUE,
            bytes_of(&p::NewCommandQueue { handle: h(p::Type::Queue, 2, 0), max_command_buffers: 4 }), p::Status::BadHandle),
        ("zero generation", p::op::NEW_COMMAND_QUEUE,
            bytes_of(&p::NewCommandQueue { handle: h(p::Type::Queue, 0, 5), max_command_buffers: 4 }), p::Status::BadHandle),
        ("index over quota", p::op::NEW_COMMAND_QUEUE,
            bytes_of(&p::NewCommandQueue { handle: h(p::Type::Queue, 1, 1 << 20), max_command_buffers: 4 }), p::Status::BadHandle),
        ("arena out of bounds", p::op::NEW_LIBRARY,
            bytes_of(&p::NewLibrary { handle: h(p::Type::Library, 1, 0), kind: 1, reserved: 0,
                code: p::MemRef { arena: 0, reserved: 0, offset: arena.len as u64 - 8, length: 64 } }), p::Status::BadMemory),
        ("offset overflow", p::op::NEW_LIBRARY,
            bytes_of(&p::NewLibrary { handle: h(p::Type::Library, 1, 1), kind: 1, reserved: 0,
                code: p::MemRef { arena: 0, reserved: 0, offset: u64::MAX - 4, length: 16 } }), p::Status::BadMemory),
        ("unregistered arena", p::op::NEW_LIBRARY,
            bytes_of(&p::NewLibrary { handle: h(p::Type::Library, 1, 2), kind: 1, reserved: 0,
                code: p::MemRef { arena: 9, reserved: 0, offset: 0, length: 16 } }), p::Status::BadMemory),
        ("bad pixel format", p::op::NEW_TEXTURE,
            bytes_of(&p::NewTexture { handle: h(p::Type::Texture, 1, 0), pixel_format: 9999, width: 4, height: 4,
                usage: p::USAGE_SHADER_READ, storage: p::STORAGE_PRIVATE, reserved: 0 }), p::Status::BadValue),
        ("reserved field set", p::op::NEW_SHARED_EVENT,
            bytes_of(&p::NewSharedEvent { handle: h(p::Type::SharedEvent, 1, 0), mirror_slot: 0, reserved: 1 }), p::Status::BadValue),
        ("event slot out of range", p::op::NEW_SHARED_EVENT,
            bytes_of(&p::NewSharedEvent { handle: h(p::Type::SharedEvent, 1, 1), mirror_slot: p::EVENT_SLOTS, reserved: 0 }), p::Status::BadValue),
        ("release unknown handle", p::op::RELEASE, bytes_of(&p::HandleOp { handle: h(p::Type::Texture, 3, 77) }), p::Status::BadHandle),
    ];
    for (i, (name, op, body, want)) in cases.iter().enumerate() {
        let seq = c.raw(*op, p::F_SYNC, (i % 32) as u32, body);
        ctx.process();
        let (got, _) = c.reply((i % 32) as u32, seq);
        assert_eq!(got, *want, "case '{name}'");
        // keep below the LOST threshold (3 failures per second) for the next case
        std::thread::sleep(std::time::Duration::from_millis(600));
    }
    assert!(c.error().error_count as usize >= cases.len());
    assert!(!ctx.is_lost());

    // A malformed render record is rejected.
    let tex = h(p::Type::Texture, 1, 5);
    c.send(p::op::NEW_TEXTURE, &p::NewTexture { handle: tex, pixel_format: p::pixel::BGRA8_UNORM, width: 8, height: 8,
        usage: p::USAGE_RENDER_TARGET, storage: p::STORAGE_PRIVATE, reserved: 0 });
    let cmd = h(p::Type::CommandBuffer, 1, 2);
    let enc = h(p::Type::RenderEncoder, 1, 0);
    c.send(p::op::COMMAND_BUFFER, &p::CommandBuffer { handle: cmd, queue });
    let mut re = p::RenderEncoder { handle: enc, command_buffer: cmd, ..Default::default() };
    re.color[0] = p::ColorAttachment { texture: tex, load_action: p::LOAD_CLEAR, store_action: p::STORE_STORE, clear: CLEAR };
    c.send(p::op::RENDER_ENCODER, &re);
    let mut body = bytes_of(&p::RenderEncode { encoder: enc, record_count: 1, record_bytes: 8 });
    body.extend_from_slice(&bytes_of(&p::Rec { ty: p::rec::DRAW, size: 64, reserved: 0 })); // size beyond the body
    let seq = c.raw(p::op::RENDER_ENCODE, p::F_SYNC, 0, &body);
    ctx.process();
    assert_eq!(c.reply(0, seq).0, p::Status::BadMessage);
    c.send(p::op::END_ENCODING, &p::HandleOp { handle: enc });
    ctx.process();

    // Non-increasing sequence numbers are rejected.
    std::thread::sleep(std::time::Duration::from_millis(1100));
    let before = c.error().error_count;
    c.raw_seq(p::op::NOP, 0, 0, &[], 1);
    ctx.process();
    assert_eq!(c.error().error_count, before + 1);

    // Ring corruption (head behind tail) makes the context LOST at once.
    unsafe { (*(c.at(p::OFF_RING_CTRL) as *const AtomicU64)).store(0, Ordering::Release) };
    ctx.process();
    assert!(ctx.is_lost());
    assert_eq!(c.error().context_lost, 1);
}

#[test]
fn i1_contexts_are_isolated() {
    let (mut a, mut ca, _) = setup();
    let (mut b, mut cb, _) = setup();
    let q = h(p::Type::Queue, 1, 0);
    ca.send(p::op::NEW_COMMAND_QUEUE, &p::NewCommandQueue { handle: q, max_command_buffers: 4 });
    a.process();
    let (st, _) = cb.sync(&mut b, p::op::COMMAND_BUFFER, &p::CommandBuffer { handle: h(p::Type::CommandBuffer, 1, 0), queue: q });
    assert_eq!(st, p::Status::BadHandle);
    let (st, _) = ca.sync(&mut a, p::op::COMMAND_BUFFER, &p::CommandBuffer { handle: h(p::Type::CommandBuffer, 1, 0), queue: q });
    assert_eq!(st, p::Status::Ok);
}

#[test]
fn f1_random_garbage_never_crashes() {
    let fresh = || {
        let (ctx, mut c, arena) = setup();
        c.send(p::op::ARENA_REGISTER, &p::ArenaRegister { arena: 0, blob: 1, size: arena.len as u64 });
        (ctx, c)
    };
    let (mut ctx, mut c) = fresh();
    let (mut total_processed, mut total_rejected, mut contexts) = (0u64, 0u64, 1u32);
    let ops = [0x0001u16, 0x0002, 0x0003, 0x0004, 0x0010, 0x0011, 0x0100, 0x0101, 0x0102, 0x0103, 0x0104,
        0x0105, 0x0106, 0x0200, 0x0201, 0x0202, 0x0203, 0x0204, 0x0205, 0x0206, 0x0300, 0x9999];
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
        // bias towards valid-looking handles so deeper paths are reached
        if len >= 8 && rnd() % 2 == 0 {
            let ty = 1 + (rnd() % 9) as u8;
            body[..8].copy_from_slice(&p::handle_make(ty, 1 + (rnd() % 3) as u32, (rnd() % 4) as u32).to_le_bytes());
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
