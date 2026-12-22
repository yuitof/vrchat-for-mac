/* vfm-input-agent: injects input from the Mac's game windows into the guest X
 * server (XTest). The host connects through the VM NAT's TCP forward
 * (127.0.0.1:7002 on the Mac -> 10.0.2.15:7002 in the guest); nothing else can
 * reach the port. One connection at a time; 8-byte messages:
 *
 *   [u8 type][u8 down][u16 a][u32 b]   (little-endian)
 *   1 key       X keysym b, pressed if down
 *   2 button    X button a, pressed if down
 *   3 motion    relative: dx = (int16) a, dy = (int16) b
 *   4 position  warp within the focused toplevel window: x = a / 65535, y = b / 65535
 *               (no raw motion, so games reading raw input see no movement)
 *   5 desktop   set the output and desktop to a by b pixels; reply with the
 *               actual width and height as two little-endian u32s, or zero on failure
 *               down=1 requests feature flags in the high bits of the reply
 *   6 cursor    query confinement, native visibility and normalized cursor position
 *               down=1 subscribes: reply with STREAM and the current flags, then send
 *               EVENT | flags whenever they change on this connection
 *   7 layout    configure the output list negotiated with desktop down=2
 *   8 clipboard execute an editing shortcut with optional text (clipboard-protocol.h)
 *
 * Every key or button pressed through a connection is released when it closes.
 * SPDX-License-Identifier: MIT
 */
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <X11/keysym.h>
#include <X11/extensions/Xfixes.h>
#include <X11/extensions/Xrandr.h>
#include <X11/extensions/XTest.h>
#include "display-layout.h"
#include "clipboard-protocol.h"
#include "x11-clipboard.h"
#include "virtio-pointer.h"
#include <fcntl.h>
#include <linux/input.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static Display *dpy;
static int virtual_motion = -1;
static int64_t virtual_dx, virtual_dy;
static bool virtual_sync_lost;

static void read_virtual_motion(short ready, bool inject) {
    // Bound the amount processed on one wake so buttons and X11 state can progress.
    struct input_event events[96];
    ssize_t bytes = (ready & POLLIN) ? read(virtual_motion, events, sizeof events) : 0;
    if (bytes < 0 && (errno == EINTR || errno == EAGAIN)) return;
    if (bytes <= 0) {
        close(virtual_motion);
        virtual_motion = -1;
        return;
    }
    for (size_t i = 0; i < (size_t)bytes / sizeof events[0]; i++) {
        const struct input_event *event = &events[i];
        if (event->type == EV_SYN && event->code == SYN_DROPPED) {
            virtual_sync_lost = true;
            virtual_dx = virtual_dy = 0;
        } else if (event->type == EV_SYN && event->code == SYN_REPORT) {
            if (inject && !virtual_sync_lost && (virtual_dx || virtual_dy) &&
                virtual_dx >= INT16_MIN && virtual_dx <= INT16_MAX &&
                virtual_dy >= INT16_MIN && virtual_dy <= INT16_MAX) {
                XTestFakeRelativeMotionEvent(dpy, (int)virtual_dx, (int)virtual_dy, 0);
                XFlush(dpy);
            }
            virtual_dx = virtual_dy = 0;
            virtual_sync_lost = false;
        } else if (inject && !virtual_sync_lost && event->type == EV_REL) {
            if (event->code == REL_X) virtual_dx += event->value;
            if (event->code == REL_Y) virtual_dy += event->value;
        }
    }
}

static unsigned char held_keys[256], held_buttons[16];
static int randr_event = -1;
static RRMode managed_mode;
static int randr_error;
static int xfixes_event = -1;
static Atom active_window;
static int (*previous_x_error)(Display *, XErrorEvent *);

#define INPUT_CURSOR_FEATURE (UINT64_C(1) << 63)
#define INPUT_CURSOR_STREAM (UINT64_C(1) << 62)
#define INPUT_CURSOR_EVENT (UINT64_C(1) << 61)
enum { CURSOR_LOCKED = 1, CURSOR_FREE = 2, CURSOR_VISIBLE = 4, CURSOR_POSITION = 8 };

struct cursor_stream {
    bool subscribed;
    Window clip;
    uint8_t flags;
};

static int ignore_destroyed_window(Display *display, XErrorEvent *event) {
    if (event->error_code == BadWindow) return 0;
    return previous_x_error(display, event);
}

