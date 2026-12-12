/* Protocol v1 special and host-implemented calls: hand-written marshalling,
 * mirrored by gpu/executor/src/v1/special.rs. Included by vfmg_client.c.
 *
 * Uses DXMT's own params structs (winemetal_thunks.h, airconv_thunks.h) so
 * the field layout cannot drift from the thunks that fill them.
 *
 * SPDX-License-Identifier: MIT
 */
#define WINEMETAL_API
#include "winemetal_thunks.h"
#include "airconv_thunks.h"

#define REFLECTION_SIZE 72              /* struct MTL_SHADER_REFLECTION */
#define ERROR_TEXT_MAX 8192
#define ENCODE_FLUSH (256u << 10)       /* split long command lists into messages of this size */

/* ---- per-thread bounce memory for large synchronous transfers -------------- */

static __thread uint8_t *bounce_base;
static __thread uint64_t bounce_ref0, bounce_cap, bounce_off;

static void bounce_begin(void) { bounce_off = 0; }

/* Arena memory valid until the next bounce_begin() on this thread. Growing
 * abandons the old region (it stays mapped, so earlier pointers of this call
 * remain valid); growth is geometric, so the abandoned total stays bounded. */
static void *bounce_alloc(uint64_t len, uint64_t *ref) {
    len = (len + 63) & ~(uint64_t)63;
    if (bounce_off + len > bounce_cap) {
        uint64_t cap = bounce_cap * 2;
        if (cap < (1u << 20)) cap = 1u << 20;
        while (cap < len) cap *= 2;
        uint64_t r;
        uint8_t *p = arena_alloc(cap, &r);
        if (!p) return NULL;
        bounce_base = p; bounce_ref0 = r; bounce_cap = cap; bounce_off = 0;
    }
    void *p = bounce_base + bounce_off;
    *ref = bounce_ref0 + bounce_off;
    bounce_off += len;
    return p;
}

/* Bytes to a reference: inline in `extra` when small, bounce memory otherwise
 * (then the call must be synchronous). */
static uint64_t put_bytes(struct buf *extra, const void *src, uint64_t len, int *must_sync) {
    if (len <= INLINE_MAX) return REF_INLINE | buf_add(extra, src, len);
    uint64_t ref;
    void *dst = bounce_alloc(len, &ref);
    if (!dst) return 0;
    memcpy(dst, src, len);
    *must_sync = 1;
    return ref;
}

static int send_sync(unsigned code, const void *params, size_t size, const struct buf *extra, const uint8_t **reply,
                     uint32_t *reply_len) {
    return vfmg_send_ex(VFMG_OP_V1_BASE + code, VFMG_F_SYNC, params, size, extra ? extra->p : NULL,
                        extra ? extra->len : 0, reply, reply_len);
}
static void send_async(unsigned code, const void *params, size_t size) {
    vfmg_send(VFMG_OP_V1_BASE + code, 0, params, size, NULL, 0);
}

/* ---- client-side copies of compiled bitcode (owned until SM50DestroyBitcode) -- */

struct bitcode_copy { uint64_t handle; void *data; uint64_t size; struct bitcode_copy *next; };
static struct bitcode_copy *bitcodes;
static pthread_mutex_t bitcode_lock = PTHREAD_MUTEX_INITIALIZER;

/* ---- airconv ---------------------------------------------------------------- */

/* Flatten an SM50_SHADER_COMPILATION_ARGUMENT_DATA chain:
 * [u32 count][u32 0] then per node [u32 type][u32 len][struct, next = 0, array ptr = 0][array]. */
