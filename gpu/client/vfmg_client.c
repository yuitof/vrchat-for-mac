/* vfm-gpu protocol v1 client: DXMT's winemetal unix calls marshalled to the
 * host executor (docs/m10-dxmt-integration.md).
 *
 * Built two ways from this source:
 *  - guest: winemetal.so, the Wine unixlib behind DXMT's winemetal.dll
 *    (transport: virtio-gpu, gpu/client/transport_virtgpu.c);
 *  - host test loop: a native winemetal.dylib for DXMT's native d3d11.dylib
 *    (transport: named shared memory + pipe to vfm-gpu-executor).
 *
 * Mirrors gpu/executor/src/v1.rs: the same generated descriptor tables
 * (vfm_gpu_v1_tables.h), the same traversal order, the same reference
 * encoding. Guest pointers never travel: pointer fields carry references to
 * data appended to the message (INLINE) or to shared arena memory (ARENA).
 *
 * SPDX-License-Identifier: MIT
 */
#define _GNU_SOURCE   /* dladdr (vfmg_special.c) */
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "vfm_gpu_formats.h"
#include "vfm_gpu_proto.h"
#include "vfm_gpu_v1_tables.h"
#include "vfmg_client.h"

#define REF_INLINE (1ull << 56)
#define REF_ARENA (2ull << 56)
#define INLINE_MAX (32u << 10)       /* larger transfers go through arena memory */
#define ARENA_BYTES (64u << 20)
#define MAX_ARENAS 255
#define STATUS_SUCCESS 0
#define STATUS_NOT_SUPPORTED ((int32_t)0xC00000BB)
#define STATUS_UNSUCCESSFUL ((int32_t)0xC0000001)

static struct vfmg_transport *T;
static pthread_mutex_t ring_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t head, seq;
static uint32_t next_slot;
static __thread int my_slot = -1;

/* ---- arenas ------------------------------------------------------------------ */

/* A slot is free when base is NULL; size 0 with a base: being released. */
struct arena { uint8_t *base; uint64_t size, used; uint32_t blob; };
static struct arena arenas[MAX_ARENAS];
static uint32_t narenas;            /* slots in use or used before (high-water mark) */
static uint32_t next_blob = 1;
static pthread_mutex_t arena_lock = PTHREAD_MUTEX_INITIALIZER;

static uint64_t round_page(uint64_t n) { return (n + VFMG_PAGE - 1) & ~(uint64_t)(VFMG_PAGE - 1); }

/* Arena memory is reused once the host reports that Metal freed the buffer built on
 * it (ARENA_RECLAIM). Only ranges this client handed out for buffers are reused, each
 * exactly once, whatever the host reports. */
struct extent { uint32_t arena; uint64_t off, len; };
struct extents { struct extent *v; size_t n, cap; };
static struct extents free_list;   /* sorted by (arena, off), coalesced */
static struct extents buffer_mem;  /* ranges currently backing buffers */
static uint32_t allocs_since_reclaim;
static uint64_t released_arenas, released_bytes;   /* statistics */

static void ext_insert(struct extents *e, size_t i, struct extent x) {
    if (e->n == e->cap) { e->cap = e->cap ? e->cap * 2 : 64; e->v = realloc(e->v, e->cap * sizeof *e->v); }
    memmove(e->v + i + 1, e->v + i, (e->n - i) * sizeof *e->v);
    e->v[i] = x;
    e->n++;
}
static void ext_remove(struct extents *e, size_t i) {
    memmove(e->v + i, e->v + i + 1, (e->n - i - 1) * sizeof *e->v);
    e->n--;
}

/* Return a range to the free list, merging with its neighbours (arena_lock held). */
static void free_range(struct extent x) {
    size_t i = 0;
    while (i < free_list.n && (free_list.v[i].arena < x.arena ||
                               (free_list.v[i].arena == x.arena && free_list.v[i].off < x.off))) i++;
    if (i > 0 && free_list.v[i - 1].arena == x.arena && free_list.v[i - 1].off + free_list.v[i - 1].len == x.off) {
        free_list.v[i - 1].len += x.len;
        if (i < free_list.n && free_list.v[i].arena == x.arena && x.off + x.len == free_list.v[i].off) {
            free_list.v[i - 1].len += free_list.v[i].len;
            ext_remove(&free_list, i);
        }
        return;
    }
    if (i < free_list.n && free_list.v[i].arena == x.arena && x.off + x.len == free_list.v[i].off) {
        free_list.v[i].off = x.off;
        free_list.v[i].len += x.len;
        return;
    }
    ext_insert(&free_list, i, x);
}

/* A buffer's range is no longer in use (arena_lock held): reuse it if it is ours. */
static void release_buffer_mem(uint32_t arena, uint64_t off, uint64_t len) {
    for (size_t i = 0; i < buffer_mem.n; i++)
        if (buffer_mem.v[i].arena == arena && buffer_mem.v[i].off == off && buffer_mem.v[i].len == round_page(len)) {
            struct extent x = buffer_mem.v[i];
            ext_remove(&buffer_mem, i);
            free_range(x);
            return;
        }
}

