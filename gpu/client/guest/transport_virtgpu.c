/* Guest transport for the vfm-gpu client: Linux virtio-gpu DRM (render node),
 * context type "vfm-gpu" (capset VFMG_CAPSET_ID, two rings: 0 kick, 1 wait).
 *
 * Blobs are host3d mappable blobs created with the client's blob ids; the
 * doorbell and the waits are EXECBUFFER commands (struct vfmg_vgpu_cmd) that
 * the host provider completes as fences (docs/gpu-remoting-poc.md).
 *
 * The same source builds for x86_64 (Proton under FEX) and aarch64; the DRM
 * UAPI structs below are the stable, architecture-independent layout.
 *
 * SPDX-License-Identifier: MIT
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "vfm_gpu_proto.h"
#include "vfmg_client.h"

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
struct drm_gem_close { uint32_t handle, pad; };
#define DRM_IOCTL_GEM_CLOSE _IOW(DRM_IOCTL_BASE, 0x09, struct drm_gem_close)
#define DRM_IOCTL_VIRTGPU_MAP _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x01, struct drm_virtgpu_map)
#define DRM_IOCTL_VIRTGPU_EXECBUFFER _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x02, struct drm_virtgpu_execbuffer)
#define DRM_IOCTL_VIRTGPU_GETPARAM _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x03, struct drm_virtgpu_getparam)
#define DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB \
    _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x0a, struct drm_virtgpu_resource_create_blob)
#define DRM_IOCTL_VIRTGPU_CONTEXT_INIT _IOWR(DRM_IOCTL_BASE, DRM_COMMAND_BASE + 0x0b, struct drm_virtgpu_context_init)
#define VIRTGPU_EXECBUF_FENCE_FD_OUT 0x02
#define VIRTGPU_EXECBUF_RING_IDX 0x04
#define VIRTGPU_BLOB_MEM_HOST3D 0x0002
#define VIRTGPU_BLOB_FLAG_USE_MAPPABLE 0x0001
#define VIRTGPU_CONTEXT_PARAM_CAPSET_ID 0x0001
#define VIRTGPU_CONTEXT_PARAM_NUM_RINGS 0x0002
#define VIRTGPU_PARAM_SUPPORTED_CAPSET_IDs 7

static int fd = -1;
static struct vfmg_transport t;

static int xioctl(unsigned long req, void *arg) {
    int r;
    do r = ioctl(fd, req, arg); while (r < 0 && (errno == EINTR || errno == EAGAIN));
    return r;
}

static uint32_t bo_of_blob[256];   /* GEM handle of each blob id (blob ids < 256) */

static void close_bo(uint32_t handle) {
    struct drm_gem_close c = { .handle = handle };
    xioctl(DRM_IOCTL_GEM_CLOSE, &c);
}

static void *add_blob(uint32_t blob_id, uint64_t size) {
    if (blob_id >= 256) return NULL;
    struct drm_virtgpu_resource_create_blob c = {
        .blob_mem = VIRTGPU_BLOB_MEM_HOST3D, .blob_flags = VIRTGPU_BLOB_FLAG_USE_MAPPABLE,
        .size = size, .blob_id = blob_id };
    if (xioctl(DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB, &c)) return NULL;
    struct drm_virtgpu_map m = { .handle = c.bo_handle };
    void *p = MAP_FAILED;
    if (!xioctl(DRM_IOCTL_VIRTGPU_MAP, &m))
        p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)m.offset);
    if (p == MAP_FAILED) { close_bo(c.bo_handle); return NULL; }
    bo_of_blob[blob_id] = c.bo_handle;
    return p;
}

/* The host has dropped the arena: unmap it and destroy the blob (the kernel unmaps
 * it from the device and unrefs it; the host frees the memory). */
static void remove_blob(uint32_t blob_id, void *base, uint64_t size) {
    if (blob_id >= 256 || !bo_of_blob[blob_id]) return;
    munmap(base, size);
    close_bo(bo_of_blob[blob_id]);
    bo_of_blob[blob_id] = 0;
}

/* Doorbell (ring 0, no fence) or a wait (ring 1, returns a sync-file fd). */
static int vgpu(uint32_t type, uint32_t index, uint64_t value, int fence) {
    struct vfmg_vgpu_cmd cmd = { .type = type, .index = index, .value = value };
    struct drm_virtgpu_execbuffer e = {
        .flags = VIRTGPU_EXECBUF_RING_IDX | (fence ? VIRTGPU_EXECBUF_FENCE_FD_OUT : 0),
        .size = sizeof cmd, .command = (uintptr_t)&cmd, .fence_fd = -1,
        .ring_idx = fence ? VFMG_VGPU_RING_WAIT : VFMG_VGPU_RING_KICK };
    if (xioctl(DRM_IOCTL_VIRTGPU_EXECBUFFER, &e)) return -1;
    return fence ? e.fence_fd : 0;
}

static void kick(void) { vgpu(VFMG_VGPU_KICK, 0, 0, 0); }

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

/* Fence wait for a host-side condition; 0 when the fence signalled. */
static int fence_wait(uint32_t type, uint32_t index, uint64_t value, int timeout_ms) {
    int f = vgpu(type, index, value, 1);
    if (f < 0) return -1;
    struct pollfd pfd = { .fd = f, .events = POLLIN };
    int r = poll(&pfd, 1, timeout_ms);
    close(f);
    return r > 0 ? 0 : -1;
}

/* A wait longer than this is reported once on stderr (Proton's log). */
#define SLOW_WAIT 2.0

