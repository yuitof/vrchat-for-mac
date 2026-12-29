// SPDX-License-Identifier: MIT
// Stand between the game and the guest's PulseAudio-compatible server, and leave the outputs' monitors out of the
// list of sources, so that Wine does not offer them as microphones. Everything else passes unchanged, and so does
// a list that this program cannot read.
//   vfm-pulse-filter SERVER_SOCKET LISTEN_SOCKET
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

enum { HEADER = 20, MAX_PACKET = 16 << 20, MAX_WAITING = 32, REPLY = 2, AUTH = 8, SOURCE_LIST = 24 };
#define NONE UINT32_MAX

struct buffer { uint8_t *data; size_t start, end, size; };
struct end { int fd; struct link *link; bool from_server; struct buffer in, out; uint32_t events; };
struct link {
    struct end client, server;
    uint32_t auth_tag, version, lists[MAX_WAITING];
    unsigned waiting;
    bool auth, closed;
    struct link *next_closed;
};
struct reader { const uint8_t *at, *end; bool bad; };

static int epoll_fd;

static bool reserve(struct buffer *b, size_t more) {
    if (b->start == b->end) b->start = b->end = 0;
    if (b->size - b->end >= more) return true;
    memmove(b->data, b->data + b->start, b->end - b->start);
    b->end -= b->start;
    b->start = 0;
    if (b->size - b->end >= more) return true;
    size_t size = b->size ? b->size : 65536;
    while (size - b->end < more) size *= 2;
    uint8_t *data = realloc(b->data, size);
    if (!data) return false;
    b->data = data;
    b->size = size;
    return true;
}

static uint32_t get32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return ntohl(v); }
static void put32(uint8_t *p, uint32_t v) { v = htonl(v); memcpy(p, &v, 4); }

// Values in a message have a tag byte each (pulsecore/tagstruct.c in PulseAudio describes them).
static const uint8_t *take(struct reader *r, size_t n) {
    if (r->bad || (size_t)(r->end - r->at) < n) { r->bad = true; return NULL; }
    const uint8_t *p = r->at;
    r->at += n;
    return p;
}
static uint8_t byte(struct reader *r) { const uint8_t *p = take(r, 1); return p ? *p : 0; }
static void expect(struct reader *r, uint8_t tag) { if (byte(r) != tag) r->bad = true; }
static uint32_t u32(struct reader *r) {
    expect(r, 'L');
    const uint8_t *p = take(r, 4);
    return p ? get32(p) : 0;
}
static void string(struct reader *r) {
    uint8_t tag = byte(r);
    if (tag == 'N') return;
    if (tag != 't') { r->bad = true; return; }
    const uint8_t *nul = r->bad ? NULL : memchr(r->at, 0, (size_t)(r->end - r->at));
    if (nul) r->at = nul + 1; else r->bad = true;
}
static void sized(struct reader *r, uint8_t tag, size_t each) { expect(r, tag); take(r, byte(r) * each); }
static void fixed(struct reader *r, uint8_t tag, size_t n) { expect(r, tag); take(r, n); }
static void properties(struct reader *r) {
    expect(r, 'P');
    while (!r->bad && r->at < r->end && *r->at != 'N') {
        string(r);
        uint32_t length = u32(r);
        expect(r, 'x');
        const uint8_t *p = take(r, 4);
        if (p && get32(p) != length) r->bad = true;
        take(r, length);
    }
    expect(r, 'N');
}

