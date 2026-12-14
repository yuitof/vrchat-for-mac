// SPDX-License-Identifier: MIT
#include <errno.h>
#include <fcntl.h>
#include <linux/videodev2.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include "v4l2loopback.h"

#define PORT 4109
#define FIRST_CAMERA_PORT 4110
#define MAX_DEVICES 10
#define LABEL_BYTES 32
// v4l2loopback's private event reports whether any capture client is streaming.
#define CLIENT_USAGE (V4L2_EVENT_PRIVATE_START + 0x08e00001)

struct inventory {
    unsigned int width, height, fps;
    unsigned int count, first_port;
    bool framed;
    char labels[MAX_DEVICES][LABEL_BYTES];
};

static void fail(const char *action)
{
    perror(action);
    exit(1);
}

static void publish_frame(int camera, const unsigned char *frame, size_t length)
{
    ssize_t size;
    do {
        size = write(camera, frame, length);
    } while (size < 0 && errno == EINTR);
    if (size < 0 || (size_t)size != length) {
        if (size >= 0) errno = EIO;
        fail("write webcam frame");
    }
}

static int open_camera(unsigned int slot, const struct inventory *devices, size_t frame_size)
{
    char path[32];
    snprintf(path, sizeof(path), "/dev/video%u", slot);
    int camera = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (camera < 0) fail(path);
    struct v4l2_capability caps = {0};
    if (ioctl(camera, VIDIOC_QUERYCAP, &caps) < 0) fail("query webcam");
    if (strncmp((char *)caps.driver, "v4l2 loopback", sizeof(caps.driver)) ||
        strncmp((char *)caps.card, devices->labels[slot], sizeof(caps.card))) {
        fprintf(stderr, "%s is not the expected VFM webcam\n", path);
        exit(1);
    }
    struct v4l2_format format = {
        .type = V4L2_BUF_TYPE_VIDEO_OUTPUT,
        .fmt.pix = {
            .width = devices->width, .height = devices->height, .pixelformat = V4L2_PIX_FMT_BGR24,
            .field = V4L2_FIELD_NONE,
        },
    };
    if (ioctl(camera, VIDIOC_S_FMT, &format) < 0) fail("set webcam format");
    if (format.fmt.pix.sizeimage != frame_size || format.fmt.pix.width != devices->width ||
        format.fmt.pix.height != devices->height || format.fmt.pix.pixelformat != V4L2_PIX_FMT_BGR24) {
        fputs("webcam rejected the forwarding format\n", stderr);
        exit(1);
    }
    struct v4l2_streamparm rate = {
        .type = V4L2_BUF_TYPE_VIDEO_OUTPUT,
        .parm.output.timeperframe = {1, devices->fps},
    };
    if (ioctl(camera, VIDIOC_S_PARM, &rate) < 0) fail("set webcam frame rate");
    struct v4l2_event_subscription subscription = {
        .type = CLIENT_USAGE, .flags = V4L2_EVENT_SUB_FL_SEND_INITIAL,
    };
    if (ioctl(camera, VIDIOC_SUBSCRIBE_EVENT, &subscription) < 0) fail("subscribe to webcam usage");
    return camera;
}

static int connect_host(unsigned int port)
{
    int link = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (link < 0) fail("open camera vsock");
    struct sockaddr_vm address = {
        .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = port,
    };
    if (connect(link, (struct sockaddr *)&address, sizeof(address)) == 0) return link;
    perror("connect camera vsock");
    close(link);
    return -1;
}

static bool uses_catalog(void)
{
    FILE *cmdline = fopen("/proc/cmdline", "r");
    if (!cmdline) fail("open kernel command line");
    char token[4096];
    bool found = false;
    while (!found && fscanf(cmdline, "%4095s", token) == 1)
        found = strcmp(token, "vfm.camera.catalog") == 0;
    fclose(cmdline);
    return found;
}

static void read_exact(int socket, void *data, size_t size)
{
    unsigned char *bytes = data;
    while (size) {
        ssize_t received = read(socket, bytes, size);
        if (received < 0 && errno == EINTR) continue;
        if (received <= 0) {
            if (!received) errno = EPROTO;
            fail("read camera inventory");
        }
        bytes += received;
        size -= (size_t)received;
    }
}

static struct inventory get_inventory(void)
{
    struct inventory devices = {
        .width = 320, .height = 240, .fps = 15, .count = 1,
        .first_port = PORT, .labels = {"VFM Webcam"},
    };
    if (!uses_catalog()) return devices;

    int link = connect_host(PORT);
    if (link < 0) exit(1);
    struct timeval timeout = {.tv_sec = 2};
    if (setsockopt(link, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) < 0)
        fail("set camera inventory timeout");
    unsigned char header[10];
    read_exact(link, header, sizeof(header));
    devices.count = header[4];
    devices.fps = header[5];
    devices.width = (unsigned int)header[6] | ((unsigned int)header[7] << 8);
    devices.height = (unsigned int)header[8] | ((unsigned int)header[9] << 8);
    devices.first_port = FIRST_CAMERA_PORT;
    devices.framed = header[3] == 2;
    if (memcmp(header, "VFC", 3) || (header[3] != 1 && !devices.framed) ||
        !devices.count || devices.count > MAX_DEVICES ||
        devices.width < 48 || devices.width > 400 || devices.width % 4 ||
        devices.height < 32 || devices.height > 300 || !devices.fps || devices.fps > 15) {
        fputs("invalid camera inventory\n", stderr);
        exit(1);
    }
    for (unsigned int slot = 0; slot < devices.count; slot++) {
        char *label = devices.labels[slot];
        read_exact(link, label, LABEL_BYTES);
        if (memcmp(label, "Mac: ", 5) || !memchr(label, 0, LABEL_BYTES)) {
            fputs("invalid camera label\n", stderr);
            exit(1);
        }
    }
    close(link);
    return devices;
}

