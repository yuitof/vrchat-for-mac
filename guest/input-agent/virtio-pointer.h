// SPDX-License-Identifier: MIT
#ifndef VFM_VIRTIO_POINTER_H
#define VFM_VIRTIO_POINTER_H
#include <stdint.h>

#define VFM_VIRTIO_INPUT_FEATURE (UINT64_C(1) << 57)
#define VFM_VIRTIO_INPUT_DEVICE "/dev/vfm-window-input"
#define VFM_VIRTIO_INPUT_SESSION 9

// Private Unix datagram from the executor to the VMM, all little-endian:
// [u32 session][u32 sequence][u8 type][u8 down][u16 a][u32 b].
// On evdev, MSC_SERIAL is the session and MSC_TIMESTAMP is the sequence.
// MSC_SCAN preserves the X keysym or button plus down (bit 16) and button
// marker (bit 24). MSC_RAW preserves normalized ABS_X/ABS_Y as two u16s.
#define VFM_VIRTIO_INPUT_REPORT_SIZE 16

#endif
