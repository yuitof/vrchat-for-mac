//! Standalone executor process (transport T1, development/tests).
//!
//!   vfm-gpu-executor CONTROL_SHM ARENA_SHM ARENA_BYTES
//!   vfm-gpu-executor CONTROL_SHM BLOB_PREFIX --dxmt WINEMETAL_DYLIB
//!
//! The second form serves protocol v1 (DXMT call forwarding); blob n is the
//! named object BLOB_PREFIX<n>, mapped when the client registers it.
//!
//! Maps the named shared-memory objects created by the client, then serves the
//! ring whenever a doorbell byte arrives on stdin. Exits when stdin closes
//! (client gone) after releasing every object of the context.
//!
//! SPDX-License-Identifier: MIT
use std::cell::RefCell;
use std::collections::HashMap;
use std::io::Read;

use std::sync::Arc;

use vfm_gpu_executor::{Blobs, Context, Keep, Region, shm};
use vfm_gpu_proto as p;

struct NamedBlobs(Vec<Region>);
impl Blobs for NamedBlobs {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.0.get(blob as usize).copied()
    }
}

/// Blobs mapped by name on first use (protocol v1 mode). An unregistered arena's
/// mapping goes when the last reference does (buffers built on it hold one), as
/// the provider does with destroyed blobs: a use after that faults here, in tests.
struct PrefixBlobs {
    prefix: String,
    ctrl: Region,
    mapped: RefCell<HashMap<u32, Arc<shm::Mapping>>>,
}
impl Blobs for PrefixBlobs {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.resolve_kept(blob).map(|(r, _)| r)
    }
    fn resolve_kept(&self, blob: u32) -> Option<(Region, Option<Keep>)> {
        if blob == 0 {
            return Some((self.ctrl, None));
        }
        if let Some(m) = self.mapped.borrow().get(&blob) {
            return Some((m.0, Some(m.clone() as Keep)));
        }
        let m = Arc::new(shm::Mapping(shm::map_existing(&format!("{}{}", self.prefix, blob))?));
        self.mapped.borrow_mut().insert(blob, m.clone());
        Some((m.0, Some(m as Keep)))
    }
    fn unregistered(&self, blob: u32) {
        self.mapped.borrow_mut().remove(&blob);
    }
}

#[repr(C)]
struct PollFd {
    fd: i32,
    events: i16,
    revents: i16,
}

unsafe extern "C" {
    fn poll(fds: *mut PollFd, n: u32, timeout_ms: i32) -> i32;
    fn objc_autoreleasePoolPush() -> *mut std::ffi::c_void;
    fn objc_autoreleasePoolPop(pool: *mut std::ffi::c_void);
}

fn serve<B: Blobs>(mut ctx: Context<B>) {
    let mut stdin = std::io::stdin().lock();
    let mut buf = [0u8; 64];
    // Messages published before host_idle was set got no doorbell: process them now.
    let pool = unsafe { objc_autoreleasePoolPush() };
    ctx.process();
    unsafe { objc_autoreleasePoolPop(pool) };
    loop {
        // Doorbell bytes on stdin; a 1 ms timeout also picks up deferred replies and
        // event notifications (this test executor has no waker).
        let mut pfd = PollFd { fd: 0, events: 1, revents: 0 }; // POLLIN
        let ready = unsafe { poll(&mut pfd, 1, 1) };
        if ready > 0 {
            match stdin.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
        }
        // Objects the executor keeps are retained in its tables; everything
        // autoreleased while processing a batch is drained here.
        let pool = unsafe { objc_autoreleasePoolPush() };
        ctx.process();
        unsafe { objc_autoreleasePoolPop(pool) };
    }
    eprintln!("vfm-gpu-executor: client gone; processed {} messages, rejected {}", ctx.processed, ctx.rejected);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() == 5 && args[3] == "--dxmt" {
        let ctrl = shm::map_existing(&args[1]).expect("map control blob");
        let blobs = PrefixBlobs { prefix: args[2].clone(), ctrl, mapped: RefCell::new(HashMap::new()) };
        let mut ctx = Context::new(ctrl, blobs).expect("Metal device");
        let dxmt = vfm_gpu_executor::v1::Dxmt::load(&args[4]).expect("load DXMT winemetal.dylib");
        ctx.enable_v1(dxmt, None);
        serve(ctx);
        return;
    }
    if args.len() != 4 {
        eprintln!("usage: vfm-gpu-executor CONTROL_SHM ARENA_SHM ARENA_BYTES");
        std::process::exit(2);
    }
    let arena_len: usize = args[3].parse().expect("ARENA_BYTES");
    let ctrl = shm::map(&args[1], p::CONTROL_BLOB_BYTES as usize, false).expect("map control blob");
    let arena = shm::map(&args[2], arena_len, false).expect("map arena");
    let ctx = Context::new(ctrl, NamedBlobs(vec![ctrl, arena])).expect("Metal device");
    serve(ctx);
}
