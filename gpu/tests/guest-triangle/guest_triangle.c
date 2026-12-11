/* G1: render the reference triangle on the Mac's GPU from an ARM64 Linux guest.
 *
 * Opens the virtio-gpu render node, creates a vfm-gpu context (capset 29, two
 * rings), allocates and maps the control and arena blobs, drives the triangle
 * through the vfm-gpu protocol (doorbells on ring 0, fence waits on ring 1),
 * reads the image back and checks it against the analytic reference.
 *
 *   guest_triangle /path/to/triangle.metal [out.ppm]
 *
 * SPDX-License-Identifier: MIT
 */
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "vfm_gpu_proto.h"

/* Linux virtio-gpu DRM UAPI (include/uapi/drm/virtgpu_drm.h, stable ABI). */
#define DRM_IOCTL_BASE 'd'
#define DRM_COMMAND_BASE 0x40
struct drm_virtgpu_map { uint64_t offset; uint32_t handle, pad; };
struct drm_virtgpu_execbuffer {
    uint32_t flags, size;
    uint64_t command, bo_handles;
    uint32_t num_bo_handles;
    int32_t fence_fd;
    uint32_t ring_idx, syncobj_stride, num_in_syncobjs, num_out_syncobjs;
    uint64_t in_syncobjs, out_syncobjs;
};
struct drm_virtgpu_getparam { uint64_t param, value; };
struct drm_virtgpu_resource_create_blob {
    uint32_t blob_mem, blob_flags, bo_handle, res_handle;
    uint64_t size;
    uint32_t pad, cmd_size;
    uint64_t cmd, blob_id;
};
struct drm_virtgpu_context_set_param { uint64_t param, value; };
struct drm_virtgpu_context_init { uint32_t num_params, pad; uint64_t ctx_set_params; };
#define DRM_IOCTL_VIRTGPU_MAP _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x01, struct drm_virtgpu_map)
#define DRM_IOCTL_VIRTGPU_EXECBUFFER _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x02, struct drm_virtgpu_execbuffer)
#define DRM_IOCTL_VIRTGPU_GETPARAM _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x03, struct drm_virtgpu_getparam)
#define DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x0a, struct drm_virtgpu_resource_create_blob)
#define DRM_IOCTL_VIRTGPU_CONTEXT_INIT _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x0b, struct drm_virtgpu_context_init)
#define VIRTGPU_EXECBUF_FENCE_FD_OUT 0x02
#define VIRTGPU_EXECBUF_RING_IDX 0x04
#define VIRTGPU_BLOB_MEM_HOST3D 0x0002
#define VIRTGPU_BLOB_FLAG_USE_MAPPABLE 0x0001
#define VIRTGPU_CONTEXT_PARAM_CAPSET_ID 0x0001
#define VIRTGPU_CONTEXT_PARAM_NUM_RINGS 0x0002
#define VIRTGPU_PARAM_SUPPORTED_CAPSET_IDs 7

#define ARENA_BYTES (4u << 20)
#define SIZE 256

static int fd;
static uint8_t *ctrl, *arena;
static uint64_t head, seq;

static void die(const char *what) {
    printf("G1 FAIL: %s (%s)\n", what, strerror(errno));
    exit(1);
}

static int xioctl(unsigned long req, void *arg) {
    int r;
    do r = ioctl(fd, req, arg); while (r < 0 && (errno == EINTR || errno == EAGAIN));
    return r;
}

static uint8_t *blob(uint64_t blob_id, uint64_t size) {
    struct drm_virtgpu_resource_create_blob c = {
        .blob_mem = VIRTGPU_BLOB_MEM_HOST3D, .blob_flags = VIRTGPU_BLOB_FLAG_USE_MAPPABLE,
        .size = size, .blob_id = blob_id };
    if (xioctl(DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB, &c)) die("create blob");
    struct drm_virtgpu_map m = { .handle = c.bo_handle };
    if (xioctl(DRM_IOCTL_VIRTGPU_MAP, &m)) die("map blob");
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
    if (p == MAP_FAILED) die("mmap blob");
    return p;
}

static int vgpu(uint32_t type, uint32_t index, uint64_t value, int want_fence) {
    struct vfmg_vgpu_cmd cmd = { .type = type, .index = index, .value = value };
    struct drm_virtgpu_execbuffer e = {
        .flags = VIRTGPU_EXECBUF_RING_IDX | (want_fence ? VIRTGPU_EXECBUF_FENCE_FD_OUT : 0),
        .size = sizeof cmd, .command = (uintptr_t)&cmd, .fence_fd = -1,
        .ring_idx = want_fence ? VFMG_VGPU_RING_WAIT : VFMG_VGPU_RING_KICK };
    if (xioctl(DRM_IOCTL_VIRTGPU_EXECBUFFER, &e)) die("execbuffer");
    return want_fence ? e.fence_fd : -1;
}