static uint64_t put_sm50_args(struct buf *extra, const void *head) {
    if (!head) return 0;
    size_t start = buf_add(extra, NULL, 8);
    uint32_t count = 0;
    for (const struct SM50_SHADER_COMPILATION_ARGUMENT_DATA *a = head; a; a = a->next) {
        size_t size = 0, alen = 0, poff = 0;
        const void *arr = NULL;
        switch ((int)a->type) {
        case 1: { const struct SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA *d = (const void *)a;
            size = sizeof *d; poff = offsetof(typeof(*d), elements); arr = d->elements;
            alen = d->num_elements * sizeof(struct SM50_STREAM_OUTPUT_ELEMENT); break; }
        case 2: size = sizeof(struct SM50_SHADER_COMMON_DATA); break;
        case 3: size = sizeof(struct SM50_SHADER_PSO_PIXEL_SHADER_DATA); break;
        case 4: { const struct SM50_SHADER_IA_INPUT_LAYOUT_DATA *d = (const void *)a;
            size = sizeof *d; poff = offsetof(typeof(*d), elements); arr = d->elements;
            alen = d->num_elements * sizeof(struct SM50_IA_INPUT_ELEMENT); break; }
        case 5: size = sizeof(struct SM50_SHADER_GS_PASS_THROUGH_DATA); break;
        case 6: size = sizeof(struct SM50_SHADER_PSO_GEOMETRY_SHADER_DATA); break;
        case 7: size = sizeof(struct SM50_SHADER_PSO_TESSELLATOR_DATA); break;
        case 8: case 9: { const struct SM50_SHADER_ROOT_SIGNATURE_DATA *d = (const void *)a;
            size = sizeof *d; poff = offsetof(typeof(*d), bytecode); arr = d->bytecode; alen = d->bytecode_length; break; }
        default:
            fprintf(stderr, "vfmg: unknown SM50 argument type %d\n", (int)a->type);
            return 0;
        }
        uint32_t hdr[2] = { (uint32_t)a->type, (uint32_t)(size + alen) };
        buf_add(extra, hdr, 8);
        size_t node = buf_add(extra, a, size);
        memset(extra->p + node, 0, sizeof(void *));                  /* next */
        if (poff) memset(extra->p + node + poff, 0, sizeof(void *)); /* array pointer */
        if (alen) buf_add(extra, arr, alen);                         /* contiguous: sizes are 8-multiples */
        buf_add(extra, NULL, 0);                                     /* pad to 8 */
        count++;
    }
    uint32_t c2[2] = { count, 0 };
    memcpy(extra->p + start, c2, 8);
    return REF_INLINE | start;
}

/* Compile calls: params are [shader x n][args][func_name][bitcode*][error*][ret]. */
static int32_t sm50_compile(unsigned code, void *params, int shaders) {
    uint64_t *f = params;                     /* all fields are 8 bytes */
    size_t size = (size_t)(shaders + 5) * 8;
    uint64_t wire[7];
    memcpy(wire, params, size);
    struct buf extra = {0};
    void *args = (void *)(uintptr_t)f[shaders];
    const char *name = (const char *)(uintptr_t)f[shaders + 1];
    sm50_bitcode_t *bitcode = (sm50_bitcode_t *)(uintptr_t)f[shaders + 2];
    sm50_error_t *error = (sm50_error_t *)(uintptr_t)f[shaders + 3];
    wire[shaders] = put_sm50_args(&extra, args);
    if (args && !wire[shaders]) { free(extra.p); return STATUS_UNSUCCESSFUL; }
    wire[shaders + 1] = name ? REF_INLINE | buf_add(&extra, name, strlen(name) + 1) : 0;
    uint64_t bh = new_handle(VFMG_TY_SM50BITCODE), eh = error ? new_handle(VFMG_TY_SM50ERROR) : 0;
    wire[shaders + 2] = bh;
    wire[shaders + 3] = eh;
    wire[shaders + 4] = 0;
    const uint8_t *reply; uint32_t rlen;
    int st = send_sync(code, wire, size, &extra, &reply, &rlen);
    free(extra.p);
    if (st || rlen < size) return STATUS_UNSUCCESSFUL;
    uint64_t r[7];
    memcpy(r, reply, size);
    if (bitcode) *bitcode = (sm50_bitcode_t)(uintptr_t)r[shaders + 2];
    if (error) *error = (sm50_error_t)(uintptr_t)r[shaders + 3];
    memcpy((uint8_t *)params + (shaders + 4) * 8, &r[shaders + 4], sizeof(int));
    return STATUS_SUCCESS;
}