static void release_idle_arenas(void);

/* Pull the ranges the host has seen freed (one synchronous message). */
static void reclaim(void) {
    uint64_t zero = 0;
    const uint8_t *reply;
    uint32_t len;
    if (vfmg_send_ex(VFMG_OP_ARENA_RECLAIM, VFMG_F_SYNC, &zero, sizeof zero, NULL, 0, &reply, &len)) return;
    pthread_mutex_lock(&arena_lock);
    for (uint32_t o = 0; o + 24 <= len; o += 24) {
        uint32_t arena;
        uint64_t off, l;
        memcpy(&arena, reply + o, 4);
        memcpy(&off, reply + o + 8, 8);
        memcpy(&l, reply + o + 16, 8);
        release_buffer_mem(arena, off, l);
    }
    allocs_since_reclaim = 0;
    pthread_mutex_unlock(&arena_lock);
    release_idle_arenas();
}

/* Whether everything handed out from arena i is back on the free list (lock held). */
static int arena_idle(uint32_t i) {
    if (!arenas[i].used) return 1;
    for (size_t k = 0; k < free_list.n; k++)
        if (free_list.v[k].arena == i)   /* the first extent of the arena (sorted, coalesced) */
            return free_list.v[k].off == 0 && free_list.v[k].len >= arenas[i].used;
    return 0;
}

/* Give idle arenas back, keeping one as a spare: the host drops its reference
 * (ARENA_UNREGISTER), then the blob is unmapped and destroyed, and the host frees
 * the memory once no Metal buffer uses it either. */
static void release_idle_arenas(void) {
    if (!T->remove_blob) return;
    struct arena dead[8];
    uint32_t ids[8], n = 0;
    int spare = 0;
    pthread_mutex_lock(&arena_lock);
    for (uint32_t i = 0; i < narenas && n < 8; i++) {
        if (!arenas[i].base || !arenas[i].size || !arena_idle(i)) continue;
        if (!spare && arenas[i].size == ARENA_BYTES) { spare = 1; continue; }   /* never a big one */
        for (size_t k = free_list.n; k-- > 0;)
            if (free_list.v[k].arena == i) ext_remove(&free_list, k);
        dead[n] = arenas[i];
        ids[n++] = i;
        arenas[i].size = arenas[i].used = 0;            /* being released: skipped by allocation */
    }
    pthread_mutex_unlock(&arena_lock);
    for (uint32_t k = 0; k < n; k++) {
        struct vfmg_arena_unregister u = { ids[k], 0 };
        vfmg_send(VFMG_OP_ARENA_UNREGISTER, VFMG_F_SYNC, &u, sizeof u, NULL, 0);
        T->remove_blob(dead[k].blob, dead[k].base, dead[k].size);
        pthread_mutex_lock(&arena_lock);
        arenas[ids[k]] = (struct arena){ 0 };
        released_arenas++;
        released_bytes += dead[k].size;
        pthread_mutex_unlock(&arena_lock);
    }
}

/* A blob id no live or releasing arena uses, cycling (the host may still be
 * destroying a recently released blob of the same id); 0 if none (lock held). */
static uint32_t pick_blob(void) {
    for (uint32_t tries = 0; tries < MAX_ARENAS; tries++) {
        uint32_t b = next_blob;
        next_blob = next_blob % (MAX_ARENAS - 1) + 1;     /* 1..254 */
        int used = 0;
        for (uint32_t i = 0; i < narenas && !used; i++) used = arenas[i].base && arenas[i].blob == b;
        if (!used) return b;
    }
    return 0;
}

/* First fit from the free list (arena_lock held). */
static int take_free(uint64_t len, struct extent *out) {
    for (size_t i = 0; i < free_list.n; i++)
        if (free_list.v[i].len >= len) {
            *out = (struct extent){ free_list.v[i].arena, free_list.v[i].off, len };
            free_list.v[i].off += len;
            free_list.v[i].len -= len;
            if (!free_list.v[i].len) ext_remove(&free_list, i);
            return 1;
        }
    return 0;
}

/* Allocate page-aligned arena memory; returns the client pointer and the reference.
 * `for_buffer`: the range backs a buffer and comes back through ARENA_RECLAIM. */
