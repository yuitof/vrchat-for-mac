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

## Not tried

**[U]** The avatar's face was not looked at. Hours of use, choosing another camera in VRChat's menu, the iPhone's cameras, unplugging a camera, a change of
quality during use, a new prefix, a whole system image from `scripts/build-rootfs.sh`, and what VRChat asks of a camera with several sizes.
