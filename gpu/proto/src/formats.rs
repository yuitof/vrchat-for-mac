//! Byte counts the protocol must know to copy exactly what Metal reads.
//! Mirror of vfm_gpu_formats.h (tests/formats.rs checks both agree).
//! SPDX-License-Identifier: MIT

/// MTLPixelFormat -> (block width, block height, bytes per block); None if unknown.
pub fn format_block(f: u32) -> Option<(u64, u64, u64)> {
    Some(match f {
        1 | 10 | 11 | 12 | 13 | 14 | 253 => (1, 1, 1),
        20 | 22 | 23 | 24 | 25 | 30 | 31 | 32 | 33 | 34 | 40 | 41 | 42 | 43 | 250 => (1, 1, 2),
        53 | 54 | 55 | 60 | 62 | 63 | 64 | 65 | 70 | 71 | 72 | 73 | 74 | 80 | 81 | 90 | 91 | 92 | 93 | 94 | 252 | 255
        | 262 | 554 | 555 => (1, 1, 4),
        103 | 104 | 105 | 110 | 112 | 113 | 114 | 115 | 260 | 261 | 552 | 553 => (1, 1, 8),
        123 | 124 | 125 => (1, 1, 16),
        240 | 241 => (2, 1, 4),
        130 | 131 | 140 | 141 => (4, 4, 8),
        132 | 133 | 134 | 135 | 142 | 143 | 150 | 151 | 152 | 153 => (4, 4, 16),
        _ => return None,
    })
}

/// Bytes Metal reads/writes for replaceRegion/getBytes; None if invalid.
pub fn region_bytes(fmt: u32, w: u64, h: u64, d: u64, bpr: u64, bpi: u64) -> Option<u64> {
    let (bw, bh, bb) = format_block(fmt)?;
    if w == 0 || h == 0 || d == 0 || w > 65536 || h > 65536 || d > 65536 {
        return None;
    }
    let (row, rows) = (w.div_ceil(bw) * bb, h.div_ceil(bh));
    if bpr < row || (d > 1 && bpi < bpr.checked_mul(rows)?) {
        return None;
    }
    (d - 1).checked_mul(bpi)?.checked_add((rows - 1).checked_mul(bpr)?)?.checked_add(row)
}

/// MTLDataType -> bytes of a function constant value; 0 if unsupported.
pub fn data_type_size(t: u32) -> u32 {
    const SIZE: [u8; 57] = [
        0, 0, 0, 4, 8, 16, 16, 16, 32, 32, 24, 48, 48, 32, 64, 64, 2, 4, 8, 8, 8, 16, 16, 12, 24, 24, 16, 32, 32, 4, 8,
        16, 16, 4, 8, 16, 16, 2, 4, 8, 8, 2, 4, 8, 8, 1, 2, 4, 4, 1, 2, 4, 4, 1, 2, 4, 4,
    ];
    SIZE.get(t as usize).copied().unwrap_or(0) as u32
}

/// `struct WMTTextureInfo` fields the executor checks (offsets from
/// winemetal_layout.json; the bit-fields pinned by tests/formats.rs).
pub mod texture_info {
    pub const PIXEL_FORMAT: usize = 0;
    pub const WIDTH: usize = 4;
    pub const HEIGHT: usize = 8;
    pub const DEPTH: usize = 12;
    pub const ARRAY_LENGTH: usize = 16;
    /// u32 holding the bit-fields: type (bits 0-7), mipmap_level_count (8-15),
    /// sample_count (16-23), usage (24-31)
    pub const BITS: usize = 20;
}

