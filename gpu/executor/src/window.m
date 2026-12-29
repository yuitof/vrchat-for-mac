// Host windows for guest swapchains, and their input (M12).
//
// DXMT asks for a Metal view for a guest HWND; the host answers with a native
// macOS window whose content view is backed by a CAMetalLayer. DXMT's own layer,
// drawable and present functions then run unchanged on that layer.
//
// Input in the window goes to the guest's input agent (guest/input-agent), which
// injects it into the guest X server. Click to engage relative gameplay input.
// A gameplay click locks the Mac cursor. The launcher reports when Mission Control takes over.
// When Wine releases confinement, use absolute positions over the game image
// and let the Mac cursor cross the window edge.
//
// Settings is a Liquid Glass sidebar in this window (app/GameSidebar.swift).
// Opening it takes the mouse and keyboard from the game.
//
// Requires the executor to run AppKit on its main thread (VFM_APP_LOOP=1).
//
// SPDX-License-Identifier: MIT
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <errno.h>
#include <float.h>
#include <math.h>
#include <notify.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#import "../../../app/GameSidebar.h"
#import "corner-blur.h"
#include "../../../guest/input-agent/display-layout.h"
#include "../../../guest/input-agent/clipboard-protocol.h"
#include "../../../guest/input-agent/virtio-pointer.h"

// ---- virtio-input events and virtio-vsock control --------------------------------------------
// 8-byte messages: [u8 type][u8 down][u16 a][u32 b]
//   1 key      down, keysym in b (X11 keysym)
//   2 button   down, a = X button (1 left, 2 middle, 3 right, 4/5 wheel up/down, 6/7 wheel left/right)
//   3 motion   relative: a = (int16) dx, b = (int16) dy
//   4 position absolute in the guest's focused window: a = x, b = y (0..65535 each)
//   5 desktop  set the guest display to a by b pixels, with width and height in the reply
//              down=1 requests feature flags in the high bits of the reply
//   6 cursor   down=1 requests a snapshot and subscribes to tagged change frames
enum { EV_KEY = 1, EV_BUTTON = 2, EV_REL = 3, EV_ABS = 4, EV_DESKTOP = 5, EV_CURSOR = 6 };
#define INPUT_CURSOR_FEATURE (UINT64_C(1) << 63)
#define INPUT_CURSOR_STREAM (UINT64_C(1) << 62)
#define INPUT_CURSOR_EVENT (UINT64_C(1) << 61)
enum { CURSOR_LOCKED = 1, CURSOR_FREE = 2, CURSOR_VISIBLE = 4 };

// Matches the launcher's per-session notification state.
typedef enum {
    MISSION_CONTROL_UNAVAILABLE, MISSION_CONTROL_CLOSED, MISSION_CONTROL_OPEN
} MissionControlState;
static MissionControlState mission_control_state;
static NSString *mission_control_refresh_event;
// Open while Mission Control or a system panel has the keyboard (launcher's observer).
static BOOL overview_open(void) {
    return mission_control_state == MISSION_CONTROL_OPEN;
}

typedef void (^InputReply)(uint64_t);
typedef void (^ClipboardReply)(NSData *);

// Connection and frame state are owned by input_queue.
static int input_fd = -1;
static int input_events_fd = -1;
static uint32_t input_session, input_sequence;
static dispatch_queue_t input_queue;
static dispatch_source_t input_read_source;
static InputReply input_cursor_update;
static uint8_t input_frame[8];
static size_t input_frame_bytes;
static BOOL input_capabilities_known, input_supports_layout, input_supports_clipboard;
static BOOL input_close_after_copy;
static uint16_t input_copy_id, input_reply_id;
static uint64_t input_copy_deadline;
static ClipboardReply input_copy_reply;
static NSMutableData *input_clipboard_body;
static size_t input_clipboard_bytes;

static void input_close(void) {
    if (input_fd < 0) return;
    shutdown(input_fd, SHUT_RDWR);
    input_fd = -1;
    input_frame_bytes = 0;
    input_capabilities_known = NO;
    input_supports_layout = NO;
    input_supports_clipboard = NO;
    input_session = input_sequence = 0;
    if (input_events_fd >= 0) close(input_events_fd);
    input_events_fd = -1;
    input_close_after_copy = NO;
    input_copy_reply = nil;
    input_clipboard_body = nil;
    input_clipboard_bytes = 0;
    dispatch_source_cancel(input_read_source);
    input_read_source = nil;
    InputReply update = input_cursor_update;
    input_cursor_update = nil;
    if (update) dispatch_async(dispatch_get_main_queue(), ^{ update(0); });
}

// Returns 1 when complete, 0 if a nonblocking read needs more data, and -1 on failure.
static int input_read_bytes(void *buffer, size_t size, size_t *have, int flags) {
    while (*have < size) {
        ssize_t count = recv(input_fd, (uint8_t *)buffer + *have, size - *have, flags);
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && flags == MSG_DONTWAIT && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
        if (count <= 0) return -1;
        *have += count;
    }
    return 1;
}

static void input_finish_copy(NSData *text) {
    ClipboardReply reply = input_copy_reply;
    input_copy_reply = nil;
    if (reply && text.length && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < input_copy_deadline)
        dispatch_async(dispatch_get_main_queue(), ^{ reply(text); });
    if (input_close_after_copy) input_close();
}

static int input_read_clipboard_body(int flags) {
    int status = input_read_bytes(input_clipboard_body.mutableBytes, input_clipboard_body.length,
                                  &input_clipboard_bytes, flags);
    if (status != 1) return status;
    NSData *text = input_clipboard_body;
    input_clipboard_body = nil;
    input_clipboard_bytes = 0;
    if (input_reply_id == input_copy_id && input_copy_reply) input_finish_copy(text);
    return 1;
}

static int input_read_frame(int flags, uint64_t *value) {
    if (input_clipboard_body) {
        int status = input_read_clipboard_body(flags);
        if (status != 1) return status;
        *value = VFM_CLIPBOARD_REPLY;
        return 1;
    }
    int status = input_read_bytes(input_frame, sizeof input_frame, &input_frame_bytes, flags);
    if (status != 1) return status;
    *value = 0;
    for (unsigned i = 0; i < sizeof input_frame; i++) *value |= (uint64_t)input_frame[i] << (8 * i);
    input_frame_bytes = 0;
    // Ordinary replies use cursor/display feature bits and values below bit 48.
    if (!(*value & VFM_CLIPBOARD_REPLY)) return 1;

    uint32_t length = (uint32_t)*value;
    uint16_t id = (uint16_t)(*value >> 32);
    if (!input_supports_clipboard || (*value & ~VFM_CLIPBOARD_REPLY_MASK) || !id ||
        length > VFM_CLIPBOARD_LIMIT) return -1;
    input_reply_id = id;
    input_clipboard_body = [NSMutableData dataWithLength:length];
    *value = VFM_CLIPBOARD_REPLY;
    return input_read_clipboard_body(flags);
}

static BOOL valid_cursor_flags(uint64_t flags) {
    return flags == CURSOR_LOCKED || flags == CURSOR_FREE || flags == (CURSOR_FREE | CURSOR_VISIBLE);
}

static BOOL input_receive_cursor(uint64_t value) {
    if (!input_cursor_update || !(value & INPUT_CURSOR_EVENT) ||
        !valid_cursor_flags(value & ~INPUT_CURSOR_EVENT)) return NO;
    InputReply update = input_cursor_update;
    dispatch_async(dispatch_get_main_queue(), ^{ update(value); });
    return YES;
}

static BOOL input_read_reply(uint64_t *value) {
    for (unsigned i = 0; i < 64; i++) {
        if (input_read_frame(0, value) != 1) return NO;
        if (*value == VFM_CLIPBOARD_REPLY) continue;
        if (!(*value & INPUT_CURSOR_EVENT)) return YES;
        if (!input_receive_cursor(*value)) return NO;
    }
    return NO;
}

