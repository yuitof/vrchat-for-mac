/* Native host test loop transport: named POSIX shared memory shared with a
 * vfm-gpu-executor child process, doorbells over a pipe, spin/backoff waits.
 * The executor is started on first use (constructor) with VFMG_EXECUTOR and
 * VFMG_DXMT_LIB from the environment.
 * SPDX-License-Identifier: MIT */
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "vfm_gpu_proto.h"
#include "vfmg_client.h"

extern char **environ;
static char prefix[64];
static int doorbell = -1;
static pid_t child;

static void *map_named(const char *name, uint64_t size) {
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0 || ftruncate(fd, (off_t)size)) return NULL;
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    return p == MAP_FAILED ? NULL : p;
}

static void *add_blob(uint32_t blob, uint64_t size) {
    char name[96];
    snprintf(name, sizeof name, "%s%u", prefix, blob);
    return map_named(name, size);
}
static void remove_blob(uint32_t blob, void *base, uint64_t size) {
    char name[96];
    snprintf(name, sizeof name, "%s%u", prefix, blob);
    munmap(base, size);
    shm_unlink(name);
}
static void kick(void) { char c = 1; (void)!write(doorbell, &c, 1); }
static void backoff(int *n) {
    if (++*n < 2000) return;
    struct timespec ts = { 0, 20000 };
    nanosleep(&ts, NULL);
}
static struct vfmg_transport t;
static void wait_reply(uint32_t slot, uint64_t seq) {
    _Atomic uint64_t *done = (_Atomic uint64_t *)(t.ctrl + VFMG_OFF_SLOTS + slot * sizeof(struct vfmg_reply_slot));
    int n = 0;
    while (atomic_load_explicit(done, memory_order_acquire) < seq) backoff(&n);
}
static void wait_space(uint64_t tail) {
    _Atomic uint64_t *tl = (_Atomic uint64_t *)(t.ctrl + VFMG_OFF_RING_CTRL + 128);
    int n = 0;
    while (atomic_load_explicit(tl, memory_order_acquire) < tail) { kick(); backoff(&n); }
}

static void cleanup(void) {
    if (getenv("VFMG_ARENA_STATS")) {
        uint32_t n;
        uint64_t mapped, free_bytes, buffers;
        vfmg_arena_stats(&n, &mapped, &free_bytes, &buffers);
        uint64_t rel, rel_bytes;
        vfmg_arena_released(&rel, &rel_bytes);
        fprintf(stderr, "vfmg-arenas: %u arenas, %llu MiB mapped, %llu MiB free, %llu buffer ranges live; "
                "%llu arenas (%llu MiB) given back\n", n, (unsigned long long)(mapped >> 20),
                (unsigned long long)(free_bytes >> 20), (unsigned long long)buffers, (unsigned long long)rel,
                (unsigned long long)(rel_bytes >> 20));
    }
    char name[96];
    for (uint32_t b = 0; b < 256; b++) { snprintf(name, sizeof name, "%s%u", prefix, b); shm_unlink(name); }
    if (child > 0) kill(child, SIGTERM);
}

__attribute__((constructor)) static void vfmg_native_start(void) {
    const char *exe = getenv("VFMG_EXECUTOR"), *dxmt = getenv("VFMG_DXMT_LIB");
    if (!exe || !dxmt) { fprintf(stderr, "vfmg: set VFMG_EXECUTOR and VFMG_DXMT_LIB\n"); abort(); }
    snprintf(prefix, sizeof prefix, "/vfmg-%d-", getpid());
    t.ctrl = add_blob(0, VFMG_CONTROL_BLOB_BYTES);
    if (!t.ctrl) { perror("vfmg: control blob"); abort(); }
    int p[2];
    if (pipe(p)) abort();
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, p[0], 0);
    posix_spawn_file_actions_addclose(&fa, p[1]);
    char ctrl_name[96];
    snprintf(ctrl_name, sizeof ctrl_name, "%s0", prefix);
    char *argv[] = { (char *)exe, ctrl_name, prefix, "--dxmt", (char *)dxmt, NULL };
    if (posix_spawn(&child, exe, &fa, NULL, argv, environ)) { perror("vfmg: spawn executor"); abort(); }
    close(p[0]);
    doorbell = p[1];
    atexit(cleanup);
    t.add_blob = add_blob;
    t.remove_blob = remove_blob;
    t.kick = kick;
    t.wait_reply = wait_reply;
    t.wait_space = wait_space;
    if (vfmg_init(&t)) abort();
}
