// SPDX-License-Identifier: MIT
//
// The game window's Liquid Glass sidebar (ADR-0048), between the executor, which owns the
// window (gpu/executor/src/window.m), and libvfm_sidebar.dylib (GameSidebar.swift), which the
// executor loads on macOS 26 and later.
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// The library's class that implements VfmGameSidebar.
#define VFM_GAME_SIDEBAR_CLASS @"VfmGameSidebarController"

NS_SWIFT_UI_ACTOR
@protocol VfmGameSidebar <NSObject>
// Adds the buttons for Settings and for sound to the top right corner of `gameView`. Each opens as the
// sidebar, which covers the right side of the view. `openChanged` runs after `open` changes.
// `activateLauncher` hands the keyboard to the launcher, whose panel chooses a folder.
- (instancetype)initWithWindow:(NSWindow *)window
                      gameView:(NSView *)gameView
                settingsSocket:(NSString *)settingsSocket
                   openChanged:(void (^)(void))openChanged
              activateLauncher:(void (^)(void))activateLauncher;
@property(nonatomic, getter=isOpen) BOOL open;
// A click beside the open sidebar closes it. It stays open if that changes a typed capacity, to say why.
- (void)clickedBeside;
// They are hidden at first. This grows the buttons from points, with a ripple in the game around them, or shrinks them. The menu's
// Settings command works either way.
@property(nonatomic) BOOL showsButton;
// The place of the buttons in the window, or empty while there is none to click.
@property(nonatomic, readonly) NSRect buttonFrame;
// The place of the buttons in the window, also while they are hidden, or of the open sidebar. They take
// on the game's color there.
@property(nonatomic, readonly) NSRect backdropFrame;
// The average color of the game there, in sRGB.
- (void)updateBackdropWithRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue;
// The place in the window that the ripple bends, or empty while there is none. Until then it needs the
// game's picture there in every frame. `frame` is what `image` really covers.
@property(nonatomic, readonly) NSRect rippleFrame;
- (void)updateRippleWithImage:(CGImageRef)image frame:(NSRect)frame;
@end

NS_ASSUME_NONNULL_END