static void setup_devices(const struct inventory *devices)
{
    int control = open("/dev/v4l2loopback", O_RDWR | O_CLOEXEC);
    if (control < 0) fail("open v4l2loopback control");
    for (unsigned int slot = 0; slot < devices->count; slot++) {
        struct v4l2_loopback_config config = {.output_nr = (int)slot, .unused = -1};
        if (ioctl(control, V4L2LOOPBACK_CTL_QUERY, &config) == 0) {
            if (strncmp(config.card_label, devices->labels[slot], LABEL_BYTES)) {
                fprintf(stderr, "video%u is already assigned to another loopback device\n", slot);
                exit(1);
            }
            continue;
        }
        config = (struct v4l2_loopback_config){.output_nr = (int)slot, .unused = -1};
        memcpy(config.card_label, devices->labels[slot], LABEL_BYTES);
        if (ioctl(control, V4L2LOOPBACK_CTL_ADD, &config) != (int)slot)
            fail("create VFM webcam");
    }
    close(control);
}

static bool streaming(int camera)
{
    struct v4l2_event event;
    unsigned int clients = 0;
    while (ioctl(camera, VIDIOC_DQEVENT, &event) == 0)
        memcpy(&clients, event.u.data, sizeof(clients));
    if (errno != EAGAIN && errno != ENOENT) fail("read webcam usage");
    return clients != 0;
}

static void scale_frame(const unsigned char *source, unsigned int width, unsigned int height,
                        unsigned char *destination, const struct inventory *devices)
{
    // The Windows reader keeps a fixed format as the Mac stream changes size.
    for (unsigned int y = 0; y < devices->height; y++) {
        const unsigned char *row = source + (y * height / devices->height) * width * 3;
        for (unsigned int x = 0; x < devices->width; x++) {
            memcpy(destination, row + (x * width / devices->width) * 3, 3);
            destination += 3;
        }
    }
}

static void forward_camera(const struct inventory *devices, unsigned int slot)
{
    size_t frame_size = (size_t)devices->width * devices->height * 3;
    unsigned char *frame = calloc(1, frame_size);
    unsigned char *surface = devices->framed ? calloc(1, frame_size) : frame;
    if (!frame || !surface) fail("allocate webcam frame");
    int camera = open_camera(slot, devices, frame_size);
    publish_frame(camera, surface, frame_size);
    int link = -1;
    bool active = false;
    size_t received = 0;
    unsigned char header[4];
    unsigned int width = devices->width, height = devices->height;
    size_t frame_bytes = devices->framed ? 0 : frame_size;
    for (;;) {
        struct pollfd events[] = {{camera, POLLPRI, 0}, {link, POLLIN, 0}};
        int ready = poll(events, 2, active ? (link < 0 ? 1000 : 8000) : -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) fail("poll webcam");
        if (events[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
            fputs("webcam disconnected\n", stderr);
            exit(1);
        }
        if (events[0].revents & POLLPRI) active = streaming(camera);
        if (link >= 0 && (!active || !ready || events[1].revents)) {
            bool reading_header = frame_bytes == 0;
            unsigned char *target = reading_header ? header : frame;
            size_t expected = reading_header ? sizeof(header) : frame_bytes;
            ssize_t bytes = active && ready
                ? recv(link, target + received, expected - received, MSG_DONTWAIT)
                : 0;
            if (bytes > 0) {
                received += (size_t)bytes;
                if (received < expected) continue;
                received = 0;
                if (reading_header) {
                    width = (unsigned int)header[0] | ((unsigned int)header[1] << 8);
                    height = (unsigned int)header[2] | ((unsigned int)header[3] << 8);
                    if (!width || !height || width > devices->width || height > devices->height) {
                        fputs("invalid webcam frame dimensions\n", stderr);
                        goto disconnected;
                    }
                    frame_bytes = (size_t)width * height * 3;
                } else {
                    if (width == devices->width && height == devices->height) {
                        publish_frame(camera, frame, frame_size);
                    } else {
                        scale_frame(frame, width, height, surface, devices);
                        publish_frame(camera, surface, frame_size);
                    }
                    if (devices->framed) frame_bytes = 0;
                }
            } else if (bytes == 0 || (errno != EAGAIN && errno != EINTR)) {
            disconnected:
                close(link);
                link = -1;
                received = 0;
                frame_bytes = devices->framed ? 0 : frame_size;
                memset(surface, 0, frame_size);
                publish_frame(camera, surface, frame_size);
                continue;
            }
        }
        if (active && link < 0) link = connect_host(devices->first_port + slot);
    }
}

int main(int argc, char **argv)
{
    bool setup = argc == 2 && strcmp(argv[1], "--setup") == 0;
    if (argc != 1 && !setup) return 2;
    struct inventory devices = get_inventory();
    if (setup) {
        setup_devices(&devices);
        return 0;
    }
    for (unsigned int slot = 0; slot < devices.count; slot++) {
        pid_t process = fork();
        if (process < 0) fail("start webcam worker");
        if (!process) forward_camera(&devices, slot);
    }
    // A failed worker causes systemd to stop the remaining workers and retry the service.
    while (wait(NULL) < 0 && errno == EINTR) {}
    return 1;
}
