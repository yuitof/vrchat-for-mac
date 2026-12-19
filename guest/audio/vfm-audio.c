// PipeWire endpoints backed by the Mac's Core Audio devices.
// SPDX-License-Identifier: MIT

#define _GNU_SOURCE
#include <endian.h>
#include <errno.h>
#include <inttypes.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <linux/vm_sockets.h>
#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <spa/utils/result.h>

#define PORT 4108
#define MAX_DEVICES 128
#define NAME_BYTES 128
#define RECORD_BYTES (9 + NAME_BYTES)
#define PERIOD_FRAMES 480
#define PLAY_BYTES (PERIOD_FRAMES * 4)
#define CAPTURE_BYTES (PERIOD_FRAMES * 2)
// The graph delivers 1024-frame quanta, several at once when it catches up after a delay
// (90-vfm-quantum.conf). Overflow discards the oldest samples.
#define RING_BYTES (PLAY_BYTES * 8)
// PipeWire's client default (client.conf module-rt rt.prio).
#define RT_PRIORITY 55

enum direction { OUTPUT, INPUT, CATALOG };

// All I/O runs on one PipeWire loop using nonblocking sockets. The graph's
// process callbacks only copy samples; they never wait for the host.
struct link {
    int fd;
    bool connecting;
    size_t hello_sent;
    uint64_t retry_at;
};

struct ring {
    uint8_t data[RING_BYTES];
    size_t start, size;
};

struct endpoint {
    struct spa_list list;
    uint64_t id;
    enum direction direction;
    char name[NAME_BYTES];
    bool seen, running, broken;
    struct pw_stream *stream;
    struct spa_hook listener;
    struct link link;
    struct ring ring;
    uint8_t packet[PLAY_BYTES];
    size_t sent, received;
    bool staged, pending;
};

struct agent {
    struct pw_main_loop *loop;
    struct pw_core *core;
    struct spa_source *timer;
    bool active;
    struct spa_list endpoints;
    struct link catalog;
    uint8_t snapshot[1 + MAX_DEVICES * RECORD_BYTES];
    size_t received;
    int status;
};