static void *arena_alloc_ex(uint64_t len, uint64_t *ref, int for_buffer) {
    len = round_page(len ? len : 1);
    if (for_buffer && ++allocs_since_reclaim >= 64) reclaim();   /* keep the free list fresh */
    pthread_mutex_lock(&arena_lock);
    struct extent x;
    int found = take_free(len, &x);
    if (!found) {
        for (uint32_t i = 0; i < narenas && !found; i++)
            if (arenas[i].base && arenas[i].size - arenas[i].used >= len) {
                x = (struct extent){ i, arenas[i].used, len };
                arenas[i].used += len;
                found = 1;
            }
    }
    if (!found && for_buffer && allocs_since_reclaim) {
        pthread_mutex_unlock(&arena_lock);
        reclaim();                                   /* before growing: freed ranges may fit */
        pthread_mutex_lock(&arena_lock);
        found = take_free(len, &x);
    }
    if (!found) {
        uint32_t id = 0;
        while (id < narenas && arenas[id].base) id++;     /* a released slot, or a new one */
        uint32_t blob = pick_blob();
        if (id == MAX_ARENAS || !blob) { pthread_mutex_unlock(&arena_lock); return NULL; }
        uint64_t size = len > ARENA_BYTES ? len : ARENA_BYTES;
        uint8_t *base = T->add_blob(blob, size);
        if (!base) { pthread_mutex_unlock(&arena_lock); return NULL; }
        arenas[id] = (struct arena){ base, size, len, blob };
        if (id == narenas) narenas++;
        x = (struct extent){ id, 0, len };
        struct vfmg_arena_register r = { id, blob, size };
        pthread_mutex_unlock(&arena_lock);
        vfmg_send(VFMG_OP_ARENA_REGISTER, 0, &r, sizeof r, NULL, 0);
        pthread_mutex_lock(&arena_lock);
    }
    if (for_buffer) ext_insert(&buffer_mem, buffer_mem.n, x);
    *ref = REF_ARENA | ((uint64_t)x.arena << 40) | x.off;
    pthread_mutex_unlock(&arena_lock);
    return arenas[x.arena].base + x.off;
}

static void *arena_alloc(uint64_t len, uint64_t *ref) { return arena_alloc_ex(len, ref, 0); }

/* Diagnostics: arenas mapped, bytes they hold, bytes free for reuse, ranges backing buffers. */
void vfmg_arena_stats(uint32_t *n, uint64_t *mapped, uint64_t *free_bytes, uint64_t *buffers) {
    pthread_mutex_lock(&arena_lock);
    *n = 0;
    *mapped = *free_bytes = 0;
    for (uint32_t i = 0; i < narenas; i++) {
        if (!arenas[i].base) continue;
        ++*n;
        *mapped += arenas[i].size;
        *free_bytes += arenas[i].size - arenas[i].used;
    }
    for (size_t i = 0; i < free_list.n; i++) *free_bytes += free_list.v[i].len;
    *buffers = buffer_mem.n;
    pthread_mutex_unlock(&arena_lock);
}

/* A buffer creation failed: its substituted memory is free again. */
static void arena_free_buffer(uint64_t ref, uint64_t len) {
    pthread_mutex_lock(&arena_lock);
    release_buffer_mem((uint32_t)((ref >> 40) & 0xffff), ref & ((1ull << 40) - 1), len);
    pthread_mutex_unlock(&arena_lock);
}

/* Return memory from arena_alloc() (not a buffer's) to the free list. */
static void arena_free(uint64_t ref, uint64_t len) {
    pthread_mutex_lock(&arena_lock);
    free_range((struct extent){ (uint32_t)((ref >> 40) & 0xffff), ref & ((1ull << 40) - 1), round_page(len ? len : 1) });
    pthread_mutex_unlock(&arena_lock);
}

/* Arenas given back to the host so far (count, bytes). */
void vfmg_arena_released(uint64_t *n, uint64_t *bytes) {
    pthread_mutex_lock(&arena_lock);
    *n = released_arenas;
    *bytes = released_bytes;
    pthread_mutex_unlock(&arena_lock);
}

/* Reference of client memory that lies inside an arena, or 0. */
static uint64_t arena_ref_of(const void *p, uint64_t len) {
    for (uint32_t i = 0; i < narenas; i++) {
        const uint8_t *b = arenas[i].base;
        if (!b || !arenas[i].size) continue;
        if ((const uint8_t *)p >= b && (const uint8_t *)p + len <= b + arenas[i].size)
            return REF_ARENA | ((uint64_t)i << 40) | (uint64_t)((const uint8_t *)p - b);
    }
    return 0;
}

/* ---- ring ---------------------------------------------------------------------- */

static int slot_of_thread(void) {
    if (my_slot < 0) my_slot = (int)(__atomic_fetch_add(&next_slot, 1, __ATOMIC_RELAXED) % VFMG_REPLY_SLOTS);
    return my_slot;
}

