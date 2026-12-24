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
// Adds the button that opens the sidebar to the top right corner of `gameView`. The sidebar covers
// the right side of the view and dims the rest. `openChanged` runs after `open` changes.
// `activateLauncher` hands the keyboard to the launcher, whose panel chooses a folder.
- (instancetype)initWithWindow:(NSWindow *)window
                      gameView:(NSView *)gameView
                settingsSocket:(NSString *)settingsSocket
                   openChanged:(void (^)(void))openChanged
              activateLauncher:(void (^)(void))activateLauncher;
@property(nonatomic, getter=isOpen) BOOL open;
// Fades the button in or out. The menu's Settings command works either way.
@property(nonatomic) BOOL showsButton;
// The button's place in the window, or empty while there is no button to click.
@property(nonatomic, readonly) NSRect buttonFrame;
@end

NS_ASSUME_NONNULL_END
