<!-- SPDX-License-Identifier: MIT -->
# Window input and clipboard without TCP

**[V]** The experimental branch's desktop VMM starts a private host Unix
datagram socket for keyboard and pointer reports and a Unix stream listener
for control. The guest exposes the input device as `/dev/vfm-window-input`.
The stream terminates at the input agent's `AF_VSOCK` listener. Mac
`lsof -nP -iTCP:7002 -sTCP:LISTEN` and guest `ss -ltn 'sport = :7002'`
showed zero TCP listeners. During the live turn, guest `ss -n -f vsock`
showed an established connection from guest CID 3, port 7002, to host CID 2.
The VM used the existing development instance and the signed branch bundle.

## Live input checks

**[V]** The Mac IOHID probe posted four 180-event turns nominally at 120 Hz
at the center of the full-screen game window, using horizontal deltas
`+6, -6, +12, -12` in separate blocks. A guest evdev observer recorded each
report and a guest XInput2 observer selected raw events on the root
window. The live path delivered 712 reports at evdev and the same 712 at
XInput2, in order and with identical values. Each block contributed 178
reports. The sample counts describe the Mac capture through X11 path.

**[V]** From the kernel evdev timestamp to the XInput2 observer's receive
timestamp, the median was 0.291 ms and the 95th percentile was 0.813 ms
over those 712 reports. Both timestamps used the guest wall clock. The
measurement includes XTest, Xvnc, and the observer's scheduling and covers
only this guest-side stage.

**[V]** A separate IOHID pass alternated between mouse-look and the Escape
menu. Evdev recorded 35 relative reports and 36 normalized absolute
positions. XInput2 recorded 35 relative raw motion events and zero raw
motion events for the absolute positions. In a separate position check,
Core Graphics posted at 33%, 50%, and 67% of the game window width and
56% of its height. Immediate guest X pointer queries returned
`(997, 1063)`, `(1511, 1063)`, and `(2026, 1063)` in a 3024 × 1900
game window, within one pixel of the corresponding scaled positions.
A menu click and scroll produced one left-button press/release and one
wheel-up press/release at XInput2. Evdev showed `BTN_LEFT` and
`REL_WHEEL=+1`.

**[V]** The Mac sent a W press and switched focus to Finder while the key
was held. XInput2 observed a W release with no matching evdev release.
After bringing the game window back, a new input session forwarded
another W press and release to X11. Linux suppressed the repeated native
`EV_KEY` press because the original device press was still held. The
report's scan metadata preserved the press for the X11 bridge.

## Clipboard and build checks

**[V]** A Mac Core Graphics probe sent Cmd+V to the game window with a
temporary GTK entry focused inside Xvnc. It pasted an 8,431-byte UTF-8
test string, typed `x` via virtio-input, then issued Cmd+A and Cmd+C. The
Mac pasteboard changed and the returned 8,432 bytes matched the original
string plus `x` exactly. The probe restored the Mac pasteboard.

**[V]** The guest agent compiled for AArch64, the signed Mac app launched
VRChat into a world, and all 22 executor and VMM tests passed. The test
left the branch bundle and its VM running.