static int record_randr_error(Display *display, XErrorEvent *event) {
    (void)display;
    randr_error = event->error_code;
    return 0;
}

/* Use the host display mode for the whole guest desktop. X11 window and
 * pointer changes never request a mode change. */
static uint64_t set_desktop(uint32_t width, uint32_t height) {
    if (!width || !height || width > 16384 || height > 16384) return 0;
    Window root = DefaultRootWindow(dpy);
    XEvent event;
    while (randr_event >= 0 && XCheckTypedWindowEvent(dpy, root, randr_event + RRScreenChangeNotify, &event))
        XRRUpdateConfiguration(&event);

    Screen *screen = DefaultScreenOfDisplay(dpy);
    int old_w = WidthOfScreen(screen), old_h = HeightOfScreen(screen);
    if (randr_event < 0 || old_w <= 0 || old_h <= 0) return 0;
    int min_w, min_h, max_w, max_h;
    if (!XRRGetScreenSizeRange(dpy, root, &min_w, &min_h, &max_w, &max_h) ||
        (int)width < min_w || (int)width > max_w || (int)height < min_h || (int)height > max_h)
        return 0;
    int w = (int)width, h = (int)height;
    uint64_t dot_clock = (uint64_t)w * h * 60;
    if (dot_clock > UINT32_MAX) return 0;

    XRRScreenResources *resources = XRRGetScreenResourcesCurrent(dpy, root);
    if (!resources) return 0;
    RRCrtc crtc = resources->ncrtc == 1 ? resources->crtcs[0] : None;
    XRRCrtcInfo *info = crtc != None ? XRRGetCrtcInfo(dpy, resources, crtc) : NULL;
    if (!info || info->noutput != 1 || info->x != 0 || info->y != 0 || info->rotation != RR_Rotate_0) {
        if (info) XRRFreeCrtcInfo(info);
        XRRFreeScreenResources(resources);
        return 0;
    }
    if (w == old_w && h == old_h && width == info->width && height == info->height) {
        XRRFreeCrtcInfo(info);
        XRRFreeScreenResources(resources);
        return width | ((uint64_t)height << 32);
    }

    char name[32];
    int name_len = snprintf(name, sizeof name, "vfm-%dx%d", w, h);
    XRRModeInfo mode = { .width = w, .height = h, .dotClock = dot_clock,
                        .hTotal = w, .vTotal = h, .name = name, .nameLength = name_len };
    RRMode id = None;
    XRROutputInfo *output = XRRGetOutputInfo(dpy, resources, info->outputs[0]);
    for (int i = 0; output && i < resources->nmode; i++) {
        const XRRModeInfo *candidate = &resources->modes[i];
        if (candidate->width != (unsigned)w || candidate->height != (unsigned)h) continue;
        for (int j = 0; j < output->nmode; j++) {
            if (output->modes[j] == candidate->id) id = candidate->id;
        }
        if (id != None) break;
    }
    if (output) XRRFreeOutputInfo(output);
    XRRFreeScreenResources(resources);
    int old_mm_w = WidthMMOfScreen(screen), old_mm_h = HeightMMOfScreen(screen);
    int mm_w = (int)((int64_t)old_mm_w * w / old_w), mm_h = (int)((int64_t)old_mm_h * h / old_h);
    XSync(dpy, False);
    XErrorHandler previous = XSetErrorHandler(record_randr_error);
    randr_error = 0;
    int success = 0;
    int created = id == None;
    if (created) id = XRRCreateMode(dpy, root, &mode);
    if (id != None) {
        if (created) XRRAddOutputMode(dpy, info->outputs[0], id);
        // Grow the framebuffer first if the new CRTC needs the space. Shrink
        // it only after the new output fits, including mixed size changes.
        int stage_w = w > old_w ? w : old_w, stage_h = h > old_h ? h : old_h;
        if (stage_w != old_w || stage_h != old_h)
            XRRSetScreenSize(dpy, root, stage_w, stage_h, w > old_w ? mm_w : old_mm_w,
                             h > old_h ? mm_h : old_mm_h);
        resources = XRRGetScreenResourcesCurrent(dpy, root);
        int status = resources && !randr_error
            ? XRRSetCrtcConfig(dpy, resources, crtc, CurrentTime, 0, 0, id, info->rotation, info->outputs, 1)
            : RRSetConfigFailed;
        if (resources) XRRFreeScreenResources(resources);
        if (status == RRSetConfigSuccess) {
            if (stage_w != w || stage_h != h)
                XRRSetScreenSize(dpy, root, w, h, mm_w, mm_h);
            XSync(dpy, False);
            success = !randr_error;
        }
        if (success) {
            if (managed_mode != None && managed_mode != id) {
                XRRDeleteOutputMode(dpy, info->outputs[0], managed_mode);
                XRRDestroyMode(dpy, managed_mode);
            }
            if (managed_mode != id) managed_mode = created ? id : None;
        } else {
            if (status == RRSetConfigSuccess) {
                resources = XRRGetScreenResourcesCurrent(dpy, root);
                if (resources) {
                    XRRSetCrtcConfig(dpy, resources, crtc, CurrentTime, 0, 0,
                                     info->mode, info->rotation, info->outputs, 1);
                    XRRFreeScreenResources(resources);
                }
            }
            XRRSetScreenSize(dpy, root, old_w, old_h, old_mm_w, old_mm_h);
            if (created) {
                XRRDeleteOutputMode(dpy, info->outputs[0], id);
                XRRDestroyMode(dpy, id);
            }
        }
    }
    XSync(dpy, False);
    XSetErrorHandler(previous);
    XRRFreeCrtcInfo(info);
    return success ? width | ((uint64_t)height << 32) : 0;
}

