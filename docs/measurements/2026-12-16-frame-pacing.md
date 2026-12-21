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

## December 21 comparison of guest and Mac mouse paths

**[V]** A diagnostic executor recorded request, commit, GPU start and completion,
and Metal's drawable presentation timestamp on the M1 Max. VRChat remained at
Unlimited in a visible 1280×720-point window on the built-in 120 Hz display.
Each test ran two sets of four 180-event turns at ±6 and ±12 points at 120 Hz.
The Mac probe posted relative HID movement through the usual input path. The
guest probe called the same `XTestFakeRelativeMotionEvent` function used by the
input agent (`guest/input-agent/vfm-input-agent.c:485`) directly on the guest's
X server. This left the Mac pointer stationary. The first and last 150 ms of
each turn were excluded. In a separate check, downsampled host window captures
changed by 50.83 RGB levels on average during the guest-only turn, compared with
0.07 while stationary and 0.08 after the reverse turn.

| Turn input and Metal policy | Requests/s | Median GPU completion to display | Present request to display p50 / p95 | Display gap p95 / p99 / max | Zero display timestamps |
|---|---:|---:|---:|---:|---:|
| Guest only, immediate | 83.4 | 0.34 ms | 8.09 / 11.06 ms | 15.52 / 18.48 / 32.53 ms | 3 / 789 |
| Mac mouse, immediate | 81.9 | 11.98 ms | 19.78 / 26.01 ms | 16.67 / 20.83 / 33.33 ms | 25 / 782 |
| Mac mouse, minimum display duration of 8.33 ms | 81.0 | 11.89 ms | 19.76 / 23.58 ms | 16.67 / 25.00 / 33.33 ms | 0 / 773 |
| Mac mouse, absolute target of request time plus 12 ms | 81.5 | 16.13 ms | 24.06 / 27.92 ms | 16.67 / 16.67 / 25.00 ms | 0 / 778 |

**[V]** Adjacent frames finished on the GPU 11.91 ms apart at the median in
the guest-only runs and 12.19 ms apart in the Mac mouse runs. The p95 absolute
difference between the display gap and the GPU-completion gap increased from
0.65 ms to 6.33 ms. Under immediate presentation, 75.8% of Mac-mouse display
intervals were within 0.35 ms of a multiple of 8.33 ms, against 3.6% of guest-only
display intervals. Only 1.8% of the Mac-mouse GPU-completion intervals fell near
that grid. The window remained visible in both tests.