static uint64_t push(uint16_t op, uint16_t flags, const void *body, size_t len) {
    size_t size = (sizeof(struct vfmg_msg) + len + 15) & ~(size_t)15;
    size_t off = head % VFMG_RING_BYTES;
    if (off + size > VFMG_RING_BYTES) die("ring wrap not needed by this test");
    uint8_t *dst = ctrl + VFMG_OFF_RING_DATA + off;
    memset(dst, 0, size);
    struct vfmg_msg m = { .size = (uint32_t)size, .opcode = op, .flags = flags, .seq = ++seq };
    memcpy(dst, &m, sizeof m);
    memcpy(dst + sizeof m, body, len);
    head += size;
    /* seq_cst: ordered before the host_idle load in kick() (Dekker handshake). */
    atomic_store_explicit((_Atomic uint64_t *)(ctrl + VFMG_OFF_RING_CTRL), head, memory_order_seq_cst);
    return seq;
}

/* Ring the doorbell only if the host is not already polling the ring. */
static void kick(void) {
    _Atomic uint32_t *idle = (_Atomic uint32_t *)(ctrl + VFMG_OFF_RING_CTRL + 136);
    if (atomic_load_explicit(idle, memory_order_seq_cst)) vgpu(VFMG_VGPU_KICK, 0, 0, 0);
}

static double now(void);

/* Wait for reply slot 0 to reach `s`: brief spin, then fence waits (re-checking after each). */
static uint32_t wait_reply(uint64_t s) {
    _Atomic uint64_t *done = (_Atomic uint64_t *)(ctrl + VFMG_OFF_SLOTS);
    double deadline = now() + 200e-6;   /* spin up to 200 us before a fence wait */
    while (now() < deadline)
        if (atomic_load_explicit(done, memory_order_acquire) >= s) goto ready;
    while (atomic_load_explicit(done, memory_order_acquire) < s) {
        int f = vgpu(VFMG_VGPU_WAIT_REPLY, 0, s, 1);
        struct pollfd pfd = { .fd = f, .events = POLLIN };
        if (poll(&pfd, 1, 10000) <= 0) die("fence wait timed out");
        close(f);
    }
ready:
    return *(volatile uint32_t *)(ctrl + VFMG_OFF_SLOTS + 8);
}

static void sync_op(uint16_t op, const void *body, size_t len, const char *what) {
    uint64_t s = push(op, VFMG_F_SYNC, body, len);
    kick();
    uint32_t st = wait_reply(s);
    if (st) {
        printf("G1 FAIL: %s status %u: %.*s\n", what, st,
               (int)*(volatile uint32_t *)(ctrl + VFMG_OFF_SLOTS + 12), ctrl + VFMG_OFF_SLOTS + 64);
        exit(1);
    }
}

#define H(type, i) VFMG_HANDLE_MAKE(type, 1, i)
static const float V[18] = { 0.0f, 0.8f, 1, 0, 0, 1, -0.8f, -0.8f, 0, 1, 0, 1, 0.8f, -0.8f, 0, 0, 1, 1 };