static bool layout_matches(const struct vfm_display *displays, unsigned count, unsigned width, unsigned height) {
    Window root = DefaultRootWindow(dpy);
    XWindowAttributes attrs;
    if (!XGetWindowAttributes(dpy, root, &attrs) || attrs.width != (int)width || attrs.height != (int)height)
        return false;

    XRRScreenResources *resources = XRRGetScreenResourcesCurrent(dpy, root);
    if (!resources) return false;
    unsigned found = 0, active = 0;
    RROutput primary = None;
    for (int i = 0; i < resources->ncrtc; i++) {
        XRRCrtcInfo *info = XRRGetCrtcInfo(dpy, resources, resources->crtcs[i]);
        if (!info) continue;
        if (info->mode != None && info->noutput > 0) {
            active++;
            for (unsigned j = 0; j < count; j++) {
                if (info->x == displays[j].x && info->y == 0 && info->width == displays[j].width &&
                    info->height == displays[j].height) {
                    found |= 1u << j;
                    if (j == 0) primary = info->outputs[0];
                }
            }
        }
        XRRFreeCrtcInfo(info);
    }
    XRRFreeScreenResources(resources);
    if (active != count || found != (1u << count) - 1) return false;
    if (XRRGetOutputPrimary(dpy, root) != primary) {
        XRRSetOutputPrimary(dpy, root, primary);
        XSync(dpy, False);
    }
    return true;
}

static bool set_layout(const uint8_t *records, unsigned count) {
    struct vfm_display displays[VFM_MAX_DISPLAYS];
    unsigned width = 0, height = 0;
    if (randr_event < 0) return false;
    for (unsigned i = 0; i < count; i++) {
        const uint8_t *p = records + i * 8;
        uint32_t id = p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
        uint16_t w = p[4] | (uint16_t)p[5] << 8, h = p[6] | (uint16_t)p[7] << 8;
        if (!w || !h || width + w > VFM_MAX_DESKTOP_EDGE || h > VFM_MAX_DESKTOP_EDGE)
            return false;
        for (unsigned j = 0; j < i; j++) if (displays[j].id == id) return false;
        displays[i] = (struct vfm_display){ id, width, w, h };
        width += w;
        if (h > height) height = h;
    }
    if (layout_matches(displays, count, width, height)) return true;
    return vfm_vnc_layout(displays, count, width, height) && layout_matches(displays, count, width, height);
}

static bool startup_layout(const char *hex) {
    static const char digits[] = "0123456789abcdef";
    uint8_t message[VFM_LAYOUT_BYTES];
    size_t len = strlen(hex);
    if (len < 16 || len > 2 * sizeof message || len % 2) return false;
    for (size_t i = 0; i < len / 2; i++) {
        const char *hi = strchr(digits, hex[2 * i]), *lo = strchr(digits, hex[2 * i + 1]);
        if (!hi || !lo) return false;
        message[i] = (hi - digits) * 16 + (lo - digits);
    }
    unsigned count = message[1];
    return message[0] == VFM_INPUT_LAYOUT && count && count <= VFM_MAX_DISPLAYS &&
        len == 16 + 16 * count && set_layout(message + 8, count);
}

