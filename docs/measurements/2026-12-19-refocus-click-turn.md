<!-- SPDX-License-Identifier: MIT -->
# Camera turn after clicking the inactive game window

**[R]** The camera could turn sharply after a click refocused the Mac game window, including
with the guest input agent from `60092ae`.

**[V]** On the M1 Max running macOS 26.6, the development VM ran the Steam Windows build of
VRChat in a world with TigerVNC 1.16.2 (X server 21.1.26). Both runs used the same installed
agent (SHA-256 `e54dd64268ddcacfd0158a00d42da0145725053a0a0c292907aea1ecd7641249`).
The host baseline was `3d750c8`. The recheck used a rebuilt executor on the same VM disk.

**[V]** The host probe activated Finder with its window minimized, moved the Mac pointer to the
game at 14%/18%, 50%/50%, or 86%/82% of the window with `CGEventPost`. After 150 ms
it posted a left down and up with `IOHIDPostEvent`, about 40 ms apart. One pass left the pointer still. The other waited about 350 ms after down,
then posted three relative movements of (+6, −3) with about 140 ms between movements. A
loopback capture (`tcpdump -i lo0`, filtered to TCP 7002) recorded the executor's eight-byte
frames. A guest observer on `DISPLAY=:0` selected XI2.2 raw events on the root and cooked motion
and button events on the root and focused window with `XIAllMasterDevices`. It logged raw
and processed valuators, device IDs and timestamps. The captures were matched by frame order
and delta values. The comparison uses the host and guest input units from those
captures. It does not estimate angle from the rendered scene.

**[V]** In the baseline stationary-click pass, each click produced a type-4 position and no
type-3 motion, guest raw-motion event or game button pair. In the movement pass, the large
type-3 values arrived on the first motion after the click and appeared unchanged as XI_RawMotion
from master/source devices 2/4. Later samples at the upper-left were (+6, −4) and (+6, −2).
At the lower-right they were (+7, −3) and (+5, −3).

**[V]** The handler previously armed relative mode on a click and forwarded the first
AppKit delta without a location baseline. The handler only attempted a warp correction after
recentering in response to motion. The change records the click location and timestamp when
arming. It ignores earlier queued motion and derives the first newer delta from displacement
since the click. Subsequent events use the existing relative path and recentering correction.
A click that arms gameplay input does not send a guest cursor position. Free cursor input
continues to send normalized positions. [Host input handlers](../../gpu/executor/src/window.m)

**[I]** The first AppKit delta can include motion from before the host armed mouse-look.
The captured type-3 and XI2 values explain the turn that remained with `60092ae`. Valve Wine
passes those raw values on as relative motion when both valuators are relative
(`external/archives/957ac7cfa4f533fe995b3cccdddf9646b25f16f0.tar.gz`,
`dlls/winex11.drv/mouse.c:1744` and `:1801`).

**[V]** A separate 1600×900 Xvnc display in the guest ran the two Xlib operations used by the
old and current agents, with the same observer. `XWarpPointer` produced cooked motion to
(224, 162), (800, 450) and (1376, 738) with zero raw events. At the same three points,
`XTestFakeMotionEvent` produced raw valuators equal to the absolute coordinates.
`XTestFakeRelativeMotionEvent(6, -3)` produced raw (+6, −3) at all three points. The
`60092ae` warp is retained for free cursor placement.

## Recheck with the host change

**[V]** The original game window was 1512×949 points. After relaunch it was 1280×720, so the
probe used the same fractional positions in each window. The table gives the first type-3 frame
and matching guest raw valuators, with one clean baseline trial and two clean fixed trials per
position. The recheck brought VRChat to the front before each Finder activation to keep other
windows out of the click path.

| Refocus click | Before | After, both trials |
|---|---:|---:|
| Upper left | (+1210, +576) | (+6, −3) |
| Center | (−5, −12) | (+6, −3) |
| Lower right | (+532, +308) | (+6, −3) |

**[V]** The 12 subsequent small movements after the fix had X deltas from +5 to +7 and Y deltas
from −4 to −2. All 18 host type-3 frames matched the corresponding XI2 raw samples.
All three fixed stationary clicks emitted zero mouse frames and zero guest raw-motion events.
The release executor built successfully and all 11 executor tests passed.

**[V]** In the live VRChat menu, the agent reported a free pointer. Three host mouse moves
produced type-4 coordinates (9164, 11832), (32767, 32767) and (56370, 53702).
For the 2560×1440 guest window at (4, 30), the agent's integer scaling predicted guest
positions (361, 289), (1283, 749) and (2205, 1209). All three matched `xdotool getmouselocation`
exactly. Closing the menu returned the agent to confined mode.