static int input_open_socket(const char *path, int type) {
    if (!path) return -1;
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    size_t length = strlcpy(address.sun_path, path, sizeof address.sun_path);
    if (!length || length >= sizeof address.sun_path) return -1;
    int fd = socket(AF_UNIX, type, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    struct timeval timeout = { .tv_sec = 1 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    if (connect(fd, (struct sockaddr *)&address, SUN_LEN(&address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void input_connect(void) {
    if (input_fd >= 0) return;
    int fd = input_open_socket(getenv("VFM_VIRTIO_INPUT_CONTROL"), SOCK_STREAM);
    if (fd < 0) return;
    input_fd = fd;
    input_read_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, input_queue);
    dispatch_source_set_cancel_handler(input_read_source, ^{ close(fd); });
    dispatch_source_set_event_handler(input_read_source, ^{
        if (fd != input_fd) return;
        for (unsigned i = 0; i < 64; i++) {
            uint64_t value;
            int status = input_read_frame(MSG_DONTWAIT, &value);
            if (!status) return;
            if (status < 0 || (value != VFM_CLIPBOARD_REPLY && !input_receive_cursor(value))) {
                input_close();
                return;
            }
            if (fd != input_fd) return;
        }
    });
    dispatch_resume(input_read_source);
}

static NSData *input_message(uint8_t type, uint8_t down, uint16_t a, uint32_t b) {
    uint8_t m[8] = { type, down, (uint8_t)a, (uint8_t)(a >> 8), (uint8_t)b, (uint8_t)(b >> 8), (uint8_t)(b >> 16),
                     (uint8_t)(b >> 24) };
    return [NSData dataWithBytes:m length:sizeof m];
}

static BOOL input_write(NSData *message) {
    const uint8_t *bytes = message.bytes;
    size_t left = message.length;
    while (left) {
        ssize_t sent = write(input_fd, bytes, left);
        if (sent < 0 && errno == EINTR) continue;
        if (sent <= 0) return NO;
        left -= sent;
        bytes += sent;
    }
    return YES;
}

static BOOL input_negotiate(void) {
    if (input_fd < 0) return NO;
    if (input_capabilities_known) return YES;
    uint64_t reply;
    if (!input_write(input_message(EV_DESKTOP, 2, 0, 0)) || !input_read_reply(&reply)) {
        input_close();
        return NO;
    }
    input_capabilities_known = YES;
    input_supports_layout = (reply & VFM_LAYOUT_FEATURE) != 0;
    input_supports_clipboard = (reply & VFM_CLIPBOARD_FEATURE) != 0;
    if (!(reply & VFM_VIRTIO_INPUT_FEATURE)) {
        input_close();
        return NO;
    }
    return YES;
}

static BOOL input_write_event(NSData *message) {
    if (!input_negotiate()) return NO;
    if (!input_session) {
        input_events_fd = input_open_socket(getenv("VFM_VIRTIO_INPUT_EVENTS"), SOCK_DGRAM);
        if (input_events_fd < 0) return NO;
        uint32_t session;
        do { session = arc4random(); } while (!session);
        uint64_t reply;
        if (!input_write(input_message(VFM_VIRTIO_INPUT_SESSION, 0, 0, session)) ||
            !input_read_reply(&reply) || reply != VFM_VIRTIO_INPUT_FEATURE) return NO;
        input_session = session;
        fprintf(stderr, "vfm-window: using virtio-input for keyboard and pointer, vsock for control\n");
    }
    if (input_sequence == UINT32_MAX) return NO;
    uint32_t sequence = ++input_sequence;
    uint8_t report[VFM_VIRTIO_INPUT_REPORT_SIZE];
    for (unsigned i = 0; i < 4; i++) {
        report[i] = (uint8_t)(input_session >> (8 * i));
        report[4 + i] = (uint8_t)(sequence >> (8 * i));
    }
    memcpy(report + 8, message.bytes, 8);
    ssize_t sent;
    do { sent = send(input_events_fd, report, sizeof report, MSG_DONTWAIT); }
    while (sent < 0 && errno == EINTR);
    if (sent == sizeof report) return YES;
    fprintf(stderr, "vfm-window: virtio-input send failed (%d)\n", errno);
    return NO;
}

static void input_request(uint8_t type, uint8_t down, uint16_t a, uint32_t b, InputReply complete, InputReply cursor_update) {
    NSData *msg = input_message(type, down, a, b);
    dispatch_async(input_queue, ^{
        input_close_after_copy = NO;
        input_connect();
        if (type >= EV_KEY && type <= EV_ABS) {
            if (input_fd >= 0 && !input_write_event(msg)) input_close();
            return;
        }
        uint64_t value = 0;
        if (input_fd >= 0) {
            if (!input_write(msg) || (complete && !input_read_reply(&value))) {
                input_close();
                value = 0;
            } else if (cursor_update && (value & (INPUT_CURSOR_FEATURE | INPUT_CURSOR_STREAM)) ==
                       (INPUT_CURSOR_FEATURE | INPUT_CURSOR_STREAM)) {
                input_cursor_update = cursor_update;
            }
        }
        if (complete) dispatch_async(dispatch_get_main_queue(), ^{ complete(value); });
    });
}

static void input_send(uint8_t type, uint8_t down, uint16_t a, uint32_t b) {
    input_request(type, down, a, b, nil, nil);
}

static void input_configure_displays(NSData *layout, uint16_t width, uint16_t height, InputReply complete) {
    dispatch_async(input_queue, ^{
        input_close_after_copy = NO;
        input_connect();
        uint64_t reply = 0;
        if (input_negotiate()) {
            // Xvnc may allocate a new framebuffer before acknowledging the topology.
            struct timeval timeout = { .tv_sec = 4 };
            setsockopt(input_fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
            NSData *request = input_supports_layout ? layout : input_message(EV_DESKTOP, 1, width, height);
            if (request && (!input_write(request) || !input_read_reply(&reply))) {
                input_close();
                reply = 0;
            }
            if (input_fd >= 0) {
                timeout.tv_sec = 1;
                setsockopt(input_fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ complete(reply); });
    });
}

static void input_edit(uint8_t operation, NSData *text, ClipboardReply reply) {
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + VFM_CLIPBOARD_TIMEOUT_MS * NSEC_PER_MSEC;
    dispatch_async(input_queue, ^{
        input_close_after_copy = NO;
        input_connect();
        if (!input_negotiate() || !input_supports_clipboard) return;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now >= deadline) return;
        uint16_t id = 0;
        if (reply) {
            if (++input_copy_id == 0) ++input_copy_id;
            id = input_copy_id;
            input_copy_deadline = deadline;
            input_copy_reply = reply;
        }
        NSData *header = input_message(VFM_INPUT_CLIPBOARD, operation, id, (uint32_t)text.length);
        if (text.length) {
            NSMutableData *message = [header mutableCopy];
            [message appendData:text];
            header = message;
        }
        // The guest waits for prior keyboard/pointer events before applying the edit.
        if ((input_sequence &&
             !input_write(input_message(VFM_VIRTIO_INPUT_SESSION, 1, 0, input_sequence))) ||
            !input_write(header)) { input_close(); return; }
        if (reply) {
            now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            int64_t remaining = now < deadline ? (int64_t)(deadline - now) : 0;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, remaining), input_queue, ^{
                if (input_copy_reply == reply && input_copy_id == id) input_finish_copy(nil);
            });
        }
    });
}

static void release_guest_input(void) {
    dispatch_async(input_queue, ^{
        if (input_copy_reply) {
            if (input_write(input_message(VFM_INPUT_CLIPBOARD, VFM_CLIPBOARD_RELEASE_INPUT, 0, 0))) {
                input_close_after_copy = YES;
                input_session = input_sequence = 0;
                if (input_events_fd >= 0) close(input_events_fd);
                input_events_fd = -1;
                return;
            }
        }
        input_close();
    });
}

// macOS virtual key code -> X11 keysym (US layout positions)
static uint32_t keysym_of(unsigned short kc) {
    switch (kc) {
    case kVK_ANSI_A: return 'a'; case kVK_ANSI_B: return 'b'; case kVK_ANSI_C: return 'c'; case kVK_ANSI_D: return 'd';
    case kVK_ANSI_E: return 'e'; case kVK_ANSI_F: return 'f'; case kVK_ANSI_G: return 'g'; case kVK_ANSI_H: return 'h';
    case kVK_ANSI_I: return 'i'; case kVK_ANSI_J: return 'j'; case kVK_ANSI_K: return 'k'; case kVK_ANSI_L: return 'l';
    case kVK_ANSI_M: return 'm'; case kVK_ANSI_N: return 'n'; case kVK_ANSI_O: return 'o'; case kVK_ANSI_P: return 'p';
    case kVK_ANSI_Q: return 'q'; case kVK_ANSI_R: return 'r'; case kVK_ANSI_S: return 's'; case kVK_ANSI_T: return 't';
    case kVK_ANSI_U: return 'u'; case kVK_ANSI_V: return 'v'; case kVK_ANSI_W: return 'w'; case kVK_ANSI_X: return 'x';
    case kVK_ANSI_Y: return 'y'; case kVK_ANSI_Z: return 'z';
    case kVK_ANSI_0: return '0'; case kVK_ANSI_1: return '1'; case kVK_ANSI_2: return '2'; case kVK_ANSI_3: return '3';
    case kVK_ANSI_4: return '4'; case kVK_ANSI_5: return '5'; case kVK_ANSI_6: return '6'; case kVK_ANSI_7: return '7';
    case kVK_ANSI_8: return '8'; case kVK_ANSI_9: return '9';
    case kVK_ANSI_Minus: return 0x2d; case kVK_ANSI_Equal: return 0x3d; case kVK_ANSI_LeftBracket: return 0x5b;
    case kVK_ANSI_RightBracket: return 0x5d; case kVK_ANSI_Backslash: return 0x5c; case kVK_ANSI_Semicolon: return 0x3b;
    case kVK_ANSI_Quote: return 0x27; case kVK_ANSI_Comma: return 0x2c; case kVK_ANSI_Period: return 0x2e;
    case kVK_ANSI_Slash: return 0x2f; case kVK_ANSI_Grave: return 0x60;
    case kVK_Space: return 0x20; case kVK_Return: return 0xff0d; case kVK_Tab: return 0xff09;
    case kVK_Escape: return 0xff1b; case kVK_Delete: return 0xff08; case kVK_ForwardDelete: return 0xffff;
    case kVK_LeftArrow: return 0xff51; case kVK_UpArrow: return 0xff52; case kVK_RightArrow: return 0xff53;
    case kVK_DownArrow: return 0xff54; case kVK_Home: return 0xff50; case kVK_End: return 0xff57;
    case kVK_PageUp: return 0xff55; case kVK_PageDown: return 0xff56;
    case kVK_Shift: return 0xffe1; case kVK_RightShift: return 0xffe2; case kVK_Control: return 0xffe3;
    case kVK_RightControl: return 0xffe4; case kVK_Option: return 0xffe9; case kVK_RightOption: return 0xffea;
    case kVK_CapsLock: return 0xffe5;
    case kVK_F1: return 0xffbe; case kVK_F2: return 0xffbf; case kVK_F3: return 0xffc0; case kVK_F4: return 0xffc1;
    case kVK_F5: return 0xffc2; case kVK_F6: return 0xffc3; case kVK_F7: return 0xffc4; case kVK_F8: return 0xffc5;
    case kVK_F9: return 0xffc6; case kVK_F10: return 0xffc7; case kVK_F11: return 0xffc8; case kVK_F12: return 0xffc9;
    case kVK_ANSI_Keypad0: return 0xffb0; case kVK_ANSI_Keypad1: return 0xffb1; case kVK_ANSI_Keypad2: return 0xffb2;
    case kVK_ANSI_Keypad3: return 0xffb3; case kVK_ANSI_Keypad4: return 0xffb4; case kVK_ANSI_Keypad5: return 0xffb5;
    case kVK_ANSI_Keypad6: return 0xffb6; case kVK_ANSI_Keypad7: return 0xffb7; case kVK_ANSI_Keypad8: return 0xffb8;
    case kVK_ANSI_Keypad9: return 0xffb9; case kVK_ANSI_KeypadEnter: return 0xff8d;
    case kVK_ANSI_KeypadPlus: return 0xffab; case kVK_ANSI_KeypadMinus: return 0xffad;
    case kVK_ANSI_KeypadMultiply: return 0xffaa; case kVK_ANSI_KeypadDivide: return 0xffaf;
    case kVK_ANSI_KeypadDecimal: return 0xffae;
    default: return 0;
    }
}

static CGDirectDisplayID screen_id(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

static NSURL *game_window_state_url(void) {
    const char *path = getenv("VFM_GAME_WINDOW_STATE_PATH");
    return path ? [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil] : nil;
}

// Saved states from earlier versions held VRChat's 1024x768-pixel startup size; ignore them once.
static const NSInteger game_window_state_version = 2;

static void set_windowed_titlebar(NSWindow *window, BOOL windowed) {
    window.titlebarAppearsTransparent = windowed;
    window.titleVisibility = windowed ? NSWindowTitleHidden : NSWindowTitleVisible;
    window.toolbar.visible = windowed;  // the sidebar's, only for the shape of the window
}

static NSCursor *invisible_cursor(void) {
    static NSCursor *cursor;
    if (!cursor) {
        NSImage *image = [NSImage imageWithSize:NSMakeSize(1, 1) flipped:NO drawingHandler:^BOOL(NSRect rect) {
            [NSColor.clearColor setFill];
            NSRectFillUsingOperation(rect, NSCompositingOperationCopy);
            return YES;
        }];
        cursor = [[NSCursor alloc] initWithImage:image hotSpot:NSZeroPoint];
    }
    return cursor;
}

static const struct {
    const char *title;
    const char *key;
    uint8_t operation;
    BOOL shifted;
} game_edit_commands[] = {
    {"Undo", "z", VFM_CLIPBOARD_UNDO, NO},
    {"Redo", "z", VFM_CLIPBOARD_REDO, YES},
    {0},
    {"Cut", "x", VFM_CLIPBOARD_CUT, NO},
    {"Copy", "c", VFM_CLIPBOARD_COPY, NO},
    {"Paste", "v", VFM_CLIPBOARD_PASTE, NO},
    {0},
    {"Select All", "a", VFM_CLIPBOARD_SELECT_ALL, NO},
};

@interface VfmView : NSView <CALayerDelegate>
@property(nonatomic) BOOL relativeMouse;
@property(nonatomic) CFMachPortRef relativeMotionTap;
@property(nonatomic) BOOL mouseArmed;
@property(nonatomic) NSTimeInterval pointerLockTime;
@property(nonatomic) BOOL firstLockedMotion;
@property(nonatomic) BOOL releaseShortcutHeld;
@property(nonatomic) BOOL pointerInWindow;
@property(nonatomic) BOOL hidesImageCursor;
// Mouse-look outlives focus loss and is restored whenever the game is focused again.
@property(nonatomic) BOOL wantsCapture;
@property(nonatomic) CGPoint captureLostPoint;
@property(nonatomic, strong) NSTimer *resumeTimer;
@property(nonatomic) BOOL inputSuspended;
@property(nonatomic) BOOL guestInputInUse;
@property(nonatomic) BOOL supportsCursorState;
@property(nonatomic) BOOL cursorUpdatesStarted;
@property(nonatomic) BOOL cursorQueryPending;
@property(nonatomic) uint8_t guestCursor;
@property(nonatomic) uint16_t heldButtons;
@property(nonatomic) NSUInteger inputEpoch;
@property(nonatomic, strong) NSTimer *legacyCursorTimer;
@property(nonatomic, strong) CAMetalLayer *gameLayer;
@property(nonatomic) CGSize lastDrawable;
@property(nonatomic, strong) NSTimer *sizeTimer;
// Zero while visible. Set on the main thread and read by the executor.
@property(atomic) CFTimeInterval hiddenFrameInterval;
@property(atomic) double displayRefreshRate; // main thread writes, executor reads
@property(atomic) uint64_t windowPixels;     // width in low 32 bits, height in high 32 bits
@property(nonatomic) uint32_t fullscreenState; // 1 windowed, 2 fullscreen
@property(atomic) uint32_t reportedFullscreenState;
@property(nonatomic) BOOL changingFullscreen;
@property(nonatomic) BOOL settingDesktop;
@property(nonatomic) BOOL needsDesktopSync;
@property(atomic) uint64_t guestDesktop;
@property(nonatomic, copy) NSData *confirmedDisplayLayout;
@property(nonatomic) double desktopRetry;
@property(nonatomic) uint64_t deferredGuestSize;
@property(nonatomic) uint32_t deferredGuestFullscreen;
@property(nonatomic) CGDirectDisplayID lastDisplay; // main thread only
@property(nonatomic) double lastFrame;    // executor thread only
@property(nonatomic) BOOL remembersWindow;
@property(nonatomic) BOOL restoringWindow;
@property(nonatomic) BOOL gotClick;             // the game got a click, so its size can be the player's choice
@property(nonatomic) NSUInteger refusedSizes;
@property(nonatomic, copy) NSString *windowedFrame;
@property(nonatomic) NSMutableIndexSet *editingKeys;
@property(nonatomic) NSUInteger clipboardCopySequence;
@property(nonatomic, copy) NSDictionary *savedWindowState;
@property(nonatomic, strong) id<VfmGameSidebar> sidebar; // nil without the launcher or the library
@property(nonatomic, strong) NSTimer *sidebarButtonTimer; // shrinks the bar
@property(atomic, strong) VfmCornerBlur *cornerBlur; // set once, with the sidebar
@property(atomic) BOOL samplesBackdrop;   // set once, with the sidebar
@property(atomic) CGRect backdropPlace;   // in the frame, 0 to 1 from its top left; empty until asked for
@property(nonatomic) double lastBackdrop; // executor thread only
@property(atomic) CGRect ripplePlace;     // as backdropPlace; empty without a ripple
- (void)updateDisplayPacing;
- (void)layoutDrawable;
- (void)updateWindowLimit;
- (void)updateWindowPixels;
- (void)applyGuestSize:(uint64_t)pixels fullscreen:(uint32_t)fullscreen;
- (void)saveWindowState;
- (void)startCursorUpdates;
- (void)stopGameInput;
- (void)forwardRelativeMotionX:(CGFloat)dx y:(CGFloat)dy atTime:(NSTimeInterval)timestamp;
- (void)stopRelativeMotionTap;
- (void)performEditingOperation:(uint8_t)operation;
@end

static CGEventRef game_motion_event(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    (void)proxy;
    VfmView *view = (__bridge VfmView *)context;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        // AppKit may still be holding events delivered by the tap before it was disabled.
        view.pointerLockTime = NSProcessInfo.processInfo.systemUptime;
        [view stopRelativeMotionTap];
    } else {
        [view forwardRelativeMotionX:CGEventGetIntegerValueField(event, kCGMouseEventDeltaX)
                                   y:CGEventGetIntegerValueField(event, kCGMouseEventDeltaY)
                              atTime:(NSTimeInterval)CGEventGetTimestamp(event) / NSEC_PER_SEC];
    }
    return event;
}

// ---- The color of the game under the sidebar and its button -----------------------------------
// The guest chooses the size and format of the frames. Only their average color leaves here, and for a
// moment, while the button appears, the picture around it.

enum { kBackdropPixels = 128, kRipplePixels = 512 }; // on each side, at most
enum { kTiles = 8 }; // across and down a larger place: a grid of samples

// The average of 32-bit pixels, or NO for another format.
static BOOL average_color(const uint32_t *pixels, size_t count, MTLPixelFormat format, CGFloat color[3]) {
    unsigned shift[3], bits = 8;
    switch (format) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB: shift[0] = 16; shift[1] = 8; shift[2] = 0; break;
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB: shift[0] = 0; shift[1] = 8; shift[2] = 16; break;
        case MTLPixelFormatBGR10A2Unorm: shift[0] = 20; shift[1] = 10; shift[2] = 0; bits = 10; break;
        case MTLPixelFormatRGB10A2Unorm: shift[0] = 0; shift[1] = 10; shift[2] = 20; bits = 10; break;
        default: return NO;
    }
    if (!pixels || !count) return NO;
    uint32_t mask = (1u << bits) - 1;
    for (int c = 0; c < 3; ++c) {
        uint64_t sum = 0;
        for (size_t i = 0; i < count; ++i) sum += pixels[i] >> shift[c] & mask;
        color[c] = (CGFloat)sum / ((CGFloat)count * mask);
    }
    return YES;
}

// An image of 32-bit pixels, or NULL for another format.
static CGImageRef create_image(const void *pixels, size_t width, size_t height, MTLPixelFormat format,
                               CGColorSpaceRef space) {
    size_t bits = 8;
    CGBitmapInfo info;
    switch (format) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
            info = (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little; break;
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            info = (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big; break;
        case MTLPixelFormatBGR10A2Unorm:
            info = (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little |
                   (CGBitmapInfo)kCGImagePixelFormatRGB101010;
            bits = 10; break;
        default: return NULL;
    }
    if (!pixels || !space) return NULL;
    NSData *copy = [NSData dataWithBytes:pixels length:width * height * 4];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)copy);
    CGImageRef image = CGImageCreate(width, height, bits, 32, width * 4, space, info, provider, NULL, true,
                                     kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    return image;
}

// Where a rectangle in the window is in the frame, 0 to 1 from its top left.
static CGRect place_in_frame(VfmView *view, NSRect wanted) {
    NSRect frame = view.gameLayer.frame;
    if (NSIsEmptyRect(wanted) || NSIsEmptyRect(frame)) return CGRectZero;
    wanted = [view convertRect:wanted fromView:nil];
    return CGRectMake((NSMinX(wanted) - NSMinX(frame)) / NSWidth(frame),
                      (NSMaxY(frame) - NSMaxY(wanted)) / NSHeight(frame),
                      NSWidth(wanted) / NSWidth(frame), NSHeight(wanted) / NSHeight(frame));
}

static NSRect window_rect(VfmView *view, CGRect place) {
    NSRect frame = view.gameLayer.frame;
    return [view convertRect:NSMakeRect(NSMinX(frame) + place.origin.x * NSWidth(frame),
                                        NSMaxY(frame) - CGRectGetMaxY(place) * NSHeight(frame),
                                        place.size.width * NSWidth(frame), place.size.height * NSHeight(frame))
                      toView:nil];
}

static void place_blur(VfmView *view) {
    static const CGFloat radius = 6, reach = 100; // behind the glass and around it, in points
    CGFloat height = MAX(NSHeight(view.gameLayer.frame), 1);
    VfmGlassShape glass[kVfmBlurShapes] = { view.sidebar.soundGlass, view.sidebar.cameraGlass, view.sidebar.gateGlass };
    VfmBlurShape shapes[kVfmBlurShapes];
    for (int i = 0; i < kVfmBlurShapes; ++i) {
        shapes[i] = (VfmBlurShape){ place_in_frame(view, glass[i].frame), glass[i].cornerRadius / height, radius * glass[i].blur / height };
    }
    [view.cornerBlur setShapes:shapes reach:reach / height];
}

// Copies the place from a frame that is on the display, and gives its color to the sidebar, or the picture.
static void read_backdrop(VfmView *view, id<MTLTexture> frame, CGRect place, BOOL ripple) {
    static id<MTLCommandQueue> queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = [frame.device newCommandQueue]; });
    CGFloat unused[3];
    BOOL readable = average_color(&(uint32_t){0}, 1, frame.pixelFormat, unused);
    if (!readable || frame.isFramebufferOnly || frame.textureType != MTLTextureType2D) return;
    CGRect pixels = CGRectIntegral(CGRectMake(place.origin.x * frame.width, place.origin.y * frame.height,
                                              place.size.width * frame.width, place.size.height * frame.height));
    pixels = CGRectIntersection(pixels, CGRectMake(0, 0, frame.width, frame.height));
    if (CGRectIsEmpty(pixels)) return;
    if (ripple && (pixels.size.width > kRipplePixels || pixels.size.height > kRipplePixels)) return;
    NSUInteger width = MIN((NSUInteger)pixels.size.width, ripple ? kRipplePixels : kBackdropPixels);
    NSUInteger height = MIN((NSUInteger)pixels.size.height, ripple ? kRipplePixels : kBackdropPixels);
    id<MTLBuffer> buffer = [frame.device newBufferWithLength:width * height * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    if (!buffer || !blit) return;
    // The sidebar has far more pixels than its color needs: small tiles all over it are enough. The two
    // buttons together are wide but low, so each direction has its own.
    NSUInteger columns = !ripple && width == kBackdropPixels ? kTiles : 1;
    NSUInteger rows = !ripple && height == kBackdropPixels ? kTiles : 1;
    MTLSize size = MTLSizeMake(width / columns, height / rows, 1);
    for (NSUInteger row = 0; row < rows; ++row) {
        for (NSUInteger column = 0; column < columns; ++column) {
            NSUInteger x = columns > 1 ? ((NSUInteger)pixels.size.width - size.width) * column / (columns - 1) : 0;
            NSUInteger y = rows > 1 ? ((NSUInteger)pixels.size.height - size.height) * row / (rows - 1) : 0;
            [blit copyFromTexture:frame sourceSlice:0 sourceLevel:0
                     sourceOrigin:MTLOriginMake((NSUInteger)pixels.origin.x + x, (NSUInteger)pixels.origin.y + y, 0)
                       sourceSize:size toBuffer:buffer
                destinationOffset:(row * size.height * width + column * size.width) * 4
           destinationBytesPerRow:width * 4 destinationBytesPerImage:width * size.height * 4];
        }
    }
    [blit endEncoding];
    MTLPixelFormat format = frame.pixelFormat;
    CGRect copied = CGRectMake(pixels.origin.x / frame.width, pixels.origin.y / frame.height,
                               (CGFloat)width / frame.width, (CGFloat)height / frame.height);
    [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (ripple) {
            if (done.status != MTLCommandBufferStatusCompleted) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                // Without a color space, the layer's colors are the display's own.
                CGColorSpaceRef space = view.gameLayer.colorspace ?: view.window.screen.colorSpace.CGColorSpace;
                CGImageRef image = create_image(buffer.contents, width, height, format, space);
                if (image) [view.sidebar updateRippleWithImage:image frame:window_rect(view, copied)];
                CGImageRelease(image);
            });
            return;
        }
        CGFloat color[3];
        if (done.status != MTLCommandBufferStatusCompleted ||
            !average_color(buffer.contents, width * height, format, color)) return;
        CGFloat red = color[0], green = color[1], blue = color[2];
        dispatch_async(dispatch_get_main_queue(), ^{ [view.sidebar updateBackdropWithRed:red green:green blue:blue]; });
    }];
    [commands commit];
}