/* Openbox identifies the focused client separately from its decorations. */
static int focus_rect(int *x, int *y, unsigned *w, unsigned *h) {
    Window focus = None, root = DefaultRootWindow(dpy);
    Atom type;
    int format;
    unsigned long count, remaining;
    unsigned char *value = NULL;
    if (XGetWindowProperty(dpy, root, active_window, 0, 1, False, XA_WINDOW,
                           &type, &format, &count, &remaining, &value) == Success &&
        type == XA_WINDOW && format == 32 && count == 1) {
        focus = *(Window *)value;
    }
    if (value) XFree(value);

    if (focus == None) {
        Window parent, *children;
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
    }
    XWindowAttributes a;
    Window child;
    if (!XGetWindowAttributes(dpy, focus, &a)) return -1;
    XTranslateCoordinates(dpy, focus, root, 0, 0, x, y, &child);
    *w = a.width;
    *h = a.height;
    return 0;
}

static bool is_clip_window(const XWindowAttributes *a) {
    return a->class == InputOnly && a->override_redirect && a->map_state == IsViewable &&
           a->width == 1 && a->height == 1;
}

static uint8_t free_cursor_flags(void) {
    uint8_t flags = CURSOR_FREE | CURSOR_VISIBLE;
    XFixesCursorImage *image = xfixes_event >= 0 ? XFixesGetCursorImage(dpy) : NULL;
    if (image) {
        size_t count = (size_t)image->width * image->height;
        if (count <= 256 * 256) {
            flags = CURSOR_FREE;
            for (size_t i = 0; i < count; i++) {
                if (image->pixels[i] & 0xff000000UL) { flags |= CURSOR_VISIBLE; break; }
            }
        }
        XFree(image);
    }
    return flags;
}

static uint64_t cursor_state(void) {
    Window root = DefaultRootWindow(dpy), pointer_root, child;
    int px, py, local_x, local_y;
    unsigned mask;
    if (!XQueryPointer(dpy, root, &pointer_root, &child, &px, &py, &local_x, &local_y, &mask))
        return INPUT_CURSOR_FEATURE;

    XWindowAttributes attributes;
    // Wine confines Unity's locked pointer to a mapped 1x1 InputOnly window.
    // VRChat draws its menu cursor itself, so both modes can have a hidden X cursor.
    if (child != None && XGetWindowAttributes(dpy, child, &attributes) &&
        is_clip_window(&attributes))
        return INPUT_CURSOR_FEATURE | CURSOR_LOCKED;

    uint64_t reply = INPUT_CURSOR_FEATURE | free_cursor_flags();

    int x, y;
    unsigned w, h;
    if (!focus_rect(&x, &y, &w, &h) && px >= x && py >= y &&
        (unsigned)(px - x) < w && (unsigned)(py - y) < h) {
        uint64_t normalized_x = (uint64_t)(px - x) * 65536 / w;
        uint64_t normalized_y = (uint64_t)(py - y) * 65536 / h;
        reply |= CURSOR_POSITION | (normalized_x << 16) | (normalized_y << 32);
    }
    return reply;
}

static bool write_all(int connection, const uint8_t *data, size_t length) {
    size_t written = 0;
    while (written < length) {
        ssize_t count = write(connection, data + written, length - written);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return false;
        written += count;
    }
    return true;
}

static bool reply_u64(int connection, uint64_t value) {
    uint8_t reply[8];
    for (unsigned i = 0; i < sizeof reply; i++) reply[i] = value >> (8 * i);
    return write_all(connection, reply, sizeof reply);
}

static bool reply_clipboard(int connection, uint16_t id, const uint8_t *text, size_t length) {
    return reply_u64(connection, VFM_CLIPBOARD_REPLY | ((uint64_t)id << 32) | length) &&
           write_all(connection, text, length);
}

static void watch_cursor(bool enabled) {
    Window root = DefaultRootWindow(dpy);
    XSelectInput(dpy, root, enabled ? SubstructureNotifyMask : 0);
    if (xfixes_event >= 0) XFixesSelectCursorInput(dpy, root, enabled ? XFixesDisplayCursorNotifyMask : 0);
    XFlush(dpy);
}

