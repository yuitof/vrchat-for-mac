# Audio dropouts: guest scheduling and delivery rate (2026-12-19)

Report: VRChat's sound sometimes cuts out or crackles. M1 Max, 8-vCPU guest, VRChat desktop mode,
Mac System Default output (MacBook Pro Speakers). The audio path is VRChat → Wine winepulse →
pipewire-pulse → Steam's `pw-audio-namespace` loopback (hosted in WirePlumber) → vfm-audio →
vsock → Core Audio ([audio.md](../audio.md)).

## Before the change

- **[V]** pipewire-pulse logged `[VRChat.exe] underrun read:… avail:0` 23 times in 13 minutes at
  about 9 % CPU pressure (`/proc/pressure/cpu` some avg60), and 89 times in 10 minutes when the
  pressure rose to about 33 %. The loopback logged `spa.audioconvert … out of buffers` alongside.
- **[V]** No audio thread had real-time priority. RLIMIT_RTPRIO and RLIMIT_NICE were 0, and
  module-rt could not reach RTKit from the service's session. VRChat's process had RLIMIT_NICE 0.
- **[V]** A thread that sleeps 2 ms at normal priority, measured for 20 s while VRChat ran, woke
  up to 213 ms late (p99.9 22 ms; 8 wakeups over 30 ms). The same test at SCHED_FIFO 50 stayed
  under 12.7 ms with none over 20 ms.
- **[V]** Over 10 s, Wine's `audio_client_main` thread, which writes the game's samples to
  PulseAudio, ran for 1.09 s and waited runnable for 2.31 s (`/proc/<tid>/schedstat`). Wine asks
  for THREAD_PRIORITY_TIME_CRITICAL on it (`dlls/mmdevapi/client.c:236` at Valve Wine
  `957ac7cf`). wineserver maps priorities to nice values only when RLIMIT_NICE allows
  (`server/thread.c:238-271`).
- **[V]** Core Audio reported the running built-in speakers at an actual rate of 48000.000 Hz, so
  their clock does not drift from the host clock.

## Change

- `vfm-audio.service`: `LimitRTPRIO=60`, `LimitNICE=-11`. module-rt then applies PipeWire's own
  defaults directly. After a restart, **[V]** the data loops of pipewire run at FIFO 60, those of
  pipewire-pulse and WirePlumber at FIFO 55, and the main threads at nice -11.
- vfm-audio runs its main loop at SCHED_FIFO 55. Its streams are processed on that loop.
- `/etc/security/limits.d/90-vfm-nice.conf`: `vfm - nice -11`. pam_limits applies it to the SSH
  sessions that start Steam, and also to vfm-desktop. **[V]** wineserver then applied the game's
  priorities: nice -11 for `audio_client_main`, four unnamed game threads, six
  UnityGfxDeviceWorker threads and DXMT's encode and finish threads; -3 and -1 for
  above-normal threads; +3 and +6 for background jobs and loading.
- The host keeps playback silent after an underrun until its ring is full again. It reports the
  underruns it detects while the guest is still sending, together with the share of real time
  that the guest delivered.

## Game stream underruns, 60 s each

Load: ten busy loops at nice 0 in the guest (about 70 % CPU pressure).

| Condition | Idle | Under load |
|---|---|---|
| Before (normal priority) | — | 46 |
| Only `audio_client_main` reniced to -11 by hand | — | 12 |
| After the change | 0 (also 0 in a 90 s run) | 10, 7 |

## The remaining shortfall: Mac CPU contention

The first change left the host running dry every 3 to 10 s at times, with the guest delivering
96.6–99.9 % of real time. That was audio the guest graph never produced.

- **[V]** With VRChat in the home world and nothing else busy on the Mac, a later 5-minute run
  had no dry-outs and 100 % delivery. Eight busy loops on the Mac (10 cores, the VM already using
  about 3) brought back 21–27 dry-outs per 10 s at 92–94 % delivery. The guest timer driver
  woke about 2 ms late on average, and xruns on VRChat's stream rose from 10 to 834 in 60 s
  (`pw-top`, unpacked from `pipewire-utils` 1.6.12 into `/tmp`).
- **[V]** The running launcher predated the vCPU user-interactive QoS patch
  (`patches/libkrun/0004`). With it, and with the host's audio connection threads at the same
  QoS, the same load still gave 12–24 dry-outs per 10 s at 93–98 %. The Mac is oversubscribed,
  so priority alone does not keep the vCPUs running.
- **[V]** PipeWire's timer driver schedules each cycle from the previous position, so after a
  late wake-up it runs the missed cycles back to back (`spa/plugins/support/node-driver.c:472-505`
  at 1.6.12). A driver that starts a cycle while the last one is unfinished abandons it and
  counts an xrun for each node still running (`src/pipewire/impl-node.c:2098-2166`). The graph ran
  at 256 frames, VRChat's request, so each cycle had 5.3 ms.
- **[V]** Raising `clock.min-quantum` at runtime with the 8-loop load: at 512 frames, 84 VRChat
  xruns in 60 s and 96.5–98.6 %. At 1024 frames, 11 xruns and 98.4–99.6 %, with 1–8 dry-outs per 10 s
  left. Those matched the buffers: a 1024-frame quantum spans more than the host's 2-period ring,
  and two catch-up quanta overflow the guest client's 4-period ring.

### Change

- `/etc/pipewire/pipewire.conf.d/90-vfm-quantum.conf`: `default.clock.quantum` and
  `default.clock.min-quantum` 1024.
- vfm-audio keeps 8 periods instead of 4. Host playback keeps 4 periods instead of 2.
- The host's audio connection threads run at user-interactive QoS, like the vCPUs.

### After the change (VRChat in the home world)

| Mac load | Host dry-outs | Delivery per 10 s | New xruns (sink / VRChat) |
|---|---|---|---|
| None, 120 s | 0 | 100 % | 0 / 0 |
| 4 busy loops, 60 s | 1 | 100 % | 2 / 0 |
| 8 busy loops, 60 s | 8 | 99.0–99.9 % | 8 / 3 |

For comparison, 8 busy loops gave about 140 dry-outs in 70 s before the change. **[I]** Output
latency rises by about 35 ms (16 ms more graph quantum, 20 ms more host ring). The ring
level is not measured.

- **[V]** The hot-plug patch opens a new PulseAudio connection every 500 ms from inside the game,
  costing about 13 ms of CPU each time under FEX (266 ms of CPU in 10 s for
  `wine_mmdevapi_notification`). A subscription would avoid it.

The Mac now paces the graph and the playback buffer adapts (ADR-0039,
[2026-12-20 measurements](2026-12-20-mac-paced-audio.md)).
