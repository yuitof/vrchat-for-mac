# VRChat frame pacing on the built-in Retina display

**[V]** The M1 Max ran VRChat in a visible window with a 2560×1440 drawable on the built-in
display, which reported 120 Hz. A temporary executor build assigned a sequence number to each
Metal presentation request and recorded its submission time, GPU completion time and Metal
`presentedTime`. The capture covered startup and 19 seconds of steady in-world rendering near 60 fps.
Metal reports zero for a drawable that has yet to be displayed or whose frame was dropped. The
analysis used positive display timestamps to reconstruct display order, independent of callback
delivery order. [Metal presentation timestamp](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime)

| VRChat sample | Submitted | Positive display timestamp | Zero timestamp | Out-of-order displays |
|---|---:|---:|---:|---:|
| Startup through end of steady capture | 2,920 | 2,899 | 21 | 0 |
| Steady 19-second interval | 1,138 | 1,137 | 1 | 0 |

**[V]** In the steady sample, the median display interval was 16.67 ms, the 95th percentile was
20.23 ms and the longest interval was 42.71 ms. For that 42.71 ms interval, the two presentation
requests arrived 16.32 ms apart and the GPU finished them 16.45 ms apart. The delayed frame reached
the display 31.28 ms after its GPU work ended. The following frame's display timestamp was just
0.49 ms later. A separate 33.26 ms display interval already had a 38.20 ms submission gap and
30.73 ms between GPU completions.

