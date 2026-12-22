<!-- SPDX-License-Identifier: MIT -->
# Pointer delivery cadence on the Mac and in the guest

**[R]** The remaining camera symptom was described as a sudden jump.

**[V]** The host window sends each relative message from its serial input
queue when AppKit delivers a motion event. The launcher forwards Mac loopback
port 7002 to the guest through libslirp. The forwarding thread and guest
input agent wait for socket readiness with `poll()`. The Mac client and
guest input agent set `TCP_NODELAY` on their sockets. There is no periodic
mouse packet polling rate. [Mac input queue](../../gpu/executor/src/window.m)
[Port forwarding](../../vmm/src/net_slirp.c)
[Guest input agent](../../guest/input-agent/vfm-input-agent.c)

**[V]** On the M1 Max running macOS 26.6, the installed regular executor
ran VRChat in a world on the built-in ProMotion display. A host IOHID probe
posted fourteen constant-motion streams at requested rates of 120, 240, and
500 Hz. The probe logged actual post times. A read-only HID tap logged the
Mac deltas. A TCP capture on Mac loopback and an AF_PACKET capture on the
guest's eth0 interface recorded message bytes. The guest network capture
used software packet timestamps from the Linux kernel. An XI2.2 observer
recorded the X server's timestamps and the signed raw X and Y values.
Comparisons use intervals within each clock or timestamps on the same guest
clock.

| Requested input | Median Mac TCP interval | Median guest network interval | Median X11 interval |
|---|---:|---:|---:|
| 120 Hz | 8.33 ms | 8.34 ms | 8 ms |
| 240 Hz | 8.31 ms | 8.30 ms | 8 ms |
| 500 Hz | 8.32 ms | 8.32 ms | 8 ms |

**[V]** All 4,009 delivered relative messages had identical deltas and order
at all three boundaries. From guest network ingress to receipt by the XI2
observer, the median was 0.32 ms, p95 was 0.69 ms, and the maximum was
7.42 ms. The maximum included observer scheduling time.

**[V]** In the same capture, four +12 HID events appeared within 0.8 ms
after the synthetic sender fell behind its requested cadence. The Mac
emitted their total as a single +48 delta 31.63 ms after the preceding
message. The guest network and X server each saw +48 unchanged. This is
an example of motion already combined before transport.

**[V]** A separate Dec 21 recentering trace already recorded 703 matching
host TCP and XI2 raw messages. In one turn, the Mac sent −12, −23, −12,
and −12 over 25.05 ms. X11 assigned all four the same millisecond
timestamp. That older capture did not include guest network ingress. In
the new three-boundary trace, two −1 messages were 8.19 ms apart on the Mac,
8.22 ms apart at guest ingress, and 1 ms apart at the X server. That smaller
example places the second case after guest ingress.

**[V]** A repeat scheduled each next IOHID post from the preceding actual
post, so a late probe wake could not generate catch-up posts. All 1,718
relative messages still matched at each boundary. In one −12 turn two
separate eight-byte messages were 9.71 ms apart on Mac loopback. They
arrived in separate guest network packets 0.54 µs apart and had the same
X server timestamp. Another pair was 10.19 ms apart on the Mac and
0.60 ms apart at guest ingress. Those pairs were already bunched when
the guest kernel received them. The capture does not separate time in
the host network forwarder from time waiting for guest delivery.

**[I]** Combined deltas and late deliveries can concentrate a turn into one
game update without TCP altering the input values. The rare older burst
cannot be assigned to a specific stage on the available timestamps. These
tests do not establish which event the player felt or how VRChat grouped
the individual input events.

## Live pass with the player's mouse

**[R]** The player reported recreating both the sudden camera jumps and
the isolated odd-looking frames during this pass.

**[V]** The player turned the camera in the installed regular executor
while the same four input probes recorded passively. ScreenCaptureKit
also delivered 8,355 complete 320×180 luminance samples over 143.87 s
with the cursor excluded. All 5,106 relative messages matched in value
and order at Mac loopback, guest ingress, and XI2. TCP capture reported
zero kernel drops.

**[V]** Five pairs of consecutive messages during slow turns had
opposite horizontal deltas, each at least 40 units with a combined
horizontal displacement within four units of zero. The members were
8.09–8.57 ms apart. In the first example the nearby horizontal deltas
were +1 to +2. The Mac sent (+49, +3) and then (−47, −3), and the
HID listener recorded (−47, −3) just after the first send. Both
messages reached X11 unchanged. In a leftward example, the HID
listener recorded (+48, 0) and the Mac sent (−50, −1) followed
by (+48, 0).

**[V]** The two strongest isolated image changes in the capture
coincided with those two examples. In samples 1879–1881, the world
shifted roughly 14 pixels horizontally, then returned in the next
sample. The gaps either side were 11.15 and 14.36 ms. In samples
6574–6576 the world shifted about 15 pixels in the opposite direction
and returned about 14 pixels. The gaps were 10.33 and 15.60 ms. These
are image displacements at capture resolution. The estimated shifts
come from minimizing mean absolute luminance error over horizontal
and vertical translations. Both triplets were inspected visually.

**[V]** Another slow turn sent a single +50 horizontal delta between
ordinary +1 and +2 deltas. The HID listener recorded a −47 horizontal
event just after the +50 send. The captured view took an approximately
16-pixel step and continued turning from that position.

**[I]** The sudden steps and one-frame reversals in these examples
share a host input signature consistent with pointer recentering.
The live capture observes the HID events and output messages, but
does not expose which branch the AppKit handler took around each
warp. No independent scene replacement was confirmed in this pass.
The scene change during world entry in the earlier pointer-lock
experiment remains a separate unresolved observation.

