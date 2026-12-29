// Compile the libslirp NAT module (src/net_slirp.c) and link libslirp.
// libslirp comes from Homebrew in development builds (`brew install libslirp`).
// SPDX-License-Identifier: MIT
use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=src/net_slirp.c");
    // NSScreen can register this process with Launch Services during VM startup.
    println!("cargo:rerun-if-changed=Info.plist");
    let info = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("Info.plist");
    println!("cargo:rustc-link-arg-bin=vfm-vmm=-Wl,-sectcreate,__TEXT,__info_plist");
    println!("cargo:rustc-link-arg-bin=vfm-vmm=-Xlinker");
    println!("cargo:rustc-link-arg-bin=vfm-vmm={}", info.display());
    let prefix = env::var("LIBSLIRP_PREFIX").unwrap_or_else(|_| {
        let out = Command::new("brew").args(["--prefix", "libslirp"]).output().expect("brew --prefix libslirp");
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    });
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let obj = out_dir.join("net_slirp.o");
    let display_obj = out_dir.join("display-layout.o");
    let lib = out_dir.join("libvfmnet.a");
    let ok = Command::new("clang")
        .args(["-c", "-O2", "-Wall", "-Wextra", "-Werror", "-fPIC"])
        .arg(format!("-I{prefix}/include/slirp"))
        .arg("src/net_slirp.c")
        .arg("-o")
        .arg(&obj)
        .status()
        .expect("clang");
    assert!(ok.success(), "compiling net_slirp.c failed");
    let display_src = "../gpu/executor/src/display-layout.m";
    println!("cargo:rerun-if-changed={display_src}");
    println!("cargo:rerun-if-changed=../guest/input-agent/display-layout.h");
    let ok = Command::new("clang")
        .args(["-c", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", display_src, "-o"])
        .arg(&display_obj)
        .status()
        .expect("clang");
    assert!(ok.success(), "compiling the desktop layout collector failed");
    let camera_obj = out_dir.join("camera_capture.o");
    println!("cargo:rerun-if-changed=src/camera_capture.m");
    let ok = Command::new("clang")
        .args(["-c", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "src/camera_capture.m", "-o"])
        .arg(&camera_obj)
        .status()
        .expect("clang");
    assert!(ok.success(), "compiling the camera capture failed");
    let _ = std::fs::remove_file(&lib);
    assert!(Command::new("ar").arg("rcs").arg(&lib).arg(&obj).arg(&display_obj).arg(&camera_obj).status().unwrap().success());
    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=vfmnet");
    println!("cargo:rustc-link-lib=framework=AppKit");
    println!("cargo:rustc-link-lib=framework=Foundation");
    for framework in ["AVFoundation", "CoreMedia", "CoreVideo", "VideoToolbox"] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
    println!("cargo:rustc-link-search=native={prefix}/lib");
    println!("cargo:rustc-link-lib=dylib=slirp");
    println!("cargo:rustc-env=VFM_LIBSLIRP_LIB={prefix}/lib");
}
