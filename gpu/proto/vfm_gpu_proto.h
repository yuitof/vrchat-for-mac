/* vfm-gpu wire protocol: canonical layout (docs/gpu-remoting-poc.md).
 *
 * Shared between the guest client (C) and the host executor (Rust mirror in
 * gpu/proto/src/lib.rs, checked by the L1 layout test). All integers are
 * little-endian; all structs are naturally aligned with explicit reserved
 * fields (which must be zero) and no implicit padding.
 *
 * SPDX-License-Identifier: MIT
 */
#ifndef VFM_GPU_PROTO_H
#define VFM_GPU_PROTO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
#define VFMG_STATIC_ASSERT static_assert
extern "C" {
#else
#define VFMG_STATIC_ASSERT _Static_assert
#endif

/* ---- constants ---------------------------------------------------------- */

#define VFMG_MAGIC 0x474d4656u /* "VFMG" little-endian */
#define VFMG_PROTO_MAJOR 0u
#define VFMG_PROTO_MINOR 1u
#define VFMG_CAPSET_ID 29u /* provisional private virtio-gpu capset */

#define VFMG_PAGE 16384u                 /* host page size (Apple silicon) */
#define VFMG_CONTROL_BLOB_BYTES (4u << 20)
#define VFMG_RING_BYTES (1u << 20)       /* power of two */
#define VFMG_REPLY_SLOTS 32u
#define VFMG_REPLY_SLOT_DATA 16384u
#define VFMG_EVENT_SLOTS 4096u
#define VFMG_MSG_ALIGN 16u
#define VFMG_MAX_MSG (VFMG_RING_BYTES / 2)
#define VFMG_MAX_ARENAS 256u

/* control blob layout (offsets from the start of blob 0) */
#define VFMG_OFF_HEADER 0u
#define VFMG_OFF_RING_CTRL VFMG_PAGE
#define VFMG_OFF_RING_DATA (2u * VFMG_PAGE)
#define VFMG_OFF_SLOTS (VFMG_OFF_RING_DATA + VFMG_RING_BYTES)
#define VFMG_OFF_EVENTS (VFMG_OFF_SLOTS + VFMG_REPLY_SLOTS * sizeof(struct vfmg_reply_slot))
#define VFMG_OFF_ERROR (VFMG_OFF_EVENTS + VFMG_EVENT_SLOTS * sizeof(uint64_t))
#define VFMG_OFF_CAPS (VFMG_OFF_ERROR + VFMG_PAGE)

/* ---- control blob structures -------------------------------------------- */

struct vfmg_header {           /* at VFMG_OFF_HEADER, written by the client before HELLO */
    uint32_t magic;            /* VFMG_MAGIC */
    uint16_t proto_major;
    uint16_t proto_minor;
    uint32_t ring_bytes;
    uint32_t slot_count;
    uint32_t slot_data_bytes;
    uint32_t event_slots;
    uint64_t client_features;
    uint64_t reserved[4];
};

struct vfmg_ring_ctrl {        /* at VFMG_OFF_RING_CTRL; each counter on its own cache line */
    uint64_t head;             /* client: bytes produced (monotonic) */
    uint8_t pad0[120];
    uint64_t tail;             /* host: bytes consumed (monotonic) */
    uint32_t host_idle;        /* host: 1 = sleeping, client must ring the doorbell */
    uint32_t reserved0;
    uint8_t pad1[112];
};

struct vfmg_reply_slot {
    uint64_t done_seq;         /* host: seq of the completed request (release) */
    uint32_t status;           /* enum vfmg_status */
    uint32_t out_len;          /* bytes valid in data */
    uint32_t waiting;          /* client: 1 = blocked, host must notify */
    uint32_t reserved[11];
    uint8_t data[VFMG_REPLY_SLOT_DATA];
};

struct vfmg_error_record {     /* at VFMG_OFF_ERROR, host-written, sticky */
    uint32_t sticky_status;    /* first error (0 = none) */
    uint32_t context_lost;     /* 1 once the context is LOST */
    uint64_t failing_seq;
    uint16_t failing_opcode;
    uint16_t reserved0;
    uint32_t error_count;
    uint64_t reserved[5];
};

/* ---- messages ------------------------------------------------------------ */

enum vfmg_status {
    VFMG_STATUS_OK = 0,
    VFMG_STATUS_BAD_MESSAGE = 1,     /* malformed header or body */
    VFMG_STATUS_BAD_HANDLE = 2,      /* wrong type, stale generation, not live */
    VFMG_STATUS_BAD_MEMORY = 3,      /* arena range out of bounds / unregistered arena */
    VFMG_STATUS_BAD_VALUE = 4,       /* enum or limit violation */
    VFMG_STATUS_UNSUPPORTED = 5,     /* unknown opcode or feature */
    VFMG_STATUS_OUT_OF_MEMORY = 6,   /* quota or allocation failure */
    VFMG_STATUS_METAL_ERROR = 7,     /* Metal returned an error (text in reply) */
    VFMG_STATUS_TIMEOUT = 8,
    VFMG_STATUS_DEVICE_LOST = 9,     /* context is LOST */
};

enum vfmg_msg_flags {
    VFMG_F_SYNC = 1u << 0,      /* reply expected in reply_slot */
    VFMG_F_PAD = 1u << 1,       /* filler up to the ring end; skip to offset 0. Fewer than
                                   sizeof(struct vfmg_msg) bytes before the end hold no
                                   message at all: both sides skip them implicitly. */
};
#define VFMG_F_KNOWN (VFMG_F_SYNC | VFMG_F_PAD)

struct vfmg_msg {               /* 24 bytes; body follows */
    uint32_t size;              /* total incl. header, multiple of 16 */
    uint16_t opcode;            /* enum vfmg_op */
    uint16_t flags;             /* enum vfmg_msg_flags */
    uint64_t seq;               /* strictly increasing per context */
    uint32_t reply_slot;        /* valid with VFMG_F_SYNC */
    uint32_t reserved;          /* 0 */
};

typedef uint64_t vfmg_handle;   /* 0 = null; types: VFMG_TY_* in vfm_gpu_v1_tables.h */
#define VFMG_HANDLE_TYPE(h) ((uint8_t)((h) >> 56))
#define VFMG_HANDLE_GEN(h) ((uint32_t)(((h) >> 32) & 0xffffffu))
#define VFMG_HANDLE_INDEX(h) ((uint32_t)(h))
#define VFMG_HANDLE_MAKE(type, gen, index) \
    (((uint64_t)(uint8_t)(type) << 56) | ((uint64_t)((gen) & 0xffffffu) << 32) | (uint32_t)(index))

enum vfmg_op {
    VFMG_OP_HELLO = 0x0001,
    VFMG_OP_ARENA_REGISTER = 0x0002,
    VFMG_OP_ARENA_UNREGISTER = 0x0003,
    VFMG_OP_NOP = 0x0004,
    /* 0x0005-0x0007 and 0x1000 + a call's index: protocol v1 (gpu/client/vfmg_client.h) */
};

/* ---- message bodies (follow struct vfmg_msg) ------------------------------ */

struct vfmg_hello {            /* SYNC; reply: struct vfmg_hello_reply */
    uint16_t proto_major;
    uint16_t proto_minor;
    uint32_t reserved;
    uint64_t client_features;
};
struct vfmg_hello_reply {
    uint16_t proto_major;
    uint16_t proto_minor;
    uint32_t caps_offset;      /* VFMG_OFF_CAPS */
    uint64_t features;
};

struct vfmg_arena_register {   /* async */
    uint32_t arena;            /* client-chosen id < VFMG_MAX_ARENAS */
    uint32_t blob;             /* transport blob id */
    uint64_t size;             /* multiple of VFMG_PAGE */
};
struct vfmg_arena_unregister { uint32_t arena; uint32_t reserved; };

/* ---- host capability block (at VFMG_OFF_CAPS) ------------------------------ */

struct vfmg_caps {
    uint32_t magic;            /* VFMG_MAGIC */
    uint32_t size;             /* sizeof(struct vfmg_caps) */
    uint32_t macos_major, macos_minor, macos_patch;
    uint32_t unified_memory;
    uint64_t gpu_families;     /* bit n: see VFMG_FAMILY_* */
    uint64_t registry_id;
    uint64_t max_buffer_length;
    uint64_t recommended_working_set;
    uint32_t argument_buffers_tier;
    uint32_t reserved0;
    char device_name[64];      /* NUL-terminated UTF-8 */
    uint64_t reserved[8];
};
enum vfmg_family_bit {
    VFMG_FAMILY_APPLE7 = 0, VFMG_FAMILY_APPLE8 = 1, VFMG_FAMILY_APPLE9 = 2, VFMG_FAMILY_APPLE10 = 3,
    VFMG_FAMILY_MAC2 = 8, VFMG_FAMILY_METAL3 = 16, VFMG_FAMILY_METAL4 = 17,
};

/* ---- virtio-gpu transport (T2): EXECBUFFER commands -------------------------- */

/* Rings of the virtio-gpu context (VIRTGPU_CONTEXT_PARAM_NUM_RINGS = 2). */
#define VFMG_VGPU_RING_KICK 0u   /* doorbells, no fence needed */
#define VFMG_VGPU_RING_WAIT 1u   /* waits; the fence signals when the condition holds */

enum vfmg_vgpu_cmd_type {
    VFMG_VGPU_KICK = 1,         /* the ring has new messages */
    VFMG_VGPU_WAIT_REPLY = 2,   /* fence when reply slot `index` has done_seq >= value */
    VFMG_VGPU_WAIT_EVENT = 3,   /* fence when event mirror slot `index` >= value */
    VFMG_VGPU_WAIT_SPACE = 4,   /* fence when ring tail >= value (backpressure) */
};

struct vfmg_vgpu_cmd {          /* 24 bytes, one per EXECBUFFER */
    uint32_t type;              /* enum vfmg_vgpu_cmd_type */
    uint32_t index;
    uint64_t value;
    uint64_t reserved;          /* 0 */
};

/* ---- layout assertions (mirrored in Rust) ---------------------------------- */

VFMG_STATIC_ASSERT(sizeof(struct vfmg_header) == 64, "vfmg_header");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_ring_ctrl) == 256, "vfmg_ring_ctrl");
VFMG_STATIC_ASSERT(offsetof(struct vfmg_ring_ctrl, tail) == 128, "ring tail");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_reply_slot) == 64 + VFMG_REPLY_SLOT_DATA, "vfmg_reply_slot");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_error_record) == 64, "vfmg_error_record");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_msg) == 24, "vfmg_msg");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_caps) == 192, "vfmg_caps");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_vgpu_cmd) == 24, "vfmg_vgpu_cmd");
VFMG_STATIC_ASSERT(VFMG_OFF_CAPS + sizeof(struct vfmg_caps) <= VFMG_CONTROL_BLOB_BYTES, "control blob too small");

#ifdef __cplusplus
}
#endif
#endif /* VFM_GPU_PROTO_H */
