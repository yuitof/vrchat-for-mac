/* SPDX-License-Identifier: MIT */
#include "x11-clipboard.h"
#include "clipboard-protocol.h"
#include <X11/Xatom.h>
#include <X11/extensions/Xfixes.h>
#include <string.h>
#include <time.h>

static Display *display;
static int fixes_event;
static VfmClipboardReply send_reply;
static Window owner_window;
static Atom clipboard, utf8, targets, incr, property;
static uint8_t owned_text[VFM_CLIPBOARD_LIMIT];
static size_t owned_length;

static struct {
    Window window, owner;
    uint16_t id;
    int64_t deadline;
    bool incremental;
    size_t length;
    uint8_t text[VFM_CLIPBOARD_LIMIT];
} request;

static int64_t now_millis(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static bool valid_text(const uint8_t *text, size_t length) {
    for (size_t i = 0; i < length;) {
        uint8_t lead = text[i++];
        if (!lead) return false;
        if (lead < 0x80) continue;
        unsigned extra;
        uint32_t scalar, minimum;
        if (lead >= 0xc2 && lead <= 0xdf) { extra = 1; scalar = lead & 0x1f; minimum = 0x80; }
        else if (lead >= 0xe0 && lead <= 0xef) { extra = 2; scalar = lead & 0x0f; minimum = 0x800; }
        else if (lead >= 0xf0 && lead <= 0xf4) { extra = 3; scalar = lead & 0x07; minimum = 0x10000; }
        else return false;
        if (length - i < extra) return false;
        while (extra--) {
            uint8_t byte = text[i++];
            if ((byte & 0xc0) != 0x80) return false;
            scalar = (scalar << 6) | (byte & 0x3f);
        }
        if (scalar < minimum || scalar > 0x10ffff || (scalar >= 0xd800 && scalar <= 0xdfff)) return false;
    }
    return true;
}

void vfm_clipboard_init(Display *dpy, int event, VfmClipboardReply reply) {
    display = dpy;
    fixes_event = event;
    send_reply = reply;
    if (event < 0) return;
    clipboard = XInternAtom(display, "CLIPBOARD", False);
    utf8 = XInternAtom(display, "UTF8_STRING", False);
    targets = XInternAtom(display, "TARGETS", False);
    incr = XInternAtom(display, "INCR", False);
    property = XInternAtom(display, "_VFM_CLIPBOARD", False);
    owner_window = XCreateSimpleWindow(display, DefaultRootWindow(display), 0, 0, 1, 1, 0, 0, 0);
}

bool vfm_clipboard_available(void) { return owner_window != None; }

bool vfm_clipboard_set(const uint8_t *text, size_t length) {
    if (!length || length > sizeof owned_text || !valid_text(text, length)) return false;
    XSetSelectionOwner(display, clipboard, owner_window, CurrentTime);
    if (XGetSelectionOwner(display, clipboard) != owner_window) return false;
    memcpy(owned_text, text, length);
    owned_length = length;
    return true;
}

void vfm_clipboard_cancel(void) {
    if (!request.window) return;
    XDestroyWindow(display, request.window);
    XFlush(display);
    request.window = None;
}

void vfm_clipboard_begin(uint16_t id) {
    vfm_clipboard_cancel();
    request.window = XCreateSimpleWindow(display, DefaultRootWindow(display), 0, 0, 1, 1, 0, 0, 0);
    request.owner = None;
    request.id = id;
    request.length = 0;
    request.incremental = false;
    request.deadline = now_millis() + VFM_CLIPBOARD_TIMEOUT_MS;
    XSelectInput(display, request.window, PropertyChangeMask);
    XFixesSelectSelectionInput(display, request.window, clipboard, XFixesSetSelectionOwnerNotifyMask);
}

static bool finish(int connection, bool received_text) {
    if (!request.window) return true;
    size_t length = received_text && valid_text(request.text, request.length) ? request.length : 0;
    uint16_t id = request.id;
    vfm_clipboard_cancel();
    return send_reply(connection, id, request.text, length);
}

int vfm_clipboard_poll_timeout(void) {
    if (!request.window) return -1;
    int64_t remaining = request.deadline - now_millis();
    return remaining > 0 ? (int)remaining : 0;
}

bool vfm_clipboard_expire(int connection) {
    return vfm_clipboard_poll_timeout() != 0 || finish(connection, false);
}

static void serve_selection(const XSelectionRequestEvent *selection) {
    XEvent reply = {0};
    reply.xselection = (XSelectionEvent){
        .type = SelectionNotify, .display = display, .requestor = selection->requestor,
        .selection = selection->selection, .target = selection->target, .time = selection->time,
    };
    Atom destination = selection->property != None ? selection->property : selection->target;
    if (owned_length && selection->selection == clipboard) {
        if (selection->target == targets) {
            Atom formats[] = {targets, utf8};
            XChangeProperty(display, selection->requestor, destination, XA_ATOM, 32, PropModeReplace,
                            (const unsigned char *)formats, sizeof formats / sizeof formats[0]);
            reply.xselection.property = destination;
        } else if (selection->target == utf8) {
            XChangeProperty(display, selection->requestor, destination, utf8, 8, PropModeReplace,
                            owned_text, (int)owned_length);
            reply.xselection.property = destination;
        }
    }
    XSendEvent(display, selection->requestor, False, 0, &reply);
    XFlush(display);
}

static bool read_selection(int connection, bool first) {
    Atom type;
    int format;
    unsigned long items, remaining;
    unsigned char *data = NULL;
    int status = XGetWindowProperty(display, request.window, property, 0, VFM_CLIPBOARD_LIMIT / 4,
                                    True, AnyPropertyType, &type, &format, &items, &remaining, &data);
    bool ok = status == Success && !remaining;
    bool complete = true;
    if (ok && first && type == incr && format == 32 && items == 1) {
        ok = ((unsigned long *)data)[0] <= VFM_CLIPBOARD_LIMIT;
        request.incremental = ok;
        complete = !ok;
    } else if (ok && type == utf8 && format == 8 && items <= VFM_CLIPBOARD_LIMIT - request.length) {
        if (items) memcpy(request.text + request.length, data, items);
        request.length += items;
        complete = !request.incremental || items == 0;
    } else {
        ok = false;
    }
    if (data) XFree(data);
    if (complete) return finish(connection, ok);
    XFlush(display);
    return true;
}

bool vfm_clipboard_event(int connection, XEvent *event) {
    if (!owner_window) return true;
    if (event->type == SelectionRequest && event->xselectionrequest.owner == owner_window) {
        serve_selection(&event->xselectionrequest);
    } else if (event->type == SelectionClear && event->xselectionclear.window == owner_window &&
               event->xselectionclear.selection == clipboard &&
               XGetSelectionOwner(display, clipboard) != owner_window) {
        memset(owned_text, 0, owned_length);
        owned_length = 0;
    }
    if (!request.window) return true;
    if (!vfm_clipboard_expire(connection)) return false;
    if (!request.window) return true;
    if (event->type == fixes_event + XFixesSelectionNotify) {
        XFixesSelectionNotifyEvent *change = (XFixesSelectionNotifyEvent *)event;
        if (change->window == request.window && change->selection == clipboard &&
            change->owner != None && change->owner != owner_window && request.owner == None) {
            request.owner = change->owner;
            XConvertSelection(display, clipboard, utf8, property, request.window, change->timestamp);
            XFlush(display);
        }
    } else if (event->type == SelectionNotify && event->xselection.requestor == request.window &&
               event->xselection.selection == clipboard && event->xselection.target == utf8) {
        if (event->xselection.property != property || XGetSelectionOwner(display, clipboard) != request.owner)
            return finish(connection, false);
        // A property can precede SelectionNotify on the same X11 stream.
        return read_selection(connection, true);
    } else if (event->type == PropertyNotify && request.incremental &&
               event->xproperty.window == request.window && event->xproperty.atom == property &&
               event->xproperty.state == PropertyNewValue) {
        return read_selection(connection, false);
    }
    return true;
}
