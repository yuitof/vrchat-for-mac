# Audio paced by the Mac, with an adaptive buffer (2026-12-20)

Follows [the 2026-12-19 dropout measurements](2026-12-19-audio-dropouts.md). Request: let the Mac
set the audio pace, keep the buffer small when there is little work and larger under load, and if
possible return to VRChat's small 256-frame step. M1 Max, 6-vCPU guest (ADR-0038), VRChat desktop
mode in the home world, Mac System Default output (MacBook Pro Speakers). Load is busy loops on the
Mac as before. Dry-outs are the launcher's `ran dry` reports; xruns come from `pw-top` (unpacked
from `pipewire-utils` 1.6.12 into the guest's `/tmp`).

## Design tried first: a cycle per Mac acknowledgment

vfm-audio's sink became the graph driver (`PW_STREAM_FLAG_DRIVER`) and started a cycle with
`pw_stream_trigger_process` whenever the Mac acknowledged a period, one cycle at a time.

- **[V]** At 256 frames the guest fell behind: about two cycles per period, each taking up to
  11–19 ms in the VM, started only after an acknowledgment that the client polls every 2 ms.
  1–4 cycles every 10 s never reported completion; with a 50 ms restart timeout each left a hole.
  With a period kept ready ahead and a 20 ms timeout, the Mac still ran dry about every 10–60 s
  and the buffer climbed to 90 ms.
- **[V]** It broke asynchronous followers. A driver's cycle completes without waiting for nodes
  flagged asynchronous (`src/pipewire/impl-node.c:2158-2165` at PipeWire 1.6.12), such as
  pipewire-pulse streams. Starting the next cycle at once caught them still running: VRChat's
  playback stream and the microphone logged about 6,000 xruns each in roughly 8 minutes.

## Design kept: a graph clock that follows the Mac

The sink drives its graph from its own timer, one cycle per quantum, as PipeWire's timer driver
does. While connected, the timer runs up to 5 % slower or faster to keep about one period queued
in vfm-audio; that queue grows when the Mac plays slower than the guest clock and empties when it
plays faster. After the VM was held up, missed cycles are skipped rather than run back to back.
Without a connection the timer runs at the guest clock. The Mac keeps an adaptive playback target
(see [audio.md](../audio.md)).

- **[V]** At 256 frames with the clock, on an idle Mac: 8 dry-outs in about 5 minutes, VRChat's
  playback stream 109 xruns, and 2–8 cycles every 10 s still running when the next was due. The
  VM does not wake the graph's processes reliably within 5.3 ms, whoever sets the pace. The
  small step stays out of reach; the guest keeps `90-vfm-quantum.conf` (1024 frames).
- **[V]** At 1024 frames the pace stayed within 1.000 ± 0.005 on the built-in speakers, whose
  clock matches the guest's.

| Mac load | Dry-outs | New xruns (VRChat playback / microphone) |
|---|---|---|
| Start-up, first minute (target started at 20 ms) | 5 | — |
| None, 4 min | 1 | 2 / 2 |
| 4 busy loops, 2 min | 0 | 2 / 1 |
| 8 busy loops, 1 min | 1 | 0 / 0 |
| None, following 5 min | 0 | — |

With the guest timer and fixed buffers (c6027ac), 8 busy loops gave 8 dry-outs in 70 s.

- **[V]** The playback target grew to 60 ms during start-up and the first loads, then shrank to
  50 and 40 ms over the next 5 idle minutes. The target now starts at 40 ms so that the game's
  start-up does not run it dry.
- **[I]** Output latency at rest is about 21 ms of graph quantum, 10 ms queued in vfm-audio, the
  playback target (40 ms here) and Core Audio's 30 ms of queue buffers: about 100 ms. With c6027ac's
  fixed rings it was up to about 170 ms when the guest ring was full. Not measured end to end.
- Not measured: USB, Bluetooth or display outputs, whose clocks can drift from the guest's; the
  pace is meant to absorb that drift.