static int32_t sm50_initialize(unsigned code, struct sm50_initialize_params *p) {
    struct buf extra = {0};
    int must_sync = 1;
    bounce_begin();
    struct sm50_initialize_params w;
    memset(&w, 0, sizeof w);
    uint64_t ref = put_bytes(&extra, p->bytecode, p->bytecode_size, &must_sync);
    if (!ref) { free(extra.p); return STATUS_UNSUCCESSFUL; }
    uint64_t sh = new_handle(VFMG_TY_SM50SHADER), eh = p->error ? new_handle(VFMG_TY_SM50ERROR) : 0;
    memcpy(&w.bytecode, &ref, 8);
    w.bytecode_size = p->bytecode_size;
    memcpy(&w.shader, &sh, 8);
    w.reflection = p->reflection ? (void *)1 : NULL;
    memcpy(&w.error, &eh, 8);
    const uint8_t *reply; uint32_t rlen;
    int st = send_sync(code, &w, sizeof w, &extra, &reply, &rlen);
    free(extra.p);
    if (st || rlen < sizeof w + (p->reflection ? REFLECTION_SIZE : 0)) return STATUS_UNSUCCESSFUL;
    struct sm50_initialize_params r;
    memcpy(&r, reply, sizeof r);
    if (p->shader) memcpy(p->shader, &r.shader, 8);
    if (p->error) memcpy(p->error, &r.error, 8);
    if (p->reflection) memcpy(p->reflection, reply + sizeof r, REFLECTION_SIZE);
    p->ret = r.ret;
    return STATUS_SUCCESS;
}

static int32_t sm50_get_compiled_bitcode(unsigned code, struct sm50_get_compiled_bitcode_params *p) {
    uint64_t h;
    memcpy(&h, &p->bitcode, 8);
    pthread_mutex_lock(&bitcode_lock);
    for (struct bitcode_copy *b = bitcodes; b; b = b->next)
        if (b->handle == h) {
            p->data_out->Data = b->data;
            p->data_out->Size = b->size;
            pthread_mutex_unlock(&bitcode_lock);
            return STATUS_SUCCESS;
        }
    pthread_mutex_unlock(&bitcode_lock);
    uint64_t cap = 1u << 20;
    for (;;) {
        bounce_begin();
        uint64_t ref;
        uint8_t *dst = bounce_alloc(cap, &ref);
        if (!dst) return STATUS_UNSUCCESSFUL;
        uint64_t w[2] = { h, ref };
        struct buf extra = {0};
        buf_add(&extra, &cap, 8);
        const uint8_t *reply; uint32_t rlen;
        int st = send_sync(code, w, sizeof w, &extra, &reply, &rlen);
        free(extra.p);
        if (st || rlen < 8) return STATUS_UNSUCCESSFUL;
        uint64_t size;
        memcpy(&size, reply, 8);
        if (size > cap) { cap = size; continue; }
        struct bitcode_copy *b = malloc(sizeof *b);
        b->handle = h; b->size = size; b->data = malloc(size ? size : 1);
        memcpy(b->data, dst, size);
        pthread_mutex_lock(&bitcode_lock);
        b->next = bitcodes; bitcodes = b;
        pthread_mutex_unlock(&bitcode_lock);
        p->data_out->Data = b->data;
        p->data_out->Size = size;
        return STATUS_SUCCESS;
    }
}

static int32_t sm50_destroy_bitcode(unsigned code, struct sm50_destroy_bitcode_params *p) {
    uint64_t h;
    memcpy(&h, &p->bitcode, 8);
    pthread_mutex_lock(&bitcode_lock);
    for (struct bitcode_copy **pb = &bitcodes; *pb; pb = &(*pb)->next)
        if ((*pb)->handle == h) {
            struct bitcode_copy *b = *pb;
            *pb = b->next;
            free(b->data);
            free(b);
            break;
        }
    pthread_mutex_unlock(&bitcode_lock);
    send_async(code, &h, 8);
    return STATUS_SUCCESS;
}