static void report(const char *what, uint32_t slot, uint64_t want, uint64_t have) {
    uint64_t head = atomic_load((_Atomic uint64_t *)(t.ctrl + VFMG_OFF_RING_CTRL));
    uint64_t tail = atomic_load((_Atomic uint64_t *)(t.ctrl + VFMG_OFF_RING_CTRL + 128));
    uint32_t idle = atomic_load((_Atomic uint32_t *)(t.ctrl + VFMG_OFF_RING_CTRL + 136));
    struct vfmg_error_record e;
    memcpy(&e, t.ctrl + VFMG_OFF_ERROR, sizeof e);
    fprintf(stderr, "vfmg: still waiting for %s (slot %u: want %llu, have %llu; ring head %llu tail %llu, host_idle %u; "
            "host errors %u, first status %u at seq %llu op %#x, context lost %u)\n",
            what, slot, (unsigned long long)want, (unsigned long long)have, (unsigned long long)head,
            (unsigned long long)tail, idle, e.error_count, e.sticky_status, (unsigned long long)e.failing_seq,
            e.failing_opcode, e.context_lost);
}

/* The host's executor is gone (crashed, or the context is LOST): no reply will ever
 * come. DXMT cannot recover a lost device, so the game ends here instead of hanging. */
static void check_lost(void) {
    if (!atomic_load_explicit((_Atomic uint32_t *)(t.ctrl + VFMG_OFF_ERROR + 4), memory_order_acquire)) return;
    fprintf(stderr, "vfmg: the GPU executor on the host is gone (context lost); the program cannot continue\n");
    _exit(70);
}

static void wait_reply(uint32_t slot, uint64_t seq) {
    _Atomic uint64_t *done = (_Atomic uint64_t *)(t.ctrl + VFMG_OFF_SLOTS + slot * sizeof(struct vfmg_reply_slot));
    double start = now(), deadline = start + 200e-6;   /* short spin: most replies are fast */
    while (now() < deadline)
        if (atomic_load_explicit(done, memory_order_acquire) >= seq) return;
    int reported = 0;
    while (atomic_load_explicit(done, memory_order_acquire) < seq) {
        fence_wait(VFMG_VGPU_WAIT_REPLY, slot, seq, 10000);
        check_lost();
        if (!reported && now() - start > SLOW_WAIT) {
            report("a reply", slot, seq, atomic_load(done));
            reported = 1;
        }
    }
}

static void wait_space(uint64_t tail) {
    _Atomic uint64_t *tl = (_Atomic uint64_t *)(t.ctrl + VFMG_OFF_RING_CTRL + 128);
    double start = now();
    int reported = 0;
    while (atomic_load_explicit(tl, memory_order_acquire) < tail) {
        fence_wait(VFMG_VGPU_WAIT_SPACE, 0, tail, 10000);
        check_lost();
        if (!reported && now() - start > SLOW_WAIT) {
            report("ring space", 0, tail, atomic_load(tl));
            reported = 1;
        }
    }
}

static int wait_event(uint32_t slot, uint64_t value, int timeout_ms) {
    _Atomic uint64_t *m = (_Atomic uint64_t *)(t.ctrl + VFMG_OFF_EVENTS + 8 * slot);
    if (atomic_load_explicit(m, memory_order_acquire) >= value) return 0;
    fence_wait(VFMG_VGPU_WAIT_EVENT, slot, value, timeout_ms);
    check_lost();
    return atomic_load_explicit(m, memory_order_acquire) >= value ? 0 : -1;
}

/* Open the first render node that offers the vfm-gpu capset and create the context. */
struct vfmg_transport *vfmg_virtgpu_open(void (*set_event)(void *)) {
    for (int n = 128; n < 136 && fd < 0; n++) {
        char path[32];
        snprintf(path, sizeof path, "/dev/dri/renderD%d", n);
        fd = open(path, O_RDWR | O_CLOEXEC);
        if (fd < 0) continue;
        uint64_t caps = 0;
        struct drm_virtgpu_getparam gp = { VIRTGPU_PARAM_SUPPORTED_CAPSET_IDs, (uintptr_t)&caps };
        if (xioctl(DRM_IOCTL_VIRTGPU_GETPARAM, &gp) || !(caps & (1ull << VFMG_CAPSET_ID))) { close(fd); fd = -1; }
    }
    if (fd < 0) { fprintf(stderr, "vfmg: no virtio-gpu render node offers capset %u\n", VFMG_CAPSET_ID); return NULL; }
    struct drm_virtgpu_context_set_param params[2] = {
        { VIRTGPU_CONTEXT_PARAM_CAPSET_ID, VFMG_CAPSET_ID }, { VIRTGPU_CONTEXT_PARAM_NUM_RINGS, 2 } };
    struct drm_virtgpu_context_init ci = { .num_params = 2, .ctx_set_params = (uintptr_t)params };
    if (xioctl(DRM_IOCTL_VIRTGPU_CONTEXT_INIT, &ci)) { perror("vfmg: context init"); return NULL; }
    t.ctrl = add_blob(0, VFMG_CONTROL_BLOB_BYTES);
    if (!t.ctrl) { perror("vfmg: control blob"); return NULL; }
    t.add_blob = add_blob;
    t.remove_blob = remove_blob;
    t.kick = kick;
    t.wait_reply = wait_reply;
    t.wait_space = wait_space;
    t.wait_event = wait_event;
    t.set_event = set_event;
    return &t;
}
