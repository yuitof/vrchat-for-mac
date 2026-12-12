/* vfm-input-agent: injects input from the Mac's game windows into the guest X
 * server (XTest). The host connects through the VM NAT's TCP forward
 * (127.0.0.1:7002 on the Mac -> 10.0.2.15:7002 in the guest); nothing else can
 * reach the port. One connection at a time; 8-byte messages:
 *
 *   [u8 type][u8 down][u16 a][u32 b]   (little-endian)
 *   1 key       X keysym b, pressed if down
 *   2 button    X button a, pressed if down
 *   3 motion    relative: dx = (int16) a, dy = (int16) b
 *   4 position  absolute in the focused toplevel window: x = a / 65535, y = b / 65535
 *
 * Every key or button pressed through a connection is released when it closes.
 * SPDX-License-Identifier: MIT
 */
#include <X11/Xlib.h>
#include <X11/extensions/XTest.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static Display *dpy;
static unsigned char held_keys[256], held_buttons[16];

/* The focused window's toplevel (child of the root) and its rectangle on the root. */
static int focus_rect(int *x, int *y, unsigned *w, unsigned *h) {
    Window focus, root = DefaultRootWindow(dpy), parent, *children;
    int revert;
    unsigned n;
    XGetInputFocus(dpy, &focus, &revert);
    if (focus == None || focus == PointerRoot || focus == root) return -1;
    for (Window win = focus;;) {
        if (!XQueryTree(dpy, win, &root, &parent, &children, &n)) return -1;
        if (children) XFree(children);
        if (parent == root || parent == None) { focus = win; break; }
        win = parent;
    }
    XWindowAttributes a;
    Window child;
    if (!XGetWindowAttributes(dpy, focus, &a)) return -1;
    XTranslateCoordinates(dpy, focus, root, 0, 0, x, y, &child);
    *w = a.width;
    *h = a.height;
    return 0;
}

static void release_all(void) {
    for (int k = 0; k < 256; k++) if (held_keys[k]) { XTestFakeKeyEvent(dpy, k, False, 0); held_keys[k] = 0; }
    for (int b = 0; b < 16; b++) if (held_buttons[b]) { XTestFakeButtonEvent(dpy, b, False, 0); held_buttons[b] = 0; }
    XFlush(dpy);
}

static void handle(const uint8_t m[8]) {
    uint16_t a = m[2] | m[3] << 8;
    uint32_t b = m[4] | m[5] << 8 | m[6] << 16 | (uint32_t)m[7] << 24;
    switch (m[0]) {
    case 1: {
        KeyCode kc = XKeysymToKeycode(dpy, (KeySym)b);
        if (!kc) return;
        XTestFakeKeyEvent(dpy, kc, m[1] != 0, 0);
        held_keys[kc] = m[1] != 0;
        break;
    }
    case 2:
        if (a == 0 || a >= 16) return;
        XTestFakeButtonEvent(dpy, a, m[1] != 0, 0);
        held_buttons[a] = m[1] != 0;
        break;
    case 3:
        XTestFakeRelativeMotionEvent(dpy, (int16_t)a, (int16_t)(uint16_t)b, 0);
        break;
    case 4: {
        int x, y;
        unsigned w, h;
        if (focus_rect(&x, &y, &w, &h)) {
            Screen *s = DefaultScreenOfDisplay(dpy);
            x = 0; y = 0; w = WidthOfScreen(s); h = HeightOfScreen(s);
        }
        XTestFakeMotionEvent(dpy, -1, x + (int)((uint64_t)a * w / 65536), y + (int)((uint64_t)b * h / 65536), 0);
        break;
    }
    default:
        return;
    }
    XFlush(dpy);
}

int main(int argc, char **argv) {
    int port = argc > 1 ? atoi(argv[1]) : 7002;
    signal(SIGPIPE, SIG_IGN);
    if (!(dpy = XOpenDisplay(NULL))) { fprintf(stderr, "vfm-input-agent: cannot open display\n"); return 1; }
    int ev, er, maj, min;
    if (!XTestQueryExtension(dpy, &ev, &er, &maj, &min)) { fprintf(stderr, "vfm-input-agent: no XTest\n"); return 1; }
    int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in sa = { .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_ANY) };
    if (bind(ls, (struct sockaddr *)&sa, sizeof sa) || listen(ls, 1)) { perror("vfm-input-agent: listen"); return 1; }
    for (;;) {
        int c = accept(ls, NULL, NULL);
        if (c < 0) continue;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        uint8_t m[8];
        size_t have = 0;
        for (;;) {
            ssize_t r = read(c, m + have, sizeof m - have);
            if (r <= 0) break;
            have += r;
            if (have == sizeof m) { handle(m); have = 0; }
        }
        close(c);
        release_all();
    }
}
