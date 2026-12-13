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
#include "vfmg_airconv.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

#define ENCODE_FLUSH (256u << 10)       /* split long command lists into messages of this size */

/* ---- per-thread bounce memory for large synchronous transfers -------------- */

/* Per-thread bounce memory: arena memory for large transfers of one call. */
struct bounce {
    uint8_t *base;
    uint64_t ref0, cap, off;
    uint64_t retired_ref[32], retired_len[32];   /* outgrown regions of the current call */
    int nretired;
};
static __thread struct bounce *bounce;
static pthread_key_t bounce_key;
static pthread_once_t bounce_once = PTHREAD_ONCE_INIT;

static void bounce_retire_all(struct bounce *b) {
    for (int i = 0; i < b->nretired; i++) arena_free(b->retired_ref[i], b->retired_len[i]);
    b->nretired = 0;
}

/* Thread exit: its bounce memory goes back to the free list (the key value carries
 * the state: thread-local storage may already be gone here on macOS). */
static void bounce_thread_exit(void *v) {
    struct bounce *b = v;
    bounce_retire_all(b);
    if (b->cap) arena_free(b->ref0, b->cap);
    free(b);
}
static void bounce_key_init(void) { pthread_key_create(&bounce_key, bounce_thread_exit); }

/* A new call: memory outgrown by the previous one is free again (its transfers are
 * complete: calls using bounce memory are synchronous). */
static void bounce_begin(void) {
    if (!bounce) return;
    bounce_retire_all(bounce);
    bounce->off = 0;
}

/* Arena memory valid until the next bounce_begin() on this thread. Growing retires
 * the old region (it stays valid for earlier pointers of this call); growth is
 * geometric, so a call retires few regions. */