**[V]** Every request in the capture used immediate `presentDrawable`, with
`CAMetalLayer.displaySyncEnabled` off. DXMT disables layer display sync when creating the presenter
(`external/dxmt/src/dxmt/dxmt_presenter.cpp:19`), computes a minimum duration from DXGI's sync
interval or DXMT's configured frame cap (`external/dxmt/src/d3d11/d3d11_swapchain.cpp:878`), and
uses immediate presentation for a zero duration (`external/dxmt/src/dxmt/dxmt_context.cpp:1101`).
The existing executor FPS counter counts [presentation requests](../../gpu/executor/src/v1.rs#L246).

**[V]** A native Metal window used the steady VRChat GPU completion timestamps as its submission
schedule for the same 718 frames in each run. The probe used a solid-color render pass on the same
display. All three runs preserved presentation order. Enabling layer display sync alone still
produced many 8.33 ms and 25 ms intervals. A 16.67 ms minimum duration held 707 of 717 intervals
to 16.67 ms. The probe tested display behavior with a controlled input schedule.

| Native Metal presentation mode | 95th-percentile display interval | Maximum display interval |
|---|---:|---:|
| Immediate, layer display sync off | 23.74 ms | 36.66 ms |
| Immediate, layer display sync on | 25.00 ms | 33.33 ms |
| 16.67 ms minimum duration, layer display sync off | 16.67 ms | 25.00 ms |

**[I]** Uneven display timing explains a hitch even when consecutive frames arrive on time and
in sequence. Delays before presentation also contributed to some hitches. The trace covers one
windowed session and measures drawable order and timing. It does not establish the temporal order
of the rendered image content or cover fullscreen or external displays.

## December 21 retest during desktop mouse-look

**[V]** On the M1 Max with the built-in display reporting 120 Hz, a diagnostic build
logged Metal present requests, command-buffer commit times, GPU start and end times, and
drawable presentation timestamps. A host probe sent four 180-sample left and right turns
at a nominal 120 Hz, first at ±6 and then at ±12 points per event. TCP 7002 carried the
corresponding relative input. The test alternated immediate presentation and adaptive
pacing within the same game session. Statistics exclude gaps between scripted turns.

**[V]** One immediate-presentation gap was 29.94 ms even though the two requests were
16.29 ms apart and their GPU completions were 16.16 ms apart. Four ordinary +11 or +12
mouse messages arrived during the gap. A separate dropped frame took 51.93 ms from the
present request to GPU completion. A later trace recorded a 33.33 ms display gap in which
the affected frame was committed within 0.05 ms, waited 16.23 ms to start on the GPU, and
ran for 4.59 ms. Another 41.67 ms gap already had a 36.80 ms interval between present
requests. These were distinct timing patterns.

**[V]** A 16.67 ms minimum presentation duration reduced display jitter at the observed
60 fps cadence. The test executor selects this policy for immediate presents from a
visible host window when 32 requests average within 2.5% of half the current refresh
rate on a display at 100 Hz or higher. The policy relearns after a long gap, a display
change, faster consecutive requests, or a slow drawable acquisition. Explicit guest
presentation durations continue through DXMT. The shorter single-refresh hint still
had a 25 ms 95th-percentile display interval in its comparison run.

| Paired test | Present requests | Display interval p95 / max | Median request to display |
|---|---:|---:|---:|
| A, immediate | 354 | 25.00 / 54.17 ms | 18.10 ms |
| A, adaptive | 356 | 16.67 / 25.00 ms | 25.46 ms |
| B, immediate | 356 | 22.22 / 33.33 ms | 18.06 ms |
| B, adaptive | 357 | 16.67 / 25.00 ms | 24.97 ms |
| Commit trace, immediate | 352 | 25.00 / 41.67 ms | 19.53 ms |
| Commit trace, adaptive | 354 | 16.67 / 25.00 ms | 24.80 ms |
| Commit trace, adaptive repeat | 357 | 16.67 / 25.00 ms | 23.38 ms |

**[I]** Pacing reduces visible timing variation at the cost of several milliseconds from
request to display. Delays in frame production and Metal queue scheduling can still
produce a hitch. The timestamp trace narrows where those delays occur. It does not
identify which other GPU work or guest scheduling activity caused them.

**[V]** The cadence logic was also exercised with a synthetic clock. It entered pacing
after 32 half-refresh intervals and returned to immediate presentation for faster
production, a hidden window, and a switch to 60 Hz. In the drawable-acquisition probe,
one wait longer than half the target period or three consecutive waits longer than
one sixteenth of the period released pacing.

**[V]** The uninstrumented test executor passed the in-world turn check in a
1209×680-point window. The largest interval between complete window-capture samples
during those turns was 18.17 ms. Window-capture timestamps measure a different stage
from Metal's presentation timestamps. All 11 executor tests passed, and the GPU
fuzzer completed 30 sessions of 100 iterations without a fault, hang, or abort.

## December 21 follow-up with a stationary view

**[V]** On the same Mac, the window was 1280×720 points and the built-in display
reported 120 Hz. A diagnostic executor alternated immediate and adaptive Metal
presents in the same world. It recorded request, command-buffer commit, GPU start
and end, and positive Metal `presentedTime` by drawable sequence number. The table
uses two roughly six-second samples per mode, with one pair in each order. All
requests in those samples had a display timestamp. Segments that included the
window becoming hidden or reappearing were excluded, and intervals were measured
within each sample. All 728 adaptive requests used the 16.67 ms minimum duration.

| Measurement | Immediate | Adaptive |
|---|---:|---:|
| Displayed frames | 725 | 728 |
| Display intervals within 0.5 ms of 16.67 ms | 276 / 723 (38.2%) | 701 / 726 (96.6%) |
| Display intervals below 12.5 ms | 32 | 11 |
| Display intervals of 24.5 ms or more | 4 | 14 |
| Display interval p95 / p99 / max | 20.22 / 22.13 / 30.46 ms | 16.67 / 25.00 / 25.00 ms |
| Present request to display, median | 9.59 ms | 26.70 ms |
| GPU completion to display, median | 0.37 ms | 17.53 ms |

**[V]** All displayed drawables remained in sequence. In one immediate-presentation
pair, present requests arrived 16.08 ms apart and the GPU finished them 16.21 ms
apart. The screen interval was 25.00 ms, followed by 2.08 ms. In a different pair
the screen interval was 30.46 ms and the requests were already 27.95 ms apart.
The latter command buffer was committed 0.05 ms after its request and completed
11.57 ms after the request.

**[V]** Approximately 8 ms guest `/proc/<pid>/task/<tid>/schedstat` samples were
aligned to the host using the lowest observed SSH delivery offsets. The samples
covered 24.78 ms of the 27.95 ms request gap. Over the covered interval, the game
process's main thread accumulated 16.33 ms of CPU time and 0.14 ms of runnable
wait. The active DXMT encode thread accumulated 1.16 ms of CPU time and 0.07 ms
of runnable wait. These counters apply to the sampled interval and do not
identify what executed or which wait accounted for the rest of the gap.

**[I]** Immediate presentation can display adjacent ready frames unevenly. The
adaptive hint improves the usual spacing by waiting for a minimum duration
between presents. It added 17.11 ms of median request-to-display time here,
nearly all after GPU completion, and produced more intervals near 25 ms in
these stationary samples. Earlier turn samples showed smaller latency increases.
The request gaps and GPU queue delays measured above are separate sources of a
hitch. The current measurements do not resolve the cause of the request gaps
inside the guest or isolate the compositor's scheduling decision.

## December 21 rerun with the game FPS limit set to Unlimited

**[R]** The user changed VRChat's FPS setting to Unlimited before the rerun.

**[V]** The 1280×720-point window was visible on the built-in 120 Hz display.
The same diagnostic executor alternated immediate and adaptive modes across
six roughly nine-second stationary samples. It then ran four 180-event scripted
turns at ±6 and ±12 points per event in each mode, at a nominal 120 Hz.
Statistics use adjacent positive Metal timestamps within each sample or turn.
The window stayed visible during the samples. No adaptive minimum-duration
hint was used in any of them.

| Sample | Present requests/s | Displayed / requested | Display interval p95 / max | Median request to display |
|---|---:|---:|---:|---:|
| Stationary, immediate | 88.6 | 2,444 / 2,447 | 13.97 / 35.51 ms | 9.23 ms |
| Stationary, adaptive eligible | 87.9 | 2,422 / 2,423 | 14.05 / 27.81 ms | 9.26 ms |
| Turning, immediate | 78.9 | 464 / 467 | 16.67 / 58.33 ms | 19.34 ms |
| Turning, adaptive eligible | 77.5 | 458 / 463 | 16.67 / 29.17 ms | 18.92 ms |

**[V]** The longest stationary display interval, 35.51 ms, followed a
38.72 ms gap between present requests. During a scripted turn, one 58.33 ms
display interval followed a 52.25 ms request gap. A different pair during a
turn arrived 10.81 ms apart and finished on the GPU 11.32 ms apart, yet was
displayed 25.48 ms apart. The turn samples also showed a higher median lag from
GPU completion to display (11.13–11.62 ms) than the stationary samples
(0.32 ms).

**[I]** The uncapped cadence kept the half-refresh policy inactive in this run.
Both late requests and delays after GPU completion can still interrupt a turn.
The timestamp capture measures the delay from the host's Metal present call
until Metal reports the drawable displayed. It excludes input delivery and
game work before the call, and does not resolve why display scheduling differed
between the stationary view and the scripted turns.
