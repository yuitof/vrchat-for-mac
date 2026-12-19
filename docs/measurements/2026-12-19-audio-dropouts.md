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

## Still open: the guest delivers less than real time

- **[V]** After the change, the host still runs dry about once every 3 to 10 s while VRChat sits
  in the home world at about 5 % CPU pressure. In twelve 10-second windows the guest delivered
  96.6–99.9 % of real time, so the shortfall is audio that was never produced, not late audio.
- **[V]** Raising the host ring from 2 to 5 periods did not help: 10 dry-outs in 90 s against 3
  before, so it was reverted.
- **[I]** The guest graph is dropping cycles. During a send gap, vfm-audio's loop kept running but
  received no graph wake-up for about 20 ms, then three at once. The graph is driven by PipeWire's
  timer driver on the guest clock, and missed cycles are not made up. strace slows a real-time
  process, so the traced gap sizes are upper bounds. Next steps: per-node xrun counts with
  `pw-top`, which is not installed in the guest, or a driver paced by the host.
- **[V]** The hot-plug patch opens a new PulseAudio connection every 500 ms from inside the game,
  costing about 13 ms of CPU each time under FEX (266 ms of CPU in 10 s for
  `wine_mmdevapi_notification`). A subscription would avoid it.
