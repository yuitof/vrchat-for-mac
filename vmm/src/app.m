// Main-thread AppKit loop for vfm-vmm: windows for guest swapchains are created
// by the vfm-gpu provider (gpu/executor/src/window.m) on this thread, which also
// runs DXMT's main-thread layer updates. The VM runs on another thread.
// SPDX-License-Identifier: MIT
#import <AppKit/AppKit.h>
#include <stdlib.h>

void vfm_app_run(void) {
    setenv("VFM_APP_LOOP", "1", 1);
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];   // no Dock icon until a window opens
    }
    [NSApp run];
}