static uint64_t rnd_state = 0x9e3779b97f4a7c15ull;
static uint64_t RND(void) {
    rnd_state ^= rnd_state << 13;
    rnd_state ^= rnd_state >> 7;
    rnd_state ^= rnd_state << 17;
    return rnd_state;
}

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s triangle.metal [out.ppm]\n", argv[0]); return 2; }
    FILE *sf = fopen(argv[1], "rb");
    if (!sf) die("open shader");
    static char src[65536];
    size_t src_len = fread(src, 1, sizeof src, sf);
    fclose(sf);

    fd = open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    if (fd < 0) die("open render node");
    struct drm_virtgpu_getparam gp;
    uint64_t caps = 0;
    gp.param = VIRTGPU_PARAM_SUPPORTED_CAPSET_IDs;
    gp.value = (uintptr_t)&caps;
    if (xioctl(DRM_IOCTL_VIRTGPU_GETPARAM, &gp)) die("getparam capsets");
    printf("G1: supported capsets mask 0x%llx\n", (unsigned long long)caps);
    if (!(caps & (1ull << VFMG_CAPSET_ID))) { printf("G1 FAIL: capset %u not offered\n", VFMG_CAPSET_ID); return 1; }

    struct drm_virtgpu_context_set_param params[2] = {
        { VIRTGPU_CONTEXT_PARAM_CAPSET_ID, VFMG_CAPSET_ID }, { VIRTGPU_CONTEXT_PARAM_NUM_RINGS, 2 } };
    struct drm_virtgpu_context_init ci = { .num_params = 2, .ctx_set_params = (uintptr_t)params };
    if (xioctl(DRM_IOCTL_VIRTGPU_CONTEXT_INIT, &ci)) die("context init");

    ctrl = blob(0, VFMG_CONTROL_BLOB_BYTES);
    arena = blob(1, ARENA_BYTES);
    struct vfmg_header hdr = { .magic = VFMG_MAGIC, .proto_major = VFMG_PROTO_MAJOR, .proto_minor = VFMG_PROTO_MINOR,
        .ring_bytes = VFMG_RING_BYTES, .slot_count = VFMG_REPLY_SLOTS, .slot_data_bytes = VFMG_REPLY_SLOT_DATA,
        .event_slots = VFMG_EVENT_SLOTS };
    memcpy(ctrl + VFMG_OFF_HEADER, &hdr, sizeof hdr);

    struct vfmg_hello hello = { VFMG_PROTO_MAJOR, VFMG_PROTO_MINOR, 0, 0 };
    sync_op(VFMG_OP_HELLO, &hello, sizeof hello, "hello");

    if (argc > 2 && strcmp(argv[2], "--fuzz") == 0) {
        /* G2: random messages and random doorbell commands from the guest. */
        static const uint16_t ops[] = { 0x1, 0x2, 0x3, 0x4, 0x10, 0x11, 0x100, 0x101, 0x102, 0x103, 0x104, 0x105,
                                        0x106, 0x200, 0x201, 0x202, 0x203, 0x204, 0x205, 0x206, 0x300, 0x7777 };
        int sent = 0, cmds = 0;
        for (int i = 0; i < 3000 && head + 4096 < VFMG_RING_BYTES; i++) {
            uint8_t body[512];
            size_t len = RND() % sizeof body;
            for (size_t k = 0; k < len; k++) body[k] = (uint8_t)RND();
            push(ops[RND() % (sizeof ops / sizeof ops[0])], (uint16_t)(RND() & 1), body, len);
            sent++;
            if (i % 16 == 0) kick();
            if (i % 50 == 0) {   /* random doorbell commands, some invalid */
                struct vfmg_vgpu_cmd c;
                c.type = (uint32_t)(RND() % 6);
                c.index = (uint32_t)RND();
                c.value = RND();
                c.reserved = RND() % 2;
                uint32_t ring = (uint32_t)(RND() % 2);
                struct drm_virtgpu_execbuffer e = { .flags = VIRTGPU_EXECBUF_RING_IDX, .size = sizeof c,
                    .command = (uintptr_t)&c, .fence_fd = -1, .ring_idx = ring };
                ioctl(fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, &e);   /* errors are expected */
                cmds++;
            }
        }
        kick();
        usleep(200000);
        struct vfmg_error_record er;
        memcpy(&er, ctrl + VFMG_OFF_ERROR, sizeof er);
        printf("G2: sent %d random messages and %d random doorbell commands; host recorded %u errors, context_lost=%u\n",
               sent, cmds, er.error_count, er.context_lost);
        return 0;
    }
    struct vfmg_caps hc;
    memcpy(&hc, ctrl + VFMG_OFF_CAPS, sizeof hc);
    printf("G1: host GPU \"%s\", macOS %u.%u, families 0x%llx\n", hc.device_name, hc.macos_major, hc.macos_minor,
           (unsigned long long)hc.gpu_families);

    /* P1 over T2: synchronous NOP round trips */
    double t0 = now();
    for (int i = 0; i < 1000; i++) sync_op(VFMG_OP_NOP, NULL, 0, "nop");
    printf("G1: sync round trip over virtio-gpu, warm: %.1f us average (1000 NOPs)\n", (now() - t0) * 1e6 / 1000);
    double cold = 0;
    for (int i = 0; i < 100; i++) {
        usleep(2000);   /* let the host stop polling: the doorbell path is exercised */
        double t = now();
        sync_op(VFMG_OP_NOP, NULL, 0, "nop");
        cold += now() - t;
    }
    printf("G1: sync round trip over virtio-gpu, cold (host idle): %.1f us average (100 NOPs)\n", cold * 1e6 / 100);

    memcpy(arena, src, src_len);
    struct vfmg_arena_register ar = { 0, 1, ARENA_BYTES };
    push(VFMG_OP_ARENA_REGISTER, 0, &ar, sizeof ar);
    struct vfmg_new_library nl = { H(VFMG_T_LIBRARY, 0), 1, 0, { 0, 0, 0, src_len } };
    sync_op(VFMG_OP_NEW_LIBRARY, &nl, sizeof nl, "new library");
    const char *names[2] = { "tri_vertex", "tri_fragment" };
    for (uint32_t i = 0; i < 2; i++) {
        uint8_t body[sizeof(struct vfmg_new_function) + 32] = {0};
        struct vfmg_new_function nf = { H(VFMG_T_FUNCTION, i), H(VFMG_T_LIBRARY, 0), (uint32_t)strlen(names[i]), 0 };
        memcpy(body, &nf, sizeof nf);
        memcpy(body + sizeof nf, names[i], strlen(names[i]));
        push(VFMG_OP_NEW_FUNCTION, 0, body, sizeof nf + strlen(names[i]));
    }
    struct vfmg_new_render_pipeline rp = { H(VFMG_T_RENDER_PIPELINE, 0), H(VFMG_T_FUNCTION, 0), H(VFMG_T_FUNCTION, 1),
        { VFMG_PIXEL_BGRA8_UNORM }, 0, 1 };
    sync_op(VFMG_OP_NEW_RENDER_PIPELINE, &rp, sizeof rp, "render pipeline");
    struct vfmg_new_texture nt = { H(VFMG_T_TEXTURE, 0), VFMG_PIXEL_BGRA8_UNORM, SIZE, SIZE, VFMG_USAGE_RENDER_TARGET,
        VFMG_STORAGE_SHARED, 0 };
    sync_op(VFMG_OP_NEW_TEXTURE, &nt, sizeof nt, "texture");
    struct vfmg_new_command_queue q = { H(VFMG_T_QUEUE, 0), 4 };
    push(VFMG_OP_NEW_COMMAND_QUEUE, 0, &q, sizeof q);
    struct vfmg_new_shared_event ne = { H(VFMG_T_SHARED_EVENT, 0), 0, 0 };
    push(VFMG_OP_NEW_SHARED_EVENT, 0, &ne, sizeof ne);
    struct vfmg_command_buffer cb = { H(VFMG_T_COMMAND_BUFFER, 0), H(VFMG_T_QUEUE, 0) };
    push(VFMG_OP_COMMAND_BUFFER, 0, &cb, sizeof cb);
    struct vfmg_render_encoder re;
    memset(&re, 0, sizeof re);
    re.handle = H(VFMG_T_RENDER_ENCODER, 0);
    re.command_buffer = H(VFMG_T_COMMAND_BUFFER, 0);
    re.color[0] = (struct vfmg_color_attachment){ H(VFMG_T_TEXTURE, 0), VFMG_LOAD_CLEAR, VFMG_STORE_STORE, { 0.1, 0.1, 0.1, 1.0 } };
    push(VFMG_OP_RENDER_ENCODER, 0, &re, sizeof re);

    uint8_t body[512] = {0};
    size_t o = sizeof(struct vfmg_render_encode);
    struct vfmg_rec_set_pipeline sp = { { VFMG_REC_SET_PIPELINE, sizeof sp, 0 }, H(VFMG_T_RENDER_PIPELINE, 0) };
    memcpy(body + o, &sp, sizeof sp); o += sizeof sp;
    struct vfmg_rec_set_vertex_bytes vb = { { VFMG_REC_SET_VERTEX_BYTES, sizeof vb + sizeof V, 0 }, 0, sizeof V };
    memcpy(body + o, &vb, sizeof vb); o += sizeof vb;
    memcpy(body + o, V, sizeof V); o += sizeof V;
    struct vfmg_rec_draw dr = { { VFMG_REC_DRAW, sizeof dr, 0 }, VFMG_PRIM_TRIANGLE, 1, 0, 3, 0, 0 };
    memcpy(body + o, &dr, sizeof dr); o += sizeof dr;
    struct vfmg_render_encode enc = { H(VFMG_T_RENDER_ENCODER, 0), 3, (uint32_t)(o - sizeof enc) };
    memcpy(body, &enc, sizeof enc);
    push(VFMG_OP_RENDER_ENCODE, 0, body, o);
    struct vfmg_handle_op end = { H(VFMG_T_RENDER_ENCODER, 0) };
    push(VFMG_OP_END_ENCODING, 0, &end, sizeof end);
    struct vfmg_encode_signal_event sig = { H(VFMG_T_COMMAND_BUFFER, 0), H(VFMG_T_SHARED_EVENT, 0), 1 };
    push(VFMG_OP_ENCODE_SIGNAL_EVENT, 0, &sig, sizeof sig);
    struct vfmg_handle_op commit = { H(VFMG_T_COMMAND_BUFFER, 0) };
    push(VFMG_OP_COMMIT, 0, &commit, sizeof commit);
    kick();

    /* Wait for the GPU through the event mirror (fence on WAIT_EVENT). */
    _Atomic uint64_t *mirror = (_Atomic uint64_t *)(ctrl + VFMG_OFF_EVENTS);
    while (atomic_load_explicit(mirror, memory_order_acquire) < 1) {
        int f = vgpu(VFMG_VGPU_WAIT_EVENT, 0, 1, 1);
        struct pollfd pfd = { .fd = f, .events = POLLIN };
        if (poll(&pfd, 1, 10000) <= 0) die("event wait timed out");
        close(f);
    }

    uint64_t out = 1u << 20;
    struct vfmg_texture_read tr = { H(VFMG_T_TEXTURE, 0), 0, 0, SIZE, SIZE, SIZE * 4, 0, { 0, 0, out, SIZE * SIZE * 4 } };
    sync_op(VFMG_OP_TEXTURE_READ, &tr, sizeof tr, "texture read");
    const uint8_t *px = arena + out;

    struct vfmg_error_record er;
    memcpy(&er, ctrl + VFMG_OFF_ERROR, sizeof er);
    if (er.sticky_status) { printf("G1 FAIL: executor rejected seq %llu op 0x%x status %u\n",
                                   (unsigned long long)er.failing_seq, er.failing_opcode, er.sticky_status); return 1; }

    /* Analytic reference (same as gpu/tests/native-triangle). */
    double P[3][2];
    for (int i = 0; i < 3; i++) { P[i][0] = (V[i * 6] + 1) / 2 * SIZE; P[i][1] = (1 - V[i * 6 + 1]) / 2 * SIZE; }