// Read one source and tell whether it is the monitor of a sink. Written for the versions 22 to 35 of the protocol.
static bool source_is_monitor(struct reader *r, uint32_t version) {
    u32(r); string(r); string(r);                      // index, name, description
    fixed(r, 'a', 6); sized(r, 'm', 1); u32(r);        // sample format, channels, module
    sized(r, 'v', 4);                                  // volume
    uint8_t mute = byte(r);
    if (mute != '1' && mute != '0') r->bad = true;
    uint32_t monitor_of = u32(r);
    string(r); fixed(r, 'U', 8); string(r); u32(r);    // the sink's name, latency, driver, flags
    properties(r); fixed(r, 'U', 8);                   // properties, configured latency
    fixed(r, 'V', 4); u32(r); u32(r); u32(r);          // base volume, state, volume steps, card
    uint32_t ports = u32(r);
    for (uint32_t i = 0; i < ports && !r->bad; i++) {
        string(r); string(r); u32(r);
        if (version >= 24) u32(r);
        if (version >= 34) { string(r); u32(r); }
    }
    string(r);                                         // active port
    expect(r, 'B');
    uint8_t formats = byte(r);
    for (uint8_t i = 0; i < formats && !r->bad; i++) { expect(r, 'f'); fixed(r, 'B', 1); properties(r); }
    return monitor_of != NONE;
}

// Remove monitors from the reply in place, and return its new length.
static size_t filter_sources(uint8_t *body, size_t length, uint32_t version) {
    if (version < 22 || version > 35) return length;
    struct reader check = {body + 10, body + length, false};
    while (!check.bad && check.at < check.end) source_is_monitor(&check, version);
    if (check.bad) {
        fprintf(stderr, "vfm-pulse-filter: could not read the list of sources; passing it on as it is\n");
        return length;
    }
    struct reader r = {body + 10, body + length, false};
    uint8_t *out = body + 10;
    while (r.at < r.end) {
        const uint8_t *entry = r.at;
        if (source_is_monitor(&r, version)) continue;
        memmove(out, entry, (size_t)(r.at - entry));
        out += r.at - entry;
    }
    return (size_t)(out - body);
}

// Look at a control message. Returns the length to pass on.
static size_t inspect(struct link *link, bool from_server, uint8_t *body, size_t length) {
    if (length < 10 || body[0] != 'L' || body[5] != 'L') return length;
    uint32_t command = get32(body + 1), tag = get32(body + 6);
    struct reader r = {body + 10, body + length, false};
    if (!from_server) {
        if (command == AUTH) {
            uint32_t version = u32(&r) & 0xffff;
            if (!r.bad) { link->version = version; link->auth_tag = tag; link->auth = true; }
        } else if (command == SOURCE_LIST && link->waiting < MAX_WAITING) link->lists[link->waiting++] = tag;
        return length;
    }
    if (link->auth && tag == link->auth_tag) {
        uint32_t version = u32(&r) & 0xffff;
        if (command == REPLY && !r.bad && version < link->version) link->version = version;
        link->auth = false;
        return length;
    }
    for (unsigned i = 0; i < link->waiting; i++) {
        if (link->lists[i] != tag) continue;
        link->lists[i] = link->lists[--link->waiting];
        return command == REPLY ? filter_sources(body, length, link->version) : length;
    }
    return length;
}

static bool flush(struct end *end) {
    struct buffer *b = &end->out;
    while (b->start < b->end) {
        ssize_t n = send(end->fd, b->data + b->start, b->end - b->start, MSG_NOSIGNAL);
        if (n > 0) b->start += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else if (n < 0 && errno == EAGAIN) break;
        else return false;
    }
    return true;
}

static void watch(struct end *end) {
    struct end *peer = end->from_server ? &end->link->client : &end->link->server;
    // Stop reading while the other side does not keep up.
    uint32_t events = (peer->out.end - peer->out.start < 4 << 20 ? EPOLLIN : 0) |
                      (end->out.start < end->out.end ? EPOLLOUT : 0);
    if (events == end->events) return;
    struct epoll_event event = {.events = events, .data.ptr = end};
    epoll_ctl(epoll_fd, EPOLL_CTL_MOD, end->fd, &event);
    end->events = events;
}