**[V]** A separate native Metal window replayed 471 GPU-completion times from
the earlier unlimited turn trace as its submission schedule. The immediate
run reproduced a 6.89 ms p95 difference between GPU-completion gaps and display
gaps. Display sync, the 8.33 ms minimum duration, and a 12 ms absolute target
each put the native replay's display intervals on the 8.33 ms grid. They raised
median request-to-display latency from 4.63 ms to 20.41, 20.10, and 24.10 ms
respectively. These values describe the native replay only.
[Metal minimum display duration](https://developer.apple.com/documentation/metal/mtlcommandbuffer/present%28_%3Aafterminimumduration%3A%29)
[Metal absolute presentation time](https://developer.apple.com/documentation/metal/mtlcommandbuffer/present%28_%3Aattime%3A%29)

**[I]** The difference between the two input paths appears after GPU completion.
Most display intervals on the Mac mouse path land on a refresh grid while
GPU completion stays irregular. The absolute target reduced the worst gap
observed in the live comparison and added 4.28 ms to median latency. The
minimum-duration test eliminated zero display timestamps in its samples and
had similar median latency, but more gaps of at least 24.5 ms than the immediate
run. These tests used different series of live frames, so the single largest
gap in each series also reflects variation in frame production.

### Separating Mac pointer recentering from mouse activity

**[V]** A second diagnostic build alternated normal recentering and suppressing
the call to move the Mac pointer back to the window center. Both modes kept
AppKit mouse events and relative movement to the guest. The host probe reversed
its six-point input every 18 events at 120 Hz, which kept the pointer inside
the game window even with recentering suppressed. Two sets of four turns ran
in each mode with the game window visible. The trace observed 93 recenters in
the measured sections with normal recentering and zero with it suppressed.

| Immediate presentation | Requests/s | Median GPU completion to display | p95 absolute difference between GPU and display gaps | Present request to display p50 / p95 |
|---|---:|---:|---:|---:|
| Normal pointer recentering | 73.6 | 10.82 ms | 6.01 ms | 19.46 / 23.63 ms |
| Pointer recentering suppressed | 74.1 | 10.85 ms | 5.95 ms | 19.47 / 23.66 ms |

**[I]** Pointer recentering is unnecessary for the delay pattern to occur.
Guest-only camera turns avoid most of the delay, so the effect depends on
the host mouse path under the conditions tested. A separate native replay
with pointer activity did not reproduce the same relationship consistently.
The traces narrow the effect to host presentation scheduling during VRChat
mouse-look. They do not identify the precise macOS scheduling decision.

## December 21 comparison of system and transparent cursor hiding

**[V]** The installed launcher started a temporary executor built from `c3c6538`.
The test used the built-in ProMotion display and a visible 1512×949-point game
window. The executor independently toggled its system cursor hide
(`NSCursor.hide`) and its transparent AppKit cursor rectangle, while preserving
relative input and recentering. For each cursor state, it recorded two passes
of four 180-event turns using six-point mouse steps at 120 Hz, reversing
direction every 18 events. The analysis trimmed the first and last 150 ms
of each turn.

**[V]** DXMT supplied an 8.33 ms minimum duration during the measured gameplay
in this session. The diagnostic build also repeated the matrix with immediate
presentation substituted at the validated host Metal call. In that comparison,
every sampled request used immediate presentation.

| Cursor state, immediate presentation | Requested frames/s | Display gaps within 0.35 ms of an 8.33 ms multiple | p95 absolute difference between display and GPU gaps | Median GPU completion to display | Present request to display p50 / p95 | Display gap p99 |
|---|---:|---:|---:|---:|---:|---:|
| Transparent cursor and system hide | 67.7 | 92.0% | 6.61 ms | 9.61 ms | 20.34 / 24.22 ms | 25.00 ms |
| System hide only | 64.4 | 94.7% | 6.40 ms | 8.79 ms | 20.54 / 24.15 ms | 25.00 ms |
| Transparent cursor only | 65.5 | 7.8% | 0.25 ms | 0.44 ms | 11.32 / 14.02 ms | 24.59 ms |
| Visible arrow | 63.7 | 10.8% | 0.23 ms | 0.47 ms | 12.36 / 14.32 ms | 25.00 ms |

**[V]** With the guest's 8.33 ms minimum duration in use, the median wait
after GPU completion was 4.70 ms with both hiding methods and 5.94 ms with the
transparent cursor alone. The p99 display gap was 25.00 ms in both modes.
The latency benefit from using just the transparent cursor was specific to
the immediate-presentation comparison.

**[V]** A separate immediate-presentation repeat compared both hiding methods
with the transparent cursor alone while Instruments recorded a Metal System
Trace. Both samples displayed 301 frames at approximately 63 requests/s.
The median wait from GPU completion to display was 9.36 ms and 0.43 ms
respectively. Median request-to-display latency was 21.20 ms and 11.77 ms.
The p95 absolute difference between GPU and display gaps was 6.71 ms and
0.33 ms.

**[V]** The same Instruments trace reported built-in-display VSync events.
Within the individual turns, 195 of 363 VSync intervals were about 16.67 ms
with the system cursor hidden. With the transparent cursor only, 530 of 556
VSync intervals were about 8.33 ms. Trimming another 100 ms from either end
of each turn left the medians at 16.67 ms and 8.33 ms respectively.
Instruments reported composited display surfaces in both conditions. The
trace attributes a direct-to-display eligibility failure to edge antialiasing
with fractional edge positions in both conditions.

**[I]** System cursor hiding explains why normal mouse-look shifted most
immediate presents onto the 8.33 ms grid in this test. The associated
change in VSync cadence is consistent with a change in ProMotion scheduling
within the composited path. The trace does not expose why macOS chooses
that cadence when the system cursor is hidden. Removing the system
hide can reduce latency when Metal is presenting immediately. In the
transparent-cursor run, seven of the eight gaps of at least 24.5 ms were
dominated by late requests, so the change cannot eliminate all visible
hitches. A transparent cursor can still allow macOS
shake-to-locate to reveal the pointer during fast motion.
[Shake-to-locate measurements](2026-12-19-shake-to-locate.md)
