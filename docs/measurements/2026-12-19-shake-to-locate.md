<!-- SPDX-License-Identifier: MIT -->
# Shake to locate during gameplay

**[R]** On the M1 Max running macOS 26.6, fast back-and-forth mouse movement during gameplay
showed macOS's enlarged "Shake mouse pointer to locate" pointer over the game. The game view
hid the pointer only with a transparent cursor rect over the game image
(`3d750c8` and earlier). macOS has a single global setting for this feature
(`CGDisableCursorLocationMagnification`). An application cannot turn it off for itself.

**[R]** With `[NSCursor hide]` applied while relative motion arrived, the enlarged pointer no
longer appeared. A very large shake then stopped the camera and showed the normal pointer.

**[I]** The recentering handler pulled the pointer back only for motion over the game image.
`motion:` ignored events outside the image, `recenterPointerFrom:` refused to warp from
outside it, and over the title bar `releaseMouseAtWindowControls:` turned relative mode off. A
single coalesced event from a large shake can move the pointer farther than the distance
between the center and the image edge. The overshoot occurred with the transparent cursor too.
Hiding the system pointer made it visible.

**[R]** After the change below, large shakes kept the camera following with the pointer hidden.
The user reported pointer behavior as fine in the same session, including returning to macOS.
Mission Control opened with the game window key was not timed separately.

## Change

- During relative gameplay, motion hides the system cursor. It is shown again after 0.3 s
  without motion, when relative mode ends, or when the window or app loses focus. Mission
  Control with the game window key delivers no motion (ADR-0017), so the pointer returns there.
- Once relative mode is engaged, motion anywhere is relative input. Overshoots recenter from
  wherever the pointer landed, and the window controls do not release the mouse.
- The pointer stays associated with the mouse. Dissociating it froze the pointer in Mission
  Control (ADR-0017).

[Host input handling](../../gpu/executor/src/window.m)
