// Compile the libslirp NAT module (src/net_slirp.c) and link libslirp.
// libslirp comes from Homebrew in development builds (`brew install libslirp`).
// SPDX-License-Identifier: MIT
use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=src/net_slirp.c");
    let prefix = env::var("LIBSLIRP_PREFIX").unwrap_or_else(|_| {
        let out = Command::new("brew").args(["--prefix", "libslirp"]).output().expect("brew --prefix libslirp");
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    });
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let obj = out_dir.join("net_slirp.o");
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
    println!("cargo:rerun-if-changed=src/app.m");
    let app = out_dir.join("app.o");
    let ok = Command::new("clang")
        .args(["-c", "-O2", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "src/app.m", "-o"])
        .arg(&app)
        .status()
        .expect("clang");
    assert!(ok.success(), "compiling app.m failed");
    let _ = std::fs::remove_file(&lib);
    assert!(Command::new("ar").arg("rcs").arg(&lib).arg(&obj).arg(&app).status().unwrap().success());
    println!("cargo:rustc-link-lib=framework=AppKit");
    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=vfmnet");
    println!("cargo:rustc-link-search=native={prefix}/lib");
    println!("cargo:rustc-link-lib=dylib=slirp");
    println!("cargo:rustc-env=VFM_LIBSLIRP_LIB={prefix}/lib");
}
