// Compile the Objective-C Metal shim and link Metal/Foundation.
// SPDX-License-Identifier: MIT
use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=src/metal_shim.m");
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let obj = out.join("metal_shim.o");
    let lib = out.join("libvfmxshim.a");
    let ok = Command::new("clang")
        .args(["-c", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "src/metal_shim.m", "-o"])
        .arg(&obj)
        .status()
        .expect("clang");
    assert!(ok.success(), "compiling metal_shim.m failed");
    let _ = std::fs::remove_file(&lib);
    assert!(Command::new("ar").arg("rcs").arg(&lib).arg(&obj).status().unwrap().success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=vfmxshim");
    println!("cargo:rustc-link-lib=framework=Metal");
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
}
