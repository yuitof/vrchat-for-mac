//! vfm-gpu-fuzz: a hostile guest for protocol v1 (M10 test F2).
//!
//! Starts `vfm-gpu-executor --dxmt` in a child process (named shared memory, pipe
//! doorbell, as the native test loop does) and sends it random winemetal-level
//! messages built from the generated descriptor tables: handles from the live pool
//! (often valid, sometimes stale or forged), references in and out of bounds,
//! extreme values in every plain field, command lists with random records. Every
//! message is synchronous; after each one the executor must still be alive and must
//! have answered within the timeout. On a crash or hang the tool prints the seed, the
//! iteration and the last messages, and exits non-zero.
//!
//!   vfm-gpu-fuzz WINEMETAL_DYLIB [ITERATIONS] [SEED]
//!
//! SPDX-License-Identifier: MIT

use std::collections::HashMap;
use std::io::Write;
use std::mem::size_of;
use std::process::{Child, Command, Stdio};
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use vfm_gpu_executor::{Region, shm};
use vfm_gpu_proto as p;
use vfm_gpu_proto::v1_tables as t;

const REF_INLINE: u64 = 0x01 << 56;
const REF_ARENA: u64 = 0x02 << 56;
const ARENA: usize = 16 << 20;
const TIMEOUT: Duration = Duration::from_secs(10);

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: u64) -> u64 {
        if n == 0 { 0 } else { self.next() % n }
    }
    fn chance(&mut self, percent: u64) -> bool {
        self.below(100) < percent
    }
    /// A plain value biased to the edges that break code.
    fn value(&mut self, width: usize) -> u64 {
        let v = match self.below(10) {
            0 => 0,
            1 => 1,
            2 => u64::MAX,
            3 => self.below(16),
            4 => self.below(4096),
            5 => 1 << self.below(64),
            6 => (1u64 << self.below(64)).wrapping_sub(1),
            7 => self.below(256),
            _ => self.next(),
        };
        if width >= 8 { v } else { v & ((1u64 << (width * 8)) - 1) }
    }
}

struct Fuzz {
    ctrl: Region,
    head: u64,
    seq: u64,
    child: Child,
    rng: Rng,
    /// live handles by type (client view: created when the host reported them)
    pool: HashMap<u16, Vec<u64>>,
    next_index: HashMap<u16, u32>,
    log: Vec<String>,
}

fn wr(buf: &mut [u8], off: usize, v: u64, width: usize) {
    if off + width <= buf.len() {
        buf[off..off + width].copy_from_slice(&v.to_le_bytes()[..width]);
    }
}
fn rd(buf: &[u8], off: usize, width: usize) -> u64 {
    let mut b = [0u8; 8];
    if off + width <= buf.len() {
        b[..width].copy_from_slice(&buf[off..off + width]);
    }
    u64::from_le_bytes(b)
}
fn add(extra: &mut Vec<u8>, bytes: &[u8]) -> u64 {
    let off = extra.len().next_multiple_of(8);
    extra.resize(off, 0);
    extra.extend_from_slice(bytes);
    off as u64
}

impl Fuzz {
    fn at(&self, off: usize) -> *mut u8 {
        unsafe { self.ctrl.ptr.add(off) }
    }