/// Metal's texture descriptor rules (it aborts the process on a violation: F2).
pub fn texture_info_ok(info: &[u8]) -> bool {
    use texture_info::*;
    let u32_at = |o: usize| info.get(o..o + 4).map(|b| u32::from_le_bytes(b.try_into().unwrap()));
    let (Some(fmt), Some(w), Some(h), Some(d), Some(a), Some(bits)) =
        (u32_at(PIXEL_FORMAT), u32_at(WIDTH), u32_at(HEIGHT), u32_at(DEPTH), u32_at(ARRAY_LENGTH), u32_at(BITS))
    else {
        return false;
    };
    let (ty, mips, samples, usage) = (bits & 0xff, (bits >> 8) & 0xff, (bits >> 16) & 0xff, bits >> 24);
    if fmt & 0xfff == 0 || w == 0 || h == 0 || d == 0 || a == 0 || mips == 0 {
        return false;
    }
    if usage & !(1 | 2 | 4 | 16 | 32) != 0 || ![1, 2, 4, 8].contains(&samples) {
        return false;
    }
    let ms = ty == 4 || ty == 8;
    if (!ms && samples != 1) || (ms && mips != 1) {
        return false;
    }
    const MAX2D: u32 = 16384;
    let ok = match ty {
        0 => w <= MAX2D && h == 1 && d == 1 && a == 1 && mips == 1, // 1D
        1 => w <= MAX2D && h == 1 && d == 1 && a <= 2048 && mips == 1, // 1D array
        2 | 4 => w <= MAX2D && h <= MAX2D && d == 1 && a == 1,       // 2D, 2D MS
        3 | 8 => w <= MAX2D && h <= MAX2D && d == 1 && a <= 2048,    // 2D array, 2D MS array
        5 => w == h && w <= MAX2D && d == 1 && a == 1,               // cube
        6 => w == h && w <= MAX2D && d == 1 && a <= 2048,            // cube array
        7 => w <= 2048 && h <= 2048 && d <= 2048 && a == 1,          // 3D
        9 => w <= 1 << 28 && h == 1 && d == 1 && a == 1 && mips == 1, // texture buffer
        _ => false,
    };
    let largest = w.max(h).max(if ty == 7 { d } else { 1 });
    ok && mips <= 32 - largest.leading_zeros()
}

/// `struct WMTFXSpatialScalerInfo` / `WMTFXTemporalScalerInfo`: offset of the four
/// u32 sizes (input width, input height, output width, output height) and, for the
/// temporal one, of the two f32 content scales (min, max).
pub mod fx_scaler_info {
    pub const SPATIAL_SIZES: usize = 8;
    pub const TEMPORAL_SIZES: usize = 16;
    pub const TEMPORAL_SCALES: usize = 32;
}

/// MetalFX's descriptor rules (it aborts while creating its textures: F2).
pub fn fx_scaler_info_ok(info: &[u8], temporal: bool) -> bool {
    use fx_scaler_info::*;
    let at = |o: usize| info.get(o..o + 4).map(|b| u32::from_le_bytes(b.try_into().unwrap()));
    let base = if temporal { TEMPORAL_SIZES } else { SPATIAL_SIZES };
    let (Some(iw), Some(ih), Some(ow), Some(oh)) = (at(base), at(base + 4), at(base + 8), at(base + 12)) else {
        return false;
    };
    // pixel formats lead the struct: color, output (and depth, motion when temporal)
    let formats = if temporal { 4 } else { 2 };
    if (0..formats).any(|i| at(i * 4).is_none_or(|f| f & 0xfff == 0)) {
        return false;
    }
    let dim = |v: u32| (1..=16384).contains(&v);
    if !(dim(iw) && dim(ih) && dim(ow) && dim(oh) && iw <= ow && ih <= oh) {
        return false;
    }
    if temporal {
        let (Some(lo), Some(hi)) = (at(TEMPORAL_SCALES), at(TEMPORAL_SCALES + 4)) else {
            return false;
        };
        let (lo, hi) = (f32::from_bits(lo), f32::from_bits(hi));
        if !(lo.is_finite() && hi.is_finite() && 0.0 < lo && lo <= hi && hi <= 16.0) {
            return false;
        }
    }
    true
}

/// `struct WMTDepthStencilInfo`: the two `WMTStencilInfo` faces (offsets pinned by
/// tests/formats.rs). Each face: `enabled` (u8), then three u8 stencil operations
/// and the u8 compare function, read by DXMT only when `enabled`.
pub mod depth_stencil_info {
    pub const FACES: [usize; 2] = [2, 9];
    pub const OPS: core::ops::Range<usize> = 1..5;
}

/// Zero the fields DXMT ignores, before validation: DXMT's D3D11 front end leaves a
/// disabled stencil face uninitialised (`d3d11_state_object.cpp`), so its enums
/// hold stack garbage that would otherwise be refused.
pub fn normalize(name: &str, s: &mut [u8]) {
    if name == "WMTDepthStencilInfo" {
        use depth_stencil_info::*;
        for f in FACES {
            if s.get(f) == Some(&0) {
                if let Some(ops) = s.get_mut(f + OPS.start..f + OPS.end) {
                    ops.fill(0);
                }
            }
        }
    }
}
