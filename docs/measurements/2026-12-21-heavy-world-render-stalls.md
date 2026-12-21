# Heavy-world rendering stalls on December 21, 2026

**[V]** The installed VRChat for Mac app was running on the M1 Max with 8 vCPUs
and about 16 GiB of guest RAM. The user played in a heavy world and reported
occasional screen freezes of roughly 200–500 ms **[R]**. The guest's thread CPU and
wait state were sampled every 20 ms. A guest render wait triggered a one-second
stack sample of the Mac graphics executor. Times below are approximate UTC
times, with the guest clock aligned to the host using SSH round trips.

**[V]** A two-minute Metal System Trace recorded 2,226 presentation requests
from the game executor. The median request interval was 48 ms. There were 19
intervals of 200–500 ms and three longer intervals.

| Approximate start | Guest observation | Mac executor stack |
|---|---|---|
| 13:09:54 | Render thread polled for 280 ms while the game main thread slept for 380 ms | Synchronous Metal render-pipeline creation in 213 of 280 samples, including waits in the Metal compiler scheduler |
| 13:10:22 | Main thread slept for 2.76 s. Several graphics replies exceeded the guest transport's 2 s warning threshold | Metal fragment shader variant compilation in all 292 samples. GPU utilization later reached 0% and recovered without a GPU reset |
| 13:11:07 | Main thread slept for 720 ms shortly after AppKit reported the window hidden | `CAMetalLayer.nextDrawable` was waiting on a semaphore in 126 of 272 samples |
| 13:12:05 | A 200 ms render-thread poll was followed by several similar waits during about a second of main-thread sleep. AppKit reported the window visible and key | Synchronous render-pipeline creation in 254 of 269 samples |
| 13:12:47 | Render thread polled for 420 ms with the window visible | Synchronous render-pipeline creation in 264 of 279 samples |
| 13:13:11 | Render thread polled for 240 ms with the window visible | Synchronous render and mesh pipeline creation in 242 of 258 samples |
| 13:13:25 | Main thread slept for 760 ms shortly after AppKit reported the window hidden | `CAMetalLayer.nextDrawable` was waiting in 176 of 292 samples |

**[V]** DXMT calls the synchronous `newRenderPipelineStateWithDescriptor`
API (`external/dxmt/src/winemetal/unix/winemetal_unix.c:619`). The Mac
executor dispatches graphics requests serially and advances the shared ring
only after dispatch returns. This lets a pipeline compile hold up unrelated
graphics requests waiting behind it. The guest logged commands still queued
and an active executor, with zero protocol errors. Guest memory and I/O
pressure were near zero around the 13:09:54 and 13:10:22 stalls, and the GPU
recovery count stayed constant. [Executor ring processing](../../gpu/executor/src/lib.rs#L331)

**[I]** Synchronous host pipeline compilation is the leading explanation for
the intermittent in-world freezes. A drawable wait also stalled the executor
during a window visibility transition. The measurements do not identify the
specific world or avatar shader or map each user-observed hitch to a timestamp.
Stack counts describe each capture interval and guest thread waits can span
multiple graphics requests. Metal System Trace used appreciable Mac resources
and may have affected frame timing. Stack samples in the table were taken after
it stopped recording.

## Deferred pipeline creation

**[V]** The Mac executor now dispatches render and mesh pipeline creation to
a worker and registers the returned Metal objects before replying. Requests
with explicit binary archives stay on the executor to preserve archive ordering. A draw
that needs an unfinished pipeline can still wait in DXMT.

**[V]** In the regression test, an unrelated request received its reply in
1.34 ms while a test pipeline compilation took 300 ms. The test also verified
a release during compilation and the deferred pipeline and error replies.
The native D3D11 triangle through protocol v1 rendered 20,200 reference
pixels with zero mismatches, including a real Metal pipeline creation that
took 59.4 ms. The executor and provider passed 13 tests, and the protocol v1
fuzzer completed 60 sessions of 120 iterations with zero faults, hangs or
aborts.