static void *bounce_alloc(uint64_t len, uint64_t *ref) {
    if (!bounce) {
        pthread_once(&bounce_once, bounce_key_init);
        bounce = calloc(1, sizeof *bounce);
        if (!bounce) return NULL;
        pthread_setspecific(bounce_key, bounce);
    }
    struct bounce *b = bounce;
    len = (len + 63) & ~(uint64_t)63;
    if (b->off + len > b->cap) {
        uint64_t cap = b->cap * 2;
        if (cap < (1u << 20)) cap = 1u << 20;
        while (cap < len) cap *= 2;
        uint64_t r;
        uint8_t *p = arena_alloc(cap, &r);
        if (!p) return NULL;
        if (b->cap) {
            if (b->nretired == 32) return NULL;          /* cannot happen with doubling */
            b->retired_ref[b->nretired] = b->ref0;
            b->retired_len[b->nretired++] = b->cap;
        }
        b->base = p; b->ref0 = r; b->cap = cap; b->off = 0;
    }
    void *p = b->base + b->off;
    *ref = b->ref0 + b->off;
    b->off += len;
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

/* ---- shader translation in vfm-airconv, a native helper next to the game (ADR-0014) ----
 * The helper runs natively (aarch64 in the VM) even when this client is x86-64 code
 * translated by FEX; the Mac never sees DXBC, only the finished AIR (DispatchData).
 * Protocol: vfmg_airconv.h. Failures never return an error status (DXMT's thunks
 * assert on those): they come back as a failed compilation (ret != 0, no object). */

static int ac_ctl = -1;                  /* control socket to the helper */
static pthread_mutex_t ac_lock = PTHREAD_MUTEX_INITIALIZER;
/* Idle connections. A call borrows one (or opens a new one) and gives it back: as many
 * connections as threads compiling at once, no thread-local state, nothing to clean
 * up at thread exit (closing per-thread connections from key destructors closed live
 * descriptors of other threads on macOS). */
static int ac_idle[64];
static int ac_nidle;
static pid_t ac_pid;                     /* process the helper state belongs to */

static void ac_cloexec_nosigpipe(int fd) {
    fcntl(fd, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
}

/* VFMG_AIRCONV, or vfm-airconv next to this library (winemetal.so / .dylib). */
static int ac_path(char *buf, size_t n) {
    const char *e = getenv("VFMG_AIRCONV");
    if (e) return snprintf(buf, n, "%s", e) < (int)n ? 0 : -1;
    Dl_info info;
    if (!dladdr((void *)vfmg_unix_call, &info) || !info.dli_fname) return -1;
    snprintf(buf, n, "%s", info.dli_fname);
    char *s = strrchr(buf, '/');
    if (!s || (size_t)(s + 1 - buf) + sizeof "vfm-airconv" > n) return -1;
    strcpy(s + 1, "vfm-airconv");
    return 0;
}

/* Start the helper (ac_lock held). Double fork: the helper is never our child, so a
 * crash leaves no zombie in the game process. */
static int ac_start(void) {
    if (ac_ctl >= 0) return 0;
    char path[4096];
    int sv[2];
    if (ac_path(path, sizeof path) || socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) return -1;
    ac_cloexec_nosigpipe(sv[0]);
    ac_cloexec_nosigpipe(sv[1]);
    pid_t pid = fork();
    if (pid == 0) {                     /* only async-signal-safe calls until exec */
        if (fork() == 0) {
            if (sv[1] == 3) fcntl(3, F_SETFD, 0);
            else dup2(sv[1], 3);        /* dup2 clears close-on-exec */
            execl(path, "vfm-airconv", (char *)NULL);
            _exit(127);
        }
        _exit(0);
    }
    close(sv[1]);
    if (pid < 0) { close(sv[0]); return -1; }
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    ac_ctl = sv[0];
    return 0;
}

/* A connection to the helper: an idle one, or a new one. -1 if unavailable. */
static int ac_get(void) {
    pthread_mutex_lock(&ac_lock);
    if (ac_pid != getpid()) {
        /* a forked child: the inherited connections are the parent's streams; drop our
         * copies (the parent keeps its own) and start a helper of our own */
        if (ac_pid) {
            for (int i = 0; i < ac_nidle; i++) close(ac_idle[i]);
            if (ac_ctl >= 0) close(ac_ctl);
        }
        ac_nidle = 0;
        ac_ctl = -1;
        ac_pid = getpid();
    }
    if (ac_nidle) {
        int fd = ac_idle[--ac_nidle];
        pthread_mutex_unlock(&ac_lock);
        return fd;
    }
    int fd = -1, sv[2];
    if (ac_start() == 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0) {
        ac_cloexec_nosigpipe(sv[0]);
        ac_cloexec_nosigpipe(sv[1]);
        char byte = 0;
        struct iovec iov = { &byte, 1 };
        union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(int))]; } ctl;
        memset(&ctl, 0, sizeof ctl);
        struct msghdr m = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = ctl.b, .msg_controllen = sizeof ctl.b };
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &sv[1], sizeof(int));
#ifdef MSG_NOSIGNAL
        int flags = MSG_NOSIGNAL;
#else
        int flags = 0;
#endif
        if (sendmsg(ac_ctl, &m, flags) == 1) {
            fd = sv[0];
        } else {                        /* the helper is gone: start a new one next time */
            close(sv[0]);
            close(ac_ctl);
            ac_ctl = -1;
        }
        close(sv[1]);
    }
    pthread_mutex_unlock(&ac_lock);
    if (fd < 0) fprintf(stderr, "vfmg: cannot start the shader compiler helper (vfm-airconv)\n");
    return fd;
}

static void ac_put(int fd) {
    pthread_mutex_lock(&ac_lock);
    if (ac_nidle < 64) ac_idle[ac_nidle++] = fd;
    else close(fd);
    pthread_mutex_unlock(&ac_lock);
}

static int ac_io(int fd, void *p, size_t n, int out) {
    uint8_t *b = p;
    while (n) {
#ifdef MSG_NOSIGNAL
        ssize_t r = out ? send(fd, b, n, MSG_NOSIGNAL) : read(fd, b, n);
#else
        ssize_t r = out ? write(fd, b, n) : read(fd, b, n);
#endif
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        b += r;
        n -= (size_t)r;
    }
    return 0;
}

/* One request; *out (malloc'd, caller frees) gets the response payload. 0 if the
 * helper answered with status 0. */
