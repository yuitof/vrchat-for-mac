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
