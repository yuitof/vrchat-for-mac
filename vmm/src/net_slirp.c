/* User-mode NAT networking for the guest's virtio-net device, on libslirp.
 *
 * libkrun's virtio-net exchanges raw Ethernet frames (one per datagram, no vnet
 * header, no offloads) over one end of a SOCK_DGRAM socketpair; this module runs
 * libslirp on a thread on the other end.
 *
 *   guest network 10.0.2.0/24, gateway 10.0.2.2, DNS 10.0.2.3, DHCP from 10.0.2.15
 *   the guest cannot reach the Mac's own loopback services (disable_host_loopback)
 *   host forwards listen on 127.0.0.1 only
 *
 * SPDX-License-Identifier: MIT
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <libslirp.h>

#define MAX_FDS 256
#define MAX_TIMERS 16
#define FRAME_MAX 65536

struct timer {
    int used;
    int64_t expire_ms;   /* -1 = disarmed */
    SlirpTimerId id;
    void *cb_opaque;
};

struct net {
    Slirp *slirp;
    int vm_fd;           /* our end of the socketpair */
    int wake[2];         /* self-pipe for slirp's notify() */
    struct pollfd pfd[MAX_FDS];
    int npfd;
    struct timer timers[MAX_TIMERS];
};

static int64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static slirp_ssize_t cb_send_packet(const void *buf, size_t len, void *opaque) {
    struct net *n = opaque;
    ssize_t r = send(n->vm_fd, buf, len, MSG_DONTWAIT);
    /* dropping when the guest is not reading is allowed (TCP retransmits) */
    return r < 0 && errno != EAGAIN && errno != ENOBUFS ? -1 : (slirp_ssize_t)len;
}

static void cb_guest_error(const char *msg, void *opaque) {
    (void)opaque;
    fprintf(stderr, "vfm-vmm: net: guest error: %s\n", msg);
}

static int64_t cb_clock_get_ns(void *opaque) {
    (void)opaque;
    return now_ns();
}

static void *cb_timer_new_opaque(SlirpTimerId id, void *cb_opaque, void *opaque) {
    struct net *n = opaque;
    for (int i = 0; i < MAX_TIMERS; i++) {
        if (!n->timers[i].used) {
            n->timers[i] = (struct timer){1, -1, id, cb_opaque};
            return &n->timers[i];
        }
    }
    fprintf(stderr, "vfm-vmm: net: out of timers\n");
    return NULL;
}

static void cb_timer_free(void *timer, void *opaque) {
    (void)opaque;
    if (timer) ((struct timer *)timer)->used = 0;
}

static void cb_timer_mod(void *timer, int64_t expire_ms, void *opaque) {
    (void)opaque;
    if (timer) ((struct timer *)timer)->expire_ms = expire_ms;
}

static void cb_register_poll_socket(slirp_os_socket s, void *opaque) { (void)s; (void)opaque; }
static void cb_unregister_poll_socket(slirp_os_socket s, void *opaque) { (void)s; (void)opaque; }

static void cb_notify(void *opaque) {
    struct net *n = opaque;
    char c = 1;
    (void)!write(n->wake[1], &c, 1);
}

static int to_poll(int ev) {
    int p = 0;
    if (ev & SLIRP_POLL_IN) p |= POLLIN;
    if (ev & SLIRP_POLL_OUT) p |= POLLOUT;
    if (ev & SLIRP_POLL_PRI) p |= POLLPRI;
    return p;
}

static int from_poll(int p) {
    int ev = 0;
    if (p & POLLIN) ev |= SLIRP_POLL_IN;
    if (p & POLLOUT) ev |= SLIRP_POLL_OUT;
    if (p & POLLPRI) ev |= SLIRP_POLL_PRI;
    if (p & POLLERR) ev |= SLIRP_POLL_ERR;
    if (p & POLLHUP) ev |= SLIRP_POLL_HUP;
    return ev;
}

static int cb_add_poll(slirp_os_socket fd, int events, void *opaque) {
    struct net *n = opaque;
    if (n->npfd >= MAX_FDS) return -1;
    n->pfd[n->npfd] = (struct pollfd){.fd = fd, .events = (short)to_poll(events)};
    return n->npfd++;
}

static int cb_get_revents(int idx, void *opaque) {
    struct net *n = opaque;
    return idx >= 0 && idx < n->npfd ? from_poll(n->pfd[idx].revents) : 0;
}

static const SlirpCb callbacks = {
    .send_packet = cb_send_packet,
    .guest_error = cb_guest_error,
    .clock_get_ns = cb_clock_get_ns,
    .timer_free = cb_timer_free,
    .timer_mod = cb_timer_mod,
    .notify = cb_notify,
    .timer_new_opaque = cb_timer_new_opaque,
    .register_poll_socket = cb_register_poll_socket,
    .unregister_poll_socket = cb_unregister_poll_socket,
};