static Window find_clip_window(void) {
    Window root, parent, *children;
    unsigned count;
    if (!XQueryTree(dpy, DefaultRootWindow(dpy), &root, &parent, &children, &count)) return None;
    Window clip = None;
    // Inspect the mapped clip window even when the pointer has not reached it yet.
    for (unsigned i = count; i > 0; i--) {
        XWindowAttributes a;
        if (XGetWindowAttributes(dpy, children[i - 1], &a) && is_clip_window(&a)) {
            clip = children[i - 1];
            break;
        }
    }
    if (children) XFree(children);
    return clip;
}

static bool cursor_geometry_changed(const XEvent *event, Window clip) {
    switch (event->type) {
    case MapNotify: return event->xmap.override_redirect;
    case UnmapNotify: return clip != None && event->xunmap.window == clip;
    case DestroyNotify: return clip != None && event->xdestroywindow.window == clip;
    case ConfigureNotify:
        return event->xconfigure.override_redirect && (event->xconfigure.window == clip ||
            (event->xconfigure.width == 1 && event->xconfigure.height == 1));
    case ReparentNotify: return event->xreparent.override_redirect;
    default: return false;
    }
}

static bool send_cursor_changes(int connection, struct cursor_stream *stream) {
    bool geometry = false, visibility = false;
    for (int pending = XPending(dpy); pending > 0; pending--) {
        XEvent event;
        XNextEvent(dpy, &event);
        if (!vfm_clipboard_event(connection, &event)) return false;
        if (randr_event >= 0 && event.type == randr_event + RRScreenChangeNotify)
            XRRUpdateConfiguration(&event);
        if (!stream->subscribed) continue;
        geometry |= cursor_geometry_changed(&event, stream->clip);
        visibility |= xfixes_event >= 0 && event.type == xfixes_event + XFixesCursorNotify;
    }
    if (geometry) stream->clip = find_clip_window();
    if (!geometry && !visibility) return true;
    uint8_t flags = stream->clip != None ? CURSOR_LOCKED : free_cursor_flags();
    if (stream->flags == flags) return true;
    stream->flags = flags;
    return reply_u64(connection, INPUT_CURSOR_EVENT | flags);
}

static void release_all(void) {
    for (int k = 0; k < 256; k++) if (held_keys[k]) { XTestFakeKeyEvent(dpy, k, False, 0); held_keys[k] = 0; }
    for (int b = 0; b < 16; b++) if (held_buttons[b]) { XTestFakeButtonEvent(dpy, b, False, 0); held_buttons[b] = 0; }
    XFlush(dpy);
}

static void edit_shortcut(KeySym symbol, bool shift) {
    KeyCode key = XKeysymToKeycode(dpy, symbol);
    KeyCode control = XKeysymToKeycode(dpy, XK_Control_L);
    KeyCode shift_key = XKeysymToKeycode(dpy, XK_Shift_L);
    if (!key || !control || (shift && !shift_key)) return;

    // The physical Control and Shift keys may already be held by the guest.
    bool press_control = !held_keys[control] && !held_keys[XKeysymToKeycode(dpy, XK_Control_R)];
    bool press_shift = shift && !held_keys[shift_key] && !held_keys[XKeysymToKeycode(dpy, XK_Shift_R)];
    if (press_control) XTestFakeKeyEvent(dpy, control, True, 0);
    if (press_shift) XTestFakeKeyEvent(dpy, shift_key, True, 0);
    if (held_keys[key]) XTestFakeKeyEvent(dpy, key, False, 0);
    XTestFakeKeyEvent(dpy, key, True, 0);
    if (!held_keys[key]) XTestFakeKeyEvent(dpy, key, False, 0);
    if (press_shift) XTestFakeKeyEvent(dpy, shift_key, False, 0);
    if (press_control) XTestFakeKeyEvent(dpy, control, False, 0);
    XFlush(dpy);
}

