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
    VFMG_STATUS_BAD_MEMORY = 3,      /* mem_ref out of bounds / unregistered arena */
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

typedef uint64_t vfmg_handle;   /* 0 = null; see VFMG_HANDLE_* */
#define VFMG_HANDLE_TYPE(h) ((uint8_t)((h) >> 56))
#define VFMG_HANDLE_GEN(h) ((uint32_t)(((h) >> 32) & 0xffffffu))
#define VFMG_HANDLE_INDEX(h) ((uint32_t)(h))
#define VFMG_HANDLE_MAKE(type, gen, index) \
    (((uint64_t)(uint8_t)(type) << 56) | ((uint64_t)((gen) & 0xffffffu) << 32) | (uint32_t)(index))

enum vfmg_type {               /* handle types */
    VFMG_T_NONE = 0,
    VFMG_T_QUEUE = 1,
    VFMG_T_BUFFER = 2,
    VFMG_T_TEXTURE = 3,
    VFMG_T_LIBRARY = 4,
    VFMG_T_FUNCTION = 5,
    VFMG_T_RENDER_PIPELINE = 6,
    VFMG_T_SHARED_EVENT = 7,
    VFMG_T_COMMAND_BUFFER = 8,
    VFMG_T_RENDER_ENCODER = 9,
    VFMG_T_COUNT_ = 10,
};

struct vfmg_mem_ref {          /* 24 bytes: shared arena memory */
    uint32_t arena;
    uint32_t reserved;
    uint64_t offset;
    uint64_t length;
};