#define EDGE(a, b, x, y) ((P[b][0] - P[a][0]) * ((y) - P[a][1]) - (P[b][1] - P[a][1]) * ((x) - P[a][0]))
    double area = EDGE(0, 1, P[2][0], P[2][1]);
    double el[3] = { hypot(P[2][0] - P[1][0], P[2][1] - P[1][1]), hypot(P[0][0] - P[2][0], P[0][1] - P[2][1]),
                     hypot(P[1][0] - P[0][0], P[1][1] - P[0][1]) };
    int inside = 0, bad = 0, maxe = 0;
    for (int y = 0; y < SIZE; y++)
        for (int x = 0; x < SIZE; x++) {
            double cx = x + 0.5, cy = y + 0.5;
            double w[3] = { EDGE(1, 2, cx, cy) / area, EDGE(2, 0, cx, cy) / area, EDGE(0, 1, cx, cy) / area };
            int in = 1, outside = 0;
            for (int k = 0; k < 3; k++) {
                double d = w[k] * fabs(area) / el[k];
                if (d <= 1.0) in = 0;
                if (d < -1.0) outside = 1;
            }
            if (!in && !outside) continue;
            double e[3];
            for (int c = 0; c < 3; c++) e[c] = in ? w[0] * V[2 + c] + w[1] * V[8 + c] + w[2] * V[14 + c] : 0.1;
            inside += in;
            const uint8_t *q = px + (y * SIZE + x) * 4;
            int got[3] = { q[2], q[1], q[0] };
            for (int c = 0; c < 3; c++) {
                int d = abs(got[c] - (int)lround(e[c] * 255));
                if (d > maxe) maxe = d;
                if (d > 2) bad++;
            }
        }
    if (argc > 2) {
        FILE *f = fopen(argv[2], "wb");
        fprintf(f, "P6 %d %d 255\n", SIZE, SIZE);
        for (int i = 0; i < SIZE * SIZE; i++) { fputc(px[i * 4 + 2], f); fputc(px[i * 4 + 1], f); fputc(px[i * 4], f); }
        fclose(f);
    }
    printf("G1: inside=%d max_error=%d mismatches=%d\n", inside, maxe, bad);
    printf(bad == 0 && inside > 1000 ? "G1 PASS\n" : "G1 FAIL\n");
    return bad == 0 && inside > 1000 ? 0 : 1;
}