static int32_t sm50_get_error_message(unsigned code, struct sm50_get_error_message_params *p) {
    struct sm50_get_error_message_params w = *p;
    w.buffer = p->buffer ? (char *)1 : NULL;
    w.ret_size = 0;
    const uint8_t *reply; uint32_t rlen;
    int st = send_sync(code, &w, sizeof w, NULL, &reply, &rlen);
    if (st || rlen < sizeof w) return STATUS_UNSUCCESSFUL;
    struct sm50_get_error_message_params r;
    memcpy(&r, reply, sizeof r);
    p->ret_size = r.ret_size;
    if (p->buffer) {
        size_t n = p->buffer_size < ERROR_TEXT_MAX ? p->buffer_size : ERROR_TEXT_MAX;
        if (rlen >= sizeof w + n) memcpy(p->buffer, reply + sizeof w, n);
    }
    return STATUS_SUCCESS;
}

static int32_t sm50_get_arguments_info(unsigned code, struct sm50_get_arguments_info_params *p) {
    struct sm50_get_arguments_info_params w = *p;
    w.constant_buffers = p->constant_buffers ? (void *)1 : NULL;
    w.arguments = p->arguments ? (void *)1 : NULL;
    const uint8_t *reply; uint32_t rlen;
    int st = send_sync(code, &w, sizeof w, NULL, &reply, &rlen);
    if (st || rlen < 8) return STATUS_UNSUCCESSFUL;
    uint32_t n[2];
    memcpy(n, reply, 8);
    size_t es = sizeof(struct MTL_SM50_SHADER_ARGUMENT);
    if (rlen < 8 + (n[0] + n[1]) * es) return STATUS_UNSUCCESSFUL;
    if (p->constant_buffers) memcpy(p->constant_buffers, reply + 8, n[0] * es);
    if (p->arguments) memcpy(p->arguments, reply + 8 + n[0] * es, n[1] * es);
    return STATUS_SUCCESS;
}

/* ---- command lists -------------------------------------------------------------- */

/* Records: [u32 len][u32 0][command struct, next = 0][inline data], 8-aligned. */
static int32_t encode_commands(unsigned code, struct unixcall_generic_obj_cmd_noret *p, const struct vfmg_v1_cmd *table,
                               unsigned ntable) {
    struct marshal m;
    memset(&m, 0, sizeof m);
    bounce_begin();
    uint64_t w[2] = { p->encoder, 1 };
    for (const struct wmtcmd_base *c = p->cmd_head.ptr; c; c = c->next.ptr) {
        if (c->type >= ntable || !table[c->type].size) continue;     /* nop */
        const struct vfmg_v1_cmd *t = &table[c->type];
        size_t rec = buf_add(&m.extra, NULL, 8 + t->size);
        uint8_t *tmp = malloc(t->size);
        memcpy(tmp, c, t->size);
        memset(tmp + VFMG_CMD_NEXT_OFFSET, 0, 8);
        if (marshal_struct(&m, tmp, t->desc, t->ndesc, (uint8_t *)c) || m.nouts || m.ncreated) {
            fprintf(stderr, "vfmg: cannot marshal command %u\n", c->type);
            free(tmp); free(m.extra.p);
            return STATUS_UNSUCCESSFUL;
        }
        memcpy(m.extra.p + rec + 8, tmp, t->size);
        free(tmp);
        buf_add(&m.extra, NULL, 0);
        uint32_t hdr[2] = { (uint32_t)(m.extra.len - rec), 0 };
        memcpy(m.extra.p + rec, hdr, 8);
        if (m.extra.len >= ENCODE_FLUSH) {
            vfmg_send(VFMG_OP_V1_BASE + code, m.must_sync ? VFMG_F_SYNC : 0, w, sizeof w, m.extra.p, m.extra.len);
            m.extra.len = 0;
            m.must_sync = 0;
            bounce_begin();
        }
    }
    if (m.extra.len)
        vfmg_send(VFMG_OP_V1_BASE + code, m.must_sync ? VFMG_F_SYNC : 0, w, sizeof w, m.extra.p, m.extra.len);
    free(m.extra.p);
    return STATUS_SUCCESS;
}