    fn alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    /// Send one synchronous message; Some((status, reply)) or None if the executor
    /// died or did not answer in time.
    fn send(&mut self, op: u16, body: &[u8]) -> Option<(u32, Vec<u8>)> {
        let size = (size_of::<p::Msg>() + body.len()).next_multiple_of(16);
        if size > p::MAX_MSG as usize {
            return Some((u32::MAX, Vec::new()));
        }
        let ring = p::RING_BYTES as u64;
        let tail = unsafe { &*(self.at(p::OFF_RING_CTRL + 128) as *const AtomicU64) };
        // all messages are synchronous, so the ring is empty here
        while self.head - tail.load(Ordering::Acquire) > 0 {
            std::hint::spin_loop();
        }
        let mut off = self.head % ring;
        if off + size as u64 > ring {
            let rest = ring - off;
            if rest >= size_of::<p::Msg>() as u64 {
                let pad = p::Msg { size: rest as u32, opcode: 0, flags: p::F_PAD, seq: 0, reply_slot: 0, reserved: 0 };
                unsafe { ptr::write_unaligned(self.at(p::OFF_RING_DATA + off as usize) as *mut p::Msg, pad) };
            }
            self.head += rest;
            off = 0;
        }
        self.seq += 1;
        let m = p::Msg { size: size as u32, opcode: op, flags: p::F_SYNC, seq: self.seq, reply_slot: 0, reserved: 0 };
        unsafe {
            let dst = self.at(p::OFF_RING_DATA + off as usize);
            ptr::write_bytes(dst, 0, size);
            ptr::write_unaligned(dst as *mut p::Msg, m);
            ptr::copy_nonoverlapping(body.as_ptr(), dst.add(size_of::<p::Msg>()), body.len());
        }
        self.head += size as u64;
        unsafe { (*(self.at(p::OFF_RING_CTRL) as *const AtomicU64)).store(self.head, Ordering::SeqCst) };
        let _ = self.child.stdin.as_mut().unwrap().write_all(&[1]);
        let done = unsafe { &*(self.at(p::OFF_SLOTS) as *const AtomicU64) };
        let t0 = Instant::now();
        while done.load(Ordering::Acquire) < self.seq {
            if t0.elapsed() > TIMEOUT || !self.alive() {
                return None;
            }
            std::thread::sleep(Duration::from_micros(20));
        }
        let status = unsafe { ptr::read_volatile(self.at(p::OFF_SLOTS + 8) as *const u32) };
        let len = unsafe { ptr::read_volatile(self.at(p::OFF_SLOTS + 12) as *const u32) } as usize;
        let data = unsafe { std::slice::from_raw_parts(self.at(p::OFF_SLOTS + 64), len.min(p::REPLY_SLOT_DATA)) }.to_vec();
        Some((status, data))
    }

    fn compatible(&self, ty: u16) -> Vec<u64> {
        let types: Vec<u16> = match ty {
            t::TY_ANY => self.pool.keys().copied().collect(),
            t::TY_ALLOCATION => vec![t::TY_BUFFER, t::TY_TEXTURE, t::TY_HEAP],
            t::TY_ANYENCODER => vec![t::TY_BLITENCODER, t::TY_COMPUTEENCODER, t::TY_RENDERENCODER],
            t::TY_ANYEVENT => vec![t::TY_EVENT, t::TY_SHAREDEVENT],
            _ => vec![ty],
        };
        types.iter().flat_map(|ty| self.pool.get(ty).cloned().unwrap_or_default()).collect()
    }

    fn handle_in(&mut self, ty: u16) -> u64 {
        match self.rng.below(20) {
            0 => 0,
            1 => self.rng.next(),                                           // forged
            2 => p::handle_make(ty as u8, 1 + self.rng.below(3) as u32, self.rng.below(64) as u32), // stale/unknown
            _ => {
                let c = self.compatible(ty);
                if c.is_empty() { 0 } else { c[self.rng.below(c.len() as u64) as usize] }
            }
        }
    }

    fn handle_out(&mut self, ty: u16) -> u64 {
        if self.rng.chance(5) {
            return self.handle_in(ty); // collision: must be refused
        }
        let i = self.next_index.entry(ty).or_insert(0);
        *i += 1;
        p::handle_make(ty as u8, 1, *i)
    }

