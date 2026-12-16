/* SPDX-License-Identifier: MIT */
#ifndef VFM_X11_CLIPBOARD_H
#define VFM_X11_CLIPBOARD_H

#include <X11/Xlib.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef bool (*VfmClipboardReply)(int connection, uint16_t id, const uint8_t *text, size_t length);

void vfm_clipboard_init(Display *display, int xfixes_event, VfmClipboardReply reply);
bool vfm_clipboard_available(void);
bool vfm_clipboard_set(const uint8_t *text, size_t length);
void vfm_clipboard_begin(uint16_t id);
void vfm_clipboard_cancel(void);
int vfm_clipboard_poll_timeout(void);
bool vfm_clipboard_expire(int connection);
bool vfm_clipboard_event(int connection, XEvent *event);

#endif
