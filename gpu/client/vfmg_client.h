/* vfm-gpu protocol v1 client interface. SPDX-License-Identifier: MIT */
#ifndef VFMG_CLIENT_H
#define VFMG_CLIENT_H
#include <stddef.h>
#include <stdint.h>

#define VFMG_OP_V1_HELLO 0x0005   /* body: 64-byte hex digest of the DXMT interface */
#define VFMG_OP_AUTORELEASE_DRAIN 0x0006 /* body: handles a drained guest pool held */
#define VFMG_OP_ARENA_RECLAIM 0x0007     /* SYNC, body 8 zero bytes; reply: freed arena ranges */
#define VFMG_OP_V1_BASE 0x1000    /* + unix call index */

/* How the client reaches the host: shared control blob, arena blobs, doorbell, waits. */
struct vfmg_transport {
    uint8_t *ctrl;                                          /* control blob (blob 0), mapped */
    void *(*add_blob)(uint32_t blob, uint64_t size);         /* create + map an arena blob */
    /* Optional: unmap and destroy a blob made by add_blob (after ARENA_UNREGISTER). */
    void (*remove_blob)(uint32_t blob, void *base, uint64_t size);
    void (*kick)(void);                                     /* doorbell */
    void (*wait_reply)(uint32_t slot, uint64_t seq);         /* until slot done_seq >= seq */
    void (*wait_space)(uint64_t tail);                      /* until ring tail >= tail */
    /* Optional (guest): wait until event mirror slot >= value or timeout; 0 if reached. */
    int (*wait_event)(uint32_t slot, uint64_t value, int timeout_ms);
    /* Optional (guest): set a Win32 event (Wine's NtSetEvent). */
    void (*set_event)(void *nt_event);
};

int vfmg_init(struct vfmg_transport *t);
int32_t vfmg_unix_call(unsigned code, void *params);
int vfmg_send(uint16_t op, uint16_t flags, const void *a, size_t alen, const void *b, size_t blen);
int vfmg_send_ex(uint16_t op, uint16_t flags, const void *a, size_t alen, const void *b, size_t blen,
                 const uint8_t **reply, uint32_t *reply_len);
void vfmg_arena_stats(uint32_t *n, uint64_t *mapped, uint64_t *free_bytes, uint64_t *buffers);
void vfmg_arena_released(uint64_t *n, uint64_t *bytes);
#endif