    /// Fill a struct (params or nested) with random values, then its descriptor fields.
    fn fill(&mut self, buf: &mut [u8], descs: &[t::Desc], extra: &mut Vec<u8>, created: &mut Vec<u64>, depth: u32) {
        for w in (0..buf.len()).step_by(4) {
            let n = (buf.len() - w).min(4);
            let v = self.rng.value(n);
            wr(buf, w, v, n);
        }
        for d in descs {
            let off = d.offset as usize;
            match d.kind {
                t::K_HANDLE_IN | t::K_HANDLE_IN_OPT => {
                    let h = self.handle_in(d.arg);
                    wr(buf, off, h, 8);
                }
                t::K_HANDLE_OUT => {
                    let h = self.handle_out(d.arg);
                    created.push(h);
                    wr(buf, off, h, 8);
                }
                t::K_PTR_IN | t::K_PTR_INOUT | t::K_PTR_OUT => {
                    let st = &t::STRUCTS[d.arg as usize];
                    let v = match self.rng.below(12) {
                        0 => 0,
                        1 => self.rng.next(),
                        2 => REF_INLINE | (self.rng.below(1 << 20)),
                        _ if depth < 3 => {
                            let mut sub = vec![0u8; st.size as usize];
                            self.fill(&mut sub, st.desc, extra, created, depth + 1);
                            REF_INLINE | add(extra, &sub)
                        }
                        _ => 0,
                    };
                    wr(buf, off, v, 8);
                }
                t::K_BYTES_IN | t::K_BYTES_OUT | t::K_STRING_IN => {
                    let len = if d.len_offset < t::LEN_TEXTURE_REGION && d.kind != t::K_STRING_IN {
                        let cap = if self.rng.chance(5) { 1 << 22 } else { 4096 };
                        let l = self.rng.below(cap);
                        wr(buf, d.len_offset as usize, l, d.len_width as usize);
                        l as usize
                    } else {
                        self.rng.below(65536) as usize
                    };
                    let v = match self.rng.below(10) {
                        0 => 0,
                        1 => self.rng.next(),
                        2 => REF_ARENA | self.rng.below(ARENA as u64),
                        _ => {
                            let mut bytes: Vec<u8> = (0..len.min(1 << 20)).map(|_| self.rng.next() as u8).collect();
                            if d.kind == t::K_STRING_IN && self.rng.chance(90) {
                                bytes.truncate(self.rng.below(64) as usize);
                                for b in bytes.iter_mut() {
                                    *b = b'a' + *b % 26;
                                }
                                bytes.push(0);
                            }
                            REF_INLINE | add(extra, &bytes)
                        }
                    };
                    wr(buf, off, v, 8);
                }
                t::K_HANDLE_ARRAY_IN | t::K_STRUCT_ARRAY_IN => {
                    let cap = if self.rng.chance(5) { 100000 } else { 6 };
                    let count = self.rng.below(cap);
                    wr(buf, d.len_offset as usize, count, d.len_width as usize);
                    let mut arr = Vec::new();
                    for _ in 0..count.min(8) {
                        if d.kind == t::K_HANDLE_ARRAY_IN {
                            let h = self.handle_in(d.arg);
                            arr.extend_from_slice(&h.to_le_bytes());
                        } else {
                            let st = &t::STRUCTS[d.arg as usize];
                            let mut sub = vec![0u8; st.size as usize];
                            self.fill(&mut sub, st.desc, extra, created, depth + 1);
                            arr.extend_from_slice(&sub);
                        }
                    }
                    let v = if self.rng.chance(90) { REF_INLINE | add(extra, &arr) } else { self.rng.next() };
                    wr(buf, off, v, 8);
                }
                t::K_ARENA_MEMORY => {
                    let v = match self.rng.below(4) {
                        0 => 0,
                        1 => self.rng.next(),
                        _ => REF_ARENA | (self.rng.below(ARENA as u64 / p::PAGE as u64) * p::PAGE as u64),
                    };
                    wr(buf, off, v, 8);
                }
                t::K_MUST_BE_ZERO => {
                    let v = if self.rng.chance(90) { 0 } else { self.rng.next() };
                    wr(buf, off, v, 4);
                }
                _ => {}
            }
        }
    }

    /// Records for encodeCommands: [u32 len][u32 0][command][inline data], 8-aligned;
    /// references are relative to the start of the extra bytes.
    fn command_list(&mut self, table: &[t::Cmd], extra: &mut Vec<u8>) {
        let mut created = Vec::new();
        for _ in 0..1 + self.rng.below(16) {
            let ty = if self.rng.chance(95) { 1 + self.rng.below(table.len() as u64 - 1) } else { self.rng.below(1000) };
            let size = table.get(ty as usize).map_or(32, |c| c.size as usize).max(16);
            let start = extra.len().next_multiple_of(8);
            extra.resize(start + 8 + size, 0);
            let mut cmd = vec![0u8; size];
            let descs = table.get(ty as usize).map_or(&[][..], |c| c.desc);
            self.fill(&mut cmd, descs, extra, &mut created, 0);
            wr(&mut cmd, 0, ty, 2);
            wr(&mut cmd, t::CMD_NEXT_OFFSET, 0, 8);
            extra[start + 8..start + 8 + size].copy_from_slice(&cmd);
            extra.resize(extra.len().next_multiple_of(8), 0);
            let len = (extra.len() - start) as u32;
            let len = if self.rng.chance(3) { self.rng.next() as u32 } else { len };
            extra[start..start + 4].copy_from_slice(&len.to_le_bytes());
        }
    }

