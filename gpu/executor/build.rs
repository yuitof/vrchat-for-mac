// Compile the Objective-C shims (Metal; host windows and input) and link the frameworks.
// SPDX-License-Identifier: MIT
use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=../../guest/input-agent/display-layout.h");
    println!("cargo:rerun-if-changed=../../guest/input-agent/clipboard-protocol.h");
    println!("cargo:rerun-if-changed=../../guest/input-agent/virtio-pointer.h");
    println!("cargo:rerun-if-changed=../../app/GameSidebar.h");
    println!("cargo:rerun-if-changed=src/corner-blur.h");
    // An executor can register with Launch Services before starting its AppKit loop.
    println!("cargo:rerun-if-changed=Info.plist");
    let info = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("Info.plist");
    println!("cargo:rustc-link-arg-bin=vfm-gpu-executor=-Wl,-sectcreate,__TEXT,__info_plist");
    println!("cargo:rustc-link-arg-bin=vfm-gpu-executor=-Xlinker");
    println!("cargo:rustc-link-arg-bin=vfm-gpu-executor={}", info.display());
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let lib = out.join("libvfmxshim.a");
    let mut objs = Vec::new();
    for src in ["src/metal_shim.m", "src/window.m", "src/display-layout.m", "src/corner-blur.m"] {
        println!("cargo:rerun-if-changed={src}");
        let obj = out.join(PathBuf::from(src).with_extension("o").file_name().unwrap());
        let ok = Command::new("clang")
            .args(["-c", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", src, "-o"])
            .arg(&obj)
            .status()
            .expect("clang");
        assert!(ok.success(), "compiling {src} failed");
        objs.push(obj);
    }
    let _ = std::fs::remove_file(&lib);
    assert!(Command::new("ar").arg("rcs").arg(&lib).args(&objs).status().unwrap().success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=vfmxshim");
    for f in ["Metal", "QuartzCore", "AppKit", "Foundation", "CoreFoundation", "CoreGraphics"] {
        println!("cargo:rustc-link-lib=framework={f}");
    }
}