static uint64_t now_ms(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static void close_link(struct link *link)
{
    if (link->fd >= 0)
        close(link->fd);
    *link = (struct link){ .fd = -1 };
}

// Advance one full transfer, including partial writes/reads, without blocking.
static bool transfer(int fd, void *data, size_t length, size_t *offset, bool writing)
{
    if (*offset == length)
        return true;
    uint8_t *start = (uint8_t *)data + *offset;
    ssize_t n = writing ? send(fd, start, length - *offset, MSG_NOSIGNAL)
                        : recv(fd, start, length - *offset, 0);
    if (n > 0) {
        *offset += (size_t)n;
        return true;
    }
    return n < 0 && (errno == EAGAIN || errno == EINTR || errno == EWOULDBLOCK);
}

static bool prepare_link(struct link *link, enum direction direction, uint64_t id)
{
    if (link->fd < 0) {
        uint64_t now = now_ms();
        if (now < link->retry_at)
            return false;
        link->fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (link->fd < 0)
            goto retry;
        struct sockaddr_vm host = {
            .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = PORT
        };
        if (connect(link->fd, (void *)&host, sizeof(host)) < 0) {
            if (errno != EINPROGRESS)
                goto retry;
            link->connecting = true;
        }
    }
    if (link->connecting) {
        struct pollfd p = { .fd = link->fd, .events = POLLOUT };
        int ready = poll(&p, 1, 0);
        if (ready < 0 && errno != EINTR)
            goto retry;
        if (ready <= 0)
            return false;
        int status;
        socklen_t bytes = sizeof(status);
        if (getsockopt(link->fd, SOL_SOCKET, SO_ERROR, &status, &bytes) < 0 || status != 0)
            goto retry;
        link->connecting = false;
    }
    uint8_t hello[13] = { 'V', 'F', 'A', 1, direction };
    id = htole64(id);
    memcpy(hello + 5, &id, sizeof(id));
    if (!transfer(link->fd, hello, sizeof(hello), &link->hello_sent, true))
        goto retry;
    return link->hello_sent == sizeof(hello);

retry:
    close_link(link);
    link->retry_at = now_ms() + 1000;
    return false;
}

static void ring_drop(struct ring *ring, size_t size)
{
    ring->start = (ring->start + size) % RING_BYTES;
    ring->size -= size;
}

static size_t ring_read(struct ring *ring, uint8_t *out, size_t size)
{
    size = SPA_MIN(size, ring->size);
    size_t head = SPA_MIN(size, RING_BYTES - ring->start);
    memcpy(out, ring->data + ring->start, head);
    memcpy(out + head, ring->data, size - head);
    ring_drop(ring, size);
    return size;
}

static void ring_write(struct ring *ring, const uint8_t *data, size_t size)
{
    if (size > RING_BYTES) {
        data += size - RING_BYTES;
        size = RING_BYTES;
    }
    if (ring->size + size > RING_BYTES)
        ring_drop(ring, ring->size + size - RING_BYTES);
    size_t at = (ring->start + ring->size) % RING_BYTES;
    size_t head = SPA_MIN(size, RING_BYTES - at);
    memcpy(ring->data + at, data, head);
    memcpy(ring->data, data + head, size - head);
    ring->size += size;
}

static void reset_audio(struct endpoint *node)
{
    close_link(&node->link);
    node->ring.start = node->ring.size = 0;
    node->sent = node->received = 0;
    node->staged = node->pending = false;
}

static void pump_audio(struct endpoint *node)
{
    if (!prepare_link(&node->link, node->direction, node->id))
        return;
    int fd = node->link.fd;
    uint8_t credit = 1;
    uint8_t ack = 0;

    if (node->pending) {
        size_t size = node->direction == OUTPUT ? 1 : CAPTURE_BYTES;
        void *data = node->direction == OUTPUT ? &ack : node->packet;
        if (!transfer(fd, data, size, &node->received, false))
            goto disconnected;
        if (node->received < size)
            return;
        if (node->direction == INPUT)
            ring_write(&node->ring, node->packet, size);
        else if (ack != 1)
            goto disconnected;
        node->sent = node->received = 0;
        node->staged = node->pending = false;
    }

    if (node->direction == OUTPUT) {
        if (!node->staged) {
            if (node->ring.size < PLAY_BYTES)
                return;
            ring_read(&node->ring, node->packet, PLAY_BYTES);
            node->staged = true;
        }
        if (!transfer(fd, node->packet, PLAY_BYTES, &node->sent, true))
            goto disconnected;
        node->pending = node->sent == PLAY_BYTES;
    } else if (node->ring.size < 3 * CAPTURE_BYTES) {
        if (!transfer(fd, &credit, 1, &node->sent, true))
            goto disconnected;
        node->pending = node->sent == 1;
    }
    return;

disconnected:
    reset_audio(node);
    node->link.retry_at = now_ms() + 250;
}

static void process(void *data)
{
    struct endpoint *node = data;
    struct pw_buffer *buffer = pw_stream_dequeue_buffer(node->stream);
    if (!buffer)
        return;
    struct spa_buffer *spa = buffer->buffer;
    if (spa->n_datas > 0 && spa->datas[0].data && spa->datas[0].chunk) {
        struct spa_data *pcm = &spa->datas[0];
        if (node->direction == OUTPUT && pcm->maxsize > 0) {
            size_t offset = pcm->chunk->offset % pcm->maxsize;
            size_t size = SPA_MIN(pcm->chunk->size, pcm->maxsize - offset) & ~(size_t)3;
            if (pcm->chunk->flags & SPA_CHUNK_FLAG_EMPTY) {
                // PipeWire may represent a whole silent quantum with an empty flag.
                static const uint8_t silence[RING_BYTES] = {0};
                ring_write(&node->ring, silence, SPA_MIN(size, sizeof(silence)));
            } else {
                ring_write(&node->ring, (uint8_t *)pcm->data + offset, size);
            }
        } else if (node->direction == INPUT) {
            size_t frames = pcm->maxsize / 2;
            if (buffer->requested)
                frames = SPA_MIN(frames, buffer->requested);
            size_t bytes = frames * 2;
            size_t got = ring_read(&node->ring, pcm->data, bytes);
            memset((uint8_t *)pcm->data + got, 0, bytes - got);
            *pcm->chunk = (struct spa_chunk){ .size = bytes, .stride = 2 };
            buffer->size = frames;
        }
    }
    pw_stream_queue_buffer(node->stream, buffer);
}

static void state_changed(void *data, enum pw_stream_state old, enum pw_stream_state state,
                          const char *error)
{
    struct endpoint *node = data;
    node->running = state == PW_STREAM_STATE_STREAMING;
    if (old == PW_STREAM_STATE_STREAMING && !node->running)
        reset_audio(node);
    if (state == PW_STREAM_STATE_ERROR) {
        fprintf(stderr, "vfm-audio: PipeWire endpoint %s: %s\n", node->name, error);
        node->broken = true;
    }
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .process = process,
    .state_changed = state_changed,
};

static void destroy_endpoint(struct endpoint *node)
{
    pw_stream_destroy(node->stream);
    close_link(&node->link);
    spa_list_remove(&node->list);
    free(node);
}

static void add_endpoint(struct agent *agent, uint64_t id, enum direction direction, const char *name)
{
    struct endpoint *node = calloc(1, sizeof(*node));
    if (!node)
        return;
    node->id = id;
    node->direction = direction;
    node->seen = true;
    node->link.fd = -1;
    snprintf(node->name, sizeof(node->name), "%s", name);

    bool output = direction == OUTPUT;
    char key[48];
    snprintf(key, sizeof(key), "vfm.mac.%s.%016" PRIx64, output ? "output" : "input", id);
    struct pw_properties *properties = pw_properties_new(
        PW_KEY_NODE_NAME, key, PW_KEY_NODE_DESCRIPTION, name,
        PW_KEY_MEDIA_CLASS, output ? "Audio/Sink" : "Audio/Source",
        PW_KEY_NODE_LATENCY, "480/48000", PW_KEY_NODE_VIRTUAL, "true",
        PW_KEY_PRIORITY_SESSION, id == 0 ? "2000" : "1100", NULL);
    if (!properties) {
        free(node);
        return;
    }
    node->stream = pw_stream_new(agent->core, key, properties);
    if (!node->stream) {
        free(node);
        return;
    }
    // The hook is stored with its endpoint so it outlives callbacks.
    spa_list_append(&agent->endpoints, &node->list);

    struct spa_audio_info_raw info = {
        .format = SPA_AUDIO_FORMAT_S16_LE, .rate = 48000, .channels = output ? 2 : 1,
        .position = { output ? SPA_AUDIO_CHANNEL_FL : SPA_AUDIO_CHANNEL_MONO, SPA_AUDIO_CHANNEL_FR }
    };
    uint8_t storage[512];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
    const struct spa_pod *format = spa_format_audio_raw_build(&builder, SPA_PARAM_EnumFormat, &info);
    pw_stream_add_listener(node->stream, &node->listener, &stream_events, node);
    int result = pw_stream_connect(node->stream, output ? PW_DIRECTION_INPUT : PW_DIRECTION_OUTPUT,
        PW_ID_ANY, PW_STREAM_FLAG_MAP_BUFFERS, &format, 1);
    if (result < 0) {
        fprintf(stderr, "vfm-audio: cannot publish %s: %s\n", name, spa_strerror(result));
        destroy_endpoint(node);
    }
}

static void apply_snapshot(struct agent *agent, const uint8_t *data, size_t count)
{
    struct endpoint *node, *next;
    spa_list_for_each(node, &agent->endpoints, list)
        node->seen = false;
    for (size_t i = 0; i < count; i++, data += RECORD_BYTES) {
        uint64_t id;
        memcpy(&id, data, sizeof(id));
        id = le64toh(id);
        uint8_t direction = data[8];
        if (direction > INPUT || !memchr(data + 9, '\0', NAME_BYTES))
            continue;
        const char *name = (const char *)data + 9;
        bool found = false;
        spa_list_for_each(node, &agent->endpoints, list) {
            if (node->id != id || node->direction != direction)
                continue;
            found = true;
            node->seen = true;
            if (strcmp(node->name, name) != 0) {
                snprintf(node->name, sizeof(node->name), "%s", name);
                const struct spa_dict_item item = SPA_DICT_ITEM_INIT(PW_KEY_NODE_DESCRIPTION, node->name);
                pw_stream_update_properties(node->stream, &SPA_DICT_INIT(&item, 1));
            }
            break;
        }
        if (!found)
            add_endpoint(agent, id, direction, name);
    }
    spa_list_for_each_safe(node, next, &agent->endpoints, list) {
        if (!node->seen)
            destroy_endpoint(node);
    }
}

static void pump_catalog(struct agent *agent)
{
    if (!prepare_link(&agent->catalog, CATALOG, 0))
        return;
    if (!transfer(agent->catalog.fd, agent->snapshot, 1, &agent->received, false))
        goto disconnected;
    if (!agent->received)
        return;
    size_t count = agent->snapshot[0];
    if (count > MAX_DEVICES)
        goto disconnected;
    size_t bytes = 1 + count * RECORD_BYTES;
    if (!transfer(agent->catalog.fd, agent->snapshot, bytes, &agent->received, false))
        goto disconnected;
    if (agent->received == bytes) {
        apply_snapshot(agent, agent->snapshot + 1, count);
        agent->received = 0;
    }
    return;

disconnected:
    close_link(&agent->catalog);
    agent->catalog.retry_at = now_ms() + 1000;
    agent->received = 0;
    apply_snapshot(agent, NULL, 0);
}

static void tick(void *data, uint64_t expirations)
{
    (void)expirations;
    struct agent *agent = data;
    pump_catalog(agent);
    struct endpoint *node, *next;
    bool active = false;
    spa_list_for_each_safe(node, next, &agent->endpoints, list) {
        if (node->broken) {
            // Restart to request a fresh snapshot and recreate the endpoint.
            agent->status = 1;
            pw_main_loop_quit(agent->loop);
            break;
        }
        if (node->running) {
            active = true;
            pump_audio(node);
        }
    }
    if (active != agent->active) {
        agent->active = active;
        struct timespec interval = { .tv_nsec = active ? 2000000 : 50000000 };
        pw_loop_update_timer(pw_main_loop_get_loop(agent->loop), agent->timer, &interval, &interval, false);
    }
}

static void quit(void *data, int signal)
{
    (void)signal;
    pw_main_loop_quit(data);
}

static void core_error(void *data, uint32_t id, int seq, int result, const char *message)
{
    (void)seq;
    if (id == PW_ID_CORE && result == -EPIPE) {
        struct agent *agent = data;
        fprintf(stderr, "vfm-audio: lost PipeWire connection: %s\n", message);
        agent->status = 1;
        pw_main_loop_quit(agent->loop);
    }
}

static const struct pw_core_events core_events = {
    PW_VERSION_CORE_EVENTS,
    .error = core_error,
};

// The streams' process callbacks and the host transfers run on this main loop, which
// PipeWire's module-rt leaves at normal priority. The emulated game would otherwise
// delay it by tens of milliseconds and starve the graph and the Mac's queue.
static void acquire_realtime(void)
{
    struct sched_param param = { .sched_priority = RT_PRIORITY };
    if (sched_setscheduler(0, SCHED_FIFO | SCHED_RESET_ON_FORK, &param) < 0)
        fprintf(stderr, "vfm-audio: running without real-time priority: %s\n", strerror(errno));
}

int main(int argc, char **argv)
{
    pw_init(&argc, &argv);
    acquire_realtime();
    struct agent agent = { .catalog.fd = -1 };
    spa_list_init(&agent.endpoints);
    agent.loop = pw_main_loop_new(NULL);
    if (!agent.loop)
        return 1;
    struct pw_loop *loop = pw_main_loop_get_loop(agent.loop);
    struct pw_context *context = pw_context_new(loop, NULL, 0);
    agent.core = context ? pw_context_connect(context, NULL, 0) : NULL;
    if (!agent.core) {
        fprintf(stderr, "vfm-audio: cannot connect to PipeWire\n");
        return 1;
    }
    struct spa_hook listener;
    pw_core_add_listener(agent.core, &listener, &core_events, &agent);
    pw_loop_add_signal(loop, SIGTERM, quit, agent.loop);
    pw_loop_add_signal(loop, SIGINT, quit, agent.loop);
    agent.timer = pw_loop_add_timer(loop, tick, &agent);
    struct timespec interval = { .tv_nsec = 50000000 };
    if (!agent.timer || pw_loop_update_timer(loop, agent.timer, &interval, &interval, false) < 0)
        return 1;
    if (pw_main_loop_run(agent.loop) < 0)
        agent.status = 1;
    struct endpoint *node, *next;
    spa_list_for_each_safe(node, next, &agent.endpoints, list)
        destroy_endpoint(node);
    close_link(&agent.catalog);
    pw_core_disconnect(agent.core);
    pw_context_destroy(context);
    pw_main_loop_destroy(agent.loop);
    pw_deinit();
    return agent.status;
}