    /// One random call; returns false if the executor crashed or hung.
    fn step(&mut self) -> bool {
        // Now and then the arena goes and comes back (a client releasing an idle
        // arena): buffers built on it must keep their memory, references to it must
        // fail while it is gone. Also an unregister of an arena that does not exist.
        if self.rng.chance(1) {
            let u = p::ArenaUnregister { arena: if self.rng.chance(80) { 0 } else { self.rng.below(300) as u32 }, reserved: 0 };
            let ub = unsafe { std::slice::from_raw_parts(&u as *const _ as *const u8, size_of::<p::ArenaUnregister>()) }.to_vec();
            if self.send(p::op::ARENA_UNREGISTER, &ub).is_none() {
                return false;
            }
            if self.rng.chance(70) {
                let ar = p::ArenaRegister { arena: 0, blob: 1, size: ARENA as u64 };
                let ab = unsafe { std::slice::from_raw_parts(&ar as *const _ as *const u8, size_of::<p::ArenaRegister>()) }.to_vec();
                if self.send(p::op::ARENA_REGISTER, &ab).is_none() {
                    return false;
                }
            }
            return true;
        }
        // retain/release (0, 1) are frequent in real traffic; everything else by table
        let index = if self.rng.chance(10) { self.rng.below(2) as usize } else { self.rng.below(t::CALL_TABLE.len() as u64) as usize };
        let call = &t::CALL_TABLE[index];
        if call.flags & (t::CF_FORBIDDEN | t::CF_LOCAL) != 0 && self.rng.chance(95) {
            return true;
        }
        let name = call.name;
        // creating windows needs an AppKit loop; waits only stall the fuzzer
        if name.contains("CreateMetalView") || name.contains("waitUntil") || name.contains("nextDrawable") {
            return true;
        }
        let mut params = vec![0u8; call.params_size as usize];
        let mut extra = Vec::new();
        let mut created = Vec::new();
        if name.ends_with("encodeCommands") {
            let (enc, table): (u16, &[t::Cmd]) = if name.contains("Render") {
                (t::TY_RENDERENCODER, &t::RENDER_CMDS)
            } else if name.contains("Compute") {
                (t::TY_COMPUTEENCODER, &t::COMPUTE_CMDS)
            } else {
                (t::TY_BLITENCODER, &t::BLIT_CMDS)
            };
            let e = self.handle_in(enc);
            wr(&mut params, 0, e, 8);
            wr(&mut params, 8, 1, 8);
            self.command_list(table, &mut extra);
        } else if call.flags & (t::CF_SPECIAL | t::CF_HOST_IMPL) != 0 {
            for w in (0..params.len()).step_by(8) {
                let v = if self.rng.chance(50) { self.handle_in(t::TY_ANY) } else { self.rng.value(8) };
                let n = (params.len() - w).min(8);
                wr(&mut params, w, v, n);
            }
            let n = self.rng.below(256) as usize;
            extra.extend((0..n).map(|_| self.rng.next() as u8));
        } else {
            self.fill(&mut params, call.desc, &mut extra, &mut created, 0);
        }
        let mut body = params.clone();
        body.extend_from_slice(&extra);
        self.log.push(format!("{name} params {:02x?} extra {} bytes", &params[..params.len().min(64)], extra.len()));
        if self.log.len() > 20 {
            self.log.remove(0);
        }
        let Some((status, reply)) = self.send(vfm_gpu_executor::v1::OP_BASE + index as u16, &body) else { return false };
        // the host appends a mask of the new handles it really created
        if status == 0 && !created.is_empty() && reply.len() >= 8 {
            let mask = rd(&reply, reply.len() - 8, 8);
            for (i, h) in created.iter().enumerate() {
                if i < 64 && mask >> i & 1 == 1 {
                    self.pool.entry(p::handle_type(*h) as u16).or_default().push(*h);
                }
            }
        }
        if index == 1 && status == 0 && self.rng.chance(50) {
            // released: forget it sometimes (keeping it exercises stale handles)
            let h = rd(&params, 0, 8);
            for v in self.pool.values_mut() {
                v.retain(|x| *x != h);
            }
        }
        true
    }
}

