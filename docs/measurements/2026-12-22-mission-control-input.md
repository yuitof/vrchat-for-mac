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
pointer. Accessibility access is optional. The launcher asks for it on
its own (see Permissions). Without it, the executor detects the overview
from the window list (see Fallback without Accessibility). It also checks
the physical state of keys it already forwarded.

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
Control, before the overview closed. This ran before the window-list
fallback existed. The guest evdev trace contained the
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

**[V]** WindowServer delivers each Dock swipe to a session event tap as
event type 30 with subtype 23 (field 110), axis 2 for
vertical (field 123) and phase 1/4/8 for began/ended/cancelled (field 132).
The launcher taps type 30 only and treats a vertical began phase as
Mission Control entry. `AXExposeShowAllWindows`,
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

## Permissions

**[V]** A probe app launched with `open`, so that macOS checked its own
identity rather than a terminal's, reported these results on macOS 26.6:

| Signal | No permission | Accessibility only |
| --- | --- | --- |
| Dock `AXExpose…` notifications | `kAXErrorAPIDisabled` | delivered |
| Listen-only session tap (Dock swipe, mouse moved) | created, receives nothing | created, receives nothing |
| `CGEventSourceKeyState` (HID system state) | works | works |
| `CGEventSourceCounterForEventType`, seconds since last event | works | works |
| Window list owner, layer and bounds | works | works |

**[V]** Listen-only taps need Input Monitoring. The earlier runs passed
because the launcher inherited a terminal's permissions. The launcher
now uses a pass-through tap (`defaultTap`) that returns each event unchanged.
Accessibility alone allows it. It runs on its own thread, so
the launcher's main thread cannot delay the system gesture. With only
Accessibility granted to the test bundle, X11 released a held W 5–19 ms
after each of six synthetic swipes began.

**[V]** The bundle is ad-hoc signed, so its Accessibility entry
requires one code directory hash. After a rebuild the entry still read
as allowed in the TCC database. It no longer matched the app, System
Settings did not list it, and new requests did not show the app until
`tccutil reset Accessibility <bundle id>` removed the entry. The same
applies to any update of an ad-hoc signed release.

**[V]** The launcher asks for access on its own, once. A user who
declines or revokes access turns it on in System Settings. The launcher
asks again only when an update voided a grant the user gave. It stores
the code directory hash of the build that had access and compares it
with its own. Settings has no button for it. Before
showing the system prompt, the launcher resets its own Accessibility
entry. That clears an entry left by an earlier build and has no effect when
no entry exists. The launcher checked access every 2 s in these runs.
It now relies on the system notification instead (ADR-0044). When the user
turned on access, the observer became available without a restart.
When the user turned it off, the observer became unavailable. After a
rebuild left a stale allowed entry, the next launch reset it and
prompted. The app then appeared, switched off, in System Settings. After the user turned access off in a launch that had
already prompted, no second prompt appeared. A later build launched
without access, with no recorded grant, showed the prompt once and
recorded that it had.

**[I]** macOS offers no Allow button for Accessibility. Its prompt
offers only Deny and Open System Settings.

## Returning to the game

**[V]** When Mission Control opens within 1 s of the executor losing
an engaged or armed pointer, the executor remembers the capture. If the
game is focused within 2 s after the overview closes and the guest
reports a confined cursor, the executor locks the pointer again, as a
gameplay click would. If the cursor ended outside the game image, it
first moves to the point where the capture stopped. The release shortcut
(Cmd-Shift-Esc) clears the remembered capture. In this run, when the
overview closed and WindowManager or the Dock became frontmost within 1 s,
the launcher used Accessibility to make the game frontmost again. That
code was later removed (see Focus after the overview).

| Game window | Trial | Cursor locked after return without a click | Game frontmost after return |
| --- | --- | --- | --- |
| Windowed | cancelled swipe | yes | yes |
| Windowed | completed, Escape | yes | yes |
| Windowed | release shortcut, then cancelled swipe | no, stays free | yes |
| Fullscreen | cancelled swipe | yes | yes |
| Fullscreen | completed, Escape | yes | yes |
| Fullscreen | release shortcut, then cancelled swipe | no, stays free | yes |

