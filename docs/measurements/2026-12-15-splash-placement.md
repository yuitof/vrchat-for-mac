# Startup splash placement

**[V]** On macOS 26.6, the launcher reported local `(0, 0)` bounds for the external display even
though AppKit placed that display above and to the left of the primary screen. With the previous
placement code, SwiftUI selected the external display but the splash opened on the primary display
at `(1060, 601)` in AppKit coordinates. This happened with fresh preferences and with a seeded
off-center `NSWindow Frame startup` preference. Stage Manager was off.

**[V]** The corrected launcher matched the window center to the full screen midpoint on both
displays with fresh and seeded preferences. The 440 × 238-point window had the frames below at its
first visible placement and at 0.2, 0.65, and 1.2 seconds. All coordinates and sizes are in points.

| Display | AppKit screen frame `(x, y, width, height)` | Splash frame `(x, y, width, height)` |
|---|---|---|
| Built-in Retina | `(0, 0, 1512, 982)` | `(536, 372, 440, 238)` |
| External | `(-495, 982, 2560, 1440)` | `(565, 1583, 440, 238)` |

The probe used a separate launcher bundle without a VM runtime. It activated a test window on
each display before launching, then logged the SwiftUI display bounds and the AppKit window frame.
An instrumented launch also moved the external splash 129 points right and 21 points up before
the AppKit correction. The correction restored `(565, 1583, 440, 238)` with both preference states.

**[V]** A separate probe seeded saved frames for the splash, the retired launcher control panel,
and Settings. With splash autosave disabled, the splash opened at the display midpoint on both
launches. The probe moved and closed the splash after each launch and found the saved entries
still matched the seed. With fresh window preferences, moving, closing, and relaunching the splash
created no saved splash frame.
