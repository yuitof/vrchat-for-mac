//! Standalone executor process (transport T1, development/tests).
//!
//!   vfm-gpu-executor CONTROL_SHM ARENA_SHM ARENA_BYTES
//!
//! Maps the named shared-memory objects created by the client, then serves the
//! ring whenever a doorbell byte arrives on stdin. Exits when stdin closes
//! (client gone) after releasing every object of the context.
//!
//! SPDX-License-Identifier: MIT
use std::io::Read;

use vfm_gpu_executor::{Blobs, Context, Region, shm};
use vfm_gpu_proto as p;

struct NamedBlobs(Vec<Region>);
impl Blobs for NamedBlobs {
    fn resolve(&self, blob: u32) -> Option<Region> {
        self.0.get(blob as usize).copied()
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 4 {
        eprintln!("usage: vfm-gpu-executor CONTROL_SHM ARENA_SHM ARENA_BYTES");
        std::process::exit(2);
    }
    let arena_len: usize = args[3].parse().expect("ARENA_BYTES");
    let ctrl = shm::map(&args[1], p::CONTROL_BLOB_BYTES as usize, false).expect("map control blob");
    let arena = shm::map(&args[2], arena_len, false).expect("map arena");
    let mut ctx = Context::new(ctrl, NamedBlobs(vec![ctrl, arena])).expect("Metal device");
    let mut stdin = std::io::stdin().lock();
    let mut buf = [0u8; 64];
    loop {
        match stdin.read(&mut buf) {
            Ok(0) | Err(_) => break, // client closed the doorbell
            Ok(_) => {
                ctx.process();
            }
        }
    }
    eprintln!("vfm-gpu-executor: client gone; processed {} messages, rejected {}", ctx.processed, ctx.rejected);
}