**[V]** Locked means six +6 relative events left the Mac cursor fixed.
Free means the same input moved it 36 points. All 22 executor and VMM tests
passed.

## Fallback without Accessibility

**[V]** On macOS 26.6 a Dock window at level 18 covering the display
appeared in the window list 28 ms after a synthetic swipe began. It was
gone after the swipe was cancelled or the overview closed. Window counts
in these runs ranged from 44 to 63 and did not change the level.
Reading only the on-screen window IDs (`CGWindowListCreate`) cost about 55 µs of process CPU per call. Reading
full window descriptions cost about 200 µs. With 44 windows, the wall
times were 190–230 µs and 860–960 µs. The executor reads the IDs every 30 ms
while the game is active and the launcher's observer is unavailable. It
describes only new windows. It then watches the found window's ID until it
disappears.

**[V]** Results with Accessibility denied and the launcher reporting
its observer unavailable:

| Game window | Trial | X11 released W after the swipe began | Locked after return without a click | Pointer during the swipe |
| --- | --- | ---: | --- | --- |
| Windowed | 1.2 s pause in mouse-look | n/a | still locked after the pause | n/a |
| Windowed | cancelled swipe | 73 ms | yes | free |
| Windowed | completed, Escape | 99 ms | yes | free |
| Windowed | release shortcut, then cancelled swipe | 60 ms | no, stays free | free |
| Fullscreen | 1.2 s pause in mouse-look | n/a | still locked after the pause | n/a |
| Fullscreen | cancelled swipe | 111 ms | yes | free |
| Fullscreen | completed, Escape | 91 ms | yes | free |

**[V]** The game stayed frontmost after every trial in this run. In a later
windowed run with no click before the swipe, each cancelled swipe left
WindowManager frontmost about 1.1 s after the trial started. The same
happened with Terminal in front. After the executor detected the
overview close, it called `NSApp activate`. The system ignored the call,
and WindowManager stayed frontmost for the remaining 2.4 s in three
trials. A request through the executor's existing `focus_game_window()`
uses the deprecated `activateIgnoringOtherApps:`. That request
made the game frontmost again. The fallback used it for the runs below,
checking again when it detected the close, because focus can move before
then. That code was later removed (see Focus after the overview).

| Trial (windowed, Accessibility denied) | WindowManager frontmost | Game frontmost again |
| --- | --- | --- |
| Cancelled swipe 1 | yes | after 59 ms |
| Cancelled swipe 2 | yes | after 33 ms |
| Cancelled swipe 3 | yes | after 55 ms |
| Cancelled swipe with click and W, 1 | yes | after 53 ms |
| Cancelled swipe with click and W, 2 | yes | after 25 ms |
| Control: WindowManager made frontmost without a swipe | yes | no, stays |

**[V]** VRChat was at its login screen during those trials, so the guest
cursor was free. All 22 executor and VMM tests passed.

**[V]** A later run used the same build, in a world with the guest
cursor confined. Each trial clicked the game image, held W, and then
made a cancelled swipe. Nothing made the game frontmost after the swipe.

| Game window (in a world, Accessibility denied) | WindowManager frontmost | Game frontmost again | Locked after return without a click |
| --- | --- | --- | --- |
| Windowed, trial 1 | yes | after 24 ms | yes |
| Windowed, trial 2 | yes | after 79 ms | yes |
| Windowed, trial 3 | yes | after 48 ms | yes |
| Fullscreen, six trials | no, the game stayed frontmost | n/a | yes |

**[V]** In every windowed trial the executor logged that it took back
focus and then that it resumed mouse-look. Stage Manager was on
(`com.apple.WindowManager GloballyEnabled = 1`).

**[V]** With Stage Manager turned off, three more windowed trials in a
world left the game frontmost throughout. WindowManager never became
frontmost, the executor had nothing to take back, and mouse-look resumed
without a click each time. Losing focus after a cancelled swipe followed
Stage Manager in these runs, and the fallback handles both cases.

**[I]** `activateIgnoringOtherApps:` has been deprecated since macOS 14.
A later release may ignore it like `activate`.

## Focus after the overview

**[V]** By decision, neither the launcher nor the executor takes focus
back after the overview (ADR-0044). When Stage Manager leaves
WindowManager frontmost, the game stays unfocused. Its pointer stays
visible and free until the user returns to the game. Pointer hiding and
the lock both require the game window to be key in the active app.


