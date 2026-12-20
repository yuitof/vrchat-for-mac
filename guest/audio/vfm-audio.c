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
// A sink that follows another driver receives quanta on that driver's clock, several at once
// when it catches up after a delay. Overflow discards the oldest samples.
#define RING_BYTES (PLAY_BYTES * 8)
#define HELLO_BYTES 13
// A sink drives its graph with its own clock, one cycle per quantum. While connected, the
// clock runs up to 5 % slower or faster to keep about one period queued for the Mac, so the
// graph follows the pace at which the Mac plays. Cycles stay a quantum apart because
// asynchronous followers, such as PulseAudio clients, finish during the next quantum.
#define TARGET_BACKLOG PLAY_BYTES
#define PACE_GAIN 0.05
#define PACE_LIMIT 0.05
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
    // Output only: the clock that drives the sink's graph.
    struct pw_loop *loop;
    struct spa_source *clock;
    struct spa_io_position *position;
    uint64_t next_cycle;
    double backlog;
    // Cycles still running when the next one was due, since the last report.
    bool triggered;
    unsigned late;
    uint64_t reported_at;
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

static uint64_t now_ns(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * SPA_NSEC_PER_SEC + (uint64_t)now.tv_nsec;
}

static uint64_t now_ms(void)
{
    return now_ns() / SPA_NSEC_PER_MSEC;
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
    uint8_t hello[HELLO_BYTES] = { 'V', 'F', 'A', 1, direction };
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

static uint64_t quantum_ns(const struct spa_io_position *position)
{
    if (!position || position->clock.target_rate.denom == 0 || position->clock.target_duration == 0)
        return 10 * SPA_NSEC_PER_MSEC;
    return position->clock.target_duration * SPA_NSEC_PER_SEC / position->clock.target_rate.denom;
}

// Runs on the stream's data loop, which owns the position area.
static int start_cycle(struct spa_loop *loop, bool async, uint32_t seq, const void *data,
                       size_t size, void *user_data)
{
    (void)loop, (void)async, (void)seq, (void)data, (void)size;
    struct endpoint *node = user_data;
    struct spa_io_position *position = node->position;
    if (position) {
        uint64_t now = now_ns();
        position->clock.nsec = now;
        position->clock.rate = position->clock.target_rate;
        position->clock.position += position->clock.duration;
        position->clock.duration = position->clock.target_duration;
        position->clock.delay = 0;
        position->clock.rate_diff = 1.0;
        position->clock.next_nsec = now + quantum_ns(position);
    }
    return pw_stream_trigger_process(node->stream);
}

static void arm_clock(struct endpoint *node, uint64_t at)
{
    struct timespec value = { .tv_sec = at / SPA_NSEC_PER_SEC, .tv_nsec = at % SPA_NSEC_PER_SEC };
    struct timespec none = { 0 };
    pw_loop_update_timer(node->loop, node->clock, at ? &value : &none, &none, true);
}

// The next cycle's distance in quanta: longer while samples pile up because the Mac plays
// slower than the guest clock, shorter while they run out.
static double pace(const struct endpoint *node)
{
    const struct link *link = &node->link;
    if (link->fd < 0 || link->connecting || link->hello_sent < HELLO_BYTES)
        return 1.0;
    double error = (node->backlog - TARGET_BACKLOG) / PLAY_BYTES;
    return 1.0 + SPA_CLAMP(error * PACE_GAIN, -PACE_LIMIT, PACE_LIMIT);
}

static void on_clock(void *data, uint64_t expirations)
{
    (void)expirations;
    struct endpoint *node = data;
    if (!node->running)
        return;
    uint64_t now = now_ns();
    if (pw_stream_is_driving(node->stream)) {
        node->late += node->triggered;
        node->triggered = true;
        pw_loop_invoke(pw_stream_get_data_loop(node->stream), start_cycle, 0, NULL, 0, true, node);
    }
    // Samples queued for the Mac, averaged over about 64 cycles.
    node->backlog += ((double)node->ring.size - node->backlog) / 64;
    uint64_t step = (uint64_t)(quantum_ns(node->position) * pace(node));
    uint64_t next = node->next_cycle + step;
    // After the VM was held up, skip the missed cycles rather than run them back to back.
    if (next <= now)
        next = now + step;
    node->next_cycle = next;
    arm_clock(node, next);

    if (now - node->reported_at >= 10 * SPA_NSEC_PER_SEC) {
        if (node->late)
            fprintf(stderr, "vfm-audio: %s: %u graph cycles were still running when the next "
                    "was due; pace %.3f\n", node->name, node->late, pace(node));
        node->late = 0;
        node->reported_at = now;
    }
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
    if (node->clock && node->running != (old == PW_STREAM_STATE_STREAMING)) {
        node->next_cycle = now_ns();
        node->backlog = TARGET_BACKLOG;
        node->triggered = false;
        arm_clock(node, node->running ? node->next_cycle : 0);
    }
    if (state == PW_STREAM_STATE_ERROR) {
        fprintf(stderr, "vfm-audio: PipeWire endpoint %s: %s\n", node->name, error);
        node->broken = true;
    }
}

static void io_changed(void *data, uint32_t id, void *area, uint32_t size)
{
    (void)size;
    struct endpoint *node = data;
    if (id == SPA_IO_Position)
        node->position = area;
}

static void trigger_done(void *data)
{
    struct endpoint *node = data;
    node->triggered = false;
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .io_changed = io_changed,
    .process = process,
    .state_changed = state_changed,
    .trigger_done = trigger_done,
};

static void destroy_endpoint(struct endpoint *node)
{
    if (node->clock)
        pw_loop_destroy_source(node->loop, node->clock);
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
        PW_KEY_PRIORITY_SESSION, id == 0 ? "2000" : "1100",
        PW_KEY_PRIORITY_DRIVER, id == 0 ? "2000" : "1100", NULL);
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
    node->loop = pw_main_loop_get_loop(agent->loop);
    if (output && !(node->clock = pw_loop_add_timer(node->loop, on_clock, node))) {
        destroy_endpoint(node);
        return;
    }

    struct spa_audio_info_raw info = {
        .format = SPA_AUDIO_FORMAT_S16_LE, .rate = 48000, .channels = output ? 2 : 1,
        .position = { output ? SPA_AUDIO_CHANNEL_FL : SPA_AUDIO_CHANNEL_MONO, SPA_AUDIO_CHANNEL_FR }
    };
    uint8_t storage[512];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
    const struct spa_pod *format = spa_format_audio_raw_build(&builder, SPA_PARAM_EnumFormat, &info);
    pw_stream_add_listener(node->stream, &node->listener, &stream_events, node);
    // A sink drives its graph at the pace at which the Mac consumes its periods.
    enum pw_stream_flags flags = PW_STREAM_FLAG_MAP_BUFFERS | (output ? PW_STREAM_FLAG_DRIVER : 0);
    int result = pw_stream_connect(node->stream, output ? PW_DIRECTION_INPUT : PW_DIRECTION_OUTPUT,
        PW_ID_ANY, flags, &format, 1);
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