static void *net_thread(void *arg) {
    struct net *n = arg;
    static uint8_t frame[FRAME_MAX];
    for (;;) {
        uint32_t timeout = 1000;
        int64_t now_ms = now_ns() / 1000000;
        for (int i = 0; i < MAX_TIMERS; i++) {
            if (n->timers[i].used && n->timers[i].expire_ms >= 0) {
                int64_t d = n->timers[i].expire_ms - now_ms;
                if (d < 0) d = 0;
                if ((uint64_t)d < timeout) timeout = (uint32_t)d;
            }
        }
        n->npfd = 0;
        n->pfd[n->npfd++] = (struct pollfd){.fd = n->vm_fd, .events = POLLIN};
        n->pfd[n->npfd++] = (struct pollfd){.fd = n->wake[0], .events = POLLIN};
        slirp_pollfds_fill_socket(n->slirp, &timeout, cb_add_poll, n);
        int r = poll(n->pfd, (nfds_t)n->npfd, (int)timeout);
        if (r < 0 && errno != EINTR) {
            perror("vfm-vmm: net: poll");
            return NULL;
        }
        if (r > 0 && (n->pfd[0].revents & POLLIN)) {
            for (;;) {
                ssize_t len = recv(n->vm_fd, frame, sizeof frame, MSG_DONTWAIT);
                if (len <= 0) break;
                slirp_input(n->slirp, frame, (int)len);
            }
        }
        if (r > 0 && (n->pfd[1].revents & POLLIN)) {
            char buf[64];
            while (read(n->wake[0], buf, sizeof buf) > 0) {}
        }
        now_ms = now_ns() / 1000000;
        for (int i = 0; i < MAX_TIMERS; i++) {
            struct timer *t = &n->timers[i];
            if (t->used && t->expire_ms >= 0 && t->expire_ms <= now_ms) {
                t->expire_ms = -1;
                slirp_handle_timer(n->slirp, t->id, t->cb_opaque);
            }
        }
        slirp_pollfds_poll(n->slirp, r < 0, cb_get_revents, n);
    }
}

/* Create the datagram socketpair between libkrun's virtio-net (fds[0]) and
 * this module (fds[1]), with buffers large enough for the largest frame
 * (libkrun: 65550 bytes without a vnet header). Returns 0 or -1. */
int vfm_net_socketpair(int fds[2]) {
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, fds) != 0) return -1;
    int size = 1 << 20;
    for (int i = 0; i < 2; i++) {
        setsockopt(fds[i], SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
        setsockopt(fds[i], SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    }
    return 0;
}

/* Start the NAT thread on `vm_fd`. `forwards` holds `nforwards` pairs
 * {guest_port, host_port} (TCP, host side bound to 127.0.0.1).
 * Returns 0 on success, -1 on error (message printed). */
int vfm_net_start(int vm_fd, const unsigned short *forwards, int nforwards) {
    struct net *n = calloc(1, sizeof *n);
    if (!n) return -1;
    n->vm_fd = vm_fd;
    if (pipe(n->wake) != 0) return -1;
    for (int i = 0; i < 2; i++) fcntl(n->wake[i], F_SETFL, fcntl(n->wake[i], F_GETFL) | O_NONBLOCK);

    SlirpConfig cfg = {0};
    cfg.version = 6;   /* >= 6: libslirp uses register_poll_socket (set) instead of register_poll_fd */
    cfg.in_enabled = true;
    inet_pton(AF_INET, "10.0.2.0", &cfg.vnetwork);
    inet_pton(AF_INET, "255.255.255.0", &cfg.vnetmask);
    inet_pton(AF_INET, "10.0.2.2", &cfg.vhost);
    inet_pton(AF_INET, "10.0.2.15", &cfg.vdhcp_start);
    inet_pton(AF_INET, "10.0.2.3", &cfg.vnameserver);
    cfg.vhostname = "vfm-guest";
    cfg.if_mtu = 1500;
    cfg.if_mru = 1500;
    cfg.disable_host_loopback = true;
    n->slirp = slirp_new(&cfg, &callbacks, n);
    if (!n->slirp) {
        fprintf(stderr, "vfm-vmm: net: slirp_new failed\n");
        return -1;
    }

    struct in_addr loopback, guest;
    inet_pton(AF_INET, "127.0.0.1", &loopback);
    inet_pton(AF_INET, "10.0.2.15", &guest);
    for (int i = 0; i < nforwards; i++) {
        int gport = forwards[2 * i], hport = forwards[2 * i + 1];
        if (slirp_add_hostfwd(n->slirp, 0, loopback, hport, guest, gport) != 0) {
            fprintf(stderr, "vfm-vmm: net: cannot forward 127.0.0.1:%d -> guest:%d\n", hport, gport);
            return -1;
        }
    }

    pthread_t t;
    if (pthread_create(&t, NULL, net_thread, n) != 0) return -1;
    pthread_detach(t);
    return 0;
}