// Four times a second: asks the main thread for the place, then reads it in the next frame.
static void sample_backdrop(VfmView *view, id<CAMetalDrawable> drawable) {
    CGRect ripple = view.ripplePlace;
    if (!CGRectIsEmpty(ripple)) {
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            if (shown.presentedTime > 0) read_backdrop(view, ((id<CAMetalDrawable>)shown).texture, ripple, YES);
        }];
    }
    CGRect place = view.backdropPlace;
    if (!CGRectIsEmpty(place)) {
        view.backdropPlace = CGRectZero;
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            if (shown.presentedTime > 0) read_backdrop(view, ((id<CAMetalDrawable>)shown).texture, place, NO);
        }];
        return;
    }
    double now = CACurrentMediaTime();
    if (now - view.lastBackdrop < 0.25) return;
    view.lastBackdrop = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        view.backdropPlace = place_in_frame(view, view.sidebar.backdropFrame);
        place_blur(view);
        // The ripple is over, or the window has another size.
        if (!CGRectIsEmpty(view.ripplePlace)) view.ripplePlace = place_in_frame(view, view.sidebar.rippleFrame);
    });
}

@interface VfmMetalLayer : CAMetalLayer
@end

@implementation VfmMetalLayer
- (void)setDrawableSize:(CGSize)size {
    [super setDrawableSize:size];
    VfmView *view = (VfmView *)self.delegate;
    [view layoutDrawable]; // winemetal sets drawableSize on the main thread
}

- (id<CAMetalDrawable>)nextDrawable {
    id<CAMetalDrawable> drawable = [super nextDrawable];
    VfmView *view = (VfmView *)self.delegate;
    if (drawable && view.samplesBackdrop) sample_backdrop(view, drawable);
    return drawable;
}
@end

@implementation VfmView
- (BOOL)acceptsFirstResponder { return YES; }

