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
