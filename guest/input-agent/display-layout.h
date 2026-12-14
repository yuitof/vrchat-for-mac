/* SPDX-License-Identifier: MIT */
#ifndef VFM_DISPLAY_LAYOUT_H
#define VFM_DISPLAY_LAYOUT_H

#include <stdbool.h>
#include <stdint.h>

/* Input request 7 has an eight-byte header with the output count in byte 1.
 * Each following eight-byte record is a little-endian u32 ID, u16 width and
 * u16 height. Outputs are packed left to right in that order. */
enum { VFM_INPUT_LAYOUT = 7, VFM_MAX_DISPLAYS = 8, VFM_MAX_DESKTOP_EDGE = 16384 };
#define VFM_LAYOUT_FEATURE (UINT64_C(1) << 60)

/* The DXMT guest_desktop reply has a tagged variant for a monitor rectangle.
 * The original untagged width/height reply still supports a single output. */
#define VFM_DISPLAY_RECT (UINT64_C(1) << 63)

struct vfm_display {
    uint32_t id;
    uint16_t x, width, height;
};

bool vfm_vnc_layout(const struct vfm_display *displays, unsigned count, uint16_t width, uint16_t height);

#endif