static void ring_write(uint16_t op, uint16_t flags, uint32_t slot, const void *a, size_t alen, const void *b,
                       size_t blen, uint64_t *out_seq) {
    size_t size = (sizeof(struct vfmg_msg) + alen + blen + 15) & ~(size_t)15;
    uint8_t *ring = T->ctrl + VFMG_OFF_RING_DATA;
    _Atomic uint64_t *tail = (_Atomic uint64_t *)(T->ctrl + VFMG_OFF_RING_CTRL + 128);
    for (;;) {
        size_t off = head % VFMG_RING_BYTES;
        size_t need = size + (off + size > VFMG_RING_BYTES ? VFMG_RING_BYTES - off : 0);
        if (head + need - atomic_load_explicit(tail, memory_order_acquire) <= VFMG_RING_BYTES) break;
        T->kick();
        T->wait_space(head + need - VFMG_RING_BYTES);
    }
    size_t off = head % VFMG_RING_BYTES;
    if (off + size > VFMG_RING_BYTES) {            /* continue at the ring start */
        size_t rest = VFMG_RING_BYTES - off;
        if (rest >= sizeof(struct vfmg_msg)) {     /* a pad message; a smaller rest is skipped implicitly */
            struct vfmg_msg pad = { (uint32_t)rest, 0, VFMG_F_PAD, 0, 0, 0 };
            memcpy(ring + off, &pad, sizeof pad);
        }
        head += rest;
        off = 0;
    }
    struct vfmg_msg m = { (uint32_t)size, op, flags, ++seq, slot, 0 };
    memcpy(ring + off, &m, sizeof m);
    if (alen) memcpy(ring + off + sizeof m, a, alen);
    if (blen) memcpy(ring + off + sizeof m + alen, b, blen);
    memset(ring + off + sizeof m + alen + blen, 0, size - sizeof m - alen - blen);
    head += size;
    if (out_seq) *out_seq = m.seq;
    atomic_store_explicit((_Atomic uint64_t *)(T->ctrl + VFMG_OFF_RING_CTRL), head, memory_order_seq_cst);
}

/* Send one message (params `a` + extra `b`); for SYNC, wait and return the reply. */
int vfmg_send(uint16_t op, uint16_t flags, const void *a, size_t alen, const void *b, size_t blen) {
    return vfmg_send_ex(op, flags, a, alen, b, blen, NULL, NULL);
}

/* ---- client statistics ---------------------------------------------------------
 * Enabled when $HOME/.local/state/vfm/client-stats exists (games' environments are hard
 * to reach through Steam): every 5 s, the synchronous waits per message type (count,
 * mean and worst wait) are appended to $HOME/.local/state/vfm/client-stats.log. */
#include <time.h>
#include <unistd.h>
static int stats_on = -1;
static pthread_mutex_t stats_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { uint64_t n, ns, max; } stats_wait[0x1000 + 256];
static uint64_t stats_since;
static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + ts.tv_nsec;
}
static void stats_record(uint16_t op, uint64_t ns) {
    if (stats_on < 0) {
        char path[512];
        const char *home = getenv("HOME");
        snprintf(path, sizeof path, "%s/.local/state/vfm/client-stats", home ? home : "/tmp");
        FILE *f = fopen(path, "r");
        stats_on = f != NULL;
        if (f) fclose(f);
        stats_since = now_ns();
    }
    if (!stats_on) return;
    unsigned i = op >= 0x1000 ? 0x1000 + (op - 0x1000) % 256 : op % 0x1000;
    pthread_mutex_lock(&stats_lock);
    stats_wait[i].n++;
    stats_wait[i].ns += ns;
    if (ns > stats_wait[i].max) stats_wait[i].max = ns;
    uint64_t t = now_ns();
    if (t - stats_since >= 5000000000ull) {
        char path[512];
        const char *home = getenv("HOME");
        snprintf(path, sizeof path, "%s/.local/state/vfm/client-stats.log", home ? home : "/tmp");
        FILE *f = fopen(path, "a");
        if (f) {
            double secs = (t - stats_since) / 1e9;
            fprintf(f, "--- %.1f s, pid %d\n", secs, (int)getpid());
            for (unsigned k = 0; k < sizeof stats_wait / sizeof *stats_wait; k++) {
                if (!stats_wait[k].n) continue;
                const char *name = k >= 0x1000 && k - 0x1000 < VFMG_V1_CALLS ? vfmg_v1_calls[k - 0x1000].name : "control";
                fprintf(f, "%-48s %8.1f/s  mean %7.1f us  max %8.1f us\n", name ? name : "?", stats_wait[k].n / secs,
                        stats_wait[k].ns / 1e3 / stats_wait[k].n, stats_wait[k].max / 1e3);
            }
            fclose(f);
        }
        memset(stats_wait, 0, sizeof stats_wait);
        stats_since = t;
    }
    pthread_mutex_unlock(&stats_lock);
}

int vfmg_send_ex(uint16_t op, uint16_t flags, const void *a, size_t alen, const void *b, size_t blen,
                 const uint8_t **reply, uint32_t *reply_len) {
    uint32_t slot = (flags & VFMG_F_SYNC) ? (uint32_t)slot_of_thread() : 0;
    uint64_t s;
    pthread_mutex_lock(&ring_lock);
    ring_write(op, flags, slot, a, alen, b, blen, &s);
    pthread_mutex_unlock(&ring_lock);
    _Atomic uint32_t *idle = (_Atomic uint32_t *)(T->ctrl + VFMG_OFF_RING_CTRL + 136);
    /* Dekker handshake with the host (it stores host_idle, fences, then reads head): the
     * head store above must be visible before host_idle is read, or both sides wait and
     * the doorbell is never rung. An explicit full fence: under FEX, x86 code's seq_cst
     * store (xchg) did not keep the following load from passing it (VRChat froze with
     * unprocessed messages and host_idle 1). GCC's seq_cst fence on x86-64 is a locked
     * RMW like that xchg, so x86-64 uses mfence, which FEX maps to a full barrier. */
#if defined(__x86_64__)
    __asm__ volatile("mfence" ::: "memory");
#else
    atomic_thread_fence(memory_order_seq_cst);
#endif
    if (atomic_load_explicit(idle, memory_order_seq_cst)) T->kick();
    if (!(flags & VFMG_F_SYNC)) return 0;
    uint64_t t0 = stats_on ? now_ns() : 0;
    T->wait_reply(slot, s);
    if (stats_on) stats_record(op, now_ns() - t0);
    else if (stats_on < 0) stats_record(op, 0);
    uint8_t *sl = T->ctrl + VFMG_OFF_SLOTS + slot * sizeof(struct vfmg_reply_slot);
    if (reply) *reply = sl + 64;
    if (reply_len) *reply_len = *(volatile uint32_t *)(sl + 12);
    return (int)*(volatile uint32_t *)(sl + 8);
}

