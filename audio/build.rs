// Links WebRTC's echo canceller, built by scripts/build-webrtc-apm.sh (ADR-0046).
// SPDX-License-Identifier: MIT

use std::path::Path;
use std::process::Command;

fn main() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
    println!("cargo:rerun-if-changed=src/aec3.cc");
    println!("cargo:rerun-if-changed=../scripts/build-webrtc-apm.sh");
    println!("cargo:rerun-if-changed=../deps/sources.lock");
    // Incremental: Meson rebuilds nothing when the pinned sources are unchanged.
    let status = Command::new(root.join("scripts/build-webrtc-apm.sh"))
        .status()
        .expect("run scripts/build-webrtc-apm.sh");
    assert!(status.success(), "scripts/build-webrtc-apm.sh failed");
    let lib = root.join("build/webrtc-apm");
    println!("cargo:rustc-link-search=native={}", lib.display());
    println!("cargo:rustc-link-lib=static=vfm_aec3");
    println!("cargo:rustc-link-lib=dylib=c++");
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
}
