//! The C header (vfm_gpu_formats.h) and the Rust mirror must agree. SPDX-License-Identifier: MIT
use std::process::Command;
use vfm_gpu_proto::formats::*;

#[test]
fn c_and_rust_agree() {
    let dir = std::env::temp_dir().join(format!("vfmg-formats-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let src = dir.join("f.c");
    std::fs::write(&src, format!(r#"#include "{}/vfm_gpu_formats.h"
#include <stdio.h>
int main(void) {{
  for (unsigned f = 0; f < 600; f++) {{ uint32_t bw, bh, b; int k = vfmg_format_block(f, &bw, &bh, &b);
    printf("%u %d %u %u %u %llu\n", f, k, k ? bw : 0, k ? bh : 0, b,
           (unsigned long long)vfmg_region_bytes(f, 37, 19, 3, 4096, 4096 * 20)); }}
  for (unsigned t = 0; t < 60; t++) printf("t %u %u\n", t, vfmg_data_type_size(t));
  return 0; }}"#, env!("CARGO_MANIFEST_DIR"))).unwrap();
    let exe = dir.join("f");
    assert!(Command::new("cc").arg("-o").arg(&exe).arg(&src).status().unwrap().success());
    let out = String::from_utf8(Command::new(&exe).output().unwrap().stdout).unwrap();
    let mut expect = String::new();
    for f in 0..600u32 {
        let b = format_block(f);
        let (bw, bh, bb) = b.unwrap_or((0, 0, 0));
        let r = region_bytes(f, 37, 19, 3, 4096, 4096 * 20).unwrap_or(0);
        expect += &format!("{f} {} {bw} {bh} {bb} {r}\n", b.is_some() as i32);
    }
    for t in 0..60u32 {
        expect += &format!("t {t} {}\n", data_type_size(t));
    }
    assert_eq!(out, expect);
    let _ = std::fs::remove_dir_all(&dir);
}