## Dec 22 paired-input test with the fixed pointer

**[V]** The app built from the merge commit `5c6d08e` ran on the
built-in ProMotion display with VRChat in a world and the real
pointer lock engaged. A host IOHID probe posted 120 pairs of
same-direction 20-unit requests, alternating the direction between
pairs and waiting about 148 ms after each pair. The requested
intra-pair intervals were 6, 10, 16, 24, and 32 ms, with 24 pairs per
setting. The probe then posted six steady turns. Mac loopback TCP,
guest packet ingress, and XI2 recorded the actual deltas and gaps.
ScreenCaptureKit collected 3,832 complete 320×180 luminance samples.
All 2,879 relative messages matched in order and value at all three
boundaries. The requested paired deltas came through as 19 or
20 units each.

**[V]** Image matching compared each captured sample with the
stationary view just before that pair. A sampled intermediate
position between 25% and 75% of the settled displacement counted
as two visible steps. The median settled displacement was
approximately 11 pixels at capture resolution.

| Time between X11 events | Pairs | One visible step | Two visible steps |
|---|---:|---:|---:|
| Up to 6 ms | 5 | 4 | 1 |
| Over 6 ms through 14 ms | 37 | 16 | 21 |
| Over 14 ms | 78 | 1 | 77 |

**[V]** One pair sent 11.11 ms apart on the Mac arrived 10.37 ms
apart at guest ingress and 9 ms apart at X11. It showed the whole
11-pixel turn in one captured step. A different pair sent
8.58 ms apart arrived 8.17 ms apart at ingress and 7 ms apart at
X11. It reached a 6-pixel intermediate position, then 12 pixels
total in the next capture 16.67 ms later.

**[V]** In a steady +6 turn, two messages sent 11.76 ms apart on Mac
loopback arrived together in one guest TCP segment. Another pair,
13.06 ms apart on the Mac, arrived in separate guest TCP packets
less than 1 µs apart. Both pairs had matching X11 timestamps within
each pair. Nearby capture gaps of 51.00 ms and 75.25 ms prevent
attributing the subsequent visible step to one of these pairs.
Across the steady turns, the p99 gaps were 19.40 ms on the Mac,
19.98 ms at guest ingress, and 20 ms at X11.

**[I]** The same input can appear as one larger step or two smaller
steps. Shorter delivery gaps increase the chance of the events
landing together, while their phase relative to the game's updates
and window sampling also matters. These measurements do not
identify the exact game update that consumed each event.

## Higher-rate motion during pointer lock

**[V]** A standalone AppKit view disassociated the Mac cursor and counted
ordinary motion callbacks while an IOHID probe posted two-unit steps. With a
nominal 500 Hz source that actually posted about 395 events/s, the default
AppKit view received about 120 callbacks/s. Turning off AppKit mouse
coalescing gave about 398 callbacks/s. In a repeat at approximately 400
posts/s, about 70% of the uncoalesced callbacks arrived less than 0.35 ms
apart and the p95 interval was still 8.30–8.32 ms. This increased the
number of callbacks without spacing them like the source.

**[V]** A listen-only Core Graphics tap restricted to the test process saw
the early events individually. At approximately 400 posts/s, the tap
received 395–403 events/s with 2.45–2.49 ms median callback gaps. At about
760 posts/s it received 750–767 events/s with 1.28–1.31 ms median gaps.
[AppKit mouse coalescing](https://developer.apple.com/documentation/appkit/nsevent/ismousecoalescingenabled)
[Core Graphics event taps](https://developer.apple.com/documentation/coregraphics/cgevent)

**[V]** An experimental executor routes ordinary mouse movement through a
process-local tap only while the game view has an active relative lock.
AppKit handles unlocked movement, drags and buttons. If the tap cannot
start or is disabled, the game view forwards AppKit motion. Both paths
use the existing TCP input connection and guest input agent. A live A/B
run alternated the two paths, waiting for the idle release before setting
up each turn. The table reports medians across two trials of each setting
with successful IOHID posts, window focus and the initial lock acquisition
excluded from the measured intervals.

| Nominal IOHID rate | Actual posts/s, AppKit / tap | XI2 messages/s, AppKit / tap | XI2 gap p50 / p95, AppKit | XI2 gap p50 / p95, tap |
|---|---:|---:|---:|---:|
| 240 Hz | 159 / 160 | 135 / 160 | 8 / 10.5 ms | 6 / 11.5 ms |
| 500 Hz | 298 / 319 | 137 / 319 | 8 / 9 ms | 3 / 7.5 ms |
| 1,000 Hz | 603 / 599 | 140 / 599 | 8 / 9 ms | 1 / 6 ms |

**[V]** All 3,585 relative messages matched at Mac loopback, guest ingress,
and XI2. The tap runs sent the requested two-unit steps individually.
The TCP capture recorded zero kernel drops. At the highest source rate,
the median of the per-trial maximum XI2 gaps increased from 10.5 to
13.5 ms even as the p95 gap decreased. Display and physical scanout
latency were not measured in this comparison.

**[V]** With the tap active, a menu test sent 36 absolute positions and no
relative motion while the menu was open. Manual release restored free
cursor motion and the next 36 moves sent no relative messages. A 550 ms
pause allowed automatic reacquisition when the game received movement
again. Mission Control let the cursor move across the 54-point probe
range, starting about 562 ms after opening. After returning, ordinary
movement reacquired the lock. These tests used IOHID motion and X11 traces
on the built-in display.
