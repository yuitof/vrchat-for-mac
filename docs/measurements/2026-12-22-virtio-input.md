<!-- SPDX-License-Identifier: MIT -->
# Relative motion over virtio-input

**[V]** The experiment ran on the M1 Max with VRChat in a world inside
the usual guest. The guest kernel enumerated the named relative-motion
device as an evdev device. The guest input agent opened that device and
relayed its reports to Xvnc through XTest. In two live passes, four
scripted turns each produced 712 matching evdev and XInput2 reports.
The Mac loopback capture saw zero TCP relative-motion messages during
either pass. The turns used the fixed pointer on the branch with high-rate mouse
capture.

## Transport comparison

**[V]** A Mac probe alternated writes to the existing TCP forwarder and
to the VMM's local Unix socket in the same guest session. VRChat was
running with its guest cursor confined. This test started at the
transport write and ended at the guest XInput2 observer, so it excludes
Mac event capture and VRChat rendering. Each route had three
two-second blocks at each nominal rate. The probe recorded actual send
times. It adjusted the host–guest clock offset using SSH round-trip
samples before and after the pass. The median round trips among the
fastest 12 samples were about 0.58 ms and 0.59 ms. The estimated clock
offset moved 3.41 ms between those snapshots, so the one-way latency
figures are estimates. Spacing error compares consecutive intervals
and uses the X11 server's millisecond timestamps.

**[V]** All 10,320 reports matched the sent values and order in the
repeat, including 5,160 through evdev. The guest agent flushed XTest
after each report on both paths for this repeat.

| Nominal source | Estimated median latency TCP / virtio-input | Estimated p95 latency TCP / virtio-input | p99 absolute spacing error TCP / virtio-input |
|---|---:|---:|---:|
| 120 Hz | 0.511 / 0.280 ms | 1.030 / 0.746 ms | 3.807 / 2.654 ms |
| 240 Hz | 0.472 / 0.252 ms | 0.974 / 0.630 ms | 2.479 / 1.960 ms |
| 500 Hz | 0.347 / 0.196 ms | 0.829 / 0.844 ms | 2.371 / 1.969 ms |

**[V]** An earlier pass flushed after each evdev read batch and ran
while build tests were active on the Mac. At 240 Hz, virtio-input had
37 adjacent pairs shrink from at least 4 ms on the Mac to at most
1 ms in X11, versus four over TCP. Its p99 spacing error was 8.867 ms
versus 2.664 ms for TCP. This pass and the repeat differ in both
conditions, so the measurement cannot isolate the contribution of
each change.

**[I]** The virtual device can shorten transport time, but wake-up and
X11 scheduling can still bunch reports together. This comparison
does not establish an improvement in camera smoothness or physical
input-to-display latency.

**[V]** The final signed development bundle loaded a world from the
existing instance. A game-to-menu-to-game check captured 35 relative
reports on evdev, then 36 absolute menu positions and four key events
on TCP. TCP carried zero relative-motion messages in that check. The
executor and VMM test suites passed all 22 tests.