static bool receive(struct end *end) {
    struct end *peer = end->from_server ? &end->link->client : &end->link->server;
    struct buffer *in = &end->in;
    if (!reserve(in, 65536)) return false;
    ssize_t n = recv(end->fd, in->data + in->end, in->size - in->end, 0);
    if (n <= 0) return n < 0 && (errno == EAGAIN || errno == EINTR);
    in->end += (size_t)n;
    while (in->end - in->start >= HEADER) {
        uint8_t *packet = in->data + in->start;
        size_t length = get32(packet);
        if (length > MAX_PACKET) return false;
        if (in->end - in->start < HEADER + length) {
            if (!reserve(in, HEADER + length - (in->end - in->start))) return false;
            break;
        }
        size_t keep = get32(packet + 4) == NONE ? inspect(end->link, end->from_server, packet + HEADER, length) : length;
        put32(packet, (uint32_t)keep);
        if (!reserve(&peer->out, HEADER + keep)) return false;
        memcpy(peer->out.data + peer->out.end, packet, HEADER + keep);
        peer->out.end += HEADER + keep;
        in->start += HEADER + length;
    }
    return flush(peer);
}

static int unix_socket(const char *path, struct sockaddr_un *address) {
    *address = (struct sockaddr_un){.sun_family = AF_UNIX};
    if (strlen(path) >= sizeof(address->sun_path)) { errno = ENAMETOOLONG; return -1; }
    strcpy(address->sun_path, path);
    return socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
}

static void accept_client(int listener, const char *server) {
    int client = accept4(listener, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
    if (client < 0) return;
    struct sockaddr_un address;
    int fd = unix_socket(server, &address);
    struct link *link = calloc(1, sizeof(*link));
    if (fd < 0 || !link || connect(fd, (struct sockaddr *)&address, sizeof(address))) {
        perror("vfm-pulse-filter: connect to the sound server");
        if (fd >= 0) close(fd);
        close(client);
        free(link);
        return;
    }
    fcntl(fd, F_SETFL, O_NONBLOCK);
    link->client = (struct end){.fd = client, .link = link, .events = EPOLLIN};
    link->server = (struct end){.fd = fd, .link = link, .from_server = true, .events = EPOLLIN};
    for (int i = 0; i < 2; i++) {
        struct end *end = i ? &link->server : &link->client;
        struct epoll_event event = {.events = EPOLLIN, .data.ptr = end};
        epoll_ctl(epoll_fd, EPOLL_CTL_ADD, end->fd, &event);
    }
}

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: %s SERVER_SOCKET LISTEN_SOCKET\n", argv[0]); return 2; }
    struct sockaddr_un address;
    int listener = unix_socket(argv[2], &address);
    unlink(argv[2]);
    if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof(address)) || listen(listener, 16)) {
        perror("vfm-pulse-filter: listen");
        return 1;
    }
    // The sound of the game passes here, so run ahead of it, as vfm-audio does (docs/audio.md).
    struct sched_param priority = {.sched_priority = 55};
    if (sched_setscheduler(0, SCHED_FIFO | SCHED_RESET_ON_FORK, &priority)) perror("vfm-pulse-filter: priority");
    epoll_fd = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event events[32], event = {.events = EPOLLIN, .data.ptr = NULL};
    epoll_ctl(epoll_fd, EPOLL_CTL_ADD, listener, &event);
    for (;;) {
        int count = epoll_wait(epoll_fd, events, 32, -1);
        struct link *closed = NULL;
        for (int i = 0; i < count; i++) {
            struct end *end = events[i].data.ptr;
            if (!end) { accept_client(listener, argv[1]); continue; }
            struct link *link = end->link;
            if (link->closed) continue;
            bool alive = true;
            if (events[i].events & EPOLLOUT) alive = flush(end);
            if (alive && events[i].events & (EPOLLIN | EPOLLHUP | EPOLLERR)) alive = receive(end);
            if (alive) {
                watch(&link->client);
                watch(&link->server);
                continue;
            }
            close(link->client.fd);
            close(link->server.fd);
            link->closed = true;
            link->next_closed = closed;
            closed = link;
        }
        while (closed) {
            struct link *next = closed->next_closed;
            free(closed->client.in.data); free(closed->client.out.data);
            free(closed->server.in.data); free(closed->server.out.data);
            free(closed);
            closed = next;
        }
    }
}