/* ---- handles --------------------------------------------------------------------- */

/* Handles are numbered by a 64-bit counter per type and never reused: the low 32 bits are the
 * index, the next 24 bits + 1 the generation, so a handle stays unique after the index wraps
 * (the host limits live objects, not indices). */
static uint64_t next_index[256];
static uint64_t new_handle(uint16_t type) {
    uint64_t n = __atomic_fetch_add(&next_index[type & 0xff], 1, __ATOMIC_RELAXED);
    return VFMG_HANDLE_MAKE(type, 1 + ((n >> 32) % 0xffffffu), (uint32_t)n);
}

/* ---- guest autorelease pools ------------------------------------------------------
 * Non-owned results (getters) stay valid until the guest pool that received them
 * drains; the host keeps a pool reference for each until told. Pools nest per thread. */

struct pool { uint64_t handle; uint64_t *held; size_t n, cap; struct pool *outer; };
static __thread struct pool *pools;

static void pool_push(uint64_t handle) {
    struct pool *p = calloc(1, sizeof *p);
    p->handle = handle;
    p->outer = pools;
    pools = p;
}

static void pool_hold(uint64_t h) {
    struct pool *p = pools;
    if (!p) return;              /* no pool: the reference lives as long as the process (as natively) */
    if (p->n == p->cap) { p->cap = p->cap ? p->cap * 2 : 16; p->held = realloc(p->held, p->cap * 8); }
    p->held[p->n++] = h;
}

/* Releasing `handle`: if it is a pool of this thread, drain it (and any inner pools). */
static void pool_release(uint64_t handle) {
    struct pool *p = pools;
    while (p && p->handle != handle) p = p->outer;
    if (!p) return;
    for (;;) {
        struct pool *top = pools;
        pools = top->outer;
        if (top->n) vfmg_send(VFMG_OP_AUTORELEASE_DRAIN, 0, top->held, top->n * 8, NULL, 0);
        int last = top == p;
        free(top->held);
        free(top);
        if (last) break;
    }
}

/* ---- marshalling ------------------------------------------------------------------ */

struct buf { uint8_t *p; size_t len, cap; };
static size_t buf_add(struct buf *b, const void *src, size_t len) {
    size_t off = (b->len + 7) & ~(size_t)7;
    if (off + len > b->cap) {
        b->cap = (off + len) * 2 + 4096;
        b->p = realloc(b->p, b->cap);
    }
    memset(b->p + b->len, 0, off - b->len);
    if (src) memcpy(b->p + off, src, len);
    else memset(b->p + off, 0, len);
    b->len = off + len;
    return off;
}

static uint64_t rd(const uint8_t *p, unsigned w) { uint64_t v = 0; memcpy(&v, p, w); return v; }
static void wr64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

/* An output the reply will carry, in host order. */
struct out { void *dst; size_t len; const uint8_t *orig; const struct vfmg_v1_struct *st; uint64_t arena_ptr_fix; };
struct marshal {
    struct buf extra;
    struct out outs[64];
    int nouts;
    void *temp_out[16]; void *temp_dst[16]; size_t temp_len[16]; int ntemp;   /* arena-routed outputs */
    int must_sync;
    struct { uint8_t *field; uint64_t handle; } created[64];
    int ncreated;
    struct { uint8_t *guest_field; void *value; uint64_t ref, len; } arena_fixups[8];
    int nfix;
};

static int marshal_struct(struct marshal *m, uint8_t *copy, const struct vfmg_v1_desc *d, uint32_t n,
                          uint8_t *guest_struct);
int32_t vfmg_unix_call(unsigned code, void *params);

/* Length of a BYTES field (UINT64_MAX if invalid), mirroring the executor: a length
 * field, a texture region sized by the texture's pixel format (one query), or a
 * function constant's data type. */
