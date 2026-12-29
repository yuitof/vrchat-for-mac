// SPDX-License-Identifier: MIT
//
// The game window's Liquid Glass sidebar (ADR-0048), between the executor, which owns the
// window (gpu/executor/src/window.m), and libvfm_sidebar.dylib (GameSidebar.swift), which the
// executor loads on macOS 26 and later.
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// The library's class that implements VfmGameSidebar.
#define VFM_GAME_SIDEBAR_CLASS @"VfmGameSidebarController"

// A piece of glass in the window, with round corners, and how much of the blur the game has behind it, 0 to 1.
typedef struct {
    NSRect frame;
    CGFloat cornerRadius;
    CGFloat blur;
} VfmGlassShape;

NS_SWIFT_UI_ACTOR
@protocol VfmGameSidebar <NSObject>
// Adds three dots to the top right corner of `gameView`. They grow into a bar with buttons for Settings and
// sound, which open a field of glass beside it, for the camera and for the website. `openChanged` runs after `open` changes.
// `activateLauncher` hands the keyboard to the launcher, whose panel chooses a folder.
- (instancetype)initWithWindow:(NSWindow *)window
                      gameView:(NSView *)gameView
                settingsSocket:(NSString *)settingsSocket
                   openChanged:(void (^)(void))openChanged
              activateLauncher:(void (^)(void))activateLauncher;
@property(nonatomic, getter=isOpen) BOOL open;
// A click beside the open sidebar closes it. It stays open if that changes a typed capacity, to say why.
- (void)clickedBeside;
// The dots are hidden at first. This grows them from a point, with a ripple in the game around them, or shrinks them.
// The menu's Settings command works either way.
@property(nonatomic) BOOL showsButton;
// The dots are the bar. It needs `showsButton`.
@property(nonatomic) BOOL expandsButton;
// The place of the dots or of the bar in the window, or empty while there is nothing to click.
@property(nonatomic, readonly) NSRect buttonFrame;
// The same place also while the dots are hidden, or that of the open field. The glass takes on the game's color there.
@property(nonatomic, readonly) NSRect backdropFrame;
// The average color of the game there, in sRGB.
- (void)updateBackdropWithRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue;
// The place in the window that the ripple bends, or empty while there is none. Until then it needs the
// game's picture there in every frame. `frame` is what `image` really covers.
@property(nonatomic, readonly) NSRect rippleFrame;
- (void)updateRippleWithImage:(CGImageRef)image frame:(NSRect)frame;
// The game is blurred behind the sound's field, the noise gate's slider and the camera's choices. This is where they are now, also while they
// open, close or are swiped. `glassMoved` runs on the main thread at each step of that.
@property(nonatomic, readonly) VfmGlassShape soundGlass;
@property(nonatomic, readonly) VfmGlassShape cameraGlass;
@property(nonatomic, readonly) VfmGlassShape gateGlass;
@property(nonatomic, copy) void (^glassMoved)(void);
@end

NS_ASSUME_NONNULL_END
