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
