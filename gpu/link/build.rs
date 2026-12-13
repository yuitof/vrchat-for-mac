// SPDX-License-Identifier: MIT
use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    let src = "src/link.c";
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let obj = out.join("link.o");
    let lib = out.join("libvfm_gpu_link.a");
    println!("cargo:rerun-if-changed={src}");
    let status = Command::new("clang")
        .args(["-c", "-O2", "-Wall", "-Wextra", "-Werror", src, "-o"])
        .arg(&obj)
        .status()
        .expect("clang");
    assert!(status.success(), "compiling {src} failed");
    let status = Command::new("ar")
        .arg("rcs")
        .arg(&lib)
        .arg(&obj)
        .status()
        .expect("ar");
    assert!(status.success(), "archiving {src} failed");
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=vfm_gpu_link");
}
