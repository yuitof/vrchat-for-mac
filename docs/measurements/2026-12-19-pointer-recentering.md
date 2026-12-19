# Backward mouse deltas after pointer recentering

**[V]** On the M1 Max running macOS 26.6, an AppKit probe ran the executor's recentering and
relative motion methods in a focused window with the game view's mouse tracking options. It fed
four streams of rightward movement through macOS using `IOHIDPostEvent` and captured the signed
relative deltas that the handler would send to the guest. Each stream ran with and without
recentering. Both cases moved the pointer to the center once at setup. The counts below omit
the first motion event in each run, which could contain that setup move.

| In-motion recentering | Motion events | Recenters | Leftward deltas from rightward input |
|---|---:|---:|---:|
| Off | 163 | 0 | 0 |
| On | 165 | 6 | 5 |

**[V]** In one repeated case, the host moved the cursor 48 points left. The next AppKit event
reported the cursor at the center and supplied an X delta of −41. Removing the −48 point warp
would leave +7 to the right. The handler compared +7 with the zero displacement inferred from
the event location. Because that difference exceeded its four-point tolerance, the handler
forwarded −41 to the guest. In another run, a +3 residual fell within the tolerance and the
handler forwarded +3. [Host recentering and relative motion](../../gpu/executor/src/window.m#L813)

**[V]** The physical-input pass recorded 25 recenters in 1,011 motion events. The next event
after six of those recenters forwarded a horizontal delta of at least 20 points in the warp
direction, opposite to the delta obtained by subtracting the warp. For example, rightward
deltas of +8 preceded a 50.26-point leftward recenter. The next event reported a centered
cursor and forwarded −40. Subtracting the warp would have left +10.26, consistent with the
following +5, +4 and +9 deltas. The reverse occurred during a leftward turn. A 58.59-point
rightward recenter leaked a +47 delta between −11 and −10 events.

**[V]** The guest input agent forwards the signed relative motion to X11 through
`XTestFakeRelativeMotionEvent`. This probe reproduced the reversed delta before guest input or
rendering was involved. [Guest input agent](../../guest/input-agent/vfm-input-agent.c#L483)

**[I]** This can make the camera snap backward during a steady turn even when the display shows
frames in order. The separate display timing spikes measured on December 16 can also cause
stutter. [Display timing measurements](2026-12-16-frame-pacing.md)

## Recheck with the correction

**[V]** Reasserting pointer association immediately after recentering let the cursor move again
on the first subsequent event. In the original 6-point rightward stream, that event reported a
position 6 points right of center and a combined delta of −41. The handler subtracted the warp
and forwarded +7. The corrected handler then ran ten controlled leftward and rightward streams
at different speeds. Across 49 recenters and 262 motion events after excluding the setup events,
there were zero deltas in the opposite direction. One motion event queued before a recenter
retained its original delta and left the pending correction for the next event.
