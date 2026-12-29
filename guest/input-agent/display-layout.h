/* SPDX-License-Identifier: MIT */
#ifndef VFM_DISPLAY_LAYOUT_H
#define VFM_DISPLAY_LAYOUT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Input request 7 has an eight-byte header with the output count in byte 1.
 * Each following eight-byte record is a little-endian u32 ID, u16 width and
 * u16 height. Outputs are packed left to right in that order. */
enum { VFM_INPUT_LAYOUT = 7, VFM_MAX_DISPLAYS = 8, VFM_MAX_DESKTOP_EDGE = 16384 };
enum { VFM_LAYOUT_BYTES = 8 + 8 * VFM_MAX_DISPLAYS };
#define VFM_LAYOUT_FEATURE (UINT64_C(1) << 60)

/* Tags the DXMT guest_desktop reply as a monitor rectangle. DXMT's patches also
 * accept an untagged width and height, which the executor no longer sends. */
#define VFM_DISPLAY_RECT (UINT64_C(1) << 63)

struct vfm_display {
    uint32_t id;
    uint16_t x, width, height;
};

bool vfm_vnc_layout(const struct vfm_display *displays, unsigned count, uint16_t width, uint16_t height);

#ifdef __APPLE__
size_t vfm_display_layout(uint32_t selected, uint8_t *message, size_t capacity, uint64_t *destination);
#ifdef __OBJC__
#import <AppKit/AppKit.h>
NSSize vfm_display_pixels(NSScreen *screen);
#endif
#endif

#endif
