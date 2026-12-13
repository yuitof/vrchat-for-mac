// The link between the vfm-gpu provider (in vfm-vmm) and an executor process: blob
// memory shared by file descriptor, fixed-size messages over a Unix stream socket, and
// the spawn of the executor with nothing but that socket (ADR-0015).
// SPDX-License-Identifier: MIT
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;

/* Shared memory with no name: created under a random name that is removed at once.
 * Returns the mapping (and its descriptor in *fd_out), or NULL. */
void *vfmx_shm_create(uint64_t len, int *fd_out) {
    for (int tries = 0; tries < 16; tries++) {
        char name[64];
        snprintf(name, sizeof name, "/vfm-gpu-%d-%08x%08x", getpid(), arc4random(), arc4random());
        int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
        if (fd < 0) {
            if (errno == EEXIST) continue;
            return NULL;
        }
        shm_unlink(name);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        if (ftruncate(fd, (off_t)len) != 0) { close(fd); return NULL; }
        void *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (p == MAP_FAILED) { close(fd); return NULL; }
        *fd_out = fd;
        return p;
    }
    return NULL;
}

/* Map shared memory received from the provider: `len` bytes, which the object must hold. */
void *vfmx_shm_map(int fd, uint64_t len) {
    struct stat st;
    if (fstat(fd, &st) != 0 || (uint64_t)st.st_size < len) return NULL;
    void *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    return p == MAP_FAILED ? NULL : p;
}

void vfmx_unmap(void *p, uint64_t len) { munmap(p, len); }

/* Send one message, with a descriptor when pass_fd >= 0. 0 on success. */
int vfmx_link_send(int sock, const void *msg, uint32_t len, int pass_fd) {
    struct iovec iov = { (void *)msg, len };
    union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(int))]; } ctl;
    memset(&ctl, 0, sizeof ctl);
    struct msghdr m = { .msg_iov = &iov, .msg_iovlen = 1 };
    if (pass_fd >= 0) {
        m.msg_control = ctl.b;
        m.msg_controllen = sizeof ctl.b;
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &pass_fd, sizeof(int));
    }
    for (;;) {
        ssize_t n = sendmsg(sock, &m, 0);
        if (n == (ssize_t)len) return 0;
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        /* a partial write: the rest without the descriptor (already sent) */
        const char *rest = (const char *)msg + n;
        uint32_t left = len - (uint32_t)n;
        while (left) {
            ssize_t k = write(sock, rest, left);
            if (k < 0 && errno == EINTR) continue;
            if (k <= 0) return -1;
            rest += k;
            left -= (uint32_t)k;
        }
        return 0;
    }
}

/* Receive exactly one message of `len` bytes. Returns 1, 0 at end of stream, -1 on error.
 * A descriptor that came with it is stored in *fd_out (close-on-exec), else -1. */
int vfmx_link_recv(int sock, void *msg, uint32_t len, int *fd_out) {
    *fd_out = -1;
    struct iovec iov = { msg, len };
    union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(int) * 4)]; } ctl;
    struct msghdr m = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = ctl.b, .msg_controllen = sizeof ctl.b };
    ssize_t n;
    do n = recvmsg(sock, &m, 0); while (n < 0 && errno == EINTR);
    if (n == 0) return 0;
    if (n < 0) return -1;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
        if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) continue;
        int count = (int)((c->cmsg_len - CMSG_LEN(0)) / sizeof(int));
        for (int i = 0; i < count; i++) {
            int fd;
            memcpy(&fd, CMSG_DATA(c) + i * sizeof(int), sizeof fd);
            if (*fd_out < 0) { fcntl(fd, F_SETFD, FD_CLOEXEC); *fd_out = fd; }
            else close(fd);                 /* one descriptor per message */
        }
    }
    char *p = (char *)msg + n;
    uint32_t left = len - (uint32_t)n;
    while (left) {
        ssize_t k = read(sock, p, left);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) { if (*fd_out >= 0) { close(*fd_out); *fd_out = -1; } return -1; }
        p += k;
        left -= (uint32_t)k;
    }
    return 1;
}

/* Start the executor with the link socket as fd 3 and stdout/stderr; nothing else of
 * this process (VM images, sockets) is inherited. Returns the pid, or -1. */
int vfmx_spawn_executor(const char *exe, int link_fd) {
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t at;
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addinherit_np(&fa, 1);
    posix_spawn_file_actions_addinherit_np(&fa, 2);
    posix_spawn_file_actions_adddup2(&fa, link_fd, 3);
    char *argv[] = { (char *)exe, "--link", "3", NULL };
    pid_t pid = -1;
    int r = posix_spawn(&pid, exe, &fa, &at, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    return r == 0 ? (int)pid : -1;
}