## Other system panels

**[V]** In a world, fullscreen, with Accessibility denied, a probe clicked
the game image and held W. It then opened Notification Center (Globe-N),
Control Center (Globe-C) or Apps (a synthetic trackpad pinch). It released
W 1.2 s later and closed the panel again.

| Panel | Game frontmost | X11 released W after the panel opened | Pointer while open | Pointer after close |
| --- | --- | ---: | --- | --- |
| Notification Center | yes | 55–65 ms | locked | locked |
| Control Center | yes | 481 ms | locked | locked |
| Apps (Spotlight) | yes | 25–28 ms | locked | locked |
| Control: no panel | yes | not before W-up | locked | locked |
| Control: Fn tap only | yes | not before W-up | locked | locked |

**[V]** The Mac's HID key state still reported W down while each panel
was open, so the executor's physical-key check did not release it.
**[I]** The game window received a W key-up when the panel took keyboard
focus. None of the Mission Control detectors sees these panels. Because the
game stays active and key, the pointer remains captured while a panel is
open. The user cannot move the cursor onto it.

## Event-driven detection

**[V]** The window-list fallback, the held-key check and the swipe tap
were later removed (ADR-0044). The sections above record what they
measured. An Accessibility probe and then the launcher's own observer,
built into a harness, ran on macOS 26.6 with Finder frontmost. Globe-N,
Globe-C, a synthetic pinch, Cmd-Space, synthetic vertical Dock swipes and
Ctrl-Up opened the system UI. Escape or the same shortcut closed it.

| System UI | Accessibility event that opens it | State open after the trigger | Closes on | State closed after the close |
| --- | --- | ---: | --- | ---: |
| Notification Center | focused window changed (`AXSystemDialog`) | 165 ms | window destroyed | 471 ms |
| Control Center | focused window changed | 425 ms | window destroyed | 388 ms |
| Apps (pinch) | Spotlight focused window changed | 96 ms | window destroyed, Spotlight hidden | after the second Escape |
| Spotlight (Cmd-Space) | focused window changed | 248 ms | window destroyed, Spotlight hidden | 931 ms |
| Mission Control (Ctrl-Up) | `AXExposeShowAllWindows` | 446 ms | `AXExposeExit` | 451 ms |
| Completed vertical swipe | `AXExposeShowAllWindows` at the end of the gesture | 728 ms (gesture end) | `AXExposeExit` | after Escape |
| Cancelled vertical swipe | none; `AXExposeExit` only | stays closed; release signal 860 ms after the start | — | — |
| Notification banner | none (Control Center created a window without focus 6 s later) | stays closed | — | — |
| Cmd-Tab switcher, dismissed with Escape | Dock focused element changed (`AXProcessSwitcherList`) | 292 ms | list destroyed | 55 ms after Escape |
| Cmd-Tab switcher, switching apps | Dock focused element changed (`AXProcessSwitcherList`) | 291 ms | list destroyed | about 60 ms after releasing Cmd |

**[I]** The game tests for this design are pending: whether held keys
and the pointer are released and mouse-look returns on close, in a world.

## Grant left behind by an update

**[V]** On 2026-12-23 a source install replaced a test build. The Cmd-Tab
switcher then left the pointer locked, and the executor log had no
`system overlay` line at all, not even `observer available`. The TCC
entry for `org.vfm.launcher` was allowed, but its requirement named the
test build's code directory hash (`c067c11a…`). The installed app's was
`6c90e9a0…`. tccd logged `Failed to match existing code requirement` at
launch, and again after the switch was turned on in System Settings.
The requirement still named the old build after that.

**[V]** The launcher had not prompted. Its preferences held no granted
build, only the flag that it had asked once before. **[I]** The switch
had been turned off in the test build, which cleared the grant record.
The launcher now asks once per installed build (ADR-0044).

**[V]** The installed build with that rule (`43cffeab…`) reset the old
entry and prompted at launch. After the grant, the TCC requirement named
this build and the executor logged `observer available` in the same
session. **[R]** The project owner confirmed that Cmd-Tab then released
the pointer in a world, and that the next launch did not ask again.
