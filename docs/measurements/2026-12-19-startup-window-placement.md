# Startup window placement and Dock presence

Checks for commits `f533d2d` (launcher in the Dock until the game window appears) and `cefe941`
(splash on the primary display; sign-in and agreement windows over the splash). macOS 26.6,
Stage Manager off. All coordinates are AppKit points.

| Display | AppKit screen frame `(x, y, width, height)` |
|---|---|
| Built-in Retina (primary, menu bar) | `(0, 0, 1512, 982)` |
| External A, above the built-in | `(0, 982, 1920, 1080)` |
| External B, above and left | `(-1920, 982, 1920, 1080)` |

**Method.** A separate probe bundle without a VM runtime compiled the real `SteamSignInWindow`
and `SteamAgreementWindow` with verbatim copies of the splash scene (its `defaultWindowPlacement`
and `screen(for:)`), `SplashWindowBinding` and `Runtime.placeOverSplash`, as in
[the splash placement probe](2026-12-15-splash-placement.md). The agreement windows loaded an
unreachable URL, so no Steam page was fetched. A background thread polled
`CGWindowListCopyWindowInfo` every 2 ms for the first 1.5 s and logged the bounds and alpha
of the probe's on-screen windows. A helper made a window key on the chosen display, then opened
the probe. The probe's Info.plist had no `LSUIElement`.

**[V] Splash on the primary display.** With the built-in display focused, the splash opened at
`(426, 312, 660, 357)`, centered on the built-in display. With external A or B focused, SwiftUI's
default display matched that external display. Its size-only placement put the splash at
`(630, 346)` on the built-in display, and the binding moved it to `(426, 312)` before the window
server first listed it. In all three runs the window server's first entry was already at the final
bounds (alpha 0 at first with the built-in focused, alpha 1 on the externals), so the splash was
never on screen at another position or on another display.

**[V] Windows over the splash.** After the splash was moved to external B at
`(-1720, 1482, 660, 357)` and ordered out, Steam Sign-In opened at
`(-1595, 1388, 410, 544)` and the first agreement window at `(-1730, 1364, 680, 592)`. Both are
centered on the splash's midpoint `(-1390, 1660.5)` (rounded to whole points). After the license
window was moved and resized to `(300, 1132, 900, 760)` on external A, the next agreement window
opened at exactly that frame. With the splash at external A's top-right corner
`(1620, 1962, 660, 357)`, an agreement window opened at `(1240, 1440, 680, 592)`, inside that
display's visible frame. Results were identical with each display focused at launch.

**[V] Dock.** The activation policy was `regular` from launch through the sign-in and agreement
windows and `accessory` after the game-window handoff call.

**[V] Launch arguments.** The first probe passed a log path as a launch argument. AppKit treated
it as a document to open, and SwiftUI then opened no windows at all, with or without
`LSUIElement`. The launcher is opened without arguments, including its `open -n` relaunch.

## Real app on a fresh disk

`install-from-source.sh` built `c8c1aa8` from the local checkout and created a new default disk.
A recorder polled `CGWindowListCopyWindowInfo` every 250 ms during the first launch. Window
bounds below are in the window server's top-left coordinates.

**[V] Placement.** The splash opened at `(426, 313, 660, 357)` on the built-in display. Steam
Sign-In opened at `(551, 195, 410, 594)` and the first agreement window at
`(416, 196, 680, 592)`, both centered on the splash's midpoint `(756, 491.5)`. The second
agreement window opened at the same frame while the first faded out. `lsappinfo` reported the
launcher as `UIElement` after the game window took over. (The recorder's own activation-policy
column stayed at `regular` because its process had no run loop to refresh
`NSRunningApplication`.) During the run the user's view switched desktops (Spaces) on the
built-in display several times. Windows slid off and back with unchanged frames.

**[I]** The user saw the agreement windows on a different desktop from the splash. The windows
had no Space behavior set, so a window kept to the desktop it opened on. The launcher's
windows now use `moveToActiveSpace`.

**[V] Double sign-in.** Steam's `connection_log.txt` recorded the first logon at 06:12:25 with
`persistence: 0`, a one-time session. The launch script did not recognize it as one: the helper
records a one-time session only for a password submitted with **Remember me** off. The script
restarted Steam (`LogOff()` at 06:15:16), which discarded the session, so Steam asked again and
the user signed in a second time at 06:16:05. A later launch repeated this (06:30:52, then
06:32:13 with `persistence: 1`). The launcher now keeps Steam's debugger for the whole session
and no longer restarts Steam before requesting the game (ADR-0021, 2026-12-19).

**[V] Game window.** With no saved frame, the guest requested VRChat's default 1024×768 pixels,
which the executor applied as a 512×384-point window at `(116, 509)` in AppKit coordinates on the
Retina display, and saved for later launches.

## Helper registration and Dock handoff

**[V] December 20, macOS 26.6.** The Dock accessibility tree showed three running `VRChat`
tiles in the live game. Launch Services listed the VMM and two GPU executors as foreground.
Only one executor owned the game window. The launcher was already an accessory app.

**[V] Reproduction.** An isolated signed bundle booted a disposable minimal guest with the
packaged VMM and sent DXMT display queries to two sandboxed executors via their normal link
transport. Only one received a swapchain window request. The old binaries produced four
tiles during startup and three after handoff. The display query calls `NSScreen` from DXMT
(`external/dxmt/src/winemetal/unix/winemetal_unix.c:2368`), and the VMM's startup display
layout also calls `NSScreen`. Both calls can register their processes as foreground.

**[V] Handoff timing.** After the launcher switched to accessory policy, the Dock accessibility
tree retained its tile for about 550 ms. With a 600 ms acknowledgement delay and the new
helper metadata, the probe counted one tile before the handoff, a brief gap, and one tile
once the game window was visible.

## Moving the splash between displays

**[V]** December 20, macOS 26.6. An isolated launcher moved the real 660 × 357-point splash
using AppKit frame changes across the three displays listed above. The splash centered on
external A at `(630, 1343)`, on external B at `(-1290, 1343)`, and back on Retina at
`(426, 312)`. Each midpoint was within half a point of the full display midpoint. A move
within Retina preserved the requested origin.

**[V]** With the left mouse button state simulated in the same probe, a cross-display move
preserved the supplied frame while the button was held. Releasing on a new display centered
the splash on that display. Returning to the starting display before releasing preserved
the final frame.
