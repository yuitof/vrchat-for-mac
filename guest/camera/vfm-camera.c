// SPDX-License-Identifier: MIT
// Windows programs cannot open a vsock connection, so this passes their connections to 127.0.0.1 on to the ports of
// the VMM's camera channel, which have the same numbers (docs/camera.md). It does not look at the data. The Mac's
// camera runs while such a connection is open.
#include <arpa/inet.h>
#include <errno.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

#define FIRST_PORT 4109 // the list of cameras, and then one port for each
#define PORTS 11

static void fail(const char *action)
{
    perror(action);
    exit(1);
}

static int listen_local(unsigned int port)
{
    int server = socket(AF_INET, SOCK_STREAM, 0), on = 1;
    struct sockaddr_in address = {
        .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    if (server < 0 || setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on)) < 0 ||
        bind(server, (struct sockaddr *)&address, sizeof(address)) < 0 || listen(server, 4) < 0)
        fail("listen for Windows programs");
    return server;
}

static bool pass_on(int from, int to)
{
    static char data[1 << 16];
    ssize_t size = recv(from, data, sizeof(data), 0);
    if (size < 0 && errno == EINTR) return true;
    if (size <= 0) return false;
    for (ssize_t sent = 0; sent < size;) {
        ssize_t part = send(to, data + sent, size - sent, MSG_NOSIGNAL);
        if (part < 0 && errno == EINTR) continue;
        if (part <= 0) return false;
        sent += part;
    }
    return true;
}

static void relay(int program, unsigned int port)
{
    int host = socket(AF_VSOCK, SOCK_STREAM, 0);
    struct sockaddr_vm address = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = port};
    if (host < 0 || connect(host, (struct sockaddr *)&address, sizeof(address)) < 0) fail("connect to the Mac's cameras");
    struct pollfd ends[] = {{program, POLLIN, 0}, {host, POLLIN, 0}};
    for (;;) {
        if (poll(ends, 2, -1) < 0) {
            if (errno == EINTR) continue;
            fail("wait for pictures");
        }
        for (int i = 0; i < 2; i++)
            if (ends[i].revents && !pass_on(ends[i].fd, ends[!i].fd)) return;
    }
}

int main(void)
{
    struct pollfd servers[PORTS];
    signal(SIGCHLD, SIG_IGN); // No child is waited for.
    for (int i = 0; i < PORTS; i++) servers[i] = (struct pollfd){.fd = listen_local(FIRST_PORT + i), .events = POLLIN};
    for (;;) {
        if (poll(servers, PORTS, -1) < 0 && errno != EINTR) fail("wait for Windows programs");
        for (int i = 0; i < PORTS; i++) {
            if (!(servers[i].revents & POLLIN)) continue;
            int program = accept(servers[i].fd, NULL, NULL);
            if (program < 0) continue;
            if (fork() == 0) {
                for (int other = 0; other < PORTS; other++) close(servers[other].fd);
                relay(program, FIRST_PORT + i);
                return 0;
            }
            close(program);
        }
    }
}
