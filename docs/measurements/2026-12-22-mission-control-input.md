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