enum Outcome {
    Pass,
    /// a deliberate termination: Metal's "failed assertion" or another abort
    Abort(String),
    /// a memory fault or other signal: the cases that matter for security
    Fault(String),
    Hang,
}

/// One executor process, `iterations` messages from `seed`.
fn session(dylib: &str, iterations: u64, seed: u64, n: u64, last: &mut Vec<String>) -> Outcome {
    let prefix = format!("/vfmgfz-{}-{n}-", std::process::id());
    let ctrl_name = format!("{prefix}0");
    let ctrl = shm::map(&ctrl_name, p::CONTROL_BLOB_BYTES as usize, true).expect("control blob");
    unsafe { ptr::write_bytes(ctrl.ptr, 0, ctrl.len) };
    let _arena = shm::map(&format!("{prefix}1"), ARENA, true).expect("arena");
    let exe = std::env::current_exe().unwrap().with_file_name("vfm-gpu-executor");
    let log = std::env::temp_dir().join(format!("vfmgfz-{}-{n}.log", std::process::id()));
    let child = Command::new(&exe)
        .args([&ctrl_name, &prefix, "--dxmt", dylib])
        .stdin(Stdio::piped())
        .stderr(std::fs::File::create(&log).unwrap())
        .spawn()
        .expect("spawn vfm-gpu-executor");
    let mut f = Fuzz {
        ctrl,
        head: 0,
        seq: 0,
        child,
        rng: Rng(seed),
        pool: HashMap::new(),
        next_index: HashMap::new(),
        log: Vec::new(),
    };
    // session setup, as a real client does
    let hello = p::Hello { proto_major: p::PROTO_MAJOR, proto_minor: p::PROTO_MINOR, reserved: 0, client_features: 0 };
    let hb = unsafe { std::slice::from_raw_parts(&hello as *const _ as *const u8, size_of::<p::Hello>()) }.to_vec();
    assert_eq!(f.send(p::op::HELLO, &hb).map(|r| r.0), Some(0), "hello");
    assert_eq!(f.send(0x0005, t::DIGEST.as_bytes()).map(|r| r.0), Some(0), "v1 hello (digest)");
    let ar = p::ArenaRegister { arena: 0, blob: 1, size: ARENA as u64 };
    let ab = unsafe { std::slice::from_raw_parts(&ar as *const _ as *const u8, size_of::<p::ArenaRegister>()) }.to_vec();
    assert_eq!(f.send(p::op::ARENA_REGISTER, &ab).map(|r| r.0), Some(0), "arena");
    // a real device and array to start from
    let all = t::CALL_TABLE.iter().position(|c| c.name == "_MTLCopyAllDevices").unwrap();
    let array = p::handle_make(t::TY_ARRAY as u8, 1, 1);
    f.send(vfm_gpu_executor::v1::OP_BASE + all as u16, &array.to_le_bytes()).expect("copy devices");
    f.pool.entry(t::TY_ARRAY).or_default().push(array);
    let obj = t::CALL_TABLE.iter().position(|c| c.name == "_NSArray_object").unwrap();
    let device = p::handle_make(t::TY_DEVICE as u8, 1, 1);
    let mut q = vec![0u8; t::CALL_TABLE[obj].params_size as usize];
    wr(&mut q, 0, array, 8);
    wr(&mut q, 16, device, 8);
    f.send(vfm_gpu_executor::v1::OP_BASE + obj as u16, &q).expect("device");
    f.pool.entry(t::TY_DEVICE).or_default().push(device);
    f.next_index.insert(t::TY_ARRAY, 1);
    f.next_index.insert(t::TY_DEVICE, 1);

    let mut outcome = Outcome::Pass;
    for _ in 0..iterations {
        if !f.step() {
            std::thread::sleep(Duration::from_millis(200));
            outcome = match f.child.try_wait().ok().flatten() {
                None => Outcome::Hang,
                Some(st) => {
                    let text = std::fs::read_to_string(&log).unwrap_or_default();
                    // the last failure line, and the detail Metal prints after it
                    let lines: Vec<&str> = text
                        .lines()
                        .filter(|l| !l.starts_with("executor: rejected") && !l.contains("raised an Objective-C"))
                        .collect();
                    let reason = lines
                        .iter()
                        .rposition(|l| l.contains("assertion") || l.contains("fatal") || l.contains("error"))
                        .map(|i| {
                            let detail = lines.get(i + 1).map_or("", |l| l.trim());
                            format!("{} {}", lines[i].trim(), detail).trim().to_string()
                        })
                        .unwrap_or_default();
                    use std::os::unix::process::ExitStatusExt;
                    if st.signal() == Some(6) { Outcome::Abort(reason) } else { Outcome::Fault(format!("{st}: {reason}")) }
                }
            };
            break;
        }
    }
    *last = f.log.clone();
    if matches!(outcome, Outcome::Pass) {
        // a clean end: closing stdin makes the executor tear the context down
        // (releasing everything the session created), which must not crash either
        drop(f.child.stdin.take());
        let t0 = Instant::now();
        loop {
            match f.child.try_wait() {
                Ok(Some(st)) => {
                    use std::os::unix::process::ExitStatusExt;
                    if let Some(sig) = st.signal() {
                        let text = std::fs::read_to_string(&log).unwrap_or_default();
                        let why = text.lines().rev().find(|l| l.contains("assertion") || l.contains("fatal")).unwrap_or("");
                        outcome = Outcome::Fault(format!("signal {sig} at teardown: {why}"));
                    }
                    break;
                }
                Ok(None) if t0.elapsed() < Duration::from_secs(10) => std::thread::sleep(Duration::from_millis(20)),
                _ => {
                    outcome = Outcome::Hang; // teardown did not finish
                    break;
                }
            }
        }
    }
    let _ = f.child.kill();
    let _ = f.child.wait();
    shm::unlink(&ctrl_name);
    shm::unlink(&format!("{prefix}1"));
    let _ = std::fs::remove_file(&log);
    outcome
}

