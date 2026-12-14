// SPDX-License-Identifier: MIT
#include "../../../guest/input-agent/display-layout.h"
#include <math.h>
#include <string.h>

NSSize vfm_display_pixels(NSScreen *screen) {
    NSRect frame = screen.frame;
    NSEdgeInsets insets = screen.safeAreaInsets;
    frame.size.width -= insets.left + insets.right;
    frame.size.height -= insets.top + insets.bottom;
    return [screen convertRectToBacking:frame].size;
}

size_t vfm_display_layout(uint32_t selected, uint8_t *message, size_t capacity, uint64_t *destination) {
    @autoreleasepool {
        NSArray<NSScreen *> *screens = NSScreen.screens;
        size_t length = 8 + 8 * screens.count;
        if (destination) *destination = 0;
        if (!screens.count || screens.count > VFM_MAX_DISPLAYS || length > capacity) return 0;
        // AppKit puts the primary screen first. Use a row in backing pixels so
        // mixed display scales cannot create overlapping guest outputs.
        memset(message, 0, length);
        message[0] = VFM_INPUT_LAYOUT;
        message[1] = (uint8_t)screens.count;
        unsigned x = 0;
        for (NSUInteger i = 0; i < screens.count; i++) {
            NSScreen *screen = screens[i];
            NSSize size = vfm_display_pixels(screen);
            long width = lround(size.width), height = lround(size.height);
            if (width < 1 || height < 1 || width + x > VFM_MAX_DESKTOP_EDGE || height > VFM_MAX_DESKTOP_EDGE)
                return 0;
            uint32_t id = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
            uint8_t *record = message + 8 + i * 8;
            for (unsigned j = 0; j < 4; j++) record[j] = (uint8_t)(id >> (8 * j));
            record[4] = (uint8_t)width;
            record[5] = (uint8_t)(width >> 8);
            record[6] = (uint8_t)height;
            record[7] = (uint8_t)(height >> 8);
            if (destination && id == selected)
                *destination = VFM_DISPLAY_RECT | x | ((uint64_t)width << 32) | ((uint64_t)height << 48);
            x += (unsigned)width;
        }
        return destination && !*destination ? 0 : length;
    }
}
