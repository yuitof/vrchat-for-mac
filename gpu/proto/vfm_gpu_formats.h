/* Byte counts the protocol must know to copy exactly what Metal reads.
 * Mirrored in gpu/proto/src/formats.rs (tests/formats.rs checks both agree).
 * SPDX-License-Identifier: MIT */
#ifndef VFM_GPU_FORMATS_H
#define VFM_GPU_FORMATS_H
#include <stdint.h>

/* MTLPixelFormat (== WMTPixelFormat) -> block width/height and bytes per block.
 * Formats D3D11 never produces (PVRTC, ETC, ASTC) are unknown: 0. */
static inline int vfmg_format_block(uint32_t f, uint32_t *bw, uint32_t *bh, uint32_t *bytes) {
    *bw = *bh = 1;
    switch (f) {
    case 1: case 10: case 11: case 12: case 13: case 14: case 253: *bytes = 1; return 1;
    case 20: case 22: case 23: case 24: case 25: case 30: case 31: case 32: case 33: case 34:
    case 40: case 41: case 42: case 43: case 250: *bytes = 2; return 1;
    case 53: case 54: case 55: case 60: case 62: case 63: case 64: case 65: case 70: case 71: case 72: case 73:
    case 74: case 80: case 81: case 90: case 91: case 92: case 93: case 94: case 252: case 255: case 262:
    case 554: case 555: *bytes = 4; return 1;
    case 103: case 104: case 105: case 110: case 112: case 113: case 114: case 115: case 260: case 261:
    case 552: case 553: *bytes = 8; return 1;
    case 123: case 124: case 125: *bytes = 16; return 1;
    case 240: case 241: *bw = 2; *bytes = 4; return 1;                              /* 4:2:2 */
    case 130: case 131: case 140: case 141: *bw = *bh = 4; *bytes = 8; return 1;     /* BC1, BC4 */
    case 132: case 133: case 134: case 135: case 142: case 143: case 150: case 151: case 152: case 153:
        *bw = *bh = 4; *bytes = 16; return 1;                                         /* BC2/3/5/6H/7 */
    default: *bytes = 0; return 0;
    }
}

/* Bytes Metal reads/writes for replaceRegion/getBytes of a w x h x d region:
 * (d-1) images, then (rows-1) full rows and the last row's blocks. 0 if invalid. */
static inline uint64_t vfmg_region_bytes(uint32_t fmt, uint64_t w, uint64_t h, uint64_t d, uint64_t bpr, uint64_t bpi) {
    uint32_t bw, bh, bb;
    if (!vfmg_format_block(fmt, &bw, &bh, &bb) || !w || !h || !d || w > 65536 || h > 65536 || d > 65536) return 0;
    uint64_t row = (w + bw - 1) / bw * bb, rows = (h + bh - 1) / bh;
    if (bpr < row || (d > 1 && bpi < bpr * rows)) return 0;
    return (d - 1) * bpi + (rows - 1) * bpr + row;
}

/* MTLDataType (== WMTDataType) -> bytes of a function constant value; 0 if unsupported. */
static inline uint32_t vfmg_data_type_size(uint32_t t) {
    static const uint8_t size[57] = {
        0, 0, 0,                         /* none, struct, array */
        4, 8, 16, 16,                    /* float .. float4 */
        16, 32, 32, 24, 48, 48, 32, 64, 64, /* float2x2 .. float4x4 */
        2, 4, 8, 8,                      /* half .. half4 */
        8, 16, 16, 12, 24, 24, 16, 32, 32, /* half2x2 .. half4x4 */
        4, 8, 16, 16, 4, 8, 16, 16,      /* int, uint */
        2, 4, 8, 8, 2, 4, 8, 8,          /* short, ushort */
        1, 2, 4, 4, 1, 2, 4, 4,          /* char, uchar */
        1, 2, 4, 4,                      /* bool .. bool4 */
    };
    return t < 57 ? size[t] : 0;
}
#endif
