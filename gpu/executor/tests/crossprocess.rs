//! M7 tests over the cross-process transport (T1): the executor runs as a child
//! process (`vfm-gpu-executor`) sharing named POSIX shared memory with this
//! test, which acts as the client; doorbells go over a pipe.
//!
//!   R2  handshake, arenas and a clean exit with the executor in another process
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

const ARENA: usize = 4 << 20;

fn bytes_of<T: Copy>(v: &T) -> Vec<u8> {
    unsafe { std::slice::from_raw_parts(v as *const T as *const u8, size_of::<T>()) }.to_vec()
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

fn spawn() -> (Client, Executor) {
    // unique per spawn: tests run in parallel threads of one process
    static SPAWNS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let tag = format!("{}-{}", std::process::id(), SPAWNS.fetch_add(1, std::sync::atomic::Ordering::Relaxed));
    let prefix = format!("/vfmg-{tag}-");
    let names = [format!("{prefix}0"), format!("{prefix}1")];
    let ctrl = shm::create(&names[0], p::CONTROL_BLOB_BYTES as usize).expect("create control shm");
    shm::create(&names[1], ARENA).expect("create arena shm");
    let child = Command::new(env!("CARGO_BIN_EXE_vfm-gpu-executor"))
        .args([&names[0], &prefix])
        .stdin(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn executor");
    (Client { ctrl, head: 0, seq: 0 }, Executor { child, names })
}

#[test]
fn r2_executor_in_another_process() {
    let (mut c, mut exe) = spawn();
    let mut stdin = exe.child.stdin.take().unwrap();
    let mut sync = |op: u16, body: Vec<u8>| {
        let seq = c.push(op, p::F_SYNC, &body);
        stdin.write_all(b"!").unwrap();
        c.wait_reply(seq)
    };
    let register = |arena, blob| bytes_of(&p::ArenaRegister { arena, blob, size: ARENA as u64 });
    assert_eq!(sync(p::op::HELLO, bytes_of(&p::Hello { proto_major: 0, proto_minor: 1, reserved: 0, client_features: 0 })), p::Status::Ok as u32);
    assert_eq!(sync(p::op::ARENA_REGISTER, register(0, 1)), p::Status::Ok as u32);
    assert_eq!(sync(p::op::ARENA_REGISTER, register(1, 9)), p::Status::BadMemory as u32, "no such blob");
    assert_eq!(sync(p::op::ARENA_UNREGISTER, bytes_of(&p::ArenaUnregister { arena: 0, reserved: 0 })), p::Status::Ok as u32);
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
    let (mut c, mut exe) = spawn();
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
    let ctrl = shm::create(&name, p::CONTROL_BLOB_BYTES as usize).unwrap();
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
