//! M7 tests over the cross-process transport (T1): the executor runs as a child
//! process (`vfm-gpu-executor`) sharing named POSIX shared memory with this
//! test, which acts as the client; doorbells go over a pipe.
//!
//!   R2  triangle through the protocol with the executor in another process
//!   P1  synchronous round-trip latency (NOP) for T0 and T1
//!
//! SPDX-License-Identifier: MIT
use std::io::Write;
use std::mem::size_of;
use std::process::{Child, Command, Stdio};
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use vfm_gpu_executor::{Blobs, Context, Region, shm};
use vfm_gpu_proto as p;

const SIZE: u32 = 256;
const ARENA: usize = 4 << 20;
const VERTICES: [f32; 18] = [0.0, 0.8, 1.0, 0.0, 0.0, 1.0, -0.8, -0.8, 0.0, 1.0, 0.0, 1.0, 0.8, -0.8, 0.0, 0.0, 1.0, 1.0];

fn bytes_of<T: Copy>(v: &T) -> Vec<u8> {
    unsafe { std::slice::from_raw_parts(v as *const T as *const u8, size_of::<T>()) }.to_vec()
}
fn h(ty: p::Type, i: u32) -> p::Handle {
    p::handle_make(ty as u8, 1, i)
}

struct Client {
    ctrl: Region,
    head: u64,
    seq: u64,
}

impl Client {
    fn at(&self, off: usize) -> *mut u8 {
        unsafe { self.ctrl.ptr.add(off) }
    }
    /// Append a message (no wrap handling needed: tests stay far below the ring size).
    fn push(&mut self, opcode: u16, flags: u16, body: &[u8]) -> u64 {
        self.seq += 1;
        let size = (size_of::<p::Msg>() + body.len()).next_multiple_of(16);
        let off = (self.head % p::RING_BYTES as u64) as usize;
        assert!(off + size <= p::RING_BYTES as usize);
        let m = p::Msg { size: size as u32, opcode, flags, seq: self.seq, reply_slot: 0, reserved: 0 };
        unsafe {
            let dst = self.at(p::OFF_RING_DATA + off);
            ptr::write_bytes(dst, 0, size);
            ptr::write_unaligned(dst as *mut p::Msg, m);
            ptr::copy_nonoverlapping(body.as_ptr(), dst.add(size_of::<p::Msg>()), body.len());
        }
        self.head += size as u64;
        unsafe { (*(self.at(p::OFF_RING_CTRL) as *const AtomicU64)).store(self.head, Ordering::Release) };
        self.seq
    }
    fn wait_reply(&self, seq: u64) -> u32 {
        let done = unsafe { &*(self.at(p::OFF_SLOTS) as *const AtomicU64) };
        let t0 = Instant::now();
        while done.load(Ordering::Acquire) != seq {
            assert!(t0.elapsed() < Duration::from_secs(10), "timeout waiting for seq {seq}");
            std::hint::spin_loop();
        }
        unsafe { ptr::read_volatile(self.at(p::OFF_SLOTS + 8) as *const u32) }
    }
}