static int ac_call_once(uint32_t op, const void *a, size_t alen, const void *b, size_t blen, uint8_t **out,
                        uint32_t *outlen, int *lost) {
    *lost = 0;
    *out = NULL;
    *outlen = 0;
    int fd = ac_get();
    if (fd < 0) return -1;
    struct vfm_airconv_req q = { op, (uint32_t)(alen + blen) };
    struct vfm_airconv_resp s;
    int stage = 0;
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    if (ac_io(fd, &q, sizeof q, 1) || (stage = 1, alen && ac_io(fd, (void *)a, alen, 1)) ||
        (stage = 2, blen && ac_io(fd, (void *)b, blen, 1)) || (stage = 3, ac_io(fd, &s, sizeof s, 0)) ||
        (stage = 4, s.len > VFM_AIRCONV_MAX_MSG)) {
        if (getenv("VFMG_DEBUG")) {
            clock_gettime(CLOCK_MONOTONIC, &t1);
            fprintf(stderr, "vfmg: vfm-airconv request %u failed at stage %d after %.3f s\n", op, stage,
                    (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) * 1e-9);
        }
        goto broken;
    }
    if (s.len) {
        *out = malloc(s.len);
        if (!*out || ac_io(fd, *out, s.len, 0)) { free(*out); *out = NULL; goto broken; }
    }
    *outlen = s.len;
    ac_put(fd);
    if (s.status && getenv("VFMG_DEBUG")) fprintf(stderr, "vfmg: vfm-airconv refused request %u\n", op);
    return s.status;
broken:
    if (getenv("VFMG_DEBUG")) fprintf(stderr, "vfmg: vfm-airconv connection lost (request %u, errno %d)\n", op, errno);
    close(fd);
    *lost = 1;
    return -1;
}

/* A lost connection is retried once on a fresh one. On macOS (the host test loop, D1)
 * the helper sometimes receives a passed connection that is already at EOF while the
 * client's end is still open: 5 of 8 runs at worst, all passing with the retry.
 * Requests are idempotent except creations, whose lost results are only leaked. */
static int ac_call(uint32_t op, const void *a, size_t alen, const void *b, size_t blen, uint8_t **out, uint32_t *outlen) {
    int lost;
    int r = ac_call_once(op, a, alen, b, blen, out, outlen, &lost);
    if (lost) r = ac_call_once(op, a, alen, b, blen, out, outlen, &lost);
    return r;
}

static int32_t sm50_initialize(struct sm50_initialize_params *p) {
    uint32_t hdr[2] = { 0, 0 };
    uint8_t *r;
    uint32_t n;
    uint64_t ids[2] = { 0, 0 };
    int32_t ret = 1;
    if (ac_call(VFM_AIRCONV_INIT, hdr, sizeof hdr, p->bytecode, p->bytecode_size, &r, &n) == 0 &&
        n >= 24 + VFM_AIRCONV_REFLECTION) {
        memcpy(ids, r, 16);
        memcpy(&ret, r + 16, 4);
        if (p->reflection) memcpy(p->reflection, r + 24, VFM_AIRCONV_REFLECTION);
    }
    free(r);
    if (p->shader) memcpy(p->shader, &ids[0], 8);
    if (p->error) memcpy(p->error, &ids[1], 8);
    p->ret = ids[0] ? ret : (ret ? ret : 1);
    return STATUS_SUCCESS;
}

