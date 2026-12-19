# VM CPU and memory sizes for VRChat (2026-12-19)

Host: MacBook Pro, Apple M1 Max (8 performance + 2 efficiency cores, 64 GB), macOS 26.6, built-in
display. App and guest disk built from `c8c1aa8` by `install-from-source`; the measured copy of the app
carried an executor with present-interval percentiles in `VFMG_STATS` (this branch). VRChat in desktop
mode in the user's private home world, untouched, window visible, VRChat's frame limit set to
unlimited. All results **[V]** unless marked.

## Method

Each run set `cpus` and `memoryGiB` in the launcher's preferences, started the app with
`VFMG_STATS=1`, waited for `guest-launch-vrchat: in a world`, waited 60 s more, then recorded for
120 s and quit through the app (Steam stopped cleanly). Recorded:

- Frame rate and present intervals from the executor (5 s windows): median of the per-window
  medians and 95th percentiles, the worst 99th percentile, the longest interval.
- Guest: `/proc/stat` busy time, PSI `cpu some` (share of time a runnable task waited for a CPU),
  memory and swap, per-thread CPU of the `VRChat.exe` process.
- Mac: CPU time of `vfm-vmm` and every executor process (`VRChat --link`), per-thread `%CPU` and
  priority from `ps -M` every 15 s, `footprint` of `vfm-vmm`.

The Mac was not idle: Creative Cloud used about one core and Docker Desktop's VM about 0.4 throughout
(1-minute load average before each run in the table).

## Results

| vCPUs / GiB | Load | fps | Interval p50 / p95 / p99 worst / max (ms) | Game main thread | Guest busy (vCPUs) | PSI cpu | VMM / executors (% of a core) |
|---|---|---|---|---|---|---|---|
| 6 / 24 (a) | 7.3 | 83.3 | 9.9 / 16.2 / 82.0 / 348.8 | 78% | 2.41 | 10.4% | 275 / — |
| 6 / 24 (b) | 5.8 | 115.4 | 8.5 / 10.9 / 16.9 / 56.4 | 95% | 2.84 | 11.7% | 310 / 57 |
| 8 / 24 | 7.8 | 90.2 | 10.8 / 14.6 / 23.6 / 45.8 | 94% | 3.07 | 8.1% | 356 / 52 |
| 10 / 24 | 13.6 | 106.4 | 9.2 / 11.6 / 16.7 / 51.1 | 95% | 3.17 | 4.3% | 356 / 52 |
| 8 / 12 | 5.1 | 112.3 | 8.7 / 11.3 / 20.0 / 47.5 | 95% | 3.05 | 7.3% | 344 / 56 |
| 8 / 8 | 3.2 | 105.4 | 9.3 / 11.8 / 20.9 / 148.1 | 95% | 3.01 | 6.6% | 334 / 53 |
| 8 / 24, vCPU QoS | 7.7 | 113.8 | 8.7 / 10.8 / 16.2 / 53.1 | 96% | 3.18 | 6.3% | 358 / 52 |
| 4 / 24 (×3) | — | did not reach a world | | | | | |

Run 6/24 (a) was the first run, and its executor processes were not yet all counted. "vCPU QoS" used
a libkrun copy whose vCPU threads call `pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE)`
(`external/libkrun/src/libkrun/src/vmm/macos/vstate.rs:458`): `ps` showed them at priority 46
instead of 31.

Memory, from the same runs:

| Guest GiB | Guest used (excl. cache) | File cache | zram swap used | PSI memory | `VRChat.exe` RSS | `vfm-vmm` footprint |
|---|---|---|---|---|---|---|
| 24 | 6.8–7.4 GiB | 4.2 GiB | 0 | 0 | 4.1 GiB | 4.6–5.3 GB |
| 12 | 7.3 GiB | 4.1 GiB | 0 | 0 | 4.1 GiB | 4.9 GB |
| 8 | 5.7 GiB | 1.8 GiB | 1.9 GiB | 0 | 3.4 GiB | 4.8 GB |

## Findings

- **VRChat is limited by its main thread.** In every complete run the game's main thread was busy
  94–96% of the time, and the whole game used 2.2–2.4 cores' worth of guest CPU (Unity's render thread
  ~23%, the first job worker ~16%, DXMT's encode thread ~12%). The guest kept about 3 vCPUs busy
  whatever it was given.
- **More than 6 vCPUs did not raise the frame rate.** Frame rate varied between runs (90–115 fps)
  without following the vCPU count; the spread matches the background load and where macOS placed
  the main thread **[I]**. Waiting for a CPU fell from ~11% (6) to 4% (10), but the VMM spent more
  Mac CPU for the same guest work: 3.1 cores at 6 vCPUs, 3.4–3.6 at 8 and 10.