static bool handle_clipboard(struct cursor_stream *stream, const uint8_t *message,
                             uint16_t id, uint32_t length) {
    switch (message[1]) {
    case VFM_CLIPBOARD_PASTE:
        if (vfm_clipboard_set(message + 8, length)) edit_shortcut(XK_v, false);
        return true;
    case VFM_CLIPBOARD_COPY:
    case VFM_CLIPBOARD_CUT:
        vfm_clipboard_begin(id);
        edit_shortcut(message[1] == VFM_CLIPBOARD_COPY ? XK_c : XK_x, false);
        return true;
    case VFM_CLIPBOARD_SELECT_ALL:
        edit_shortcut(XK_a, false);
        return true;
    case VFM_CLIPBOARD_UNDO:
    case VFM_CLIPBOARD_REDO:
        edit_shortcut(XK_z, message[1] == VFM_CLIPBOARD_REDO);
        return true;
    case VFM_CLIPBOARD_RELEASE_INPUT:
        if (stream->subscribed) watch_cursor(false);
        *stream = (struct cursor_stream){0};
        release_all();
        return true;
    default:
        return false;
    }
}

static bool handle(int connection, struct cursor_stream *stream, const uint8_t m[8]) {
    uint16_t a = m[2] | m[3] << 8;
    uint32_t b = m[4] | m[5] << 8 | m[6] << 16 | (uint32_t)m[7] << 24;
    switch (m[0]) {
    case 1: {
        KeyCode kc = XKeysymToKeycode(dpy, (KeySym)b);
        if (!kc) return true;
        XTestFakeKeyEvent(dpy, kc, m[1] != 0, 0);
        held_keys[kc] = m[1] != 0;
        break;
    }
    case 2:
        if (a == 0 || a >= 16) return true;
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
        /* Warp instead of an absolute XTest motion. The X server reports an absolute XTest
         * motion's desktop coordinates as raw valuators of the relative XTest pointer, and
         * Wine forwards those as a raw mouse delta, so a click at (1500, 900) turned the
         * camera by that much. A warp moves the cursor without a raw event. */
        XWarpPointer(dpy, None, DefaultRootWindow(dpy), 0, 0, 0, 0,
                     x + (int)((uint64_t)a * w / 65536), y + (int)((uint64_t)b * h / 65536));
        break;
    }
    case 5: {
        if (m[1] == 2) {
            uint64_t features = INPUT_CURSOR_FEATURE | VFM_LAYOUT_FEATURE;
            if (vfm_clipboard_available()) features |= VFM_CLIPBOARD_FEATURE;
            if (virtual_motion >= 0) features |= VFM_VIRTIO_POINTER_FEATURE;
            return reply_u64(connection, features);
        }
        uint64_t desktop = set_desktop(a, b);
        return reply_u64(connection, desktop | (m[1] == 1 ? INPUT_CURSOR_FEATURE : 0));
    }
    case 6:
        if (m[1] != 1) return reply_u64(connection, cursor_state());
        if (!stream->subscribed) watch_cursor(true);
        stream->subscribed = true;
        stream->clip = find_clip_window();
        stream->flags = stream->clip != None ? CURSOR_LOCKED : free_cursor_flags();
        return reply_u64(connection, INPUT_CURSOR_FEATURE | INPUT_CURSOR_STREAM | stream->flags);
    default:
        return true;
    }
    XFlush(dpy);
    return true;
}