/* Compile calls: params are [shader x n][args][func_name][bitcode*][error*][ret]. */
static int32_t sm50_compile(void *params, int shaders, uint32_t kind) {
    uint64_t *f = params;                     /* all fields are 8 bytes */
    const char *name = (const char *)(uintptr_t)f[shaders + 1];
    sm50_bitcode_t *bitcode = (sm50_bitcode_t *)(uintptr_t)f[shaders + 2];
    sm50_error_t *error = (sm50_error_t *)(uintptr_t)f[shaders + 3];
    struct buf args = {0};
    int32_t ret = 1;
    uint64_t ids[2] = { 0, 0 };
    if (!f[shaders] || put_sm50_args(&args, (void *)(uintptr_t)f[shaders])) {
        size_t name_len = name ? strnlen(name, 1024) : 0;
        struct buf req = {0};
        uint32_t h0[2] = { kind, 0 };
        uint64_t sh[2] = { f[0], shaders > 1 ? f[1] : 0 };
        uint32_t h1[2] = { (uint32_t)name_len, (uint32_t)args.len };
        buf_add(&req, h0, 8);
        buf_add(&req, sh, 16);
        buf_add(&req, h1, 8);
        size_t at = req.len;
        if (req.len + name_len + args.len > req.cap) {
            req.cap = req.len + name_len + args.len + 64;
            req.p = realloc(req.p, req.cap);
        }
        memcpy(req.p + at, name, name_len);
        if (args.len) memcpy(req.p + at + name_len, args.p, args.len);
        req.len = at + name_len + args.len;
        uint8_t *r;
        uint32_t n;
        if (ac_call(VFM_AIRCONV_COMPILE, req.p, req.len, NULL, 0, &r, &n) == 0 && n >= 20) {
            memcpy(ids, r, 16);
            memcpy(&ret, r + 16, 4);
        }
        free(r);
        free(req.p);
    }
    free(args.p);
    if (bitcode) *bitcode = (sm50_bitcode_t)(uintptr_t)ids[0];
    if (error) *error = (sm50_error_t)(uintptr_t)ids[1];
    if (!ids[0] && !ret) ret = 1;
    memcpy((uint8_t *)params + (shaders + 4) * 8, &ret, sizeof ret);
    return STATUS_SUCCESS;
}

static int32_t sm50_get_compiled_bitcode(struct sm50_get_compiled_bitcode_params *p) {
    uint64_t h;
    memcpy(&h, &p->bitcode, 8);
    p->data_out->Data = NULL;
    p->data_out->Size = 0;
    pthread_mutex_lock(&bitcode_lock);
    for (struct bitcode_copy *b = bitcodes; b; b = b->next)
        if (b->handle == h) {
            p->data_out->Data = b->data;
            p->data_out->Size = b->size;
            pthread_mutex_unlock(&bitcode_lock);
            return STATUS_SUCCESS;
        }
    pthread_mutex_unlock(&bitcode_lock);
    uint8_t *r;
    uint32_t n;
    if (ac_call(VFM_AIRCONV_GET_BITCODE, &h, 8, NULL, 0, &r, &n) == 0) {
        struct bitcode_copy *b = malloc(sizeof *b);
        b->handle = h; b->size = n; b->data = r ? r : malloc(1);
        pthread_mutex_lock(&bitcode_lock);
        b->next = bitcodes; bitcodes = b;
        pthread_mutex_unlock(&bitcode_lock);
        p->data_out->Data = b->data;
        p->data_out->Size = n;
    } else {
        free(r);
    }
    return STATUS_SUCCESS;
}

static int32_t sm50_destroy_bitcode(struct sm50_destroy_bitcode_params *p) {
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
    uint8_t *r;
    uint32_t n;
    if (h) ac_call(VFM_AIRCONV_DESTROY_BITCODE, &h, 8, NULL, 0, &r, &n), free(r);
    return STATUS_SUCCESS;
}

static int32_t sm50_release(uint32_t op, void *params) {   /* SM50Destroy, SM50FreeError */
    uint64_t h;
    memcpy(&h, params, 8);
    uint8_t *r;
    uint32_t n;
    if (h) ac_call(op, &h, 8, NULL, 0, &r, &n), free(r);
    return STATUS_SUCCESS;
}

static int32_t sm50_get_error_message(struct sm50_get_error_message_params *p) {
    uint64_t q[2];
    memcpy(&q[0], &p->error, 8);
    q[1] = p->buffer ? p->buffer_size : 0;
    uint8_t *r;
    uint32_t n;
    p->ret_size = 0;
    if (q[0] && ac_call(VFM_AIRCONV_ERROR_MESSAGE, q, 16, NULL, 0, &r, &n) == 0 && n >= 8) {
        uint64_t size;
        memcpy(&size, r, 8);
        p->ret_size = size;
        if (p->buffer) memcpy(p->buffer, r + 8, n - 8 < p->buffer_size ? n - 8 : p->buffer_size);
        free(r);
    } else {
        static const char msg[] = "shader compiler helper (vfm-airconv) unavailable";
        p->ret_size = sizeof msg - 1;
        if (p->buffer && p->buffer_size) {
            size_t k = p->buffer_size - 1 < sizeof msg - 1 ? p->buffer_size - 1 : sizeof msg - 1;
            memcpy(p->buffer, msg, k);
            p->buffer[k] = 0;
        }
    }
    return STATUS_SUCCESS;
}