enum vfmg_op {
    VFMG_OP_HELLO = 0x0001,
    VFMG_OP_ARENA_REGISTER = 0x0002,
    VFMG_OP_ARENA_UNREGISTER = 0x0003,
    VFMG_OP_NOP = 0x0004,
    VFMG_OP_RETAIN = 0x0010,
    VFMG_OP_RELEASE = 0x0011,
    VFMG_OP_NEW_COMMAND_QUEUE = 0x0100,
    VFMG_OP_NEW_BUFFER = 0x0101,
    VFMG_OP_NEW_TEXTURE = 0x0102,
    VFMG_OP_NEW_LIBRARY = 0x0103,
    VFMG_OP_NEW_FUNCTION = 0x0104,
    VFMG_OP_NEW_RENDER_PIPELINE = 0x0105,
    VFMG_OP_NEW_SHARED_EVENT = 0x0106,
    VFMG_OP_COMMAND_BUFFER = 0x0200,
    VFMG_OP_RENDER_ENCODER = 0x0201,
    VFMG_OP_RENDER_ENCODE = 0x0202,
    VFMG_OP_END_ENCODING = 0x0203,
    VFMG_OP_ENCODE_SIGNAL_EVENT = 0x0204,
    VFMG_OP_COMMIT = 0x0205,
    VFMG_OP_WAIT_EVENT = 0x0206,
    VFMG_OP_TEXTURE_READ = 0x0300,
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

struct vfmg_handle_op { vfmg_handle handle; };            /* RETAIN, RELEASE, END_ENCODING, COMMIT */

struct vfmg_new_command_queue { vfmg_handle handle; uint64_t max_command_buffers; };

enum vfmg_storage { VFMG_STORAGE_SHARED = 0, VFMG_STORAGE_PRIVATE = 2 };

struct vfmg_new_buffer {       /* SYNC; reply: uint64_t gpu_address */
    vfmg_handle handle;
    uint64_t length;
    uint32_t storage;          /* enum vfmg_storage */
    uint32_t reserved;
    struct vfmg_mem_ref memory; /* SHARED: arena range of `length` bytes, offset VFMG_PAGE aligned */
};

enum vfmg_pixel_format {       /* subset (values equal MTLPixelFormat) */
    VFMG_PIXEL_RGBA8_UNORM = 70,
    VFMG_PIXEL_BGRA8_UNORM = 80,
    VFMG_PIXEL_RGBA16_FLOAT = 115,
    VFMG_PIXEL_RGBA32_FLOAT = 125,
    VFMG_PIXEL_DEPTH32_FLOAT = 252,
};
enum vfmg_texture_usage { VFMG_USAGE_SHADER_READ = 1, VFMG_USAGE_SHADER_WRITE = 2, VFMG_USAGE_RENDER_TARGET = 4 };

struct vfmg_new_texture {      /* SYNC; reply: uint64_t gpu_resource_id */
    vfmg_handle handle;
    uint32_t pixel_format;     /* enum vfmg_pixel_format */
    uint32_t width;
    uint32_t height;
    uint32_t usage;            /* enum vfmg_texture_usage bits */
    uint32_t storage;          /* enum vfmg_storage */
    uint32_t reserved;
};

struct vfmg_new_library {      /* SYNC; reply: status + optional UTF-8 error text */
    vfmg_handle handle;
    uint32_t kind;             /* 0 = metallib bytes, 1 = MSL source (development only) */
    uint32_t reserved;
    struct vfmg_mem_ref code;
};

#define VFMG_MAX_NAME 256u
struct vfmg_new_function {     /* async; name bytes follow (name_len, no NUL), padded */
    vfmg_handle handle;
    vfmg_handle library;
    uint32_t name_len;
    uint32_t reserved;
};

struct vfmg_new_render_pipeline { /* SYNC; reply: status + optional error text */
    vfmg_handle handle;
    vfmg_handle vertex_function;
    vfmg_handle fragment_function;
    uint32_t color_formats[8]; /* 0 = unused */
    uint32_t depth_format;     /* 0 = none */
    uint32_t sample_count;     /* 1 */
};

struct vfmg_new_shared_event { vfmg_handle handle; uint32_t mirror_slot; uint32_t reserved; };

struct vfmg_command_buffer { vfmg_handle handle; vfmg_handle queue; };

enum vfmg_load_action { VFMG_LOAD_DONT_CARE = 0, VFMG_LOAD_LOAD = 1, VFMG_LOAD_CLEAR = 2 };
enum vfmg_store_action { VFMG_STORE_DONT_CARE = 0, VFMG_STORE_STORE = 1 };

struct vfmg_color_attachment {
    vfmg_handle texture;       /* 0 = unused */
    uint32_t load_action;
    uint32_t store_action;
    double clear[4];
};
struct vfmg_render_encoder {
    vfmg_handle handle;
    vfmg_handle command_buffer;
    struct vfmg_color_attachment color[8];
};

struct vfmg_render_encode {    /* records (struct vfmg_rec ...) follow, record_bytes total */
    vfmg_handle encoder;
    uint32_t record_count;
    uint32_t record_bytes;
};

struct vfmg_encode_signal_event { vfmg_handle command_buffer; vfmg_handle event; uint64_t value; };

struct vfmg_wait_event {       /* SYNC */
    vfmg_handle event;
    uint64_t value;
    uint64_t timeout_ns;
};

struct vfmg_texture_read {     /* SYNC */
    vfmg_handle texture;
    uint32_t x, y, width, height;
    uint32_t bytes_per_row;
    uint32_t reserved;
    struct vfmg_mem_ref destination;
};

/* ---- render records (RENDER_ENCODE body) ----------------------------------- */

struct vfmg_rec { uint16_t type; uint16_t size; uint32_t reserved; }; /* size % 8 == 0 */

enum vfmg_rec_type {
    VFMG_REC_SET_PIPELINE = 1,
    VFMG_REC_SET_VERTEX_BUFFER = 2,
    VFMG_REC_SET_VERTEX_BYTES = 3,
    VFMG_REC_SET_VIEWPORT = 4,
    VFMG_REC_DRAW = 5,
};

struct vfmg_rec_set_pipeline { struct vfmg_rec rec; vfmg_handle pipeline; };
struct vfmg_rec_set_vertex_buffer {
    struct vfmg_rec rec;
    vfmg_handle buffer;
    uint64_t offset;
    uint32_t index;            /* <= 30 */
    uint32_t reserved;
};
#define VFMG_MAX_INLINE_BYTES 4096u
struct vfmg_rec_set_vertex_bytes { /* `length` bytes follow, padded to 8 */
    struct vfmg_rec rec;
    uint32_t index;
    uint32_t length;           /* <= VFMG_MAX_INLINE_BYTES */
};
struct vfmg_rec_set_viewport { struct vfmg_rec rec; double origin_x, origin_y, width, height, znear, zfar; };
enum vfmg_primitive { VFMG_PRIM_POINT = 0, VFMG_PRIM_LINE = 1, VFMG_PRIM_LINE_STRIP = 2, VFMG_PRIM_TRIANGLE = 3, VFMG_PRIM_TRIANGLE_STRIP = 4 };
struct vfmg_rec_draw {
    struct vfmg_rec rec;
    uint32_t primitive;        /* enum vfmg_primitive */
    uint32_t instance_count;
    uint64_t vertex_start;
    uint64_t vertex_count;
    uint32_t base_instance;
    uint32_t reserved;
};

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
VFMG_STATIC_ASSERT(sizeof(struct vfmg_mem_ref) == 24, "vfmg_mem_ref");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_new_buffer) == 48, "vfmg_new_buffer");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_new_texture) == 32, "vfmg_new_texture");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_new_library) == 40, "vfmg_new_library");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_new_render_pipeline) == 64, "vfmg_new_render_pipeline");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_color_attachment) == 48, "vfmg_color_attachment");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_render_encoder) == 16 + 8 * 48, "vfmg_render_encoder");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_texture_read) == 56, "vfmg_texture_read");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_rec_draw) == 40, "vfmg_rec_draw");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_rec_set_viewport) == 56, "vfmg_rec_set_viewport");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_caps) == 192, "vfmg_caps");
VFMG_STATIC_ASSERT(sizeof(struct vfmg_vgpu_cmd) == 24, "vfmg_vgpu_cmd");
VFMG_STATIC_ASSERT(VFMG_OFF_CAPS + sizeof(struct vfmg_caps) <= VFMG_CONTROL_BLOB_BYTES, "control blob too small");

#ifdef __cplusplus
}
#endif
#endif /* VFM_GPU_PROTO_H */