- (void)layoutDrawable {
    CAMetalLayer *layer = self.gameLayer;
    NSRect frame = self.bounds;
    CGSize drawable = layer.drawableSize;
    if ((self.fullscreenState == 2 || self.changingFullscreen) && drawable.width > 0 && drawable.height > 0) {
        CGFloat scale = MIN(frame.size.width / drawable.width, frame.size.height / drawable.height);
        frame = NSInsetRect(frame, (frame.size.width - drawable.width * scale) / 2,
                           (frame.size.height - drawable.height * scale) / 2);
    }
    if (!layer || NSEqualRects(layer.frame, frame)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.frame = frame;
    [CATransaction commit];
    [self.window invalidateCursorRectsForView:self];
}

- (void)layout {
    [super layout];
    [self layoutDrawable];
}

- (void)updateDisplayPacing {
    NSWindow *window = self.window;
    NSScreen *screen = window.screen;
    if (!screen && _lastDisplay != kCGNullDirectDisplay) {
        // AppKit can report no screen for a hidden window. Keep its last display if connected.
        for (NSScreen *candidate in NSScreen.screens) {
            if (screen_id(candidate) == _lastDisplay) {
                screen = candidate;
                break;
            }
        }
    }
    screen = screen ?: NSScreen.screens.firstObject;
    if (screen) _lastDisplay = screen_id(screen);

    CGDisplayModeRef mode = screen && _lastDisplay != kCGNullDirectDisplay ? CGDisplayCopyDisplayMode(_lastDisplay) : NULL;
    double rate = mode ? CGDisplayModeGetRefreshRate(mode) : 0;
    if (mode) CGDisplayModeRelease(mode);
    // Some modes, including variable-refresh modes, may report no fixed rate.
    if (!isfinite(rate) || rate <= 0) rate = MAX(0, screen.maximumFramesPerSecond);
    if (rate > 0 && rate != self.displayRefreshRate)
        fprintf(stderr, "vfm-window: display refresh %.2f Hz on %s\n", rate, screen.localizedName.UTF8String);
    self.displayRefreshRate = rate;

    BOOL hidden = !(window.occlusionState & NSWindowOcclusionStateVisible);
    CFTimeInterval interval = hidden && rate > 0 ? 1.0 / rate : 0;
    if (interval > 0 && interval != self.hiddenFrameInterval)
        fprintf(stderr, "vfm-window: hidden pacing at %.2f Hz on %s\n", rate, screen.localizedName.UTF8String);
    self.hiddenFrameInterval = interval;
}

// AppKit applies maxSize to user resizes. Dragging an existing window to a
// smaller screen can leave its frame oversized, so fit it to the new screen.
- (void)fitWindowContent:(NSSize)requested {
    NSWindow *window = self.window;
    NSRect visible = window.screen.visibleFrame;
    NSRect frame = window.frame;
    NSSize decorations = NSMakeSize(frame.size.width - self.bounds.size.width, frame.size.height - self.bounds.size.height);
    CGFloat scale = MIN(1.0, MIN((visible.size.width - decorations.width) / requested.width,
                                 (visible.size.height - decorations.height) / requested.height));
    if (scale <= 0) return;
    NSSize size = NSMakeSize(floor(requested.width * scale), floor(requested.height * scale));
    if (size.width < 1 || size.height < 1 || NSEqualSizes(size, self.bounds.size)) return;
    frame.origin.y = NSMaxY(frame) - size.height - decorations.height;
    frame.size = NSMakeSize(size.width + decorations.width, size.height + decorations.height);
    frame.origin.x = MAX(NSMinX(visible), MIN(frame.origin.x, NSMaxX(visible) - frame.size.width));
    frame.origin.y = MAX(NSMinY(visible), MIN(frame.origin.y, NSMaxY(visible) - frame.size.height));
    [window setFrame:frame display:YES];
}

- (void)updateWindowLimit {
    NSWindow *window = self.window;
    if (!window.screen || self.changingFullscreen || (window.styleMask & NSWindowStyleMaskFullScreen)) return;
    NSSize limit = window.screen.visibleFrame.size;
    if (!NSEqualSizes(window.maxSize, limit)) window.maxSize = limit;
    if (!self.inLiveResize && (window.frame.size.width > limit.width || window.frame.size.height > limit.height))
        [self fitWindowContent:self.bounds.size];
}

// The Mac window controls its backing size. Sample on AppKit's main thread so
// intermediate drag sizes do not force the game to rebuild its swapchain.
- (void)updateWindowPixels {
    if (!self.window.screen || self.inLiveResize || self.window.miniaturized || self.changingFullscreen) return;
    [self updateWindowLimit];
    if (self.deferredGuestSize || self.deferredGuestFullscreen) {
        uint64_t pixels = self.deferredGuestSize;
        uint32_t fullscreen = self.deferredGuestFullscreen;
        self.deferredGuestSize = 0;
        self.deferredGuestFullscreen = 0;
        [self applyGuestSize:pixels fullscreen:fullscreen];
        return;
    }
    NSSize size = [self convertSizeToBacking:self.bounds.size];
    if (!(size.width >= 1 && size.width <= 16384 && size.height >= 1 && size.height <= 16384)) return;
    uint32_t width = (uint32_t)lround(size.width), height = (uint32_t)lround(size.height);
    uint64_t pixels = width | ((uint64_t)height << 32);
    NSScreen *screen = self.window.screen;
    NSSize displaySize = vfm_display_pixels(screen);
    uint32_t displayWidth = (uint32_t)fmin(16384, lround(displaySize.width));
    uint32_t displayHeight = (uint32_t)fmin(16384, lround(displaySize.height));
    uint64_t mode = displayWidth | ((uint64_t)displayHeight << 32);
    uint64_t destination;
    uint8_t message[VFM_LAYOUT_BYTES];
    size_t length = vfm_display_layout(screen_id(screen), message, sizeof message, &destination);
    NSData *layout = length ? [NSData dataWithBytes:message length:length] : nil;
    BOOL confirmed = layout && [layout isEqualToData:self.confirmedDisplayLayout];
    BOOL legacyReady = !self.confirmedDisplayLayout && self.guestDesktop == mode;
    if (self.settingDesktop || self.needsDesktopSync || (!confirmed && !legacyReady)) {
        if (!self.settingDesktop && CACurrentMediaTime() >= self.desktopRetry) {
            self.settingDesktop = YES;
            self.needsDesktopSync = NO;
            __weak VfmView *weak = self;
            input_configure_displays(layout, (uint16_t)displayWidth, (uint16_t)displayHeight, ^(uint64_t reply) {
                VfmView *v = weak;
                if (!v) return;
                v.settingDesktop = NO;
                v.supportsCursorState = (reply & INPUT_CURSOR_FEATURE) != 0;
                [v startCursorUpdates];
                uint64_t desktop = reply & ~INPUT_CURSOR_FEATURE;
                if (layout && (reply & VFM_LAYOUT_FEATURE)) {
                    v.confirmedDisplayLayout = layout;
                    [v updateWindowPixels];
                } else if (desktop == mode) {
                    v.confirmedDisplayLayout = nil;
                    if (desktop != v.guestDesktop)
                        fprintf(stderr, "vfm-window: guest desktop %ux%u\n", displayWidth, displayHeight);
                    v.guestDesktop = desktop;
                    [v updateWindowPixels];
                } else {
                    v.needsDesktopSync = YES;
                    v.desktopRetry = CACurrentMediaTime() + 2;
                }
            });
        }
    } else {
        if (confirmed && destination != self.guestDesktop) {
            self.guestDesktop = destination;
            fprintf(stderr, "vfm-window: guest output %s %ux%u at x=%u\n", screen.localizedName.UTF8String,
                    displayWidth, displayHeight, (uint16_t)destination);
        }
        if (pixels != self.windowPixels) {
            self.windowPixels = pixels;
            fprintf(stderr, "vfm-window: requested %ux%u backing pixels\n", width, height);
        }
        self.reportedFullscreenState = self.fullscreenState;
        self.restoringWindow = NO;
    }
    CGSize drawable = self.gameLayer.drawableSize;
    if (!CGSizeEqualToSize(drawable, _lastDrawable)) {
        _lastDrawable = drawable;
        if (drawable.width > 0 && drawable.height > 0)
            fprintf(stderr, "vfm-window: drawable %.0fx%.0f pixels\n", drawable.width, drawable.height);
    }
}

- (void)applyGuestSize:(uint64_t)pixels fullscreen:(uint32_t)fullscreen {
    // Publish the restored host geometry before accepting guest startup defaults.
    if (self.restoringWindow) return;
    NSWindow *window = self.window;
    if (!window.screen || window.miniaturized || self.changingFullscreen || self.inLiveResize) {
        if (pixels) self.deferredGuestSize = pixels;
        if (fullscreen) self.deferredGuestFullscreen = fullscreen;
        return;
    }
    BOOL isFullscreen = (window.styleMask & NSWindowStyleMaskFullScreen) != 0;
    if (fullscreen && (fullscreen == 2) != isFullscreen) {
        fprintf(stderr, "vfm-window: guest requested %s mode\n", fullscreen == 2 ? "fullscreen" : "windowed");
        self.deferredGuestSize = fullscreen == 1 ? pixels : 0;
        [window toggleFullScreen:nil];
        return;
    }
    if (!pixels || isFullscreen) return;
    // Without a saved resolution, as on a new guest disk, VRChat sets its default of 1024x768 pixels
    // again after it took the window's size. A resolution chosen in its settings needs a click first.
    // Naming the game's size once makes the size timer's next one a change, which the game follows.
    // The limit ends this for a game that insists.
    if (!self.gotClick && self.refusedSizes < 5) {
        if (pixels == self.windowPixels) return;
        self.refusedSizes++;
        fprintf(stderr, "vfm-window: kept the window's size over the game's %ux%u pixels at startup\n",
                (uint32_t)pixels, (uint32_t)(pixels >> 32));
        self.windowPixels = pixels;
        return;
    }

    NSSize requested = [self convertSizeFromBacking:NSMakeSize((uint32_t)pixels, (uint32_t)(pixels >> 32))];
    [self fitWindowContent:requested];
    [self updateWindowPixels];
}

- (void)saveWindowState {
    NSWindow *window = self.window;
    if (!self.remembersWindow || !window.screen || self.changingFullscreen || self.inLiveResize) return;

    BOOL fullscreen = self.fullscreenState == 2;
    if (!fullscreen && !window.isMiniaturized) self.windowedFrame = window.stringWithSavedFrame;
    if (!self.windowedFrame) return;
    NSDictionary *state = @{
        @"version": @(game_window_state_version),
        @"frame": self.windowedFrame,
        @"fullscreen": @(fullscreen),
        @"fullscreenDisplay": @(fullscreen ? screen_id(window.screen) : 0),
    };
    if ([state isEqualToDictionary:self.savedWindowState]) return;
    if ([state writeToURL:game_window_state_url() atomically:YES]) self.savedWindowState = state;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }

- (BOOL)acceptsGameInput {
    return !self.inputSuspended && !self.sidebar.isOpen && !overview_open() &&
           self.window.isKeyWindow && NSApp.isActive &&
           (self.window.occlusionState & NSWindowOcclusionStateVisible);
}

- (CGFloat)windowControlsBottom {
    NSWindow *window = self.window;
    NSRect content = [self convertRect:self.bounds toView:nil];
    CGFloat bottom = NSMaxY(window.contentLayoutRect);
    if (self.fullscreenState == 2) {
        // The fullscreen title bar can overlay content without reducing its layout rect.
        NSWindowStyleMask style = window.styleMask & ~(NSWindowStyleMaskFullSizeContentView | NSWindowStyleMaskFullScreen);
        CGFloat titleHeight = NSHeight([NSWindow frameRectForContentRect:NSZeroRect styleMask:style]);
        bottom = MIN(bottom, NSMaxY(content) - titleHeight);
    }
    return bottom;
}

- (BOOL)pointInWindowControls:(NSPoint)point {
    if (NSPointInRect(point, self.sidebar.buttonFrame)) return YES;
    NSRect content = [self convertRect:self.bounds toView:nil];
    return point.x >= NSMinX(content) && point.x < NSMaxX(content) && point.y >= [self windowControlsBottom];
}

- (NSRect)gameInputRect {
    NSRect image = NSIntersectionRect(self.gameLayer.frame, self.visibleRect);
    CGFloat controlsBottom = [self convertPoint:NSMakePoint(0, [self windowControlsBottom]) fromView:nil].y;
    image.size.height = MAX(0, MIN(NSMaxY(image), controlsBottom) - NSMinY(image));
    return image;
}

- (BOOL)pointerInsideImage {
    NSPoint point = self.window.mouseLocationOutsideOfEventStream;
    return self.pointerInWindow && ![self pointInWindowControls:point] &&
           NSPointInRect([self convertPoint:point fromView:nil], [self gameInputRect]);
}

- (void)updateCursorVisibility {
    BOOL softwareCursor = (self.guestCursor & CURSOR_FREE) && !(self.guestCursor & CURSOR_VISIBLE);
    BOOL hide = [self acceptsGameInput] && (self.mouseArmed || softwareCursor);
    if (hide != self.hidesImageCursor) {
        self.hidesImageCursor = hide;
        [self.window invalidateCursorRectsForView:self];
    }
    [self updateSidebarButton];
}

- (BOOL)pointerNearSidebarButtons {
    if (self.relativeMouse || !self.window.isKeyWindow || !NSApp.isActive) return NO;
    NSPoint point = self.window.mouseLocationOutsideOfEventStream;
    if (!NSPointInRect([self convertPoint:point fromView:nil], self.bounds)) return NO;
    // The bar stays for a little further than it comes, so that it does not flicker at the limit.
    CGFloat reach = self.sidebar.expandsButton ? 60 : 40;
    return NSPointInRect(point, NSInsetRect(self.sidebar.backdropFrame, -reach, -reach));
}

// The sidebar's three dots show while the game has its pointer free, as in its menus, and mouse-look hides them. While
// the game does not say, they stay as they are.
- (BOOL)wantsSidebarButton {
    if (self.relativeMouse || !self.window.isKeyWindow || !NSApp.isActive) return NO;
    uint8_t mode = self.guestCursor & (CURSOR_LOCKED | CURSOR_FREE);
    return mode == CURSOR_FREE || (!mode && self.sidebar.showsButton);
}

// They are a bar with the buttons while the pointer is close, also the one that the game draws, and until a moment
// after it has left. With the Mac's pointer out of a game that wants it, that is the only way to them.
- (void)updateSidebarButton {
    // An open sidebar has their place. They are looked at again when it closes.
    if (!self.sidebar || self.sidebar.isOpen) return;
    BOOL near = [self pointerNearSidebarButtons];
    if (near || self.relativeMouse || !self.sidebar.expandsButton) {
        [self.sidebarButtonTimer invalidate];
        self.sidebarButtonTimer = nil;
        [self showSidebarButton:near || [self wantsSidebarButton] expanded:near];
    } else if (!self.sidebarButtonTimer) {
        __weak VfmView *weak = self;
        self.sidebarButtonTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:NO block:^(NSTimer *timer) {
            (void)timer;
            VfmView *v = weak;
            v.sidebarButtonTimer = nil;
            if (v && !v.sidebar.isOpen && ![v pointerNearSidebarButtons])
                [v showSidebarButton:[v wantsSidebarButton] expanded:NO];
        }];
    }
}

- (void)showSidebarButton:(BOOL)show expanded:(BOOL)expanded {
    if (show == self.sidebar.showsButton && expanded == self.sidebar.expandsButton) return;
    self.sidebar.showsButton = show;
    self.sidebar.expandsButton = expanded;
    if (self.samplesBackdrop) self.ripplePlace = place_in_frame(self, self.sidebar.rippleFrame);
    [self.window invalidateCursorRectsForView:self];
}