static void serve(int connection) {
    uint8_t message[8 + VFM_CLIPBOARD_LIMIT];
    size_t have = 0, size = 8;
    struct cursor_stream stream = {0};
    struct pollfd fds[] = {{ .fd = connection, .events = POLLIN },
                           { .fd = ConnectionNumber(dpy), .events = POLLIN },
                           { .fd = virtual_motion, .events = POLLIN }};
    virtual_dx = virtual_dy = 0;
    while (send_cursor_changes(connection, &stream) && vfm_clipboard_expire(connection)) {
        int timeout = XEventsQueued(dpy, QueuedAlready) ? 0 : vfm_clipboard_poll_timeout();
        fds[2].fd = virtual_motion;
        int ready = poll(fds, 3, timeout);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || (fds[1].revents & (POLLERR | POLLHUP | POLLNVAL))) break;
        if (fds[2].revents) {
            bool connected = !(fds[0].revents & (POLLERR | POLLHUP | POLLNVAL));
            read_virtual_motion(fds[2].revents, connected && stream.subscribed && stream.flags == CURSOR_LOCKED);
            // Renegotiate over TCP after losing the device so the host falls back.
            if (virtual_motion < 0) break;
        }
        if (!fds[0].revents) continue;
        ssize_t count = read(connection, message + have, size - have);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) break;
        have += count;
        if (have < size) continue;
        if (message[0] == VFM_INPUT_CLIPBOARD) {
            uint8_t operation = message[1];
            uint16_t id = message[2] | (uint16_t)message[3] << 8;
            uint32_t length = message[4] | (uint32_t)message[5] << 8 |
                              (uint32_t)message[6] << 16 | (uint32_t)message[7] << 24;
            bool copy = operation == VFM_CLIPBOARD_COPY || operation == VFM_CLIPBOARD_CUT;
            if (!vfm_clipboard_available() || copy != (id != 0)) break;
            if (operation == VFM_CLIPBOARD_PASTE) {
                if (!length || length > VFM_CLIPBOARD_LIMIT) break;
                if (size == 8) {
                    size += length;
                    continue;
                }
            } else if (length) {
                break;
            }
            if (!handle_clipboard(&stream, message, id, length)) break;
        } else if (message[0] == VFM_INPUT_LAYOUT) {
            unsigned displays = message[1];
            if (!displays || displays > VFM_MAX_DISPLAYS) break;
            if (size == 8) {
                size += 8 * displays;
                continue;
            }
            bool ok = set_layout(message + 8, displays);
            if (!reply_u64(connection, INPUT_CURSOR_FEATURE | (ok ? VFM_LAYOUT_FEATURE : 0))) break;
        } else if (!handle(connection, &stream, message)) break;
        have = 0;
        size = 8;
    }
    if (stream.subscribed) watch_cursor(false);
    vfm_clipboard_cancel();
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (!(dpy = XOpenDisplay(NULL))) { fprintf(stderr, "vfm-input-agent: cannot open display\n"); return 1; }
    previous_x_error = XSetErrorHandler(ignore_destroyed_window);
    active_window = XInternAtom(dpy, "_NET_ACTIVE_WINDOW", False);
    int ev, er, maj, min;
    if (XFixesQueryExtension(dpy, &ev, &er) && XFixesQueryVersion(dpy, &maj, &min) && maj >= 2)
        xfixes_event = ev;
    if (!XTestQueryExtension(dpy, &ev, &er, &maj, &min)) { fprintf(stderr, "vfm-input-agent: no XTest\n"); return 1; }
    if (XRRQueryExtension(dpy, &ev, &er) && XRRQueryVersion(dpy, &maj, &min) && (maj > 1 || (maj == 1 && min >= 2))) {
        randr_event = ev;
        XRRSelectInput(dpy, DefaultRootWindow(dpy), RRScreenChangeNotifyMask);
    }
    if (argc == 3 && !strcmp(argv[1], "--layout")) {
        bool ok = startup_layout(argv[2]);
        XCloseDisplay(dpy);
        return ok ? 0 : 1;
    }
    vfm_clipboard_init(dpy, xfixes_event, reply_clipboard);
    int port = argc > 1 ? atoi(argv[1]) : 7002;
    int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in sa = { .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_ANY) };
    if (bind(ls, (struct sockaddr *)&sa, sizeof sa) || listen(ls, 1)) { perror("vfm-input-agent: listen"); return 1; }
    virtual_motion = open(VFM_VIRTIO_POINTER_DEVICE, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    struct pollfd idle[] = {{ .fd = ls, .events = POLLIN },
                            { .fd = ConnectionNumber(dpy), .events = POLLIN },
                            { .fd = virtual_motion, .events = POLLIN }};
    struct cursor_stream unused = {0};
    for (;;) {
        // Serve selection requests even after the host game window loses focus.
        if (!send_cursor_changes(-1, &unused)) return 1;
        idle[2].fd = virtual_motion;
        int ready = poll(idle, 3, XEventsQueued(dpy, QueuedAlready) ? 0 : -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || ((idle[0].revents | idle[1].revents) & (POLLERR | POLLHUP | POLLNVAL))) return 1;
        if (idle[2].revents) read_virtual_motion(idle[2].revents, false);
        if (!(idle[0].revents & POLLIN)) continue;
        int c = accept(ls, NULL, NULL);
        if (c < 0) continue;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        struct timeval timeout = { .tv_sec = 1 };
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        serve(c);
        close(c);
        release_all();
    }
}
