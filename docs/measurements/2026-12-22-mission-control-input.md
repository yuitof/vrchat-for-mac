<!-- SPDX-License-Identifier: MIT -->
# Mission Control keyboard release and pointer lock

**[V]** On macOS 26.6, the original windowed and fullscreen repros recorded
a Mac W release during Mission Control that never reached the game process.
In fullscreen X11 still held W more than one second after the overview closed.
The Dock sent the Accessibility notifications `AXExposeShowAllWindows` and
`AXExposeExit` in two fullscreen trials and seven windowed trials. The
windowed trials included a desktop with only the game window. The open
callback arrived 356–381 ms after launching Mission Control. Fullscreen
also produced game-window occlusion notifications, while the windowed
game remained visible.

**[V]** The launcher observes the Dock and publishes only the overview
state to its game executor. Entry stops the guest input session immediately
when the callback arrives, which releases the guest's held keys and
buttons and unlocks the pointer. The window's hidden and focus-loss
handlers also release input. When the overview closes, the game accepts
input again if visible and focused. A fresh gameplay click engages the
pointer. The 100 ms pointer idle checks are inactive when the Dock
observer is available. The macOS settings permission is optional. Without
it, pointer idle release remains available and the executor checks the
physical state of keys it already forwarded.

## Live checks

**[V]** The signed branch bundle ran VRChat in the existing guest.
For the two-mode comparison, the launcher ran with the development
session's existing Accessibility access and registered its Dock observer.
A Core Graphics probe pressed W before opening Mission Control and
posted W-up only after the overview closed. The guest
sampled X11's W key state every 20 ms and recorded evdev reports. Host
and guest wall clocks were aligned using SSH request/reply samples. The
guest release times are approximate.

| Game window | X11 released W after the Mission Control request | Mac probe posted W-up after the request |
| --- | ---: | ---: |
| Windowed | 374 ms | 2,004 ms |
| Fullscreen | 415 ms | 2,009 ms |

**[V]** In each mode, the probe waited 800 ms after engaging the cursor,
then posted six relative (+6) events. The Mac cursor stayed fixed.
During Mission Control the same input moved the Mac cursor 36 points.
After the overview closed, the cursor moved freely until a new gameplay
click re-engaged the lock. The probe verified a fresh W press and release
and a free cursor in VRChat's Escape menu in both modes.

**[V]** With the Dock observer unavailable, the signed windowed game
released W in X11 about 25 ms after the probe posted W-up during Mission
Control, before the overview closed. The guest evdev trace contained the
reconciled key-up. All 22 executor and VMM tests passed.

**[I]** Dock notification availability and timing can vary across macOS
versions. These runs used the Mission Control system app and cover the
tested macOS version.

## Partial trackpad swipes

**[V]** `AXExposeShowAllWindows` arrives only once Mission Control is fully
open. For a trackpad swipe it arrived with the swipe's end event, at finger
lift. A swipe that starts and is then cancelled never sends it, so the
original observer missed the gesture. With W held across two cancelled
synthetic vertical Dock swipes, the old build kept W pressed in X11 until a
later W press and release, about 2.1 s after the swipe began. The Dock
still sent `AXExposeExit` 134–141 ms after each cancel.

**[V]** WindowServer delivers each Dock swipe to a listen-only
session event tap as event type 30 with subtype 23 (field 110), axis 2 for
vertical (field 123) and phase 1/4/8 for began/ended/cancelled (field 132).
The launcher now listens for type 30 only and treats a vertical
began phase as Mission Control entry. `AXExposeShowAllWindows`,
`AXExposeShowFrontWindows` (App Exposé) or `AXExposeExit` then confirm
the result. If neither arrives within 400 ms of the swipe ending, the
launcher reads the Dock's overview element again. [Field and phase meanings
from dockswipe (MIT)](https://github.com/oomol-lab/dockswipe)

| Game window | Swipe | X11 released W after the swipe began | Mac W-up after the swipe began |
| --- | --- | ---: | ---: |
| Windowed | cancelled at 20% | 11 ms | 817 ms |
| Windowed | cancelled at 40% | 18 ms | 811 ms |
| Windowed | completed | 13 ms | 802 ms |
| Fullscreen | cancelled at 20% | 11 ms | 807 ms |
| Fullscreen | cancelled at 40% | 9 ms | 805 ms |
| Fullscreen | completed | 16 ms | 807 ms |

**[V]** In all six trials, a click first locked the pointer, and six +6 relative
events left the Mac cursor fixed. During the partial swipe, the same input
moved the cursor 36 points. After the overview closed, the cursor stayed
free until a fresh click on the game image locked it again. The executor
logged one open and one close per swipe. Host and guest clocks were
aligned with SSH round trips under 0.6 ms. The guest sampled X11 every 20 ms.

**[V]** In windowed mode the game app lost activation about 60 ms after
the `AXExposeExit` that followed each synthetic cancel, and WindowManager
became frontmost. The same
happened with the launcher paused, so it is not caused by the observer.
After the cancelled swipes in fullscreen the game stayed active and
accepted the next W press without a click.

**[R]** On a physical trackpad with Mission Control set to four fingers
and three-finger vertical swipe turned off (verified in
`com.apple.AppleMultitouchTrackpad`), a four-finger swipe released held
keys, and a three-finger vertical swipe neither opened Mission Control nor
released input. The Dock swipe event follows the configured gesture,
not the finger count.

**[I]** The synthetic swipes reproduce the Dock's event stream, but they
are not a physical trackpad. The event type and field numbers are
undocumented and may change in a later macOS release. Without the event
tap, the observer still handles completed entries.
