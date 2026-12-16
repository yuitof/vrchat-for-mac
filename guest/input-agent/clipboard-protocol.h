/* SPDX-License-Identifier: MIT */
#ifndef VFM_INPUT_CLIPBOARD_H
#define VFM_INPUT_CLIPBOARD_H

#include <stdint.h>

/* Request 8 uses the usual eight-byte little-endian input header. Byte 1 is
 * the operation. Bytes 2–3 contain a nonzero ID for Copy/Cut only. Bytes 4–7
 * contain the length of the UTF-8 payload for Paste only. */
enum { VFM_INPUT_CLIPBOARD = 8, VFM_CLIPBOARD_LIMIT = 64 * 1024, VFM_CLIPBOARD_TIMEOUT_MS = 1000 };
enum {
    VFM_CLIPBOARD_PASTE = 1, VFM_CLIPBOARD_COPY, VFM_CLIPBOARD_CUT, VFM_CLIPBOARD_SELECT_ALL,
    VFM_CLIPBOARD_UNDO, VFM_CLIPBOARD_REDO, VFM_CLIPBOARD_RELEASE_INPUT,
};
#define VFM_CLIPBOARD_FEATURE (UINT64_C(1) << 59)
/* Asynchronous response: tag, 16-bit request ID at bit 32, 32-bit byte
 * length, then UTF-8. A zero length means there is no text to transfer. */
#define VFM_CLIPBOARD_REPLY (UINT64_C(1) << 58)
#define VFM_CLIPBOARD_REPLY_MASK (VFM_CLIPBOARD_REPLY | UINT64_C(0xffffffffffff))

#endif