- (void)resetCursorRects {
    [super resetCursorRects];
    if (!self.hidesImageCursor) return;
    NSRect image = [self gameInputRect];
    if (NSIsEmptyRect(image)) return;
    NSRect button = NSIntersectionRect(image, [self convertRect:self.sidebar.buttonFrame fromView:nil]);
    if (NSIsEmptyRect(button)) {
        [self addCursorRect:image cursor:invisible_cursor()];
        return;
    }
    // The Mac's pointer shows over the button: hide it on the four sides around.
    NSRect below, above, left, right, middle;
    NSDivideRect(image, &below, &middle, NSMinY(button) - NSMinY(image), NSRectEdgeMinY);
    NSDivideRect(middle, &middle, &above, NSHeight(button), NSRectEdgeMinY);
    NSDivideRect(middle, &left, &middle, NSMinX(button) - NSMinX(image), NSRectEdgeMinX);
    NSDivideRect(middle, &middle, &right, NSWidth(button), NSRectEdgeMinX);
    NSRect around[] = {below, above, left, right};
    for (size_t i = 0; i < sizeof around / sizeof *around; i++)
        if (!NSIsEmptyRect(around[i])) [self addCursorRect:around[i] cursor:invisible_cursor()];
}

- (void)startRelativeMotionTap {
    // Listen only to movement addressed to this executor. Drags, buttons and menu
    // motion continue through their AppKit handlers.
    CFMachPortRef tap = CGEventTapCreateForPid(getpid(), kCGHeadInsertEventTap, kCGEventTapOptionListenOnly,
        CGEventMaskBit(kCGEventMouseMoved), game_motion_event, (__bridge void *)self);
    if (!tap) return;
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    if (!source) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        return;
    }
    self.relativeMotionTap = tap;
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
}

- (void)stopRelativeMotionTap {
    CFMachPortRef tap = self.relativeMotionTap;
    if (!tap) return;
    self.relativeMotionTap = NULL;
    CFMachPortInvalidate(tap);
    CFRelease(tap);
}

- (void)setRelativeMouse:(BOOL)relativeMouse {
    if (relativeMouse == _relativeMouse) return;
    CGError status = CGAssociateMouseAndMouseCursorPosition(!relativeMouse);
    if (status != kCGErrorSuccess) {
        fprintf(stderr, "vfm-window: could not %s Mac pointer (%d)\n",
                relativeMouse ? "lock" : "release", status);
        if (relativeMouse) return;
    }
    _relativeMouse = relativeMouse;
    fprintf(stderr, "vfm-window: Mac pointer %s\n", relativeMouse ? "locked" : "released");
    if (relativeMouse) {
        self.pointerLockTime = NSProcessInfo.processInfo.systemUptime;
        self.firstLockedMotion = YES;
        self.mouseArmed = YES;
        self.wantsCapture = YES;
        [self startRelativeMotionTap];
    } else {
        [self stopRelativeMotionTap];
    }
    [self updateCursorVisibility];
}

- (BOOL)releaseMouseAtWindowControls:(NSPoint)point {
    // A locked pointer stays in the game image until capture is released.
    if (self.relativeMouse || ![self pointInWindowControls:point]) return NO;
    self.mouseArmed = NO;
    [self updateCursorVisibility];
    return YES;
}

static CGPoint cursor_location(void) {
    CGEventRef event = CGEventCreate(NULL);
    CGPoint point = event ? CGEventGetLocation(event) : CGPointZero;
    if (event) CFRelease(event);
    return point;
}

- (void)stopGameInput {
    if (self.relativeMouse || self.mouseArmed) self.captureLostPoint = cursor_location();
    [self.resumeTimer invalidate];
    self.resumeTimer = nil;
    self.inputEpoch++;
    [self.legacyCursorTimer invalidate];
    self.legacyCursorTimer = nil;
    self.cursorUpdatesStarted = NO;
    self.cursorQueryPending = NO;
    self.mouseArmed = NO;
    self.releaseShortcutHeld = NO;
    [self.editingKeys removeAllIndexes];
    self.pointerInWindow = NO;
    self.heldButtons = 0;
    self.guestCursor = 0;
    self.relativeMouse = NO;
    [self updateCursorVisibility];
    if (self.guestInputInUse) release_guest_input();
    self.guestInputInUse = NO;
}

- (void)sendGameInput:(uint8_t)type down:(uint8_t)down value:(uint16_t)a payload:(uint32_t)b {
    self.guestInputInUse = YES;
    input_send(type, down, a, b);
}

- (void)cursorConnectionLost {
    self.supportsCursorState = NO;
    self.needsDesktopSync = YES;
    [self stopGameInput];
}

- (void)applyCursorFlags:(uint8_t)flags {
    uint8_t mode = flags & (CURSOR_LOCKED | CURSOR_FREE);
    if ((mode == CURSOR_LOCKED || mode == CURSOR_FREE) &&
        mode != (self.guestCursor & (CURSOR_LOCKED | CURSOR_FREE))) {
        fprintf(stderr, "vfm-window: guest pointer %s\n", mode == CURSOR_LOCKED ? "confined" : "free");
    }
    self.guestCursor = valid_cursor_flags(flags) ? flags : 0;
    if (mode != CURSOR_LOCKED) {
        self.mouseArmed = NO;
        self.relativeMouse = NO;
    }
    [self updateCursorVisibility];
    [self resumeCaptureIfFocused];
}

// Focus loss, a hidden window, the overview or the game's menu release the pointer but keep
// the intent. Only the release shortcut clears it.
// When the game window is focused and visible again and the guest is still in mouse-look,
// lock the pointer as a gameplay click would.
- (void)resumeCaptureIfFocused {
    if (!self.wantsCapture || self.relativeMouse) return;
    // The game's menu frees the cursor; closing it returns to mouse-look without a click.
    if ((self.guestCursor & (CURSOR_LOCKED | CURSOR_FREE)) != CURSOR_LOCKED || ![self acceptsGameInput]) return;
    if (NSEvent.pressedMouseButtons) {
        // Let a title bar drag or a resize finish before taking the pointer.
        if (self.resumeTimer) return;
        __weak VfmView *weak = self;
        self.resumeTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) {
            VfmView *v = weak;
            if (v && NSEvent.pressedMouseButtons) return;
            [timer invalidate];
            if (!v) return;
            v.resumeTimer = nil;
            [v resumeCaptureIfFocused];
        }];
        return;
    }

    // Global display coordinates start at the top left of the primary display.
    NSRect image = [self.window convertRectToScreen:[self convertRect:[self gameInputRect] toView:nil]];
    CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
    CGRect global = CGRectMake(NSMinX(image), top - NSMaxY(image), NSWidth(image), NSHeight(image));
    if (CGRectIsEmpty(global)) return;
    if (!CGRectContainsPoint(global, cursor_location())) {
        CGPoint point = self.captureLostPoint;
        if (!CGRectContainsPoint(global, point)) point = CGPointMake(CGRectGetMidX(global), CGRectGetMidY(global));
        CGWarpMouseCursorPosition(point);
    }
    self.pointerInWindow = YES;
    self.relativeMouse = YES;
    fprintf(stderr, "vfm-window: resumed mouse-look\n");
}

- (void)requestCursorState:(BOOL)subscribe {
    if (![self acceptsGameInput] || self.cursorQueryPending) return;
    self.cursorQueryPending = YES;
    self.guestInputInUse = YES;
    NSUInteger epoch = self.inputEpoch;
    __weak VfmView *weak = self;
    InputReply update = nil;
    if (subscribe) update = ^(uint64_t value) {
        VfmView *v = weak;
        if (!v || v.inputEpoch != epoch) return;
        if (!value) { [v cursorConnectionLost]; return; }
        if ([v acceptsGameInput]) [v applyCursorFlags:(uint8_t)value];
    };
    input_request(EV_CURSOR, subscribe, 0, 0, ^(uint64_t reply) {
        VfmView *v = weak;
        if (!v || v.inputEpoch != epoch) return;
        v.cursorQueryPending = NO;
        if (![v acceptsGameInput]) return;

        BOOL stream = (reply & INPUT_CURSOR_STREAM) != 0;
        if (!(reply & INPUT_CURSOR_FEATURE) ||
            (stream && !valid_cursor_flags(reply & ~(INPUT_CURSOR_FEATURE | INPUT_CURSOR_STREAM)))) {
            [v cursorConnectionLost];
            return;
        }
        [v applyCursorFlags:(uint8_t)reply & (CURSOR_LOCKED | CURSOR_FREE | CURSOR_VISIBLE)];
        if (subscribe && stream) fprintf(stderr, "vfm-window: subscribed to guest cursor changes\n");
        if (subscribe && !stream) {
            // Guests installed before cursor subscriptions still answer queries.
            v.legacyCursorTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) {
                VfmView *view = weak;
                if (view) [view requestCursorState:NO]; else [timer invalidate];
            }];
        }
    }, update);
}

- (void)startCursorUpdates {
    if (mission_control_state == MISSION_CONTROL_OPEN && self.window.isKeyWindow && NSApp.isActive)
        notify_post(mission_control_refresh_event.UTF8String);
    if (!self.supportsCursorState || self.cursorUpdatesStarted || ![self acceptsGameInput]) return;
    self.cursorUpdatesStarted = YES;
    [self requestCursorState:YES];
}

- (BOOL)position:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    NSRect b = self.gameLayer.frame;
    if (NSIsEmptyRect(b)) return NO;
    double x = (p.x - b.origin.x) / b.size.width, y = 1.0 - (p.y - b.origin.y) / b.size.height;
    if (x < 0 || x > 1 || y < 0 || y > 1) return NO;
    [self sendGameInput:EV_ABS down:0 value:(uint16_t)(x * 65535) payload:(uint32_t)(y * 65535)];
    return YES;
}

- (void)motion:(NSEvent *)e {
    [self updateSidebarButton];
    if (![self acceptsGameInput]) return;
    NSPoint point = [self convertPoint:e.locationInWindow fromView:nil];
    self.pointerInWindow = NSPointInRect(point, self.bounds);
    if ([self releaseMouseAtWindowControls:e.locationInWindow]) return;
    if (self.guestCursor & CURSOR_FREE) {
        [self position:e];
        return;
    }
    if (!self.relativeMouse) {
        // Only the focused game view can resume an existing gameplay capture.
        // The overview gets the motion events while Mission Control is open.
        if (self.mouseArmed && (self.guestCursor & CURSOR_LOCKED) &&
            NSPointInRect(point, [self gameInputRect])) self.relativeMouse = YES;
        return;
    }
    if (!self.relativeMotionTap || e.type != NSEventTypeMouseMoved)
        [self forwardRelativeMotionX:e.deltaX y:e.deltaY atTime:e.timestamp];
}

- (void)forwardRelativeMotionX:(CGFloat)dx y:(CGFloat)dy atTime:(NSTimeInterval)timestamp {
    if (!self.relativeMouse || ![self acceptsGameInput] || timestamp <= self.pointerLockTime) return;
    if (self.firstLockedMotion) {
        // This delta can include cursor movement made before the lock.
        self.firstLockedMotion = NO;
        return;
    }
    int16_t x = (int16_t)lround(MAX(INT16_MIN, MIN(INT16_MAX, dx)));
    int16_t y = (int16_t)lround(MAX(INT16_MIN, MIN(INT16_MAX, dy)));
    if (x || y) [self sendGameInput:EV_REL down:0 value:(uint16_t)x payload:(uint16_t)y];
}
- (void)mouseEntered:(NSEvent *)e { (void)e; self.pointerInWindow = YES; }
- (void)mouseExited:(NSEvent *)e {
    (void)e;
    self.pointerInWindow = NO;
    [self updateSidebarButton];
}
- (void)mouseMoved:(NSEvent *)e { [self motion:e]; }
- (void)mouseDragged:(NSEvent *)e { [self motion:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self motion:e]; }
- (void)otherMouseDragged:(NSEvent *)e { [self motion:e]; }

- (void)buttonDown:(uint16_t)button event:(NSEvent *)e {
    if (self.sidebar.isOpen) {
        // A click beside the sidebar returns to the game. The game does not get this click.
        if (![self pointInWindowControls:e.locationInWindow]) [self.sidebar clickedBeside];
        return;
    }
    if (mission_control_state == MISSION_CONTROL_OPEN && self.window.isKeyWindow && NSApp.isActive)
        notify_post(mission_control_refresh_event.UTF8String);
    if (![self acceptsGameInput] || [self releaseMouseAtWindowControls:e.locationInWindow]) return;
    self.pointerInWindow = YES;
    if (!self.relativeMouse) {
        NSPoint point = [self convertPoint:e.locationInWindow fromView:nil];
        if (!NSPointInRect(point, [self gameInputRect])) return;
        if (!(self.guestCursor & CURSOR_FREE)) {
            self.relativeMouse = YES;
            return;  // the first gameplay click engages the mouse
        }
        if (![self position:e]) return;
    }
    self.gotClick = YES;
    self.heldButtons |= 1 << button;
    [self sendGameInput:EV_BUTTON down:1 value:button payload:0];
}