static int32_t sm50_get_arguments_info(struct sm50_get_arguments_info_params *p) {
    uint64_t h;
    memcpy(&h, &p->shader, 8);
    uint8_t *r;
    uint32_t n;
    if (ac_call(VFM_AIRCONV_ARGUMENTS_INFO, &h, 8, NULL, 0, &r, &n) == 0 && n >= 8) {
        uint32_t c[2];
        memcpy(c, r, 8);
        size_t es = sizeof(struct MTL_SM50_SHADER_ARGUMENT);
        if (n >= 8 + (c[0] + c[1]) * es) {
            if (p->constant_buffers) memcpy(p->constant_buffers, r + 8, c[0] * es);
            if (p->arguments) memcpy(p->arguments, r + 8 + c[0] * es, c[1] * es);
        }
    }
    free(r);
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

/* ---- Win32 events at shared-event values ------------------------------------------
 * Each shared event gets an event-mirror slot (1..EVENT_SLOTS-1). The host raises the
 * slot when Metal reports the value and bumps the generation in slot 0; listener
 * threads (SharedEventListener_start) wait on the generation and set the Win32
 * events whose values have been reached. */

struct ev_slot { uint64_t event; uint32_t slot; };
struct ev_wait { uint32_t slot; uint64_t value; void *nt_event; };
static struct ev_slot ev_slots[VFMG_EVENT_SLOTS];
static uint32_t ev_nslots;
static struct ev_wait *ev_waits;
static size_t ev_nwaits, ev_capwaits;
static uint64_t ev_live[64];          /* running listeners */
static pthread_mutex_t ev_lock = PTHREAD_MUTEX_INITIALIZER;

static uint64_t mirror(uint32_t slot) {
    return atomic_load_explicit((_Atomic uint64_t *)(T->ctrl + VFMG_OFF_EVENTS + 8 * slot), memory_order_acquire);
}

static uint32_t ev_slot_of(uint64_t event) {
    for (uint32_t i = 0; i < ev_nslots; i++)
        if (ev_slots[i].event == event) return ev_slots[i].slot;
    if (ev_nslots + 1 >= VFMG_EVENT_SLOTS) return 0;
    ev_slots[ev_nslots] = (struct ev_slot){ event, ev_nslots + 1 };
    return ev_slots[ev_nslots++].slot;
}

/* Set every Win32 event whose value has been reached. */
static void ev_pump(void) {
    pthread_mutex_lock(&ev_lock);
    for (size_t i = 0; i < ev_nwaits;) {
        if (mirror(ev_waits[i].slot) >= ev_waits[i].value) {
            if (T->set_event) T->set_event(ev_waits[i].nt_event);
            ev_waits[i] = ev_waits[--ev_nwaits];
        } else {
            i++;
        }
    }
    pthread_mutex_unlock(&ev_lock);
}

static int ev_is_live(uint64_t listener) {
    int live = 0;
    pthread_mutex_lock(&ev_lock);
    for (int i = 0; i < 64; i++) if (ev_live[i] == listener) live = 1;
    pthread_mutex_unlock(&ev_lock);
    return live;
}

static int32_t set_event_at_value(unsigned code, struct unixcall_mtlsharedevent_setevent *p) {
    pthread_mutex_lock(&ev_lock);
    uint32_t slot = ev_slot_of(p->shared_event);
    if (slot && ev_nwaits == ev_capwaits) {
        ev_capwaits = ev_capwaits ? ev_capwaits * 2 : 64;
        ev_waits = realloc(ev_waits, ev_capwaits * sizeof *ev_waits);
    }
    if (slot) ev_waits[ev_nwaits++] = (struct ev_wait){ slot, p->value, (void *)(uintptr_t)p->event_handle };
    pthread_mutex_unlock(&ev_lock);
    if (!slot) return STATUS_UNSUCCESSFUL;
    struct unixcall_mtlsharedevent_setevent w = *p;
    w.event_handle = slot;                  /* the host sees a slot, never the Win32 handle */
    send_async(code, &w, sizeof w);
    ev_pump();                              /* the value may already have been reached */
    return STATUS_SUCCESS;
}

static int32_t listener_start(struct unixcall_generic_obj_noret *p) {
    if (!T->wait_event) return STATUS_SUCCESS;   /* native host loop: no Win32 events */
    pthread_mutex_lock(&ev_lock);
    for (int i = 0; i < 64; i++) if (!ev_live[i]) { ev_live[i] = p->handle; break; }
    pthread_mutex_unlock(&ev_lock);
    while (ev_is_live(p->handle)) {
        uint64_t gen = mirror(0);
        ev_pump();
        T->wait_event(0, gen + 1, 2000);         /* destroy bumps the generation too */
    }
    return STATUS_SUCCESS;
}

static void listener_stop(uint64_t listener) {
    pthread_mutex_lock(&ev_lock);
    for (int i = 0; i < 64; i++) if (ev_live[i] == listener) ev_live[i] = 0;
    pthread_mutex_unlock(&ev_lock);
}

/* ---- completed command buffers ----------------------------------------------------
 * The final status of a command buffer the guest waited for (it cannot change). */
static struct { uint64_t handle, status; } cmdbuf_done[64];
static unsigned cmdbuf_next;
static pthread_mutex_t cmdbuf_lock = PTHREAD_MUTEX_INITIALIZER;

static void cmdbuf_status_remember(uint64_t h, uint64_t st) {
    pthread_mutex_lock(&cmdbuf_lock);
    cmdbuf_done[cmdbuf_next++ % 64].handle = h;
    cmdbuf_done[(cmdbuf_next - 1) % 64].status = st;
    pthread_mutex_unlock(&cmdbuf_lock);
}

/* MTLCommandBuffer_status answered locally if the buffer is known complete. */
static int cmdbuf_status_cached(uint64_t h, uint64_t *st) {
    int found = 0;
    pthread_mutex_lock(&cmdbuf_lock);
    for (unsigned i = 0; i < 64; i++)
        if (cmdbuf_done[i].handle == h && h) { *st = cmdbuf_done[i].status; found = 1; break; }
    pthread_mutex_unlock(&cmdbuf_lock);
    return found;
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
    if (!strcmp(n, "_SharedEventListener_start")) return listener_start(params);
    if (!strcmp(n, "_SharedEventListener_destroy")) {
        listener_stop(((struct unixcall_generic_obj_noret *)params)->handle);
        send_async(code, params, sizeof(struct unixcall_generic_obj_noret));
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_MTLSharedEvent_setWin32EventAtValue")) return set_event_at_value(code, params);
    if (!strcmp(n, "_CacheReader_alloc_init") || !strcmp(n, "_CacheWriter_alloc_init")) {
        struct unixcall_cache_alloc_init *p = params;
        const char *path = p->path.ptr;
        struct buf extra = {0};
        uint64_t w[3] = { path ? REF_INLINE | buf_add(&extra, path, strnlen(path, 1023) + 1) : 0, p->version,
                          new_handle(n[6] == 'R' ? VFMG_TY_CACHEREADER : VFMG_TY_CACHEWRITER) };
        if (path && strnlen(path, 1024) == 1024) { free(extra.p); return STATUS_UNSUCCESSFUL; }
        const uint8_t *reply; uint32_t rlen;
        int st = send_sync(code, w, sizeof w, &extra, &reply, &rlen);
        free(extra.p);
        if (st || rlen < sizeof w) return STATUS_UNSUCCESSFUL;
        memcpy(&p->ret_cache, reply + 16, 8);
        return STATUS_SUCCESS;
    }
    /* presentation: the host opens a window with a CAMetalLayer for the swapchain */
    if (!strcmp(n, "_CreateMetalViewFromHWND")) {
        struct unixcall_create_metal_view_from_hwnd *p = params;
        uint64_t w[4] = { p->hwnd, p->device, new_handle(VFMG_TY_VIEW), new_handle(VFMG_TY_LAYER) };
        const uint8_t *reply; uint32_t rlen;
        if (send_sync(code, w, sizeof w, NULL, &reply, &rlen) || rlen < sizeof w) return STATUS_UNSUCCESSFUL;
        memcpy(&p->ret_view, reply + 16, 8);
        memcpy(&p->ret_layer, reply + 24, 8);
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_ReleaseMetalView")) {
        send_async(code, params, 8);
        return STATUS_SUCCESS;
    }
    /* DXMT's developer HUD (an on-screen overlay) is not offered: nil HUD, as DXMT allows */
    if (!strncmp(n, "_DeveloperHUDProperties_", 24)) {
        if (!strcmp(n, "_DeveloperHUDProperties_instance"))
            ((struct unixcall_generic_obj_ret *)params)->ret = 0;
        else if (!strcmp(n, "_DeveloperHUDProperties_addLabel"))
            ((struct unixcall_generic_obj_obj_obj_uint64_ret *)params)->ret = 0;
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

    /* blocking waits: the host answers when done (deferred reply) */
    if (!strcmp(n, "_MTLCommandBuffer_waitUntilCompleted")) {
        const uint8_t *reply; uint32_t rlen;
        if (send_sync(code, params, sizeof(struct unixcall_generic_obj_noret), NULL, &reply, &rlen))
            return STATUS_UNSUCCESSFUL;
        if (rlen >= 16) {   /* the final status: later status() calls need no round trip */
            uint64_t st;
            memcpy(&st, reply + 8, 8);
            cmdbuf_status_remember(((struct unixcall_generic_obj_noret *)params)->handle, st);
        }
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_MTLCommandBuffer_logs")) {   /* no shader logs are offered */
        ((struct unixcall_generic_obj_obj_ret *)params)->ret = 0;
        return STATUS_SUCCESS;
    }
    if (!strcmp(n, "_MTLSharedEvent_waitUntilSignaledValue")) {
        struct unixcall_mtlsharedevent_waituntilsignaledvalue *p = params;
        const uint8_t *reply; uint32_t rlen;
        if (send_sync(code, p, sizeof *p, NULL, &reply, &rlen) || rlen < sizeof *p) return STATUS_UNSUCCESSFUL;
        p->ret_timeout = ((const struct unixcall_mtlsharedevent_waituntilsignaledvalue *)reply)->ret_timeout;
        return STATUS_SUCCESS;
    }

    /* shader translation: local, in the helper */
    if (!strcmp(n, "thunk_SM50Initialize")) return sm50_initialize(params);
    if (!strcmp(n, "thunk_SM50Compile")) return sm50_compile(params, 1, VFM_AIRCONV_KIND_COMPILE);
    if (!strcmp(n, "thunk_SM50CompileGeometryPipelineVertex")) return sm50_compile(params, 2, VFM_AIRCONV_KIND_GS_VERTEX);
    if (!strcmp(n, "thunk_SM50CompileGeometryPipelineGeometry")) return sm50_compile(params, 2, VFM_AIRCONV_KIND_GS_GEOMETRY);
    if (!strcmp(n, "thunk_SM50CompileTessellationPipelineHull")) return sm50_compile(params, 2, VFM_AIRCONV_KIND_TS_HULL);
    if (!strcmp(n, "thunk_SM50CompileTessellationPipelineDomain")) return sm50_compile(params, 2, VFM_AIRCONV_KIND_TS_DOMAIN);
    if (!strcmp(n, "thunk_SM50GetCompiledBitcode")) return sm50_get_compiled_bitcode(params);
    if (!strcmp(n, "thunk_SM50DestroyBitcode")) return sm50_destroy_bitcode(params);
    if (!strcmp(n, "thunk_SM50Destroy")) return sm50_release(VFM_AIRCONV_DESTROY_SHADER, params);
    if (!strcmp(n, "thunk_SM50FreeError")) return sm50_release(VFM_AIRCONV_FREE_ERROR, params);
    if (!strcmp(n, "thunk_SM50GetErrorMessage")) return sm50_get_error_message(params);
    if (!strcmp(n, "thunk_SM50GetArgumentsInfo")) return sm50_get_arguments_info(params);

    fprintf(stderr, "vfmg: %s is not implemented yet\n", n);
    return STATUS_NOT_SUPPORTED;
}