/// vfm-gpu-fuzz WINEMETAL_DYLIB [SESSIONS] [ITERATIONS] [SEED]: runs SESSIONS executor
/// processes (seeds SEED, SEED+1, ...), restarting after every death, and reports
/// deaths by kind. Exit status 1 if any memory fault or hang was seen.
fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 2 {
        eprintln!("usage: vfm-gpu-fuzz WINEMETAL_DYLIB [SESSIONS] [ITERATIONS] [SEED]");
        std::process::exit(2);
    }
    let sessions: u64 = args.get(2).map_or(10, |s| s.parse().expect("SESSIONS"));
    let iterations: u64 = args.get(3).map_or(20000, |s| s.parse().expect("ITERATIONS"));
    let seed: u64 = args.get(4).map_or_else(
        || std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as u64 | 1,
        |s| s.parse().expect("SEED"),
    );
    let t0 = Instant::now();
    let (mut pass, mut aborts, mut bad) = (0, HashMap::<String, u32>::new(), 0);
    for n in 0..sessions {
        let mut last = Vec::new();
        match session(&args[1], iterations, seed + n, n, &mut last) {
            Outcome::Pass => pass += 1,
            Outcome::Abort(r) => {
                if std::env::var_os("VFMG_FUZZ_VERBOSE").is_some() {
                    eprintln!("vfm-gpu-fuzz: seed {}: abort {r}; last messages:", seed + n);
                    for l in last.iter().rev().take(3).rev() {
                        eprintln!("    {l}");
                    }
                }
                *aborts.entry(r).or_default() += 1
            }
            o => {
                bad += 1;
                let what = match o { Outcome::Fault(s) => format!("FAULT {s}"), _ => "HANG".into() };
                eprintln!("vfm-gpu-fuzz: seed {}: {what}; last messages:", seed + n);
                for l in last.iter().rev().take(6).rev() {
                    eprintln!("    {l}");
                }
            }
        }
    }
    eprintln!("vfm-gpu-fuzz: {sessions} sessions x {iterations} iterations from seed {seed} in {:.0?}", t0.elapsed());
    eprintln!("  completed: {pass}, memory faults or hangs: {bad}, assertion/abort deaths: {}", aborts.values().sum::<u32>());
    let mut v: Vec<_> = aborts.into_iter().collect();
    v.sort_by(|a, b| b.1.cmp(&a.1));
    for (r, c) in v {
        eprintln!("  {c:4} x {}", if r.is_empty() { "(abort without message)" } else { &r });
    }
    std::process::exit(if bad > 0 { 1 } else { 0 });
}