- (void)buttonUp:(uint16_t)button {
    if (![self acceptsGameInput] || !(self.heldButtons & (1 << button))) return;
    self.heldButtons &= ~(1 << button);
    [self sendGameInput:EV_BUTTON down:0 value:button payload:0];
}

- (void)mouseDown:(NSEvent *)e { [self buttonDown:1 event:e]; }
- (void)mouseUp:(NSEvent *)e { (void)e; [self buttonUp:1]; }
- (void)rightMouseDown:(NSEvent *)e { [self buttonDown:3 event:e]; }
- (void)rightMouseUp:(NSEvent *)e { (void)e; [self buttonUp:3]; }
- (void)otherMouseDown:(NSEvent *)e { [self buttonDown:2 event:e]; }
- (void)otherMouseUp:(NSEvent *)e { (void)e; [self buttonUp:2]; }
- (void)scrollWheel:(NSEvent *)e {
    if (![self acceptsGameInput] || [self releaseMouseAtWindowControls:e.locationInWindow] ||
        (!self.relativeMouse && ![self pointerInsideImage])) return;
    int b = e.scrollingDeltaY > 0 ? 4 : e.scrollingDeltaY < 0 ? 5 : e.scrollingDeltaX > 0 ? 6 : e.scrollingDeltaX < 0 ? 7 : 0;
    if (b) {
        [self sendGameInput:EV_BUTTON down:1 value:(uint16_t)b payload:0];
        [self sendGameInput:EV_BUTTON down:0 value:(uint16_t)b payload:0];
    }
}
- (BOOL)performEditingShortcut:(NSEvent *)event modifiers:(NSEventModifierFlags)modifiers {
    if (modifiers != NSEventModifierFlagCommand &&
        modifiers != (NSEventModifierFlagCommand | NSEventModifierFlagShift)) return NO;
    BOOL shifted = (modifiers & NSEventModifierFlagShift) != 0;
    uint8_t operation = 0;
    NSString *key = event.charactersIgnoringModifiers.lowercaseString;
    for (size_t i = 0; i < sizeof(game_edit_commands) / sizeof(game_edit_commands[0]); ++i) {
        const char *commandKey = game_edit_commands[i].key;
        if (commandKey && shifted == game_edit_commands[i].shifted &&
            [key isEqualToString:@(commandKey)]) {
            operation = game_edit_commands[i].operation;
            break;
        }
    }
    if (!operation) return NO;
    if (!self.editingKeys) self.editingKeys = [NSMutableIndexSet indexSet];
    [self.editingKeys addIndex:event.keyCode];
    if (!event.isARepeat) [self performEditingOperation:operation];
    return YES;
}

- (void)performEditingOperation:(uint8_t)operation {
    if (![self acceptsGameInput]) return;
    self.guestInputInUse = YES;
    if (operation == VFM_CLIPBOARD_PASTE) {
        NSString *string = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        NSUInteger length = [string lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (length && length <= VFM_CLIPBOARD_LIMIT) {
            NSData *text = [string dataUsingEncoding:NSUTF8StringEncoding];
            if (text.length && !memchr(text.bytes, 0, text.length))
                input_edit(operation, text, nil);
        }
    } else if (operation == VFM_CLIPBOARD_COPY || operation == VFM_CLIPBOARD_CUT) {
        NSInteger changeCount = NSPasteboard.generalPasteboard.changeCount;
        NSUInteger sequence = ++self.clipboardCopySequence;
        __weak VfmView *weakView = self;
        input_edit(operation, nil, ^(NSData *text) {
            VfmView *view = weakView;
            if (!view || view.clipboardCopySequence != sequence || memchr(text.bytes, 0, text.length)) return;
            NSString *string = [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding];
            if (!string.length) return;
            NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
            if (pasteboard.changeCount != changeCount) return;
            [pasteboard clearContents];
            [pasteboard setString:string forType:NSPasteboardTypeString];
        });
    } else {
        input_edit(operation, nil, nil);
    }
}

- (BOOL)performKeyEquivalent:(NSEvent *)e {
    NSEventModifierFlags modifiers = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift |
        NSEventModifierFlagOption | NSEventModifierFlagControl);
    if ([self acceptsGameInput] && e.keyCode == kVK_Escape &&
        modifiers == (NSEventModifierFlagCommand | NSEventModifierFlagShift)) {
        self.releaseShortcutHeld = YES;
        self.wantsCapture = NO;
        self.mouseArmed = NO;
        self.relativeMouse = NO;
        [self updateCursorVisibility];
        return YES;
    }
    if ([self acceptsGameInput] && [self performEditingShortcut:e modifiers:modifiers]) return YES;
    return [super performKeyEquivalent:e];
}
- (void)forwardKey:(unsigned short)code down:(BOOL)down {
    uint32_t ks = keysym_of(code);
    if (!ks) return;
    [self sendGameInput:EV_KEY down:down value:0 payload:ks];
}

- (void)keyDown:(NSEvent *)e {
    if (![self acceptsGameInput]) return;
    // Menu and system shortcuts are handled before keyDown. Drop the rest silently
    // instead of letting AppKit play the alert sound; they never reach the game.
    if (e.modifierFlags & NSEventModifierFlagCommand) return;
    if (e.isARepeat) return;                                                        // the guest repeats keys itself
    // AppKit may consume the key-up for a key equivalent.
    if (e.keyCode == kVK_Escape) self.releaseShortcutHeld = NO;
    [self forwardKey:e.keyCode down:YES];
}
- (void)keyUp:(NSEvent *)e {
    if ([self.editingKeys containsIndex:e.keyCode]) {
        [self.editingKeys removeIndex:e.keyCode];
        return;
    }
    if (![self acceptsGameInput]) return;
    if (e.keyCode == kVK_Escape && self.releaseShortcutHeld) {
        self.releaseShortcutHeld = NO;
        return;
    }
    [self forwardKey:e.keyCode down:NO];
}
- (void)flagsChanged:(NSEvent *)e {
    if (![self acceptsGameInput]) return;
    uint32_t ks = keysym_of(e.keyCode);
    if (!ks) return;
    NSEventModifierFlags f = e.modifierFlags;
    BOOL down = (ks == 0xffe1 || ks == 0xffe2) ? !!(f & NSEventModifierFlagShift)
              : (ks == 0xffe3 || ks == 0xffe4) ? !!(f & NSEventModifierFlagControl)
              : (ks == 0xffe9 || ks == 0xffea) ? !!(f & NSEventModifierFlagOption)
              : !!(f & NSEventModifierFlagCapsLock);
    [self forwardKey:e.keyCode down:down];
}
@end

static BOOL focus_game_window(void) {
    for (NSWindow *window in NSApp.windows) {
        if (![window.contentView isKindOfClass:[VfmView class]]) continue;
        VfmView *view = (VfmView *)window.contentView;
        if (view.gameLayer.delegate != view) continue;  // the guest has released this swapchain
        if (window.isMiniaturized) [window deminiaturize:nil];
        if (!window.isVisible) continue;
        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        return YES;
    }
    return NO;
}

// The window of the guest's current swapchain, if it is on screen.
static NSWindow *current_game_window(void) {
    for (NSWindow *window in NSApp.windows) {
        if (![window.contentView isKindOfClass:[VfmView class]]) continue;
        VfmView *view = (VfmView *)window.contentView;
        if (view.gameLayer.delegate == view && window.isVisible) return window;
    }
    return nil;
}

// Posts a launcher request whose state names `window`'s display (0 for none).
static void post_launcher_request(NSString *event, NSWindow *window) {
    int token;
    BOOL registered = notify_register_check(event.UTF8String, &token) == NOTIFY_STATUS_OK;
    if (registered) notify_set_state(token, window.screen ? screen_id(window.screen) : 0);
    if (notify_post(event.UTF8String) != NOTIFY_STATUS_OK) fprintf(stderr, "vfm-window: %s failed\n", event.UTF8String);
    if (registered) notify_cancel(token);
}

static void activate_launcher(void) {
    // macOS lets the active app yield and then activate another app from itself.
    const char *launcherPID = getenv("VFM_LAUNCHER_PID");
    NSRunningApplication *launcher = launcherPID
        ? [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)atoi(launcherPID)] : nil;
    if (!launcher) {
        fprintf(stderr, "vfm-window: the launcher is not running\n");
    } else if (@available(macOS 14.0, *)) {
        [NSApp yieldActivationToApplication:launcher];
        if (![launcher activateFromApplication:NSRunningApplication.currentApplication options:0])
            fprintf(stderr, "vfm-window: macOS declined to activate the launcher\n");
    }
}

static void request_game_shutdown(NSWindow *window, const char *event) {
    if ([window.contentView isKindOfClass:[VfmView class]]) {
        VfmView *view = (VfmView *)window.contentView;
        [view saveWindowState];
        [view stopGameInput];
    }
    uint32_t result = notify_post(event);
    if (result != NOTIFY_STATUS_OK) fprintf(stderr, "vfm-window: close request failed (%u)\n", result);
}

// The sidebar is optional: runs without the launcher have none, and without the library Settings is
// the launcher's window. The library sits next to DXMT, where the sandbox lets this process read.
static Class sidebar_class(void) {
    static Class class;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *dxmt = getenv("VFM_DXMT_LIB");
        if (!dxmt) return;
        NSString *path = [@(dxmt).stringByDeletingLastPathComponent stringByAppendingPathComponent:@"libvfm_sidebar.dylib"];
        if (access(path.fileSystemRepresentation, R_OK) != 0) return;
        if (!dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL)) {
            fprintf(stderr, "vfm-window: no sidebar: %s\n", dlerror());
            return;
        }
        class = NSClassFromString(VFM_GAME_SIDEBAR_CLASS);
    });
    return class;
}

static void add_sidebar(NSWindow *window, VfmView *view) {
    const char *socket = getenv("VFM_SETTINGS_SOCKET");
    Class class = socket ? sidebar_class() : Nil;
    if (!class) return;
    __weak VfmView *weak = view;
    view.sidebar = [(id<VfmGameSidebar>)[class alloc] initWithWindow:window gameView:view settingsSocket:@(socket)
        openChanged:^{
            VfmView *v = weak;
            if (v.sidebar.isOpen) {
                [v stopGameInput];
            } else {
                [v.window makeFirstResponder:v];
                // The game does not get the release of the Escape key that closed the sidebar.
                NSEvent *event = NSApp.currentEvent;
                v.releaseShortcutHeld = event.type == NSEventTypeKeyDown && event.keyCode == kVK_Escape;
                [v startCursorUpdates];  // mouse-look resumes if the game had it
                [v updateSidebarButton];
            }
        }
        activateLauncher:^{ activate_launcher(); }];
    if (view.sidebar && view.gameLayer.device) {
        view.cornerBlur = [[VfmCornerBlur alloc] initWithDevice:view.gameLayer.device];
        view.sidebar.glassMoved = ^{ if (weak) place_blur(weak); };
    }
    view.samplesBackdrop = view.sidebar != nil;
}

// The guest is about to present DRAWABLE with COMMANDS, which has no open encoder.
void vfmx_blur_corner(void *commands, void *drawable) {
    @autoreleasepool {
        @try {
            id<CAMetalDrawable> frame = (__bridge id<CAMetalDrawable>)drawable;
            if (![frame.layer isKindOfClass:VfmMetalLayer.class]) return;
            [((VfmView *)frame.layer.delegate).cornerBlur encodeInto:(__bridge id<MTLCommandBuffer>)commands frame:frame.texture];
        } @catch (NSException *e) {
            NSLog(@"vfm-window: no blur: %@", e.reason);
        }
    }
}