/// Render the reference triangle through the protocol; `kick` makes the
/// executor run (T0: process in place, T1: doorbell). Returns the pixels.
fn render_triangle(c: &mut Client, arena: Region, kick: &mut dyn FnMut()) -> Vec<u8> {
    let src = std::fs::read(concat!(env!("CARGO_MANIFEST_DIR"), "/../tests/native-triangle/triangle.metal")).unwrap();
    unsafe { ptr::copy_nonoverlapping(src.as_ptr(), arena.ptr, src.len()) };
    let mut sync = |c: &mut Client, op: u16, body: Vec<u8>| {
        let seq = c.push(op, p::F_SYNC, &body);
        kick();
        assert_eq!(c.wait_reply(seq), 0, "op {op:#x} failed");
    };
    sync(c, p::op::HELLO, bytes_of(&p::Hello { proto_major: 0, proto_minor: 1, reserved: 0, client_features: 0 }));
    c.push(p::op::ARENA_REGISTER, 0, &bytes_of(&p::ArenaRegister { arena: 0, blob: 1, size: ARENA as u64 }));
    let lib = h(p::Type::Library, 0);
    sync(c, p::op::NEW_LIBRARY, bytes_of(&p::NewLibrary { handle: lib, kind: 1, reserved: 0,
        code: p::MemRef { arena: 0, reserved: 0, offset: 0, length: src.len() as u64 } }));
    for (i, name) in ["tri_vertex", "tri_fragment"].iter().enumerate() {
        let mut body = bytes_of(&p::NewFunction { handle: h(p::Type::Function, i as u32), library: lib, name_len: name.len() as u32, reserved: 0 });
        body.extend_from_slice(name.as_bytes());
        c.push(p::op::NEW_FUNCTION, 0, &body);
    }
    let mut colors = [0u32; 8];
    colors[0] = p::pixel::BGRA8_UNORM;
    let pso = h(p::Type::RenderPipeline, 0);
    sync(c, p::op::NEW_RENDER_PIPELINE, bytes_of(&p::NewRenderPipeline { handle: pso, vertex_function: h(p::Type::Function, 0),
        fragment_function: h(p::Type::Function, 1), color_formats: colors, depth_format: 0, sample_count: 1 }));
    let tex = h(p::Type::Texture, 0);
    sync(c, p::op::NEW_TEXTURE, bytes_of(&p::NewTexture { handle: tex, pixel_format: p::pixel::BGRA8_UNORM, width: SIZE, height: SIZE,
        usage: p::USAGE_RENDER_TARGET, storage: p::STORAGE_SHARED, reserved: 0 }));
    let (q, cmd, enc, ev) = (h(p::Type::Queue, 0), h(p::Type::CommandBuffer, 0), h(p::Type::RenderEncoder, 0), h(p::Type::SharedEvent, 0));
    c.push(p::op::NEW_COMMAND_QUEUE, 0, &bytes_of(&p::NewCommandQueue { handle: q, max_command_buffers: 4 }));
    c.push(p::op::NEW_SHARED_EVENT, 0, &bytes_of(&p::NewSharedEvent { handle: ev, mirror_slot: 0, reserved: 0 }));
    c.push(p::op::COMMAND_BUFFER, 0, &bytes_of(&p::CommandBuffer { handle: cmd, queue: q }));
    let mut re = p::RenderEncoder { handle: enc, command_buffer: cmd, ..Default::default() };
    re.color[0] = p::ColorAttachment { texture: tex, load_action: p::LOAD_CLEAR, store_action: p::STORE_STORE, clear: [0.1, 0.1, 0.1, 1.0] };
    c.push(p::op::RENDER_ENCODER, 0, &bytes_of(&re));
    let mut recs = bytes_of(&p::RecSetPipeline { rec: p::Rec { ty: p::rec::SET_PIPELINE, size: 16, reserved: 0 }, pipeline: pso });
    let v: Vec<u8> = VERTICES.iter().flat_map(|f| f.to_le_bytes()).collect();
    recs.extend(bytes_of(&p::RecSetVertexBytes { rec: p::Rec { ty: p::rec::SET_VERTEX_BYTES, size: (16 + v.len()) as u16, reserved: 0 }, index: 0, length: v.len() as u32 }));
    recs.extend(&v);
    recs.extend(bytes_of(&p::RecDraw { rec: p::Rec { ty: p::rec::DRAW, size: 40, reserved: 0 }, primitive: p::prim::TRIANGLE, instance_count: 1,
        vertex_start: 0, vertex_count: 3, base_instance: 0, reserved: 0 }));
    let mut body = bytes_of(&p::RenderEncode { encoder: enc, record_count: 3, record_bytes: recs.len() as u32 });
    body.extend(recs);
    c.push(p::op::RENDER_ENCODE, 0, &body);
    c.push(p::op::END_ENCODING, 0, &bytes_of(&p::HandleOp { handle: enc }));
    c.push(p::op::ENCODE_SIGNAL_EVENT, 0, &bytes_of(&p::EncodeSignalEvent { command_buffer: cmd, event: ev, value: 1 }));
    c.push(p::op::COMMIT, 0, &bytes_of(&p::HandleOp { handle: cmd }));
    sync(c, p::op::WAIT_EVENT, bytes_of(&p::WaitEvent { event: ev, value: 1, timeout_ns: 5_000_000_000 }));
    let out = 1 << 20;
    sync(c, p::op::TEXTURE_READ, bytes_of(&p::TextureRead { texture: tex, x: 0, y: 0, width: SIZE, height: SIZE, bytes_per_row: SIZE * 4,
        reserved: 0, destination: p::MemRef { arena: 0, reserved: 0, offset: out, length: (SIZE * SIZE * 4) as u64 } }));
    unsafe { std::slice::from_raw_parts(arena.ptr.add(out as usize), (SIZE * SIZE * 4) as usize) }.to_vec()
}

