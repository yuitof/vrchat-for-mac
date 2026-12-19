// vfm-discord: relays Discord IPC connections from the game's Wine prefix to the Mac.
//
// vfm-discord-bridge.exe serves Discord's pipe (\\.\pipe\discord-ipc-0) inside the
// prefix and connects to 127.0.0.1:PORT here, since Wine's Winsock has no AF_UNIX or
// AF_VSOCK. Each connection is copied unchanged to the host's vsock PORT, where
// vfm-vmm validates the frames and talks to the Discord app (vmm/src/discord.rs).
//
// SPDX-License-Identifier: MIT
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <linux/vm_sockets.h>

#define PORT 4120
#define MAX_CLIENTS 8

static atomic_int clients;

static int write_all(int fd, const char *data, size_t size) {
    while (size) {
        ssize_t n = send(fd, data, size, MSG_NOSIGNAL);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        data += n;
        size -= (size_t)n;
    }
    return 0;
}

static int connect_host(void) {
    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    struct sockaddr_vm address = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = PORT};
    if (connect(fd, (struct sockaddr *)&address, sizeof address) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void *relay(void *argument) {
    int game = (int)(intptr_t)argument;
    int host = connect_host();
    struct pollfd fds[2] = {{.fd = game, .events = POLLIN}, {.fd = host, .events = POLLIN}};
    char data[65536];
    // Either side closing or failing ends the connection; the game's SDK reconnects.
    while (host >= 0) {
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            break;
        }
        int from = (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) ? 0 : 1;
        if (!(fds[from].revents & (POLLIN | POLLHUP | POLLERR))) continue;
        ssize_t n = recv(fds[from].fd, data, sizeof data, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || write_all(fds[!from].fd, data, (size_t)n) < 0) break;
    }
    if (host >= 0) close(host);
    close(game);
    atomic_fetch_sub(&clients, 1);
    return NULL;
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    int listener = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int on = 1;
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(PORT),
                                  .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (listener < 0 || setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on) < 0 ||
        bind(listener, (struct sockaddr *)&address, sizeof address) < 0 || listen(listener, 8) < 0) {
        perror("vfm-discord: listen on 127.0.0.1:4120");
        return 1;
    }
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    for (;;) {
        int game = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
        if (game < 0) {
            if (errno == EINTR || errno == ECONNABORTED) continue;
            perror("vfm-discord: accept");
            return 1;
        }
        if (atomic_fetch_add(&clients, 1) >= MAX_CLIENTS) {
            atomic_fetch_sub(&clients, 1);
            close(game);
            continue;
        }
        setsockopt(game, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
        pthread_t thread;
        if (pthread_create(&thread, &attributes, relay, (void *)(intptr_t)game) != 0) {
            atomic_fetch_sub(&clients, 1);
            close(game);
        }
    }
}