@interface VfmWindowDelegate : NSObject <NSWindowDelegate, NSApplicationDelegate, NSMenuItemValidation>
@end
@implementation VfmWindowDelegate
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    (void)app;
    (void)visible;
    return !focus_game_window();
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    const char *event = getenv("VFM_WINDOW_CLOSE_EVENT");
    if (!event) return NSTerminateNow;
    request_game_shutdown(app.mainWindow, event);
    return NSTerminateCancel;  // The launcher shuts down the guest before the executor exits.
}
- (void)openLauncherSettings:(id)sender {
    (void)sender;
    VfmView *view = (VfmView *)current_game_window().contentView;
    if (view.sidebar) {
        if (!view.window.attachedSheet) view.sidebar.open = YES;
        return;
    }
    const char *readyEvent = getenv("VFM_WINDOW_READY_EVENT");
    if (!readyEvent) return;
    NSString *event = [NSString stringWithFormat:@"%s.settings", readyEvent];
    // The state names the game window's display, where the launcher centers Settings.
    post_launcher_request(event, NSApp.keyWindow ?: NSApp.mainWindow);
    activate_launcher();
}
- (void)revealLauncherLog:(NSMenuItem *)sender {
    const char *readyEvent = getenv("VFM_WINDOW_READY_EVENT");
    if (!readyEvent) return;
    NSString *event = [NSString stringWithFormat:@"%s.%@", readyEvent, sender.representedObject];
    uint32_t result = notify_post(event.UTF8String);
    if (result != NOTIFY_STATUS_OK) fprintf(stderr, "vfm-window: reveal log request failed (%u)\n", result);
}
- (VfmView *)focusedGameView {
    NSView *view = NSApp.keyWindow.contentView;
    return [view isKindOfClass:VfmView.class] ? (VfmView *)view : nil;
}
// The Mac's action for an Edit command, used while a text field in the sidebar has the keyboard.
static SEL mac_editing_action(NSInteger operation) {
    switch (operation) {
    case VFM_CLIPBOARD_UNDO: return NSSelectorFromString(@"undo:");
    case VFM_CLIPBOARD_REDO: return NSSelectorFromString(@"redo:");
    case VFM_CLIPBOARD_CUT: return @selector(cut:);
    case VFM_CLIPBOARD_COPY: return @selector(copy:);
    case VFM_CLIPBOARD_PASTE: return @selector(paste:);
    case VFM_CLIPBOARD_SELECT_ALL: return @selector(selectAll:);
    default: return NULL;
    }
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action != @selector(editGameText:)) return YES;
    VfmView *view = [self focusedGameView];
    if (view.sidebar.isOpen) return [NSApp targetForAction:mac_editing_action(item.tag) to:nil from:item] != nil;
    return [view acceptsGameInput];
}
- (void)editGameText:(NSMenuItem *)sender {
    VfmView *view = [self focusedGameView];
    if (view.sidebar.isOpen) [NSApp sendAction:mac_editing_action(sender.tag) to:nil from:sender];
    else [view performEditingOperation:(uint8_t)sender.tag];
}
// The launcher quits VRChat, deletes its cache and starts it again in the same VM.
- (void)clearVRChatCache:(id)sender {
    (void)sender;
    const char *readyEvent = getenv("VFM_WINDOW_READY_EVENT");
    NSWindow *window = current_game_window();
    if (!readyEvent || !window || window.attachedSheet) {
        NSBeep();
        return;
    }
    NSString *event = [NSString stringWithFormat:@"%s.clear-cache", readyEvent];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Clear VRChat’s cache?";
    alert.informativeText = @"VRChat quits, deletes the worlds, avatars and images it has downloaded, and starts "
                            @"again. It downloads them again when you need them.";
    [alert addButtonWithTitle:@"Clear Cache and Restart"];
    [alert addButtonWithTitle:@"Cancel"].keyEquivalent = @"\e";
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        // The splash shows the restart on the game window's display.
        if (response == NSAlertFirstButtonReturn) post_launcher_request(event, window);
    }];
}
- (void)signOutOfSteam:(id)sender {
    (void)sender;
    const char *readyEvent = getenv("VFM_WINDOW_READY_EVENT");
    NSWindow *window = current_game_window();
    if (!readyEvent || !window || window.attachedSheet) {
        NSBeep();
        return;
    }
    NSString *event = [NSString stringWithFormat:@"%s.sign-out-steam", readyEvent];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Sign out of Steam?";
    alert.informativeText = @"Signing out will close VRChat. You’ll need to sign in to Steam the next time you play.";
    [alert addButtonWithTitle:@"Sign Out"].hasDestructiveAction = YES;
    [alert addButtonWithTitle:@"Cancel"].keyEquivalent = @"\e";
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        VfmView *view = (VfmView *)window.contentView;
        [view saveWindowState];
        post_launcher_request(event, window);
        activate_launcher();
    }];
}
// The launcher asks first and does the work. This process handles guest data, so it can only ask for that.
- (void)uninstallLauncher:(id)sender {
    (void)sender;
    const char *readyEvent = getenv("VFM_WINDOW_READY_EVENT");
    if (!readyEvent) return;
    post_launcher_request([NSString stringWithFormat:@"%s.uninstall", readyEvent], current_game_window());
    activate_launcher();
}
- (void)windowDidBecomeKey:(NSNotification *)n {
    VfmView *v = (VfmView *)((NSWindow *)n.object).contentView;
    v.needsDesktopSync = YES;
    [v startCursorUpdates];
}
- (void)windowDidResignKey:(NSNotification *)n {
    [(VfmView *)((NSWindow *)n.object).contentView stopGameInput];
}
- (void)applicationDidResignActive:(NSNotification *)n {
    (void)n;
    for (NSWindow *window in NSApp.windows) {
        if ([window.contentView isKindOfClass:[VfmView class]]) {
            [(VfmView *)window.contentView stopGameInput];
        }
    }
}
- (void)applicationDidBecomeActive:(NSNotification *)n {
    (void)n;
    NSView *view = NSApp.keyWindow.contentView;
    if ([view isKindOfClass:[VfmView class]]) [(VfmView *)view startCursorUpdates];
}
- (BOOL)windowShouldClose:(NSWindow *)w {
    const char *event = getenv("VFM_WINDOW_CLOSE_EVENT");
    if (!event) {
        [w miniaturize:nil];
        return NO;
    }
    request_game_shutdown(w, event);
    // Keep the window until the game exits and releases its swapchain.
    return NO;
}
- (void)windowDidChangeScreen:(NSNotification *)n {
    VfmView *v = (VfmView *)((NSWindow *)n.object).contentView;
    [v updateDisplayPacing];
    [v updateWindowLimit];
}
- (void)windowDidEndLiveResize:(NSNotification *)n {
    VfmView *v = (VfmView *)((NSWindow *)n.object).contentView;
    [v updateWindowLimit];
}
- (void)beginFullscreenChange:(NSWindow *)window {
    VfmView *v = (VfmView *)window.contentView;
    v.changingFullscreen = YES;
    window.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    [v layoutDrawable];
}
- (void)windowWillEnterFullScreen:(NSNotification *)n {
    NSWindow *window = n.object;
    VfmView *v = (VfmView *)window.contentView;
    if (v.remembersWindow) v.windowedFrame = window.stringWithSavedFrame;
    [self beginFullscreenChange:window];
    set_windowed_titlebar(window, NO);
}
- (void)windowWillExitFullScreen:(NSNotification *)n { [self beginFullscreenChange:n.object]; }
- (void)finishFullscreenChange:(NSWindow *)window {
    VfmView *v = (VfmView *)window.contentView;
    v.changingFullscreen = NO;
    v.fullscreenState = (window.styleMask & NSWindowStyleMaskFullScreen) ? 2 : 1;
    fprintf(stderr, "vfm-window: now %s\n", v.fullscreenState == 2 ? "fullscreen" : "windowed");
    set_windowed_titlebar(window, v.fullscreenState == 1);
    [v layoutDrawable];
    [v updateWindowLimit];
    [v updateWindowPixels];
    [v saveWindowState];
}
- (void)windowDidEnterFullScreen:(NSNotification *)n { [self finishFullscreenChange:n.object]; }
- (void)windowDidExitFullScreen:(NSNotification *)n { [self finishFullscreenChange:n.object]; }
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window { [self finishFullscreenChange:window]; }
- (void)windowDidFailToExitFullScreen:(NSWindow *)window { [self finishFullscreenChange:window]; }
- (void)displayParametersChanged:(NSNotification *)n {
    (void)n;
    for (NSWindow *window in NSApp.windows) {
        if ([window.contentView isKindOfClass:[VfmView class]]) {
            VfmView *v = (VfmView *)window.contentView;
            [v updateDisplayPacing];
            [v updateWindowLimit];
        }
    }
}
// Presentation is paced by the display only while the window is visible; while it is
// hidden, vfmx_layer_pace() paces it.
- (void)windowDidChangeOcclusionState:(NSNotification *)n {
    NSWindow *w = n.object;
    VfmView *v = (VfmView *)w.contentView;
    [v updateDisplayPacing];
    BOOL visible = (w.occlusionState & NSWindowOcclusionStateVisible) != 0;
    if (visible) [v startCursorUpdates];
    else [v stopGameInput];
    fprintf(stderr, "vfm-window: %s (app active %d, key %d)\n",
            visible ? "visible" : "hidden",
            NSApp.isActive, w.isKeyWindow);
}
@end

static VfmWindowDelegate *delegate;

static BOOL restore_game_window(NSWindow *window, VfmView *view) {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfURL:game_window_state_url()];
    NSString *descriptor = state[@"frame"];
    NSNumber *fullscreen = state[@"fullscreen"];
    NSNumber *version = state[@"version"];
    if (![version isKindOfClass:NSNumber.class] || version.integerValue != game_window_state_version) return NO;
    if (![descriptor isKindOfClass:NSString.class] || !descriptor.length ||
        ![fullscreen isKindOfClass:NSNumber.class]) return NO;

    [window setFrameFromString:descriptor];
    if (!window.screen || !NSIntersectsRect(window.frame, window.screen.visibleFrame)) [window center];
    NSNumber *display = state[@"fullscreenDisplay"];
    if (fullscreen.boolValue && [display isKindOfClass:NSNumber.class]) {
        NSScreen *source = window.screen;
        for (NSScreen *target in NSScreen.screens) {
            if (screen_id(target) != display.unsignedIntValue || source == target) continue;
            NSRect targetFrame = target.visibleFrame;
            NSRect sourceFrame = source.visibleFrame;
            NSRect frame = window.frame;
            frame.origin.x += NSMinX(targetFrame) - NSMinX(sourceFrame);
            frame.origin.y += NSMaxY(targetFrame) - NSMaxY(sourceFrame);
            [window setFrame:[window constrainFrameRect:frame toScreen:target] display:NO];
            break;
        }
    }
    view.windowedFrame = window.stringWithSavedFrame;
    view.savedWindowState = state;
    view.restoringWindow = YES;
    return fullscreen.boolValue;
}

// A game window without a saved frame opens at 16:9, 80% of the display's usable area,
// centered on the splash's display. The game then renders at this size instead of
// VRChat's 1024x768-pixel default, which is small on a Retina display.
static void place_new_game_window(NSWindow *window, VfmView *view, CGDirectDisplayID display) {
    NSScreen *target = NSScreen.screens.firstObject;
    for (NSScreen *screen in NSScreen.screens) {
        if (display && screen_id(screen) == display) target = screen;
    }
    if (!target) return;
    NSRect visible = target.visibleFrame;
    CGFloat width = floor(MIN(0.8 * NSWidth(visible), 0.8 * NSHeight(visible) * 16 / 9));
    CGFloat height = floor(width * 9 / 16);
    if (width < 1 || height < 1) return;
    NSRect frame = NSMakeRect(floor(NSMidX(visible) - width / 2), floor(NSMidY(visible) - height / 2), width, height);
    [window setFrame:frame display:NO];
    // Publish this size before accepting the game's startup size, as for a restored window.
    view.restoringWindow = YES;
}

// Opening the launcher again can forward focus to the existing game window.
static void listen_for_game_activation(const char *readyEvent) {
    NSString *event = [NSString stringWithFormat:@"%s.activate", readyEvent];
    int token;
    if (notify_register_dispatch(event.UTF8String, &token, dispatch_get_main_queue(), ^(int unused) {
        (void)unused;
        focus_game_window();
    }) != NOTIFY_STATUS_OK) {
        fprintf(stderr, "vfm-window: could not listen for app activation\n");
    }
}

static void apply_overview(BOOL open) {
    for (NSWindow *window in NSApp.windows) {
        if (![window.contentView isKindOfClass:[VfmView class]]) continue;
        VfmView *view = (VfmView *)window.contentView;
        if (open) [view stopGameInput];
        else [view startCursorUpdates];  // mouse-look resumes if the game is focused
    }
}

// A Mission Control swipe that was cancelled before the overview opened. Keys pressed
// during the gesture can have lost their key-up to the Dock, so release everything and
// let a focused game return to mouse-look.
static void release_after_gesture(void) {
    fprintf(stderr, "vfm-window: released input after a cancelled Mission Control swipe\n");
    for (NSWindow *window in NSApp.windows) {
        if (![window.contentView isKindOfClass:[VfmView class]]) continue;
        VfmView *view = (VfmView *)window.contentView;
        [view stopGameInput];
        if (!overview_open()) [view startCursorUpdates];
    }
}

static void read_mission_control_state(int token) {
    uint64_t state;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK || state > MISSION_CONTROL_OPEN) return;
    MissionControlState previous = mission_control_state;
    if (state == previous) return;
    mission_control_state = (MissionControlState)state;
    fprintf(stderr, "vfm-window: system overlay %s\n", state == MISSION_CONTROL_OPEN ? "opened" :
            state == MISSION_CONTROL_UNAVAILABLE ? "observer unavailable" :
            previous == MISSION_CONTROL_OPEN ? "closed" : "observer available");
    BOOL wasOpen = previous == MISSION_CONTROL_OPEN, isOpen = state == MISSION_CONTROL_OPEN;
    if (isOpen != wasOpen) apply_overview(isOpen);
}

