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
#include <unistd.h>

#define WIDTH 320
#define HEIGHT 240
#define FPS 15
#define PORT 4109
// v4l2loopback's private event reports whether any capture client is streaming.
#define CLIENT_USAGE (V4L2_EVENT_PRIVATE_START + 0x08e00001)

static unsigned char frame[WIDTH * HEIGHT * 3];

static void fail(const char *action)
{
    perror(action);
    exit(1);
}

static void publish_frame(int camera)
{
    ssize_t size;
    do {
        size = write(camera, frame, sizeof(frame));
    } while (size < 0 && errno == EINTR);
    if (size != sizeof(frame)) {
        if (size >= 0) errno = EIO;
        fail("write webcam frame");
    }
}

static int open_camera(void)
{
    int camera = open("/dev/video0", O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (camera < 0) fail("open /dev/video0");
    struct v4l2_capability caps = {0};
    if (ioctl(camera, VIDIOC_QUERYCAP, &caps) < 0) fail("query webcam");
    if (strncmp((char *)caps.driver, "v4l2 loopback", sizeof(caps.driver)) ||
        strncmp((char *)caps.card, "VFM Webcam", sizeof(caps.card))) {
        fputs("/dev/video0 is not the VFM webcam\n", stderr);
        exit(1);
    }
    struct v4l2_format format = {
        .type = V4L2_BUF_TYPE_VIDEO_OUTPUT,
        .fmt.pix = {
            .width = WIDTH, .height = HEIGHT, .pixelformat = V4L2_PIX_FMT_BGR24,
            .field = V4L2_FIELD_NONE,
        },
    };
    if (ioctl(camera, VIDIOC_S_FMT, &format) < 0) fail("set webcam format");
    if (format.fmt.pix.sizeimage != sizeof(frame) || format.fmt.pix.width != WIDTH ||
        format.fmt.pix.height != HEIGHT || format.fmt.pix.pixelformat != V4L2_PIX_FMT_BGR24) {
        fputs("webcam rejected the forwarding format\n", stderr);
        exit(1);
    }
    struct v4l2_streamparm rate = {
        .type = V4L2_BUF_TYPE_VIDEO_OUTPUT,
        .parm.output.timeperframe = {1, FPS},
    };
    if (ioctl(camera, VIDIOC_S_PARM, &rate) < 0) fail("set webcam frame rate");
    struct v4l2_event_subscription subscription = {
        .type = CLIENT_USAGE, .flags = V4L2_EVENT_SUB_FL_SEND_INITIAL,
    };
    if (ioctl(camera, VIDIOC_SUBSCRIBE_EVENT, &subscription) < 0) fail("subscribe to webcam usage");
    publish_frame(camera);
    return camera;
}

static int connect_host(void)
{
    int link = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (link < 0) fail("open camera vsock");
    struct sockaddr_vm address = {
        .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = PORT,
    };
    if (connect(link, (struct sockaddr *)&address, sizeof(address)) == 0) return link;
    perror("connect camera vsock");
    close(link);
    return -1;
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

int main(void)
{
    int camera = open_camera();
    int link = -1;
    bool active = false;
    size_t received = 0;
    for (;;) {
        struct pollfd events[] = {{camera, POLLPRI, 0}, {link, POLLIN, 0}};
        int ready = poll(events, 2, active ? (link < 0 ? 1000 : 8000) : -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) fail("poll webcam");
        if (events[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
            fputs("webcam disconnected\n", stderr);
            return 1;
        }
        if (events[0].revents & POLLPRI) active = streaming(camera);
        if (link >= 0 && (!active || !ready || events[1].revents)) {
            ssize_t bytes = active && ready
                ? recv(link, frame + received, sizeof(frame) - received, MSG_DONTWAIT)
                : 0;
            if (bytes > 0) {
                received += (size_t)bytes;
                if (received == sizeof(frame)) {
                    publish_frame(camera);
                    received = 0;
                }
            } else if (bytes == 0 || (errno != EAGAIN && errno != EINTR)) {
                close(link);
                link = -1;
                received = 0;
                memset(frame, 0, sizeof(frame));
                publish_frame(camera);
                continue;
            }
        }
        if (active && link < 0) link = connect_host();
    }
}