- **4 vCPUs failed every time (0 of 3).** Run a: VRChat started 72 s after boot and then looped on
  `Failed to connect to network region` (jp) every 30 s without entering the home world. Run b:
  Steam started the game at 07:18:18 and its process exited at 07:18:28, before VRChat wrote a log.
  Run c: no world within the launcher's timeout (not examined further). All 7 runs with 6, 8 or 10
  vCPUs reached the world, six of them in 87–95 s (the first run took 441 s; not examined). Why 4 fails is not known **[I]**; the Mac is not short of host cores.
- **The Mac side of rendering is small.** All executor processes together used 0.52–0.57 of a core;
  the busiest executor thread ~40%. Encoding render commands (`encodeCommands`) is the largest host
  call by time.
- **Guest memory size barely changes the Mac's cost.** `vfm-vmm`'s footprint stayed at 4.6–5.3 GB from
  8 to 24 GiB of guest memory, because free page reporting returns what the guest does not use. The
  home world fits in 8 GiB with ~2 GiB in zram and no memory pressure; the only cost seen was one
  148 ms interval. Busy instances have held more than 12 GB ([2026-12-12](2026-12-12-m10-m13.md#memory-2026-12-12)),
  which the home world does not reach.
- **User-interactive QoS on vCPU threads looked promising in one run:** 113.8 fps and the lowest
  99th percentile (16.2 ms), within the spread of the runs without it. Repeated runs follow.

## vCPU QoS, repeated (later on 2026-12-19)

App built from `c6027ac` (main, with `patches/libkrun/0004`) and a copy whose `libkrun.2.dylib`
was built from the same sources without 0004; otherwise identical. Each launched with `open` at
the new defaults (6 vCPUs, 24 GiB), alternating without/with, three times each, same method as
above. VRChat's frame limit was back at 60 fps, so these runs measure pacing at the limit, not
throughput. `ps` showed the vCPU threads at 46 with the patch and 31 without.

| Run | Load | fps | Interval p50 / p95 / p99 worst / max (ms) | Guest busy (vCPUs) | PSI cpu | VMM (% of a core) |
|---|---|---|---|---|---|---|
| without 1 | 7.1 | 59.8 | 16.7 / 18.5 / 21.4 / 49.8 | 1.69 | 4.3% | 197 |
| with 1 | 4.9 | 59.9 | 16.7 / 17.7 / 20.8 / 48.7 | 1.70 | 3.5% | 198 |
| without 2 | 4.7 | 59.7 | 16.7 / 18.5 / 21.0 / 41.1 | 1.70 | 4.5% | 197 |
| with 2 | 5.6 | 59.9 | 16.7 / 17.6 / 19.5 / 44.8 | 1.69 | 3.4% | 198 |
| without 3 | 4.1 | 59.7 | 16.7 / 18.5 / 21.0 / 48.1 | 1.75 | 4.1% | 200 |
| with 3 | 3.9 | 60.0 | 16.7 / 17.8 / 20.7 / 48.4 | 1.66 | 3.9% | 199 |

- **QoS gives a small, consistent improvement:** in every pair the 95th-percentile interval was
  lower (17.6–17.8 ms against 18.5 ms), the worst 99th percentile equal or lower, and the guest
  waited less for a CPU, at the same Mac CPU. The main thread was ~50% busy at 60 fps.
- **QoS needs the app's launch path.** Six earlier runs of `build/bin/vfm-vmm` started from a
  shell in a Claude Code session showed the vCPU threads at 31 with and without the patch; a
  test program there that set `QOS_CLASS_USER_INTERACTIVE` (the call succeeded) also stayed
  at 31. Processes started that way are capped; apps opened through Launch Services are not.
  Development measurements of QoS must use the app.

## Defaults chosen (ADR-0038)

- vCPUs: performance cores − 2, between 6 and 8 (6 on this Mac); Settings allows 6 up to all cores.
- Guest memory: physical − 8 GiB, between 8 and 24 GiB (24 on this Mac); Settings allows 4 GiB up
  to physical − 4 GiB.
- vCPU threads with user-interactive QoS (`patches/libkrun/0004`).

## Not measured

Busy instances and world changes (where job workers and memory grow), other Mac models, an idle Mac,
QoS without VRChat's frame limit, 5 or 7 vCPUs, and why 4 vCPUs fails.

## Settings in the app (later on 2026-12-19) **[V]**

In the app built from `c6027ac`, driven through the accessibility interface: Settings showed
"CPU cores: 10 of 10" and "Guest memory: 32 of 64 GB" (the saved values). Restore Defaults
filled 6 and 24, left the disk and folders as they were, and disabled itself; Cancel discarded
the draft (reopened Settings showed 10 and 32, preferences unchanged). Restore Defaults then
Apply, confirmed, removed `cpus` and `memoryGiB` from the preferences and showed "Applies next
launch". The saved values were then written back.