static uint64_t special_len(const struct vfmg_v1_desc *d, const uint8_t *copy) {
    if (d->len_offset == VFMG_LEN_BY_DATA_TYPE) {
        uint32_t n = vfmg_data_type_size((uint32_t)rd(copy + d->arg, 2));
        return n ? n : UINT64_MAX;
    }
    if (d->len_offset == VFMG_LEN_TEXTURE_REGION) {
        static int pixel_format = -1;
        if (pixel_format < 0)
            for (unsigned i = 0; i < VFMG_V1_CALLS; i++)
                if (vfmg_v1_calls[i].name && !strcmp(vfmg_v1_calls[i].name, "_MTLTexture_pixelFormat")) pixel_format = (int)i;
        uint64_t q[2] = { rd(copy + d->arg, 8), 0 };
        if (pixel_format < 0 || vfmg_unix_call((unsigned)pixel_format, q)) return UINT64_MAX;
        uint64_t n = vfmg_region_bytes((uint32_t)q[1], rd(copy + VFMG_REGION_WIDTH, 8), rd(copy + VFMG_REGION_HEIGHT, 8),
                                       rd(copy + VFMG_REGION_DEPTH, 8), rd(copy + VFMG_REGION_BYTES_PER_ROW, 8),
                                       rd(copy + VFMG_REGION_BYTES_PER_IMAGE, 8));
        return n ? n : UINT64_MAX;
    }
    return rd(copy + d->len_offset, d->len_width);
}
static void *bounce_alloc(uint64_t len, uint64_t *ref);   /* vfmg_special.c */
static void bounce_begin(void);

/* Process one descriptor on `copy` (the wire copy of a struct whose guest
 * original is `guest`). */
static int marshal_field(struct marshal *m, uint8_t *copy, const struct vfmg_v1_desc *d, uint8_t *guest) {
    uint8_t *f = copy + d->offset;
    uint64_t v = rd(f, 8);
    switch (d->kind) {
    case VFMG_K_HANDLE_IN: case VFMG_K_HANDLE_IN_OPT: case VFMG_K_MUST_BE_ZERO: case VFMG_K_ENUM: case VFMG_K_RANGE:
        return 0;
    case VFMG_K_HANDLE_OUT: {
        if (m->ncreated == 64) return -1;
        uint64_t h = new_handle(d->arg);
        wr64(f, h);
        m->created[m->ncreated].field = guest + d->offset;
        m->created[m->ncreated++].handle = h;
        return 0;
    }
    case VFMG_K_PTR_IN: case VFMG_K_PTR_INOUT: case VFMG_K_PTR_OUT: {
        if (!v) return 0;
        const struct vfmg_v1_struct *st = &vfmg_v1_structs[d->arg];
        uint8_t *src = (uint8_t *)(uintptr_t)v;
        size_t off;
        if (d->kind == VFMG_K_PTR_OUT) {
            off = buf_add(&m->extra, NULL, 0);
        } else {
            off = buf_add(&m->extra, src, st->size);
            /* nested descriptors operate on the copy inside the extra buffer */
            uint8_t *tmp = malloc(st->size);
            memcpy(tmp, m->extra.p + off, st->size);
            if (marshal_struct(m, tmp, st->desc, st->ndesc, src)) { free(tmp); return -1; }
            memcpy(m->extra.p + off, tmp, st->size);
            free(tmp);
        }
        if (d->kind != VFMG_K_PTR_IN) {
            if (m->nouts == 64) return -1;
            m->outs[m->nouts++] = (struct out){ src, st->size, NULL, st, 0 };
            m->must_sync = 1;
        }
        wr64(f, REF_INLINE | off);
        return 0;
    }
    case VFMG_K_BYTES_IN: case VFMG_K_BYTES_OUT: {
        if (!v) return 0;
        uint64_t len = special_len(d, copy);
        if (len == UINT64_MAX) return -1;
        void *src = (void *)(uintptr_t)v;
        if (d->kind == VFMG_K_BYTES_IN) {
            if (len > INLINE_MAX) {
                uint64_t ref;
                void *tmp = bounce_alloc(len, &ref);
                if (!tmp) return -1;
                memcpy(tmp, src, len);
                wr64(f, ref);
                m->must_sync = 1;
            } else {
                wr64(f, REF_INLINE | buf_add(&m->extra, src, len));
            }
        } else {
            m->must_sync = 1;
            uint64_t ref = arena_ref_of(src, len);
            if (ref) { wr64(f, ref); return 0; }       /* host writes straight into the arena */
            if (len > INLINE_MAX) {
                void *tmp = bounce_alloc(len, &ref);
                if (!tmp) return -1;
                if (m->ntemp == 16) return -1;
                m->temp_out[m->ntemp] = tmp; m->temp_dst[m->ntemp] = src; m->temp_len[m->ntemp++] = len;
                wr64(f, ref);
            } else {
                if (m->nouts == 64) return -1;
                m->outs[m->nouts++] = (struct out){ src, len, NULL, NULL, 0 };
                wr64(f, REF_INLINE);                   /* nonzero: present */
            }
        }
        return 0;
    }
    case VFMG_K_STRING_IN: {
        if (!v) return 0;
        const char *s = (const char *)(uintptr_t)v;
        size_t n = strnlen(s, d->arg);
        if (n == d->arg) return -1;
        wr64(f, REF_INLINE | buf_add(&m->extra, s, n + 1));
        return 0;
    }
    case VFMG_K_HANDLE_ARRAY_IN: {
        uint64_t count = rd(copy + d->len_offset, d->len_width);
        if (!v || !count) return 0;
        wr64(f, REF_INLINE | buf_add(&m->extra, (void *)(uintptr_t)v, count * 8));
        return 0;
    }
    case VFMG_K_STRUCT_ARRAY_IN: {
        uint64_t count = rd(copy + d->len_offset, d->len_width);
        if (!v || !count) return 0;
        const struct vfmg_v1_struct *st = &vfmg_v1_structs[d->arg];
        uint8_t *src = (uint8_t *)(uintptr_t)v;
        size_t off = buf_add(&m->extra, src, count * st->size);
        for (uint64_t i = 0; i < count; i++) {
            uint8_t *tmp = malloc(st->size);
            memcpy(tmp, m->extra.p + off + i * st->size, st->size);
            if (marshal_struct(m, tmp, st->desc, st->ndesc, src + i * st->size)) { free(tmp); return -1; }
            memcpy(m->extra.p + off + i * st->size, tmp, st->size);
            free(tmp);
        }
        wr64(f, REF_INLINE | off);
        return 0;
    }
    case VFMG_K_ARENA_MEMORY: {
        uint64_t len = rd(copy + d->len_offset, d->len_width);
        /* WMTBufferInfo: options follow length; private storage needs no client memory */
        uint64_t options = rd(copy + 8, 8);
        if (!v && (options & 0x30) == 0x20) return 0;
        uint64_t ref = v ? arena_ref_of((void *)(uintptr_t)v, len) : 0;
        if (!ref && m->nfix == 8) return -1;
        if (!ref) {
            /* memory the host cannot see (or none): substitute arena memory; DXMT maps
             * through the pointer newBuffer returns (patches/dxmt/0001) */
            void *mem = arena_alloc_ex(len, &ref, 1);
            if (!mem) return -1;
            m->arena_fixups[m->nfix].guest_field = guest + d->offset;
            m->arena_fixups[m->nfix].ref = ref;
            m->arena_fixups[m->nfix].len = len;
            m->arena_fixups[m->nfix++].value = mem;
            m->must_sync = 1;
        }
        wr64(f, ref);
        return 0;
    }
    }
    return -1;
}