/* ---- dispatch ------------------------------------------------------------------ */

static int32_t special_call(unsigned code, void *params) {
    const char *n = vfmg_v1_calls[code].name;
    if (!strcmp(n, "_MTLRenderCommandEncoder_encodeCommands"))
        return encode_commands(code, params, vfmg_v1_render_cmds, VFMG_RENDER_CMDS);
    if (!strcmp(n, "_MTLComputeCommandEncoder_encodeCommands"))
        return encode_commands(code, params, vfmg_v1_compute_cmds, VFMG_COMPUTE_CMDS);
    if (!strcmp(n, "_MTLBlitCommandEncoder_encodeCommands"))
        return encode_commands(code, params, vfmg_v1_blit_cmds, VFMG_BLIT_CMDS);

    if (!strcmp(n, "_NSAutoreleasePool_alloc_init") || !strcmp(n, "_SharedEventListener_create")) {
        struct unixcall_generic_obj_ret *p = params;
        uint64_t h = new_handle(n[1] == 'N' ? VFMG_TY_AUTORELEASEPOOL : VFMG_TY_EVENTLISTENER);
        send_async(code, &h, 8);
        p->ret = h;
        if (n[1] == 'N') pool_push(h);
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_SharedEventListener_start"))
        return STATUS_SUCCESS;  /* TODO(M11): guest build pumps event-mirror notifications here */
    if (!strcmp(n, "_SharedEventListener_destroy")) {
        send_async(code, params, sizeof(struct unixcall_generic_obj_noret));
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_MTLSharedEvent_setWin32EventAtValue")) {
        send_async(code, params, sizeof(struct unixcall_mtlsharedevent_setevent));
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_WMTGetOSVersion") || !strcmp(n, "_MTLLogContainer_enumerate")) {
        size_t size = vfmg_v1_calls[code].params_size;
        const uint8_t *reply; uint32_t rlen;
        if (send_sync(code, params, size, NULL, &reply, &rlen) || rlen < size) return STATUS_UNSUCCESSFUL;
        memcpy(params, reply, size);
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_DispatchData_alloc_init")) {
        struct unixcall_generic_obj_uint64_obj_ret *p = params;
        struct buf extra = {0};
        int must_sync = 1;
        bounce_begin();
        uint64_t w[3] = { put_bytes(&extra, (const void *)(uintptr_t)p->handle, p->arg, &must_sync), p->arg,
                          new_handle(VFMG_TY_DISPATCHDATA) };
        const uint8_t *reply; uint32_t rlen;
        int st = send_sync(code, w, sizeof w, &extra, &reply, &rlen);
        free(extra.p);
        if (st || rlen < sizeof w) return STATUS_UNSUCCESSFUL;
        memcpy(&p->ret, reply + 16, 8);
        return STATUS_SUCCESS;
    }

    if (!strcmp(n, "thunk_SM50Initialize")) return sm50_initialize(code, params);
    if (!strcmp(n, "thunk_SM50Compile")) return sm50_compile(code, params, 1);
    if (!strncmp(n, "thunk_SM50CompileGeometryPipeline", 33) || !strncmp(n, "thunk_SM50CompileTessellationPipeline", 37))
        return sm50_compile(code, params, 2);
    if (!strcmp(n, "thunk_SM50GetCompiledBitcode")) return sm50_get_compiled_bitcode(code, params);
    if (!strcmp(n, "thunk_SM50DestroyBitcode")) return sm50_destroy_bitcode(code, params);
    if (!strcmp(n, "thunk_SM50Destroy") || !strcmp(n, "thunk_SM50FreeError")) {
        send_async(code, params, 8);
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "thunk_SM50GetErrorMessage")) return sm50_get_error_message(code, params);
    if (!strcmp(n, "thunk_SM50GetArgumentsInfo")) return sm50_get_arguments_info(code, params);

    fprintf(stderr, "vfmg: %s is not implemented yet\n", n);
    return STATUS_NOT_SUPPORTED;
}
