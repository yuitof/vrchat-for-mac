<!-- SPDX-License-Identifier: MIT -->
# A Windows camera of our own instead of a patched capture filter, 2026-12-29

Wine's capture filter offers RGB24 only, and its Smart Tee cannot connect a preview as RGB32, which VRChat needs. Until now a patched
`qcap.dll` does that (ADR-0066). `vfm-webcam.dll` (`guest/camera/`) is a DirectShow camera with a preview pin of its own. Wine uses the
Smart Tee only for cameras without one (`dlls/qcap/capturegraph.c`, `match_smart_tee_pin`, Valve's `experimental_11.0`) **[V]**, so
nothing in Wine has to change.

How the parts work together is in [camera](../camera.md), and the decision is ADR-0082.

## In test programs

M1 Max, a copy of a disk without Steam running, Proton `experimental-11.0-20261221` with Valve's `qcap.dll`. `tools/camera-probe` opened the preview
as RGB32 through the capture graph, in the Steam Linux Runtime 4 container:

- **[V]** With made-up pictures at 15 fps: 75 in 5 s, 74 of them new, and the same after a stop and a new start. Stopping took 20-30 ms, and
  no reference was left.
- **[V]** With the VMM's test pattern through `vfm-camera`, in a copy of the game's prefix, registered with the command that `vfm-proton` uses: 86-90 pictures in 6 s in each
  of four runs with two cameras. The pattern changes 3 times per second, and all its changes arrived. The registration took 5 s.
- **[V]** After a start of the VM without cameras, the registration removed them from the registry.
- **[V]** The same with a kernel without module support, on which no service failed.

## In VRChat

The owner's disk, VRChat from Steam with Easy Anti-Cheat, home world, the FaceTime HD Camera at Low. The saved webcam and Selfie Expression were found by VRChat at its start.

- **[V]** Easy Anti-Cheat's session began, and VRChat loaded `vfm-webcam.dll`. In sessions of 3 and 17 minutes nothing in VRChat's log pointed to a refusal.
- **[V]** 1,296 kB per second arrived, which is 240 × 180 at 10 pictures per second. One of eight samples had half of that, while the Mac built a kernel and ran a second VM.
- **[V]** The pictures were stopped for 12 s. Nine or ten of the game's threads, together about one core, did nearly nothing in that time and went on when the pictures
  came back. VRChat had loaded `mediapipe_c.dll`. **[I]** They are its face tracking.
- **[V]** "vfm-camera: Invalid argument" in the VMM's log comes from a program that opens a camera and closes it at once, as VRChat does first. It has no effect.

## In VRChat at 1920 × 1080

The same disk and world with the app and the DLL of branch `windows-camera-full-quality` (0917d00), the kernel without modules, and the FaceTime HD Camera at 1920 × 1080 and 30 per
second. The game's window was hidden, 6 vCPUs. The frame rate is the executor's (`VFMG_STATS`), means of 30 s.

| Camera | Game's frames per second | Cores, `VRChat.exe` | Cores, the VM's process |
|---|---:|---:|---:|
| None | 75-84 | 1.8-2.0 | 2.6-2.9 |
| 400 × 300 at 15 | 59-66 | 3.0 | 3.6-3.9 |
| 1920 × 1080 at 30 | 47-57 | 3.2-3.6 | 4.8-5.2 |

- **[V]** 29 or 30 pictures per second arrived in most samples, 27 in the last session. Easy Anti-Cheat's session began, and VRChat's log had no refusal in four sessions, the longest of 18 minutes.
- **[V]** Most of the cost is there with small pictures too. **[I]** It is VRChat's face tracking.
- **[V]** At a low frame rate VRChat pauses Selfie Expression by itself ("Selfie Expression paused due to low framerate") and closes the camera meanwhile. It happened once, for 82 s, at 12-40
  frames per second while the Mac's load was high.
- **[V]** VRChat ended once without quitting, 18 minutes after its start and 6 s after the relay ran again after a stop of 38 s. Its log stopped without the lines of a quit, and at the next start it had switched
  Selfie Expression off, as its note of a proper quit was not set. There was no dump. **[U]** The cause. Nine more stops of 3 to 60 s in two sessions, five of them of 38 s, did not
  repeat it, nor did six stops with `tools/camera-probe` at the same size.
- **[I]** VRChat opens the camera again when it gets no pictures for long: after stops of 38 and 60 s it had the size that this DLL takes without a list.
- **[U]** Which size VRChat asks for. This DLL offers only one, and Wine's logs are off in VRChat's process.

## With the sizes of VRChat's own qualities

Branch `camera-800x600` (ADR-0080): the camera offers four sizes, and the VMM sends what a program chooses. `tools/camera-probe` set a size and a rate on the preview pin and connected it to Wine's sample
grabber for 6 s, twice each. A copy of the disk, VRChat not running, 6 vCPUs, the VMM's test pattern of 30 pictures per second.

| Chosen | Pictures per second | The whole guest's cores |
|---|---:|---:|
| Nothing, which gives 800 × 600 at 30 | 30 | 0.23 |
| 800 × 600 at 30 | 30 | 0.22 |
| 800 × 600 at 20 | 20 | 0.18 |
| 640 × 480 at 20 | 20 | 0.13 |
| 320 × 240 at 15 | 15 | 0.07 |
| 176 × 144 at 5 | 5 | 0.06 |

- **[V]** No picture was missed at 30, and a saved picture of each run had the pattern in the right size, place and colors, in RGB32 and in RGB24.
- **[V]** After the relay was stopped for 38 s during use at 640 × 480 and 20, pictures came again in the same size and rate, and after it was killed too. Meanwhile the program got black.
- **[V]** A pin with a chosen type must offer only that one. Wine's sample grabber connects its input again with the first type that the camera's pin offers when that differs (`dlls/qedit/samplegrabber.c`,
  `sample_grabber_source_DecideAllocator`). While the pin still offered all types, every size but the first failed with `VFW_E_NOT_CONNECTED`, and the chosen rate was lost.
- **[V]** For these sizes the VMM would choose 1760 × 1328 or 640 × 480 of the FaceTime HD Camera, 1920 × 1440 or 640 × 480 of an iPhone, and 1920 × 1440 of its Desk View, all 4:3. No camera was started.

## Which size VRChat chooses

2026-12-30, VRChat in its home world on a copy of the disk, app and DLL of branch `camera-800x600`. For each run VRChat's own preferences were set on the disk while VRChat was closed:
Selfie Expression on, automatic quality off, and `VRC_TRACKING_SELFIE_FACE_TRACKING_QUALITY_LEVEL`. The VMM's log shows what VRChat asked for.

| VRChat's quality level | Size | Pictures per second at the start | After a change in VRChat |
|---|---|---:|---:|
| 1, Performance | 176 × 144 | 30 | 5 |
| 2, Balanced | 320 × 240 | 30 | 15 |
| 3, High Quality | 640 × 480 | 30 | 20 |
| 4, Best Quality | 800 × 600 | 30 | 30 |
| 0 | camera not opened | | |

- **[V]** VRChat chooses the size from its own quality, one of the four offered sizes for each level.
- **[V]** The owner changed the quality from Best Quality down to Performance and back while Selfie Expression was on. VRChat opened the camera again by itself at each step, with the size and the rate
  that its wiki gives for that quality. Selfie Expression did not have to be turned off and on.
- **[V]** When Selfie Expression is on at VRChat's start, it asks for the size of the quality too, but for 30 pictures per second at every level.
- **[V]** The FaceTime HD Camera ran, at 640 × 480 for the smaller sizes.
- **[V]** VRChat ran for 41 minutes with the camera on and Easy Anti-Cheat running, most of the time at 800 × 600 and 30, using about 3.3 cores. The relay was stopped for 38 s twice, the second time 18 minutes in, as
  before the crash at 1920 × 1080. VRChat went on both times and opened the camera again at 800 × 600 within 5 s.

## Not tried

**[U]** The avatar's face was not looked at. Hours of use, choosing another camera in VRChat's menu, the iPhone's cameras, unplugging a camera, a new prefix,
and a whole system image from `scripts/build-rootfs.sh`.