static void listen_for_mission_control(const char *readyEvent) {
    NSString *event = [NSString stringWithFormat:@"%s.mission-control", readyEvent];
    mission_control_refresh_event = [event stringByAppendingString:@".refresh"];
    int token;
    if (notify_register_dispatch(event.UTF8String, &token, dispatch_get_main_queue(), ^(int token) {
        read_mission_control_state(token);
    }) == NOTIFY_STATUS_OK) read_mission_control_state(token);
    NSString *release = [event stringByAppendingString:@".release"];
    if (notify_register_dispatch(release.UTF8String, &token, dispatch_get_main_queue(), ^(int token) {
        (void)token;
        release_after_gesture();
    }) != NOTIFY_STATUS_OK) fprintf(stderr, "vfm-window: could not listen for gesture releases\n");
}

// The packaged app orders the splash out before acknowledging the handoff. The
// acknowledgement's state names the splash's display (0 when unknown).
// This runs on the executor thread so AppKit can keep servicing existing windows.
static BOOL wait_for_splash_handoff(CGDirectDisplayID *splashDisplay) {
    *splashDisplay = 0;
    const char *event = getenv("VFM_WINDOW_READY_EVENT");
    if (!event) return YES;

    NSString *showEvent = [NSString stringWithFormat:@"%s.show", event];
    dispatch_semaphore_t acknowledged = dispatch_semaphore_create(0);
    int token;
    if (notify_register_dispatch(showEvent.UTF8String, &token,
                                 dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                                 ^(int unused) { (void)unused; dispatch_semaphore_signal(acknowledged); })
        != NOTIFY_STATUS_OK) {
        fprintf(stderr, "vfm-window: could not listen for splash handoff\n");
        return NO;
    }
    BOOL ready = notify_post(event) == NOTIFY_STATUS_OK &&
                 dispatch_semaphore_wait(acknowledged, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0;
    uint64_t state = 0;
    if (ready && notify_get_state(token, &state) == NOTIFY_STATUS_OK) *splashDisplay = (CGDirectDisplayID)state;
    notify_cancel(token);
    if (!ready) fprintf(stderr, "vfm-window: splash handoff was not acknowledged\n");
    return ready;
}

static dispatch_semaphore_t game_window_requested(void) {
    static dispatch_semaphore_t requested;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ requested = dispatch_semaphore_create(0); });
    return requested;
}

// Create a window for a guest swapchain. Returns 0 and retained view/layer, or -1.
int vfmx_window_create(void *device, uint64_t tag, void **view_out, void **layer_out) {
    const char *loop = getenv("VFM_APP_LOOP");
    if (!loop || strcmp(loop, "1") != 0 || [NSThread isMainThread]) {
        fprintf(stderr, "vfm-window: no window: %s\n", [NSThread isMainThread] ? "called on the main thread" : "no AppKit loop");
        return -1;
    }
    static dispatch_once_t firstWindow;
    dispatch_once(&firstWindow, ^{ dispatch_semaphore_signal(game_window_requested()); });
    const char *readyEvent = getenv("VFM_WINDOW_READY_EVENT");
    __block NSWindow *window;
    __block BOOL restoreFullscreen = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!input_queue) {
            input_queue = dispatch_queue_create("vfm.input", DISPATCH_QUEUE_SERIAL);
            [NSNotificationCenter.defaultCenter addObserver:delegate selector:@selector(displayParametersChanged:)
                                                       name:NSApplicationDidChangeScreenParametersNotification object:NSApp];
            [NSNotificationCenter.defaultCenter addObserver:delegate selector:@selector(applicationDidResignActive:)
                                                       name:NSApplicationDidResignActiveNotification object:NSApp];
            [NSNotificationCenter.defaultCenter addObserver:delegate selector:@selector(applicationDidBecomeActive:)
                                                       name:NSApplicationDidBecomeActiveNotification object:NSApp];
            if (readyEvent) {
                listen_for_game_activation(readyEvent);
                listen_for_mission_control(readyEvent);
            }
        }
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1280, 720)
                                                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                                            NSWindowStyleMaskFullSizeContentView
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        set_windowed_titlebar(w, YES);
        w.releasedWhenClosed = NO;
        w.acceptsMouseMovedEvents = YES;
        w.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        VfmView *v = [[VfmView alloc] initWithFrame:w.contentView.bounds];
        v.fullscreenState = 1;
        v.reportedFullscreenState = 1;
        v.wantsLayer = YES;
        v.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        CAMetalLayer *l = [VfmMetalLayer layer];
        v.gameLayer = l;
        l.delegate = v;
        l.device = (__bridge id<MTLDevice>)device;
        [v addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                      options:NSTrackingInVisibleRect | NSTrackingActiveInKeyWindow |
                                                              NSTrackingMouseEnteredAndExited
                                                        owner:v userInfo:nil]];
        [v.layer addSublayer:l];
        w.contentView = v;
        [v layoutDrawable];
        w.delegate = delegate;
        w.title = readyEvent ? @"VRChat for Mac" : @"vfm (click to capture the mouse)";
        (void)tag;   // Wine reuses HWND values: no per-HWND frame memory
        [w center];
        add_sidebar(w, v);
        v.remembersWindow = readyEvent && game_window_state_url() != nil;
        if (v.remembersWindow) restoreFullscreen = restore_game_window(w, v);
        [v updateWindowLimit];
        window = w;
    });
    CGDirectDisplayID splashDisplay;
    if (!wait_for_splash_handoff(&splashDisplay)) {
        dispatch_sync(dispatch_get_main_queue(), ^{ [window close]; });
        return -1;
    }

    __block void *view = NULL, *layer = NULL;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSWindow *w = window;
        VfmView *v = (VfmView *)w.contentView;
        if (readyEvent && !v.restoringWindow) place_new_game_window(w, v, splashDisplay);
        NSRect restoredFrame = w.frame;
        __weak VfmView *weak = v;
        v.sizeTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
            if (!weak) { [t invalidate]; return; }
            [weak updateWindowPixels];
            [weak saveWindowState];
        }];
        // The launcher has yielded its Dock entry. Promote the executor as it shows the game.
        if (NSApp.activationPolicy != NSApplicationActivationPolicyRegular &&
            ![NSApp setActivationPolicy:NSApplicationActivationPolicyRegular]) {
            fprintf(stderr, "vfm-window: could not enable the game Dock icon\n");
        }
        [w makeKeyAndOrderFront:nil];
        [w makeFirstResponder:v];
        [NSApp activateIgnoringOtherApps:YES];
        // Stage Manager can offset a window as it first joins the stage.
        if (v.restoringWindow && !NSEqualRects(w.frame, restoredFrame)) {
            [w setFrame:restoredFrame display:NO];
        }
        if (restoreFullscreen) {
            v.changingFullscreen = YES;
            [w toggleFullScreen:nil];
        }
        [v updateDisplayPacing];
        [v updateWindowLimit];
        [v updateWindowPixels];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            fprintf(stderr, "vfm-window: created; in front %d, visible %d\n", NSApp.isActive && w.isKeyWindow,
                    !!(w.occlusionState & NSWindowOcclusionStateVisible));
        });
        view = (__bridge_retained void *)v;
        layer = (__bridge_retained void *)v.gameLayer;
    });
    *view_out = view;
    *layer_out = layer;
    return view ? 0 : -1;
}

double vfmx_layer_refresh_rate(void *layer) {
    id d = ((__bridge CALayer *)layer).delegate;
    return [d isKindOfClass:[VfmView class]] ? ((VfmView *)d).displayRefreshRate : 0;
}

uint64_t vfmx_layer_window_pixels(void *layer) {
    id d = ((__bridge CALayer *)layer).delegate;
    return [d isKindOfClass:[VfmView class]] ? ((VfmView *)d).windowPixels : 0;
}

uint64_t vfmx_layer_guest_desktop(void *layer) {
    id d = ((__bridge CALayer *)layer).delegate;
    return [d isKindOfClass:[VfmView class]] ? ((VfmView *)d).guestDesktop : 0;
}

uint32_t vfmx_layer_window_state(void *layer, uint64_t guest_pixels, uint32_t guest_fullscreen) {
    id d = ((__bridge CALayer *)layer).delegate;
    if (![d isKindOfClass:[VfmView class]]) return 0;
    VfmView *v = d;
    if (guest_pixels || guest_fullscreen)
        dispatch_async(dispatch_get_main_queue(), ^{ [v applyGuestSize:guest_pixels fullscreen:guest_fullscreen]; });
    return v.reportedFullscreenState;
}

// Before a drawable for `layer`: while its window is hidden (covered, minimized, on another
// Space) the display no longer paces presentation and a game would render as fast as it
// can (over 2000 frames a second seen). Limit it to its display's refresh rate.
void vfmx_layer_pace(void *layer) {
    id d = ((__bridge CALayer *)layer).delegate;
    if (![d isKindOfClass:[VfmView class]]) return;
    VfmView *v = d;
    double now = CACurrentMediaTime();
    CFTimeInterval interval = v.hiddenFrameInterval;
    if (interval > 0) {
        double due = v.lastFrame + interval;
        if (due > now && due - now < 1.0) {
            usleep((useconds_t)((due - now) * 1e6));
            now = due;
        }
    }
    v.lastFrame = now;
}

// Close the window of a view created above and drop the references it holds.
void vfmx_window_release(void *view, void *layer) {
    dispatch_async(dispatch_get_main_queue(), ^{
        VfmView *v = (__bridge_transfer VfmView *)view;
        CALayer *l = (__bridge_transfer CALayer *)layer;
        [v saveWindowState];
        l.delegate = nil;
        [v.sizeTimer invalidate];
        v.inputSuspended = YES;
        [v stopGameInput];
        [v.window orderOut:nil];
    });
}

static void install_game_menu(VfmWindowDelegate *target) {
    NSMenu *menu = [NSMenu new];
    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"VRChat" action:NULL keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"VRChat"];
    NSMenuItem *settings = [appMenu addItemWithTitle:@"Settings…" action:@selector(openLauncherSettings:) keyEquivalent:@","];
    settings.target = target;
    [appMenu addItem:NSMenuItem.separatorItem];
    [appMenu addItemWithTitle:@"Clear Cache…" action:@selector(clearVRChatCache:) keyEquivalent:@""].target = target;
    [appMenu addItemWithTitle:@"Sign Out of Steam…" action:@selector(signOutOfSteam:) keyEquivalent:@""].target = target;
    [appMenu addItem:NSMenuItem.separatorItem];
    [appMenu addItemWithTitle:@"Uninstall VRChat for Mac…" action:@selector(uninstallLauncher:) keyEquivalent:@""].target = target;
    [appMenu addItem:NSMenuItem.separatorItem];
    [appMenu addItemWithTitle:@"Quit VRChat" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [menu addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:NULL keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    for (size_t i = 0; i < sizeof(game_edit_commands) / sizeof(game_edit_commands[0]); ++i) {
        if (!game_edit_commands[i].title) {
            [editMenu addItem:NSMenuItem.separatorItem];
            continue;
        }
        NSMenuItem *item = [editMenu addItemWithTitle:@(game_edit_commands[i].title)
                                             action:@selector(editGameText:)
                                      keyEquivalent:@(game_edit_commands[i].key)];
        item.target = target;
        item.tag = game_edit_commands[i].operation;
        if (game_edit_commands[i].shifted) item.keyEquivalentModifierMask |= NSEventModifierFlagShift;
    }
    editItem.submenu = editMenu;
    [menu addItem:editItem];

    NSMenuItem *helpItem = [[NSMenuItem alloc] initWithTitle:@"Help" action:NULL keyEquivalent:@""];
    NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:@"Help"];
    NSMenuItem *vmLog = [helpMenu addItemWithTitle:@"VM Log" action:@selector(revealLauncherLog:) keyEquivalent:@""];
    vmLog.target = target;
    vmLog.representedObject = @"vm-log";
    NSMenuItem *launchLog = [helpMenu addItemWithTitle:@"Launch Log" action:@selector(revealLauncherLog:) keyEquivalent:@""];
    launchLog.target = target;
    launchLog.representedObject = @"launch-log";
    helpItem.submenu = helpMenu;
    [menu addItem:helpItem];
    NSApp.mainMenu = menu;
    NSApp.helpMenu = helpMenu;
}

// Main-thread application loop for the executor.
void vfmx_app_run(void) {
    // Compute-only GPU contexts never start AppKit's application loop.
    dispatch_semaphore_wait(game_window_requested(), DISPATCH_TIME_FOREVER);
    BOOL packaged = getenv("VFM_WINDOW_READY_EVENT") != NULL;
    if (packaged) NSProcessInfo.processInfo.processName = @"VRChat";
    [NSApplication sharedApplication];
    delegate = [VfmWindowDelegate new];
    NSApp.delegate = delegate;
    if (packaged) install_game_menu(delegate);
    // AppKit does not deliver key-ups to the window while Command is held. Without this,
    // releasing W with Command down would leave the avatar walking.
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyUp handler:^NSEvent *(NSEvent *e) {
        if (!(e.modifierFlags & NSEventModifierFlagCommand)) return e;
        NSView *view = e.window.contentView;
        if (![view isKindOfClass:[VfmView class]]) return e;
        [(VfmView *)view keyUp:e];
        return nil;
    }];
    [NSApp run];
}