static int marshal_struct(struct marshal *m, uint8_t *copy, const struct vfmg_v1_desc *d, uint32_t n,
                          uint8_t *guest_struct) {
    for (uint32_t i = 0; i < n; i++)
        if (marshal_field(m, copy, &d[i], guest_struct)) return -1;
    return 0;
}

/* Copy a returned struct back into guest memory, keeping the guest's own
 * values in every descriptor field (pointers, handles). */
static void copy_back_struct(uint8_t *guest, const uint8_t *reply, const struct vfmg_v1_struct *st) {
    uint8_t *keep = malloc(st->size);
    memcpy(keep, guest, st->size);
    memcpy(guest, reply, st->size);
    for (uint32_t i = 0; i < st->ndesc; i++) {
        if (st->desc[i].kind == VFMG_K_ENUM || st->desc[i].kind == VFMG_K_RANGE) continue;   /* values */
        unsigned w = st->desc[i].kind == VFMG_K_MUST_BE_ZERO ? 4 : 8;
        memcpy(guest + st->desc[i].offset, keep + st->desc[i].offset, w);
    }
    free(keep);
}

static int32_t special_call(unsigned code, void *params);

static int32_t generic_call(unsigned code, void *params) {
    const struct vfmg_v1_call *c = &vfmg_v1_calls[code];
    struct marshal m;
    memset(&m, 0, sizeof m);
    bounce_begin();
    uint8_t *copy = malloc(c->params_size);
    memcpy(copy, params, c->params_size);
    if (marshal_struct(&m, copy, c->desc, c->ndesc, params)) {
        fprintf(stderr, "vfmg: cannot marshal %s\n", c->name);
        free(copy); free(m.extra.p);
        return STATUS_NOT_SUPPORTED;
    }
    int sync = (c->flags & VFMG_CF_SYNC) || m.must_sync;
    uint64_t created_mask = ~0ull;  /* async: creation is assumed; failures surface on later use */
    const uint8_t *reply = NULL;
    uint32_t reply_len = 0;
    int st = vfmg_send_ex(VFMG_OP_V1_BASE + code, sync ? VFMG_F_SYNC : 0, copy, c->params_size, m.extra.p, m.extra.len,
                          &reply, &reply_len);
    if (sync) {
        if (st) {
            fprintf(stderr, "vfmg: %s failed with status %d\n", c->name, st);
        } else if (reply_len >= c->params_size) {
            /* params: take the reply, keep the guest's own descriptor fields */
            uint8_t *keep = malloc(c->params_size);
            memcpy(keep, params, c->params_size);
            memcpy(params, reply, c->params_size);
            for (uint32_t i = 0; i < c->ndesc; i++) {
                if (c->desc[i].kind == VFMG_K_ENUM || c->desc[i].kind == VFMG_K_RANGE) continue;
                unsigned w = c->desc[i].kind == VFMG_K_MUST_BE_ZERO ? 4 : 8;
                memcpy((uint8_t *)params + c->desc[i].offset, keep + c->desc[i].offset, w);
            }
            free(keep);
            size_t off = c->params_size;
            for (int i = 0; i < m.nouts; i++) {
                if (off + m.outs[i].len > reply_len) break;
                if (m.outs[i].st) copy_back_struct(m.outs[i].dst, reply + off, m.outs[i].st);
                else memcpy(m.outs[i].dst, reply + off, m.outs[i].len);
                off += m.outs[i].len;
            }
            for (int i = 0; i < m.ntemp; i++) memcpy(m.temp_dst[i], m.temp_out[i], m.temp_len[i]);
            /* which new handles the host actually created (nil results stay 0) */
            if (m.ncreated && off + 8 <= reply_len) memcpy(&created_mask, reply + off, 8);
        }
    }
    /* outputs the protocol defines: new handles and substituted buffer memory */
    for (int i = 0; i < m.ncreated; i++) {
        uint64_t h = m.created[i].handle;
        if ((sync && st) || !(created_mask >> i & 1)) h = 0;
        if (h && !(c->flags & VFMG_CF_OWNED)) pool_hold(h);
        memcpy(m.created[i].field, &h, 8);
    }
    /* substituted buffer memory: handed to the guest, or free again if nothing was created */
    int all_created = !(sync && st);
    for (int i = 0; i < m.ncreated; i++) all_created &= (int)(created_mask >> i & 1);
    for (int i = 0; i < m.nfix; i++) {
        if (all_created) memcpy(m.arena_fixups[i].guest_field, &m.arena_fixups[i].value, 8);
        else arena_free_buffer(m.arena_fixups[i].ref, m.arena_fixups[i].len);
    }
    free(copy);
    free(m.extra.p);
    return st ? STATUS_UNSUCCESSFUL : STATUS_SUCCESS;
}

