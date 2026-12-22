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
