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

/// The bit-field positions texture_info_ok() assumes match DXMT's header.
#[test]
fn texture_info_bitfields() {
    let dxmt = concat!(env!("CARGO_MANIFEST_DIR"), "/../../external/dxmt");
    if !std::path::Path::new(dxmt).join("src/winemetal/winemetal.h").exists() {
        eprintln!("external/dxmt not fetched: skipped");
        return;
    }
    let dir = std::env::temp_dir().join(format!("vfmg-texinfo-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let src = dir.join("t.c");
    std::fs::write(&src, r#"#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdbool.h>
#define WINEMETAL_API
#include "winemetal_thunks.h"
int main(void) {
  struct WMTTextureInfo t; memset(&t, 0, sizeof t);
  t.type = 0x12; t.mipmap_level_count = 0x34; t.sample_count = 0x56; t.usage = 0x78;
  uint32_t bits; memcpy(&bits, (char *)&t + 20, 4);
  printf("%zu %zu %zu\n", offsetof(struct WMTFXSpatialScalerInfo, input_width), offsetof(struct WMTFXTemporalScalerInfo, input_width),
         offsetof(struct WMTFXTemporalScalerInfo, input_content_min_scale));
  printf("%zu %zu %zu\n", offsetof(struct WMTFXSpatialScalerInfo, output_height) - offsetof(struct WMTFXSpatialScalerInfo, input_width),
         offsetof(struct WMTFXTemporalScalerInfo, output_height) - offsetof(struct WMTFXTemporalScalerInfo, input_width),
         offsetof(struct WMTFXTemporalScalerInfo, input_content_max_scale) - offsetof(struct WMTFXTemporalScalerInfo, input_content_min_scale));
  printf("%zu %zu %zu %zu %zu %zu\n", offsetof(struct WMTDepthStencilInfo, front_stencil), offsetof(struct WMTDepthStencilInfo, back_stencil),
         offsetof(struct WMTStencilInfo, depth_stencil_pass_op), offsetof(struct WMTStencilInfo, stencil_fail_op),
         offsetof(struct WMTStencilInfo, depth_fail_op), offsetof(struct WMTStencilInfo, stencil_compare_function));
  printf("%08x %zu %zu %zu %zu %zu\n", bits, offsetof(struct WMTTextureInfo, pixel_format), offsetof(struct WMTTextureInfo, width),
         offsetof(struct WMTTextureInfo, height), offsetof(struct WMTTextureInfo, depth), offsetof(struct WMTTextureInfo, array_length));
  return 0; }"#).unwrap();
    let exe = dir.join("t");
    let ok = Command::new("cc").args(["-std=c11", "-w", "-I"]).arg(format!("{dxmt}/src/winemetal"))
        .arg("-I").arg(format!("{dxmt}/src/airconv")).arg("-I").arg(format!("{dxmt}/include"))
        .arg("-o").arg(&exe).arg(&src).status().unwrap();
    assert!(ok.success());
    let out = String::from_utf8(Command::new(&exe).output().unwrap().stdout).unwrap();
    use vfm_gpu_proto::formats::{fx_scaler_info::*, texture_info::*};
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines[0], format!("{SPATIAL_SIZES} {TEMPORAL_SIZES} {TEMPORAL_SCALES}"));
    assert_eq!(lines[1], "12 12 4");
    use vfm_gpu_proto::formats::depth_stencil_info::*;
    let ops: Vec<String> = OPS.map(|o| o.to_string()).collect();
    assert_eq!(lines[2], format!("{} {} {}", FACES[0], FACES[1], ops.join(" ")));
    assert_eq!(lines[3], format!("78563412 {PIXEL_FORMAT} {WIDTH} {HEIGHT} {DEPTH} {ARRAY_LENGTH}"));
    let _ = std::fs::remove_dir_all(&dir);
}