static int cmdbuf_status_cached(uint64_t h, uint64_t *st);   /* vfmg_special.c */

int32_t vfmg_unix_call(unsigned code, void *params) {
    if (code >= VFMG_V1_CALLS) return STATUS_NOT_SUPPORTED;
    static int status_call = -2;
    if (status_call == -2) {
        status_call = -1;
        for (unsigned i = 0; i < VFMG_V1_CALLS; i++)
            if (vfmg_v1_calls[i].name && !strcmp(vfmg_v1_calls[i].name, "_MTLCommandBuffer_status")) status_call = (int)i;
    }
    if ((int)code == status_call) {   /* {handle, ret}: known final status needs no round trip */
        uint64_t st;
        if (cmdbuf_status_cached(((uint64_t *)params)[0], &st)) { ((uint64_t *)params)[1] = st; return STATUS_SUCCESS; }
    }
    const struct vfmg_v1_call *c = &vfmg_v1_calls[code];
    if (c->flags & VFMG_CF_FORBIDDEN) return STATUS_NOT_SUPPORTED;
    if (c->flags & (VFMG_CF_SPECIAL | VFMG_CF_LOCAL)) return special_call(code, params);
    if (c->flags & VFMG_CF_HOST_IMPL) return special_call(code, params);   /* host-implemented: hand-written wire */
    if (code == 1 && VFMG_HANDLE_TYPE(*(uint64_t *)params) == VFMG_TY_AUTORELEASEPOOL)
        pool_release(*(uint64_t *)params);
    if (code == 0 || code == 1)                                              /* retain / release */
        return vfmg_send(VFMG_OP_V1_BASE + code, 0, params, 8, NULL, 0) ? STATUS_UNSUCCESSFUL : STATUS_SUCCESS;
    return generic_call(code, params);
}

int vfmg_init(struct vfmg_transport *t) {
    T = t;
    struct vfmg_header hdr = { VFMG_MAGIC, VFMG_PROTO_MAJOR, VFMG_PROTO_MINOR, VFMG_RING_BYTES, VFMG_REPLY_SLOTS,
                               VFMG_REPLY_SLOT_DATA, VFMG_EVENT_SLOTS, 0, {0} };
    memcpy(T->ctrl + VFMG_OFF_HEADER, &hdr, sizeof hdr);
    struct vfmg_hello h = { VFMG_PROTO_MAJOR, VFMG_PROTO_MINOR, 0, 0 };
    if (vfmg_send(VFMG_OP_HELLO, VFMG_F_SYNC, &h, sizeof h, NULL, 0)) return -1;
    /* both sides must be built from the same DXMT interface */
    char digest[64];
    memcpy(digest, VFMG_V1_DIGEST, 64);
    if (vfmg_send(VFMG_OP_V1_HELLO, VFMG_F_SYNC, digest, 64, NULL, 0)) {
        fprintf(stderr, "vfmg: host executor was built for a different DXMT interface\n");
        return -1;
    }
    return 0;
}

/* ---- special calls --------------------------------------------------------------- */
#include "vfmg_special.c"