/// Pixels well inside the triangle are not the clear colour and the corners are.
fn triangle_drawn(px: &[u8]) -> bool {
    let at = |x: u32, y: u32| &px[((y * SIZE + x) * 4) as usize..][..3];
    let clear = [26u8, 26, 26]; // 0.1 * 255 rounded (BGR)
    at(128, 140) != clear && at(2, 2) == clear && at(253, 2) == clear
}

struct Executor {
    child: Child,
    names: [String; 2],
}
impl Drop for Executor {
    fn drop(&mut self) {
        let _ = self.child.kill();
        for n in &self.names {
            shm::unlink(n);
        }
    }
}

fn spawn() -> (Client, Region, Executor) {
    // unique per spawn: tests run in parallel threads of one process
    static SPAWNS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let tag = format!("{}-{}", std::process::id(), SPAWNS.fetch_add(1, std::sync::atomic::Ordering::Relaxed));
    let names = [format!("/vfmg-c-{tag}"), format!("/vfmg-a-{tag}")];
    let ctrl = shm::map(&names[0], p::CONTROL_BLOB_BYTES as usize, true).expect("create control shm");
    let arena = shm::map(&names[1], ARENA, true).expect("create arena shm");
    let child = Command::new(env!("CARGO_BIN_EXE_vfm-gpu-executor"))
        .args([&names[0], &names[1], &ARENA.to_string()])
        .stdin(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn executor");
    (Client { ctrl, head: 0, seq: 0 }, arena, Executor { child, names })
}

#[test]
fn r2_triangle_with_executor_in_another_process() {
    let (mut c, arena, mut exe) = spawn();
    let mut stdin = exe.child.stdin.take().unwrap();
    let px = render_triangle(&mut c, arena, &mut || stdin.write_all(b"!").unwrap());
    assert!(triangle_drawn(&px), "triangle not rendered");
    // The client going away (doorbell closed) ends the executor cleanly.
    drop(stdin);
    let out = exe.child.wait_with_output_ref();
    println!("R2: executor exit {out}");
    assert_eq!(out, "0");
}

trait WaitRef {
    fn wait_with_output_ref(&mut self) -> String;
}
impl WaitRef for Child {
    fn wait_with_output_ref(&mut self) -> String {
        let t0 = Instant::now();
        loop {
            if let Some(s) = self.try_wait().unwrap() {
                return s.code().map(|c| c.to_string()).unwrap_or("signal".into());
            }
            assert!(t0.elapsed() < Duration::from_secs(10), "executor did not exit");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

fn percentile(v: &mut [Duration], q: f64) -> Duration {
    v.sort();
    v[((v.len() as f64 - 1.0) * q) as usize]
}

#[test]
fn p1_sync_round_trip_latency() {
    const N: usize = 2000;
    // T1: separate process, pipe doorbell, spinning reply wait.
    let (mut c, _arena, mut exe) = spawn();
    let mut stdin = exe.child.stdin.take().unwrap();
    let mut t1 = Vec::with_capacity(N);
    for _ in 0..N {
        let t = Instant::now();
        let seq = c.push(p::op::NOP, p::F_SYNC, &[]);
        stdin.write_all(b"!").unwrap();
        assert_eq!(c.wait_reply(seq), 0);
        t1.push(t.elapsed());
    }
    drop(stdin);

    // T0: same process, direct call.
    struct B(Vec<Region>);
    impl Blobs for B {
        fn resolve(&self, b: u32) -> Option<Region> {
            self.0.get(b as usize).copied()
        }
    }
    let name = format!("/vfmg-p0-{}", std::process::id());
    let ctrl = shm::map(&name, p::CONTROL_BLOB_BYTES as usize, true).unwrap();
    shm::unlink(&name);
    let mut ctx = Context::new(ctrl, B(vec![ctrl])).unwrap();
    let mut c0 = Client { ctrl, head: 0, seq: 0 };
    let mut t0 = Vec::with_capacity(N);
    for _ in 0..N {
        let t = Instant::now();
        let seq = c0.push(p::op::NOP, p::F_SYNC, &[]);
        ctx.process();
        assert_eq!(c0.wait_reply(seq), 0);
        t0.push(t.elapsed());
    }
    println!(
        "P1 (sync NOP round trip, {N} samples): T0 p50={:?} p99={:?} | T1 p50={:?} p99={:?}",
        percentile(&mut t0, 0.5), percentile(&mut t0, 0.99), percentile(&mut t1, 0.5), percentile(&mut t1, 0.99)
    );
}
