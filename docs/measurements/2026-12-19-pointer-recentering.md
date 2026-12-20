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

## Follow-up on December 20: jerks during steady turns

**[V]** The installed macOS app on the same M1 Max ran VRChat in its home world on the
built-in display. A host `IOHIDPostEvent` probe held each requested horizontal delta constant
for 180 samples at a nominal 120 Hz, with a pause between directions. It logged the actual
cursor position before posting each event. A loopback packet capture decoded the host's
type-3 messages and a guest XI2.2 observer logged raw motion. The probe used ordinary gameplay
after the initial click.

| Constant movement | Large host deltas in the run | Number |
|---|---:|---:|
| +6 | +60 | 10 |
| −6 | −55 | 1 |
| +12 | +72 | 19 |
| −12 | −61 | 9 |

**[V]** The guest received those same signed deltas as XI2 raw events. In one +6 sequence the
Mac cursor went from X=823 to X=769 across two adjacent observations, a 54-point recenter to
the left. The host sent +60 at that transition, then +7 and +5. The +60 was in the direction
of the turn and was ten times the requested movement.

**[V]** A separate live pass recorded window capture timestamps through ScreenCaptureKit at
a requested 120 Hz alongside the same input probe. The +12 run still had seven +72 messages
and one +84 message. The longest gap between complete window samples during that run was
17.11 ms. These are window-capture timestamps, which do not measure physical display scanout.
The earlier direct Metal timing trace still shows that display pacing can produce a separate
hitch. [Frame pacing](2026-12-16-frame-pacing.md)

**[V]** A standalone AppKit window ran the current executor's recentering and delta-correction
methods, logging event timestamps, event locations, raw deltas and the chosen correction.
With the regular method, 132 recenters in 718 motion events produced zero horizontal deltas
of 40 points or more in magnitude. In a stress pass, a 9.5 ms requested delay between taking
the recenter timestamp and calling `CGDisplayMoveCursorToPoint` produced 198 such deltas in
702 events. In one case a +6 event arrived 6.8 ms after the recorded recenter timestamp and
3.3 ms before the warp call. Its location was still 54 points right of center, so the handler
inferred that the −48-point warp was already in the delta and forwarded +54. The actual
post-warp event then forwarded −47 with the correction already consumed.
[Recenter timestamp and correction](../../gpu/executor/src/window.m#L887)

**[I]** A pre-warp event accepted by the recenter timestamp check can turn the correction
into an extra movement in the direction of the turn. The live packet spikes align with
recenters and have this signature. The installed executor was observed at its TCP output,
so its internal event timestamps were not recorded for those live spikes.

## Recheck with the recenter handoff fix

**[V]** The executor records the start and completion of a cursor move. For an event dated
inside that interval, the old and new cursor positions distinguish queued motion from the
first event after the move. The first post-move delta comes from the event's displacement
from the center. If AppKit combines movement on both sides of the warp, the handler also
counts the difference between the last delivered location and the live location sampled
before the move. A separately delivered pre-warp event clears that extra displacement.
This prevents an event that passed the sampled location from producing a backward correction.

**[V]** The rebuilt development executor ran VRChat on the built-in 120 Hz display and an
external 60 Hz display. At each display the host posted four 180-sample left and right turns
with fixed ±6 and ±12 horizontal deltas at a nominal 120 Hz. It also posted twelve
240-sample streams at 240 Hz, covering horizontal, vertical, diagonal and fast horizontal
movements. The probe counted a recenter when successive cursor positions moved more than
30 points opposite to the requested direction. A loopback capture recorded the messages
and a guest observer checked the XI2 raw samples.

| Live test | Requested samples | Type-3 frames | Observed recenters | Opposite-direction frames |
|---|---:|---:|---:|---:|
| 120 Hz input, 60 Hz display | 720 | 714 | 131 | 0 |
| 120 Hz input, 120 Hz display | 720 | 643 | 116 | 0 |
| 240 Hz input, 60 Hz display | 2,880 | 1,452 | 413 | 0 |
| 240 Hz input, 120 Hz display | 2,880 | 1,340 | 344 | 0 |

**[V]** In the 120 Hz input passes, +6 movements produced a maximum of +12 on either display,
and +12 movements produced maxima of +12 on the external display and +36 on the built-in
display. The earlier +60 and +72 spikes were absent. The 240 Hz input passes included larger
same-direction groups of up to four requested steps. Each of those passes had an exact
match between the sequence of host frames and the sequence of guest raw events.
Window-capture intervals during the 120 Hz input turns reached 25.73 ms on the external
display and 21.31 ms on the built-in display. These capture timings do not rule out a
separate rendering hitch in other sessions.

**[V]** For the focus regression check, Finder took focus before each trial. macOS Stage
Manager stowed the game window while Finder was active, so the probe restored game focus
through Accessibility before positioning the pointer and posting the click. Three stationary
clicks produced zero mouse frames. At the same three positions, two trials each sent
(+6, −3) as the first movement at the upper-left and center and (+5, −3) at the lower-right,
for a requested (+6, −3). All 18 movement frames matched the guest's raw events exactly.
With the VRChat menu open, the observed guest pointer positions (589, 502), (1511, 962)
and (2433, 1422) matched the three normalized host positions mapped into the 2560×1440
guest window at (232, 243).

**[V]** The final standalone AppKit probe repeated the 9.5 ms pre-warp delay with the
corrected handler. It produced zero deltas of magnitude 40 or more over 718 motion events
and 112 recenters. The release executor built successfully and all 11 executor tests passed.
